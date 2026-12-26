import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../models/library_models.dart';
import 'library_storage.dart';
import 'shared_folder.dart';
import 'shared_library.dart';

class SyncStatus {
  final String? folder;
  final bool busy;
  final String? error;

  const SyncStatus({this.folder, this.busy = false, this.error});
}

/// Держит библиотеку приложения и виджета Omalauncher одинаковой.
///
/// Приложение пишет в `app/` свой список и книги, виджет — в `omalauncher/`.
class SharedLibrarySync with WidgetsBindingObserver {
  final LibraryStorage _storage;
  final SharedFolder _folder;
  final status = ValueNotifier(const SyncStatus());

  Timer? _debounce;
  Future<void>? _running;
  bool _again = false;

  SharedLibrarySync(this._storage, this._folder);

  Future<void> start() async {
    WidgetsBinding.instance.addObserver(this);
    _storage.booksChanged.listen((_) {
      _debounce?.cancel();
      _debounce = Timer(const Duration(seconds: 2), sync);
    });
    await sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed ||
        state == AppLifecycleState.paused) {
      sync();
    }
  }

  Future<void> connect() async {
    try {
      if (await _folder.pick() != null) await sync();
    } catch (e) {
      status.value = SyncStatus(error: 'Не удалось подключить папку: $e');
    }
  }

  Future<void> disconnect() async {
    await _folder.forget();
    status.value = const SyncStatus();
  }

  /// Вызов во время работы не запускает вторую, а повторяет её в конце.
  Future<void> sync() {
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    return _running = _loop().whenComplete(() => _running = null);
  }

  Future<void> _loop() async {
    do {
      _again = false;
      String? folder;
      try {
        folder = await _folder.current();
        if (folder == null) {
          status.value = const SyncStatus();
          return;
        }
        status.value = SyncStatus(folder: folder, busy: true);
        await _syncOnce();
        status.value = SyncStatus(folder: folder);
      } catch (e) {
        status.value =
            SyncStatus(folder: folder, error: 'Не удалось синхронизировать: $e');
      }
    } while (_again);
  }

  Future<void> _syncOnce() async {
    final temp = await Directory.systemTemp.createTemp('shared');
    try {
      final theirs = await _read('${SharedLibrary.widgetDir}/', temp);
      if (theirs != null) {
        for (final book in theirs.books.values) {
          await _import(book);
        }
      }
      final previous = await _read('${SharedLibrary.appDir}/', temp);
      await _export(previous, temp);
    } finally {
      await temp.delete(recursive: true);
    }
  }

  Future<SharedLibrary?> _read(String dir, Directory temp) async {
    final file = File('${temp.path}/in.json');
    if (!await _folder.copyOut('$dir${SharedLibrary.listName}', file.path)) {
      return null;
    }
    return SharedLibrary.parse(await file.readAsString());
  }

  Future<void> _import(SharedBook theirs) async {
    final local = _storage.getBook(theirs.id);
    if (local == null) {
      final tomb =
          _storage.removedBooks().where((b) => b.id == theirs.id).firstOrNull;
      final merged = tomb == null ? theirs : SharedBook.merge(tomb, theirs);
      final name = theirs.file;
      if (merged.removed || name == null) return;
      final dir = await _storage.booksDir();
      final path = '${dir.path}/${theirs.id}.${theirs.format}';
      final part = '$path.part';
      if (!await _folder.copyOut('${SharedLibrary.widgetDir}/$name', part)) {
        return;
      }
      await File(part).rename(path);
      await _storage.putBook(LibraryBook(
        id: theirs.id,
        title: theirs.title,
        authors: theirs.authors,
        format: theirs.format,
        filePath: path,
        coverPath: await _storage.saveCover(theirs.id, theirs.coverUrl),
        coverUrl: theirs.coverUrl,
        addedAt: DateTime.fromMillisecondsSinceEpoch(theirs.addedAt),
        lastOpenedAt: theirs.openedAt == 0
            ? null
            : DateTime.fromMillisecondsSinceEpoch(theirs.openedAt),
        pinned: theirs.pinned,
        pinnedAt: theirs.pinnedAt,
        progressChapter: theirs.chapter,
        progressPage: theirs.format == 'pdf' ? theirs.block : 0,
        progressBlock: theirs.block,
        positionAt: theirs.positionAt,
        positionExternal: theirs.positionAt > 0,
      ));
      return;
    }

    final mine = _toShared(local);
    final merged = SharedBook.merge(mine, theirs);
    if (merged.removed) {
      await _storage.deleteBook(theirs.id, removedAt: merged.removedAt);
      return;
    }
    // позиция в другом формате той же книги сюда не подходит
    final moved = theirs.format == local.format &&
        theirs.positionAt > mine.positionAt;
    if (!moved &&
        merged.pinnedAt == mine.pinnedAt &&
        merged.openedAt == mine.openedAt) {
      return;
    }
    await _storage.putBook(local.copyWith(
      pinned: merged.pinned,
      pinnedAt: merged.pinnedAt,
      lastOpenedAt: merged.openedAt == 0
          ? null
          : DateTime.fromMillisecondsSinceEpoch(merged.openedAt),
      progressChapter: moved ? theirs.chapter : null,
      progressBlock: moved ? theirs.block : null,
      progressPage: moved && local.format == 'pdf' ? theirs.block : null,
      positionAt: moved ? theirs.positionAt : null,
      positionExternal: moved ? true : null,
    ));
  }

  Future<void> _export(SharedLibrary? previous, Directory temp) async {
    final list = SharedLibrary();
    for (final book in _storage.removedBooks()) {
      list.books[book.id] = book;
    }
    for (final local in _storage.listBooks()) {
      // id чужих файлов может не годиться в имя: такие книги не отдаём
      if (!SharedBook.isSafeName(local.id)) continue;
      final name = '${local.id}.${local.format}';
      final uploaded = previous?.books[local.id];
      if (uploaded?.file != name || uploaded?.addedAt != _addedAt(local)) {
        if (!File(local.filePath).existsSync()) continue;
        await _folder.copyIn(
            local.filePath, '${SharedLibrary.appDir}/$name');
      }
      list.books[local.id] = _toShared(local).copyWith(file: () => name);
    }
    final text = list.encode();
    if (previous == null || text != previous.encode()) {
      final file = File('${temp.path}/out.json');
      await file.writeAsString(text);
      await _folder.copyIn(
          file.path, '${SharedLibrary.appDir}/${SharedLibrary.listName}');
    }
    // список уже без этих файлов: теперь их можно убрать
    for (final old in previous?.books.values ?? const <SharedBook>[]) {
      final name = old.file;
      if (name != null && list.books[old.id]?.file != name) {
        await _folder.delete('${SharedLibrary.appDir}/$name');
      }
    }
  }

  static int _addedAt(LibraryBook b) => b.addedAt.millisecondsSinceEpoch;

  static SharedBook _toShared(LibraryBook b) {
    final opened = b.lastOpenedAt?.millisecondsSinceEpoch ?? 0;
    // у книг из версий до 1.4 время позиции не записано
    final started = b.progressChapter > 0 || b.progressPage > 0;
    return SharedBook(
      id: b.id,
      title: b.title,
      authors: b.authors,
      format: b.format,
      coverUrl: b.coverUrl,
      addedAt: _addedAt(b),
      openedAt: opened,
      pinned: b.pinned,
      pinnedAt: b.pinnedAt,
      chapter: b.progressChapter,
      block: b.format == 'pdf' ? b.progressPage : b.progressBlock,
      positionAt: b.positionAt > 0 || !started ? b.positionAt : opened,
    );
  }
}
