import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:http/http.dart' as http;

import '../models/opds_models.dart';

/// Поиск по списку книг, который Флибуста выкладывает раз в сутки.
///
/// Это CSV на ~900 тысяч строк (~120 МБ):
/// `Фамилия;Имя;Отчество;Название;Подзаголовок;Язык;Год;Серии;ID`,
/// у книги с несколькими авторами — по строке на автора. В память файл не
/// загружается: каждый поиск последовательно читает его в отдельном изоляте.
class LocalCatalog {
  static const url = 'https://flibusta.is/catalog/catalog.zip';
  static const _header = 'Last Name;First Name;Middle Name;Title;';

  /// Ссылки, которые [open] открывает без сети.
  static const scheme = 'catalog:';

  final Future<Directory> Function() _directory;
  final http.Client _client;
  final String _url;

  File? _file;
  DateTime? _updatedAt;

  LocalCatalog(this._directory, {http.Client? client, String url = url})
      : _client = client ?? http.Client(),
        // ignore: prefer_initializing_formals
        _url = url;

  /// Каталог скачан и готов к поиску.
  bool get isReady => _updatedAt != null;
  DateTime? get updatedAt => _updatedAt;

  Future<void> init() async {
    final dir = await _directory();
    await dir.create(recursive: true);
    final file = _file = File('${dir.path}/catalog.txt');
    _updatedAt = await file.exists() ? await file.lastModified() : null;
  }

  /// Скачивает свежий список. Старый остаётся рабочим, пока новый не готов.
  /// [onProgress] получает 0..1, затем null — идёт распаковка.
  Future<void> download({
    void Function(double? progress)? onProgress,
    Future<void>? cancel,
  }) async {
    final target = _file!;
    final zip = File('${target.path}.zip');
    final unpacked = File('${target.path}.new');
    try {
      final response = await _client
          .send(http.AbortableRequest('GET', Uri.parse(_url),
              abortTrigger: cancel))
          .timeout(const Duration(seconds: 60));
      if (response.statusCode != 200) {
        throw LocalCatalogException('сервер ответил ${response.statusCode}');
      }
      final total = response.contentLength ?? 0;
      var received = 0;
      final sink = zip.openWrite();
      try {
        await for (final chunk
            in response.stream.timeout(const Duration(seconds: 60))) {
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) onProgress?.call(received / total);
        }
      } finally {
        await sink.close();
      }
      if (total > 0 && received != total) {
        throw LocalCatalogException('список скачан не полностью');
      }
      onProgress?.call(null);
      await _unpackInBackground(zip.path, unpacked.path);
      await unpacked.rename(target.path);
      _updatedAt = await target.lastModified();
    } finally {
      for (final f in [zip, unpacked]) {
        if (await f.exists()) await f.delete();
      }
    }
  }

  Future<void> delete() async {
    _updatedAt = null;
    final file = _file!;
    if (await file.exists()) await file.delete();
  }

  static Future<void> _unpackInBackground(String zip, String out) =>
      Isolate.run(() {
        final input = InputFileStream(zip);
        try {
          final entry = ZipDecoder()
              .decodeStream(input)
              .files
              .where((f) => f.isFile && f.name.endsWith('.txt'))
              .firstOrNull;
          if (entry == null) {
            throw LocalCatalogException('в архиве нет списка книг');
          }
          final output = OutputFileStream(out);
          entry.writeContent(output);
          output.closeSync();
        } finally {
          input.closeSync();
        }
        final file = File(out).openSync();
        try {
          final head = utf8.decode(file.readSync(_header.length),
              allowMalformed: true);
          if (head != _header) {
            throw LocalCatalogException('незнакомый формат списка книг');
          }
        } finally {
          file.closeSync();
        }
      });

  // ---- Поиск ----

  Future<OpdsFeed> searchBooks(String query) =>
      _run((path) => _searchBooks(path, query));

  Future<OpdsFeed> searchAuthors(String query) =>
      _run((path) => _searchAuthors(path, query));

  Future<OpdsFeed> searchSequences(String query) =>
      _run((path) => _searchSequences(path, query));

  /// Книги автора или серии по ссылке из [searchAuthors]/[searchSequences].
  Future<OpdsFeed> open(String href) {
    final uri = Uri.parse(href);
    final name = uri.queryParameters['name'] ?? '';
    final author = uri.path == 'author';
    return _run((path) => author
        ? _booksOfAuthor(path, name)
        : _booksOfSequence(path, name));
  }

  Future<OpdsFeed> _run(OpdsFeed Function(String path) search) {
    final path = _file!.path;
    return _isolate(search, path);
  }

  // статический, чтобы замыкание не тянуло в изолят http-клиент
  static Future<OpdsFeed> _isolate(
          OpdsFeed Function(String path) search, String path) =>
      Isolate.run(() => search(path));
}

