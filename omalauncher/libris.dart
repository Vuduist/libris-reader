// Помощник виджета Omalauncher: общая с приложением библиотека, текст глав
// и озвучка. Собирается из кода самого приложения (см. install.sh), поэтому
// главы и абзацы у виджета и приложения одни и те же.
//
//   libris list                              книги общей библиотеки
//   libris open <книга JSON>                 скачать, если её нет, и отдать главу,
//                                            на которой остановились
//   libris pos <id> <глава> <абзац>          запомнить место
//   libris pin|remove <id>
//   libris migrate <полка JSON> <места JSON> полка виджета 1.0
//   libris say play <id> <глава> <абзац> <голос> <скорость>
//   libris say pause|resume|stop|next|prev|rate <x>|voice <имя>|sleep <минуты>
//
// Ответ — одна строка JSON; при ошибке {"error": "..."}.
import 'dart:convert';
import 'dart:io';

import 'package:libris/models/library_models.dart';
import 'package:libris/models/reader_models.dart';
import 'package:libris/services/opds_service.dart';
import 'package:libris/services/reader/book_loader.dart';
import 'package:libris/services/shared_library.dart';

import 'speech.dart';

final env = Platform.environment;
final home = env['HOME'] ?? '/root';
final shareDir = env['LIBRIS_SHARE'] ?? '/sdcard/Documents/Libris';
final stateDir = env['LIBRIS_STATE'] ?? '$home/.local/state/libris';
final dataDir = env['LIBRIS_DATA'] ?? '$home/.local/share/libris';

int now() => DateTime.now().millisecondsSinceEpoch;

Future<void> main(List<String> args) async {
  Object? answer;
  var code = 0;
  try {
    Directory(stateDir).createSync(recursive: true);
    answer = await _run(args);
  } catch (e) {
    answer = {'error': _message(e)};
    code = 1;
  }
  stdout.writeln(jsonEncode(answer));
  await stdout.flush();
  exit(code);
}

String _message(Object e) => switch (e) {
      FormatException() => 'Книга повреждена или в неизвестном формате',
      SocketException() || HttpException() => 'Нет связи с каталогом',
      StateError(:final message) => message,
      _ => e.toString(),
    };

Future<Object?> _run(List<String> args) async {
  final library = WidgetLibrary();
  switch (args) {
    case ['list']:
      final app = await library.readApp();
      final all = await library.update((_) {}, app: app);
      return {
        'books': [
          for (final b in all.visible)
            {...b.toMap(), 'author': b.authors.join(', ')}
        ],
        'app': app != null,
      };
    case ['open', final json]:
      return library.open(jsonDecode(json) as Map);
    case ['pos', final id, final chapter, final block]:
      await library.position(id, int.parse(chapter), int.parse(block));
      return {'ok': true};
    case ['pin', final id]:
      await library.change(
          id, (b) => b.copyWith(pinned: !b.pinned, pinnedAt: now()));
      return {'ok': true};
    case ['remove', final id]:
      await library.remove(id);
      return {'ok': true};
    case ['migrate', final shelf, final places]:
      await library.migrate(jsonDecode(shelf) as List, jsonDecode(places) as Map);
      return {'ok': true};
    case ['say', ...final rest]:
      await sendSpeech(rest);
      return {'ok': true};
    case ['speaker', final id, final chapter, final block, final voice, final rate]:
      await Speaker(library, id, int.parse(chapter), int.parse(block), voice,
              double.parse(rate))
          .run();
      return {'ok': true};
  }
  throw StateError('Неизвестная команда: ${args.join(' ')}');
}

/// Сторона виджета в общей библиотеке: `omalauncher/` в общей папке.
class WidgetLibrary {
  Directory get _dir => Directory('$shareDir/${SharedLibrary.widgetDir}');
  File get _list => File('${_dir.path}/${SharedLibrary.listName}');

  SharedLibrary _readOwn() {
    if (!_list.existsSync()) return SharedLibrary();
    final own = SharedLibrary.parse(_list.readAsStringSync());
    // не начинаем с пустого списка молча: он затёр бы всю полку
    if (own == null) throw StateError('Список книг ${_list.path} повреждён');
    return own;
  }

