import 'dart:convert';

/// Книга в общей библиотеке приложения и виджета Omalauncher.
///
/// У каждого изменяемого поля своё время изменения (мс): при слиянии двух
/// списков побеждает более позднее, поэтому закрепить книгу в приложении и
/// дочитать её в виджете можно независимо.
class SharedBook {
  final String id;
  final String title;
  final List<String> authors;
  final String format;
  final String? coverUrl;
  final int addedAt;
  final int openedAt;
  final bool pinned;
  final int pinnedAt;
  final int chapter;
  final int block; // номер абзаца в главе
  final int positionAt;
  final int removedAt;

  /// Имя файла в папке того, кто ведёт список; null — файла там нет.
  final String? file;

  const SharedBook({
    required this.id,
    required this.title,
    this.authors = const [],
    required this.format,
    this.coverUrl,
    this.addedAt = 0,
    this.openedAt = 0,
    this.pinned = false,
    this.pinnedAt = 0,
    this.chapter = 0,
    this.block = 0,
    this.positionAt = 0,
    this.removedAt = 0,
    this.file,
  });

  bool get removed => removedAt > addedAt;

  SharedBook copyWith({
    int? addedAt,
    int? openedAt,
    bool? pinned,
    int? pinnedAt,
    int? chapter,
    int? block,
    int? positionAt,
    int? removedAt,
    String? Function()? file,
  }) =>
      SharedBook(
        id: id,
        title: title,
        authors: authors,
        format: format,
        coverUrl: coverUrl,
        addedAt: addedAt ?? this.addedAt,
        openedAt: openedAt ?? this.openedAt,
        pinned: pinned ?? this.pinned,
        pinnedAt: pinnedAt ?? this.pinnedAt,
        chapter: chapter ?? this.chapter,
        block: block ?? this.block,
        positionAt: positionAt ?? this.positionAt,
        removedAt: removedAt ?? this.removedAt,
        file: file != null ? file() : this.file,
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'title': title,
        'authors': authors,
        'format': format,
        'coverUrl': coverUrl,
        'addedAt': addedAt,
        'openedAt': openedAt,
        'pinned': pinned,
        'pinnedAt': pinnedAt,
        'chapter': chapter,
        'block': block,
        'positionAt': positionAt,
        'removedAt': removedAt,
        'file': file,
      };

  static SharedBook? fromMap(Object? map) {
    if (map is! Map) return null;
    final id = map['id'], format = map['format'];
    if (id is! String || format is! String) return null;
    // id и формат становятся именем файла: чужому списку не верим
    if (!isSafeName(id) || !isSafeName(format)) return null;
    int number(String key) => switch (map[key]) {
          final num n when n >= 0 => n.toInt(),
          _ => 0,
        };
    final file = map['file'];
    final cover = map['coverUrl'];
    return SharedBook(
      id: id,
      title: map['title']?.toString() ?? '',
      authors: [
        if (map['authors'] case final List list)
          for (final a in list) a.toString()
      ],
      format: format,
      coverUrl: cover is String ? cover : null,
      addedAt: number('addedAt'),
      openedAt: number('openedAt'),
      pinned: map['pinned'] == true,
      pinnedAt: number('pinnedAt'),
      chapter: number('chapter'),
      block: number('block'),
      positionAt: number('positionAt'),
      removedAt: number('removedAt'),
      file: file is String && isSafeName(file) ? file : null,
    );
  }

  static bool isSafeName(String name) =>
      name.isNotEmpty &&
      name.length <= 200 &&
      !name.startsWith('.') &&
      !name.contains(RegExp(r'[/\\\x00-\x1f]'));

  /// Слияние двух записей об одной книге. [file] остаётся от [mine].
  static SharedBook merge(SharedBook mine, SharedBook other) {
    final base = other.addedAt > mine.addedAt ? other : mine;
    // номера глав и абзацев у fb2 и epub одной книги не совпадают
    final position =
        [mine, other].where((b) => b.format == base.format).reduce(
            (a, b) => b.positionAt > a.positionAt ? b : a);
    final pin = other.pinnedAt > mine.pinnedAt ? other : mine;
    int later(int a, int b) => a > b ? a : b;
    return SharedBook(
      id: mine.id,
      title: base.title,
      authors: base.authors,
      format: base.format,
      coverUrl: base.coverUrl ?? mine.coverUrl ?? other.coverUrl,
      addedAt: base.addedAt,
      openedAt: later(mine.openedAt, other.openedAt),
      pinned: pin.pinned,
      pinnedAt: pin.pinnedAt,
      chapter: position.chapter,
      block: position.block,
      positionAt: position.positionAt,
      removedAt: later(mine.removedAt, other.removedAt),
      file: mine.file,
    );
  }
}

/// Список книг одной из сторон: файл library.json в её папке.
///
/// Каждый пишет только в свою папку (`app` или `omalauncher`), поэтому
/// одновременная запись ничего не теряет.
class SharedLibrary {
  static const version = 1;
  static const listName = 'library.json';
  static const appDir = 'app';
  static const widgetDir = 'omalauncher';

  final Map<String, SharedBook> books;

  SharedLibrary([Map<String, SharedBook>? books]) : books = books ?? {};

  /// null, если текст не читается: файл мог быть записан наполовину.
  static SharedLibrary? parse(String text) {
    try {
      final json = jsonDecode(text);
      if (json is! Map || json['version'] != version) return null;
      final out = SharedLibrary();
      for (final item in json['books'] as List) {
        final book = SharedBook.fromMap(item);
        if (book != null) out.books[book.id] = book;
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  String encode() => jsonEncode({
        'version': version,
        'books': [for (final b in books.values) b.toMap()],
      });

  /// Вносит сюда более новое из [other].
  void mergeFrom(SharedLibrary other) {
    for (final book in other.books.values) {
      final mine = books[book.id];
      books[book.id] = mine == null
          ? book.copyWith(file: () => null)
          : SharedBook.merge(mine, book);
    }
  }

  /// Книги без удалённых: закреплённые, затем недавно открытые.
  List<SharedBook> get visible {
    int recent(SharedBook b) => b.openedAt > b.addedAt ? b.openedAt : b.addedAt;
    return books.values.where((b) => !b.removed).toList()
      ..sort((a, b) => a.pinned != b.pinned
          ? (a.pinned ? -1 : 1)
          : recent(b).compareTo(recent(a)));
  }
}