class LocalCatalogException implements Exception {
  final String message;
  LocalCatalogException(this.message);
  @override
  String toString() => message;
}

const _maxResults = 300;

/// Больше строк одному запросу не нужно: он слишком общий.
const _maxRows = 20000;

const _authorFields = 0x07; // фамилия, имя, отчество
const _seriesField = 1 << 7;
const _bookFields = 0x1f | _seriesField;

class _Row {
  final List<String> f;
  _Row(this.f);

  String get id => f[8];
  String get author => f.take(3).where((s) => s.isNotEmpty).join(' ');

  /// «Серия 3|Другая серия 0» — у каждой серии в конце номер книги.
  Iterable<(String, int)> get sequences sync* {
    if (f[7].isEmpty) return;
    for (final part in f[7].split('|')) {
      final space = part.lastIndexOf(' ');
      final number = space < 0 ? null : int.tryParse(part.substring(space + 1));
      yield number == null
          ? (part.trim(), 0)
          : (part.substring(0, space).trim(), number);
    }
  }
}

String _fold(String s) => s.toLowerCase().replaceAll('ё', 'е');

final _separators = RegExp(r'[^\p{L}\p{N}]+', unicode: true);

List<String> _words(String query) =>
    _fold(query).split(_separators).where((w) => w.isNotEmpty).toSet().toList();

OpdsFeed _searchBooks(String path, String query) {
  final words = _words(query);
  final phrase = words.join(' ');
  final ranks = <String, int>{};
  int rank(_Row r) {
    final title = _fold(r.f[3]).split(_separators).join(' ').trim();
    if (title == phrase) return 0;
    if (title.startsWith(phrase)) return 1;
    final author = _fold(r.author);
    if (words.every(author.contains)) return 2;
    if (title.contains(phrase)) return 3;
    if (words.every('$author $title'.contains)) return 4;
    return 5;
  }

  final rows = _scan(path, words, _bookFields);
  for (final r in rows) {
    ranks.update(r.id, (old) => min(old, rank(r)), ifAbsent: () => rank(r));
  }
  final books = _toBooks(rows);
  books.sort((a, b) {
    final byRank = ranks[a.id]!.compareTo(ranks[b.id]!);
    if (byRank != 0) return byRank;
    if ((a.language == 'ru') != (b.language == 'ru')) {
      return a.language == 'ru' ? -1 : 1;
    }
    // чем меньше в названии лишнего, тем ближе оно к запросу
    if (ranks[a.id]! > 2 && a.title.length != b.title.length) {
      return a.title.length.compareTo(b.title.length);
    }
    return a.title.compareTo(b.title);
  });
  return OpdsFeed(
      title: 'Результат поиска книг', books: books.take(_maxResults).toList());
}

OpdsFeed _searchAuthors(String path, String query) {
  final counts = <String, int>{};
  for (final r in _scan(path, _words(query), _authorFields)) {
    counts.update(r.author, (n) => n + 1, ifAbsent: () => 1);
  }
  return _toNavs('author', counts);
}