  /// Меняет список под замком: им пользуются и виджет, и озвучка.
  Future<SharedLibrary> update(void Function(SharedLibrary) change,
      {SharedLibrary? app}) async {
    final lock = await File('$stateDir/lock').open(mode: FileMode.write);
    try {
      await lock.lock(FileLock.blockingExclusive);
      final own = _readOwn();
      final before = own.encode();
      if (app != null) own.mergeFrom(app);
      change(own);
      final after = own.encode();
      if (after != before) {
        _dir.createSync(recursive: true);
        final part = File('${_list.path}.part')
          ..writeAsStringSync(after, flush: true);
        part.renameSync(_list.path);
      }
      return own;
    } finally {
      await lock.close();
    }
  }

  Future<void> change(String id, SharedBook Function(SharedBook) f) =>
      update((l) {
        final book = l.books[id];
        if (book != null) l.books[id] = f(book);
      });

  Future<void> position(String id, int chapter, int block) =>
      change(id, (b) => b.chapter == chapter && b.block == block
          ? b
          : b.copyWith(chapter: chapter, block: block, positionAt: now()));

  Future<void> remove(String id) async {
    String? file;
    await change(id, (b) {
      file = b.file;
      return b.copyWith(removedAt: now(), file: () => null);
    });
    if (file != null) {
      final f = File('${_dir.path}/$file');
      if (f.existsSync()) f.deleteSync();
    }
  }

  // ---- файлы приложения ----

  /// Копирует файл из папки приложения. Android не показывает Linux чужие
  /// файлы, поэтому берём их через папку, открытую лаунчеру.
  Future<bool> _fromApp(String name, String target) async {
    final direct = File('$shareDir/${SharedLibrary.appDir}/$name');
    try {
      if (direct.existsSync()) {
        direct.copySync(target);
        return true;
      }
    } on FileSystemException {
      // виден, но не читается: попробуем через лаунчер
    }
    try {
      final folders = await Process.run('omalauncher', ['folders']);
      if (folders.exitCode != 0) return false;
      final names = [
        for (final f in jsonDecode('${folders.stdout}') as List) '${f['name']}'
      ];
      final root = names.contains('Libris')
          ? 'Libris'
          : names.contains('Documents')
              ? 'Documents/Libris'
              : null;
      if (root == null) return false;
      final temp = Directory(stateDir).createTempSync('get');
      try {
        final got = await Process.run('omalauncher',
            ['get', '$root/${SharedLibrary.appDir}/$name', temp.path]);
        final file = File('${temp.path}/$name');
        if (got.exitCode != 0 || !file.existsSync()) return false;
        file.copySync(target);
        return true;
      } finally {
        temp.deleteSync(recursive: true);
      }
    } on ProcessException {
      return false;
    }
  }

  Future<SharedLibrary?> readApp() async {
    // Android показывает Linux только файлы, созданные им самим. Приложение
    // перезапишет этот пустой файл, и список виден без доступа лаунчера.
    try {
      final list =
          File('$shareDir/${SharedLibrary.appDir}/${SharedLibrary.listName}');
      if (!list.existsSync()) list.createSync(recursive: true);
    } on FileSystemException {
      // файл уже создало приложение: прочитаем через лаунчер
    }
    final temp = '$stateDir/app-$pid.json';
    try {
      if (!await _fromApp(SharedLibrary.listName, temp)) return null;
      return SharedLibrary.parse(File(temp).readAsStringSync());
    } finally {
      final f = File(temp);
      if (f.existsSync()) f.deleteSync();
    }
  }

  // ---- чтение ----

  Future<Map<String, Object?>> open(Map meta) async {
    final asked = SharedBook.fromMap(meta);
    if (asked == null) throw StateError('Нет сведений о книге');
    final id = asked.id;
    final app = await readApp();
    var book = (await update((_) {}, app: app)).books[id];
    if (book != null && book.removed && asked.addedAt > 0 &&
        asked.addedAt <= book.removedAt) {
      throw StateError('Книга удалена из библиотеки');
    }
    if (book == null || book.removed) {
      book = asked.copyWith(addedAt: now());
    }
    final (path, text) = await load(book, app?.books[id]?.file);
    final opened = book;
    await update((l) {
      final b = l.books[id];
      final kept = b == null || b.removed ? opened : b;
      l.books[id] = kept.copyWith(
          openedAt: now(), file: () => path.split('/').last);
    });
    _applyHint(id, text);
    book = _readOwn().books[id]!;
    final n = book.chapter.clamp(0, text.chapters.length - 1);
    final at = text.chapters[n];
    // «назад» из начала главы ведёт в конец предыдущей: виджет не знает
    // её длины и просит абзац с запасом
    final block = book.block.clamp(0, at.blocks.length - 1);
    if (n != book.chapter || block != book.block) await position(id, n, block);
    return {
      'id': id,
      'addedAt': book.addedAt,
      'chapter': n,
      'block': block,
      'total': text.chapters.length,
      'title': at.title,
      'titles': [for (final c in text.chapters) c.title],
      'blocks': [
        for (final (i, b) in at.blocks.indexed)
          if (!b.isEmpty && b.type != BlockType.image)
            {'n': i, 'type': b.type.name, 'text': b.plainText.trim()}
      ],
    };
  }

