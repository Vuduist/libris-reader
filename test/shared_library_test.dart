import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:libris/models/library_models.dart';
import 'package:libris/models/reader_models.dart';
import 'package:libris/services/library_storage.dart';
import 'package:libris/services/shared_folder.dart';
import 'package:libris/services/shared_library.dart';
import 'package:libris/services/shared_library_sync.dart';
import 'package:libris/services/tts_queue.dart';

/// Папка вместо системной: файлы лежат в [root].
class DirFolder implements SharedFolder {
  final Directory root;
  final written = <String>[];
  DirFolder(this.root);

  File file(String path) => File('${root.path}/$path');
  @override
  Future<String?> current() async => 'Documents/Libris';
  @override
  Future<String?> pick() async => 'Documents/Libris';
  @override
  Future<void> forget() async {}
  @override
  Future<bool> copyOut(String path, String target) async {
    if (!file(path).existsSync()) return false;
    file(path).copySync(target);
    return true;
  }

  @override
  Future<void> copyIn(String source, String path) async {
    written.add(path);
    file(path).createSync(recursive: true);
    File(source).copySync(file(path).path);
  }

  @override
  Future<void> delete(String path) async => file(path).deleteSync();
}

class TestStorage extends LibraryStorage {
  final Directory root;
  TestStorage(this.root);
  @override
  Future<Directory> booksDir() async =>
      Directory('${root.path}/books')..createSync();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late TestStorage storage;
  late DirFolder folder;
  late SharedLibrarySync sync;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('shared');
    Hive.init('${dir.path}/hive');
    storage = TestStorage(dir);
    await storage.openBoxes();
    folder = DirFolder(Directory('${dir.path}/share')..createSync());
    sync = SharedLibrarySync(storage, folder);
  });
  tearDown(() async {
    await Hive.close();
    dir.deleteSync(recursive: true);
  });

  Future<void> addLocal(String id, {String format = 'fb2', int added = 100}) async {
    final f = File('${(await storage.booksDir()).path}/$id.$format')
      ..writeAsStringSync('текст $id');
    await storage.putBook(LibraryBook(
        id: id,
        title: 'Книга $id',
        authors: const ['Автор'],
        format: format,
        filePath: f.path,
        addedAt: DateTime.fromMillisecondsSinceEpoch(added)));
  }

  void widgetWrites(List<SharedBook> books) {
    final list = SharedLibrary({for (final b in books) b.id: b});
    folder.file('omalauncher/library.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(list.encode());
    for (final b in books) {
      if (b.file != null) {
        folder.file('omalauncher/${b.file}').writeAsStringSync('из виджета');
      }
    }
  }

  SharedLibrary appList() => SharedLibrary.parse(
      folder.file('app/library.json').readAsStringSync())!;

  SharedBook shared(String id,
          {String format = 'fb2', int added = 100, int chapter = 0, int block = 0,
          int at = 0, int removed = 0, bool pinned = false, int pinnedAt = 0,
          String? file}) =>
      SharedBook(id: id, title: 'Книга $id', format: format, addedAt: added,
          chapter: chapter, block: block, positionAt: at, removedAt: removed,
          pinned: pinned, pinnedAt: pinnedAt, file: file);

  test('книга приложения попадает в папку один раз', () async {
    await addLocal('1');
    await sync.sync();
    expect(folder.file('app/1.fb2').readAsStringSync(), 'текст 1');
    expect(appList().books['1']!.file, '1.fb2');
    folder.written.clear();
    await sync.sync();
    expect(folder.written, isEmpty);
    await storage.saveProgress('1', chapter: 2, offset: 5, page: 0, block: 7);
    await sync.sync();
    expect(folder.written, ['app/library.json']);
    expect(appList().books['1']!.block, 7);
  });

  test('книга виджета появляется в библиотеке с местом чтения', () async {
    widgetWrites([shared('5', chapter: 3, block: 12, at: 500, file: '5.fb2')]);
    await sync.sync();
    final book = storage.getBook('5')!;
    expect(File(book.filePath).readAsStringSync(), 'из виджета');
    expect([book.progressChapter, book.progressBlock], [3, 12]);
    expect(book.positionExternal, isTrue);
  });

  test('побеждает более позднее место; открытие без чтения его не меняет',
      () async {
    await addLocal('1');
    await storage.saveProgress('1', chapter: 1, offset: 9, page: 2, block: 4);
    final mine = storage.getBook('1')!.positionAt;
    widgetWrites([shared('1', chapter: 8, block: 1, at: mine - 10)]);
    await sync.sync();
    expect(storage.getBook('1')!.progressChapter, 1);
    widgetWrites([shared('1', chapter: 8, block: 1, at: mine + 10)]);
    await sync.sync();
    expect(storage.getBook('1')!.progressChapter, 8);
    await storage.saveProgress('1', chapter: 8, offset: 700, page: 0, block: 1);
    final after = storage.getBook('1')!;
    expect(after.positionAt, mine + 10);
    expect(after.positionExternal, isFalse);
  });

  test('место из другого формата не применяется', () async {
    await addLocal('1', format: 'epub');
    widgetWrites([shared('1', chapter: 8, at: 5000, file: '1.fb2')]);
    await sync.sync();
    expect(storage.getBook('1')!.progressChapter, 0);
    expect(storage.getBook('1')!.format, 'epub');
  });

  test('удаление доходит в обе стороны и не откатывается', () async {
    await addLocal('1');
    await addLocal('2');
    await sync.sync();
    await storage.deleteBook('1');
    widgetWrites([
      shared('1', file: '1.fb2'),
      shared('2', removed: DateTime.now().millisecondsSinceEpoch),
    ]);
    await sync.sync();
    expect(storage.listBooks(), isEmpty);
    expect(folder.file('app/1.fb2').existsSync(), isFalse);
    expect(folder.file('app/2.fb2').existsSync(), isFalse);
    expect(appList().visible, isEmpty);
    // скачали заново — книга возвращается
    await addLocal('1', added: DateTime.now().millisecondsSinceEpoch + 5);
    await sync.sync();
    expect(appList().visible.single.id, '1');
  });

  test('закрепление и место меняются независимо', () {
    final a = shared('1', pinned: true, pinnedAt: 20, chapter: 1, at: 10);
    final b = shared('1', pinnedAt: 10, chapter: 5, at: 30);
    for (final m in [SharedBook.merge(a, b), SharedBook.merge(b, a)]) {
      expect([m.pinned, m.chapter], [true, 5]);
    }
  });

  test('чужому списку не верим: повреждённый и с опасными именами', () async {
    await addLocal('1');
    folder.file('omalauncher/library.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('{"version":1,"books":[{"id":"1","rem');
    await sync.sync();
    expect(sync.status.value.error, isNull);
    expect(storage.listBooks(), hasLength(1));
    expect(SharedBook.fromMap({'id': '../../x', 'format': 'fb2'}), isNull);
    expect(SharedBook.fromMap({'id': '1', 'format': '/../x'}), isNull);
    expect(
        SharedBook.fromMap({'id': '1', 'format': 'fb2', 'file': '../x'})!.file,
        isNull);
  });

  test('очередь озвучки: абзацы, длинные — по предложениям', () {
    final chapter = ReaderChapter(title: '', href: '', blocks: [
      const ReaderBlock(BlockType.h1, [ReaderSpan('Глава')]),
      const ReaderBlock(BlockType.image),
      ReaderBlock(BlockType.paragraph,
          [ReaderSpan('${'а' * 30}. ${'б' * 30}. ${'в' * 90}')]),
    ]);
    final queue = buildTtsQueue(chapter, maxLength: 40);
    expect(queue.map((q) => q.blockIndex), [0, 2, 2, 2, 2, 2]);
    expect(queue.every((q) => q.text.length <= 40), isTrue);
    expect(detectLanguage([chapter], 1000), 'ru-RU');
  });
}