OpdsFeed _searchSequences(String path, String query) {
  final words = _words(query);
  final books = <String, Set<String>>{};
  for (final r in _scan(path, words, _seriesField)) {
    for (final (name, _) in r.sequences) {
      final folded = _fold(name);
      if (words.every(folded.contains)) (books[name] ??= {}).add(r.id);
    }
  }
  return _toNavs('sequence', books.map((k, v) => MapEntry(k, v.length)));
}

OpdsFeed _booksOfAuthor(String path, String name) {
  final rows = _scan(path, _words(name), _authorFields)
      .where((r) => r.author == name)
      .toList();
  final books = _toBooks(rows)..sort((a, b) => a.title.compareTo(b.title));
  return OpdsFeed(title: name, books: books);
}

OpdsFeed _booksOfSequence(String path, String name) {
  final numbers = <String, int>{};
  final rows = _scan(path, _words(name), _seriesField).where((r) {
    for (final (n, number) in r.sequences) {
      if (n == name) {
        // без номера — в конец
        numbers[r.id] = number == 0 ? 1 << 30 : number;
        return true;
      }
    }
    return false;
  }).toList();
  final books = _toBooks(rows)
    ..sort((a, b) {
      final byNumber = numbers[a.id]!.compareTo(numbers[b.id]!);
      return byNumber != 0 ? byNumber : a.title.compareTo(b.title);
    });
  return OpdsFeed(title: name, books: books);
}

OpdsFeed _toNavs(String kind, Map<String, int> counts) {
  final names = counts.keys.toList()
    ..sort((a, b) {
      final byCount = counts[b]!.compareTo(counts[a]!);
      return byCount != 0 ? byCount : a.compareTo(b);
    });
  return OpdsFeed(title: 'Результат поиска', navs: [
    for (final name in names.take(_maxResults))
      NavEntry(
        title: name,
        href: '${LocalCatalog.scheme}$kind?name=${Uri.encodeQueryComponent(name)}',
        note: 'Книг: ${counts[name]}',
      ),
  ]);
}

/// Склеивает строки одной книги (по строке на автора).
List<BookEntry> _toBooks(List<_Row> rows) {
  final byId = <String, List<_Row>>{};
  for (final r in rows) {
    (byId[r.id] ??= []).add(r);
  }
  return [
    for (final MapEntry(key: id, value: group) in byId.entries)
      BookEntry(
        id: id,
        title: group.first.f[4].isEmpty
            ? group.first.f[3]
            : '${group.first.f[3]} [${group.first.f[4]}]',
        authors: [
          for (final name
              in group.map((r) => r.author).where((a) => a.isNotEmpty).toSet())
            OpdsAuthor(name, null),
        ],
        language: group.first.f[5].isEmpty ? null : group.first.f[5],
        issued: group.first.f[6].isEmpty ? null : group.first.f[6],
        partial: true,
      ),
  ];
}