  /// Файл книги (свой, из приложения или с сервера) и её главы.
  Future<(String, ReaderBook)> load(SharedBook book, [String? appFile]) async {
    if (!const {'fb2', 'epub', 'docx', 'doc'}.contains(book.format)) {
      throw StateError('${book.format.toUpperCase()} читается только в приложении');
    }
    _dir.createSync(recursive: true);
    final path = '${_dir.path}/${book.id}.${book.format}';
    if (!File(path).existsSync()) {
      final part = '$path.part';
      if (appFile == null || !await _fromApp(appFile, part)) {
        if (int.tryParse(book.id) == null) {
          throw StateError('Файл этой книги есть только в приложении. Откройте '
              'лаунчеру папку Documents/Libris: настройки → разрешения');
        }
        const base = 'https://flibusta.is';
        final way = book.format == 'fb2' || book.format == 'epub'
            ? book.format
            : 'download';
        final raw = await OpdsService(baseUrl: () => base)
            .downloadFile('$base/b/${book.id}/$way');
        File(part).writeAsBytesSync(unpackBookArchive(raw, book.format));
      }
      // разбираем до переименования: страница ошибки вместо книги не осядет
      try {
        final text = await _parse(book, part);
        File(part).renameSync(path);
        return (path, text);
      } catch (_) {
        File(part).deleteSync();
        rethrow;
      }
    }
    return (path, await _parse(book, path));
  }

  Future<ReaderBook> _parse(SharedBook book, String path) async {
    final text = await BookLoader().load(LibraryBook(
        id: book.id,
        title: book.title,
        authors: book.authors,
        format: book.format,
        filePath: path,
        addedAt: DateTime.now()));
    if (text.chapters.isEmpty) throw StateError('Книга пуста');
    return text;
  }

  Future<ReaderBook> text(String id) async {
    final book = _readOwn().books[id];
    if (book == null) throw StateError('Книги нет в библиотеке');
    return (await load(book)).$2;
  }

  // ---- полка виджета 1.0 ----

  File _hint(String id) => File('$stateDir/hint-$id');

  Future<void> migrate(List shelf, Map places) => update((l) {
        for (final (i, item) in shelf.indexed) {
          if (item is! Map) continue;
          final format = item['format'] ?? 'fb2';
          final cover = item['cover'];
          final book = SharedBook.fromMap({
            ...item,
            'format': format,
            'authors': '${item['author'] ?? ''}'
                .split(', ')
                .where((a) => a.isNotEmpty)
                .toList(),
            if (cover != null) 'coverUrl': 'https://flibusta.is/i/$cover',
            'addedAt': now() - i,
          });
          if (book != null) l.books.putIfAbsent(book.id, () => book);
        }
        // место хранилось номером куска по 60 строк: запомним его первую
        // строку и найдём её в тексте при открытии
        places.forEach((id, part) {
          if (!SharedBook.isSafeName('$id') || part is! num || part < 1) return;
          final old = File('$home/Books/libris/$id.txt');
          if (!old.existsSync()) return;
          final line = old
              .readAsLinesSync()
              .skip(part.toInt() * 60)
              .where((s) => s.length > 40)
              .firstOrNull;
          if (line != null) _hint('$id').writeAsStringSync(line);
        });
      });

  void _applyHint(String id, ReaderBook text) {
    final hint = _hint(id);
    if (!hint.existsSync()) return;
    String letters(String s) => s.replaceAll(RegExp(r'\s'), '');
    final wanted = letters(hint.readAsStringSync());
    hint.deleteSync();
    for (final (c, chapter) in text.chapters.indexed) {
      for (final (b, block) in chapter.blocks.indexed) {
        if (letters(block.plainText) != wanted) continue;
        final l = _readOwn();
        if (l.books[id]!.positionAt > 0) return;
        l.books[id] =
            l.books[id]!.copyWith(chapter: c, block: b, positionAt: now());
        _list.writeAsStringSync(l.encode());
        return;
      }
    }
  }
}