/// Строки, где каждое слово из [words] начинает какое-нибудь слово в полях
/// [fields] (битовая маска номеров столбцов), без учёта регистра и «ё».
List<_Row> _scan(String path, List<String> words, int fields) {
  // одна буква совпала бы почти со всем каталогом
  if (words.isEmpty || words.every((w) => w.length < 2)) return const [];
  final needles = words.map(utf8.encode).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  final main = needles.first;
  final rest = needles.skip(1).toList();
  final shift = Uint8List(256)..fillRange(0, 256, min(main.length, 255));
  for (var i = 0; i < main.length - 1; i++) {
    shift[main[i]] = min(main.length - 1 - i, 255);
  }

  final result = <_Row>[];
  const chunk = 4 << 20;
  final raw = Uint8List(chunk + (1 << 16));
  final low = Uint8List(raw.length);
  final file = File(path).openSync();
  try {
    var carry = 0; // хвост прошлого куска — начало незаконченной строки
    while (result.length < _maxRows) {
      final read = file.readIntoSync(raw, carry, min(raw.length, carry + chunk));
      final filled = carry + read;
      if (filled == 0) break;
      var end = filled;
      if (read > 0) {
        while (end > 0 && raw[end - 1] != 0x0a) {
          end--;
        }
        if (end == 0) end = filled; // не бывает: строка длиннее куска
      }
      _foldBytes(raw, low, end);

      var i = main.length - 1;
      while (i < end) {
        final b = low[i];
        if (b != main.last || !_matches(low, i - main.length + 1, main)) {
          i += shift[b];
          continue;
        }
        final at = i - main.length + 1;
        var from = at;
        while (from > 0 && low[from - 1] != 0x0a) {
          from--;
        }
        if (!_startsWord(low, at, from) || !_inFields(low, from, at, fields)) {
          i++;
          continue;
        }
        var to = i;
        while (to < end && low[to] != 0x0a) {
          to++;
        }
        if (rest.every((w) => _contains(low, from, to, w, fields))) {
          final f = utf8
              .decode(Uint8List.sublistView(raw, from, to), allowMalformed: true)
              .trimRight()
              .split(';');
          if (f.length == 9 && int.tryParse(f[8]) != null) result.add(_Row(f));
          if (result.length >= _maxRows) break;
        }
        i = to + main.length;
      }
      if (read == 0) break;
      raw.setRange(0, filled - end, raw, end);
      carry = filled - end;
    }
  } finally {
    file.closeSync();
  }
  return result;
}

/// Нижний регистр и «ё» → «е» прямо в UTF-8. Длина не меняется, поэтому
/// позиции в [to] и [from] совпадают.
void _foldBytes(Uint8List from, Uint8List to, int end) {
  for (var i = 0; i < end; i++) {
    final b = from[i];
    if (b < 0x80) {
      to[i] = b >= 0x41 && b <= 0x5a ? b + 0x20 : b;
    } else if ((b == 0xd0 || b == 0xd1) && i + 1 < end) {
      final n = from[i + 1];
      var lead = b, tail = n;
      if (b == 0xd0) {
        if (n >= 0x90 && n <= 0x9f) {
          tail = n + 0x20; // А–П
        } else if (n >= 0xa0 && n <= 0xaf) {
          lead = 0xd1; // Р–Я
          tail = n - 0x20;
        } else if (n == 0x81) {
          tail = 0xb5; // Ё
        }
      } else if (n == 0x91) {
        lead = 0xd0; // ё
        tail = 0xb5;
      }
      to[i] = lead;
      to[++i] = tail;
    } else {
      to[i] = b;
    }
  }
}

bool _matches(Uint8List text, int at, List<int> needle) {
  for (var i = 0; i < needle.length; i++) {
    if (text[at + i] != needle[i]) return false;
  }
  return true;
}

bool _contains(
    Uint8List text, int from, int to, List<int> needle, int fields) {
  for (var i = from; i + needle.length <= to; i++) {
    if (text[i] == needle[0] &&
        _matches(text, i, needle) &&
        _startsWord(text, i, from) &&
        _inFields(text, from, i, fields)) {
      return true;
    }
  }
  return false;
}

/// Перед [at] — не буква и не цифра.
bool _startsWord(Uint8List text, int at, int lineStart) {
  if (at == lineStart) return true;
  final p = text[at - 1];
  if (p < 0x80) {
    return !((p >= 0x30 && p <= 0x39) || (p >= 0x61 && p <= 0x7a));
  }
  // «, », неразрывный пробел (C2 ..) и тире с кавычками (E2 .. ..)
  return (at - 2 >= lineStart && text[at - 2] == 0xc2) ||
      (at - 3 >= lineStart && text[at - 3] == 0xe2);
}

bool _inFields(Uint8List text, int lineStart, int at, int fields) {
  var field = 0;
  for (var i = lineStart; i < at; i++) {
    if (text[i] == 0x3b) field++;
  }
  return fields & (1 << field) != 0;
}
