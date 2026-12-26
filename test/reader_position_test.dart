import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libris/cubits/reader_cubit.dart';
import 'package:libris/cubits/settings_cubit.dart';
import 'package:libris/models/library_models.dart';
import 'package:libris/services/dictionary_service.dart';
import 'package:libris/services/library_storage.dart';
import 'package:libris/services/translate_service.dart';
import 'package:libris/ui/reader/reader_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MemoryStorage extends LibraryStorage {
  final _books = <String, LibraryBook>{};
  final _changes = StreamController<void>.broadcast();
  @override
  LibraryBook? getBook(String id) => _books[id];
  @override
  Stream<void> get booksChanged => _changes.stream;
  @override
  Future<void> putBook(LibraryBook book) async {
    _books[book.id] = book;
    _changes.add(null);
  }
}

/// Место из виджета — глава и абзац: читалка должна открыть именно его,
/// и сама сохранять такое же.
void main() {
  for (final mode in ReadingMode.values) {
    // заголовок главы хранится отдельно: абзац номер 40 — это «c-41»
    testWidgets('абзац из виджета открывается и сохраняется: $mode',
        (tester) async {
      final dir = Directory.systemTemp.createTempSync('reader');
      final storage = MemoryStorage();
      late SettingsCubit settings;
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        settings = SettingsCubit(await SharedPreferences.getInstance())
          ..setReadingMode(mode);
        final file = File('${dir.path}/1.fb2')
          ..writeAsStringSync('<?xml version="1.0" encoding="utf-8"?>'
              '<FictionBook><body>${[
            for (var c = 0; c < 3; c++)
              '<section><title><p>Глава $c</p></title>${[
                for (var i = 1; i < 60; i++)
                  '<p>Абзац $c-$i. ${'Слово за словом. ' * 8}</p>'
              ].join()}</section>'
          ].join()}</body></FictionBook>');
        await storage.putBook(LibraryBook(
            id: '1', title: 'К', authors: const [], format: 'fb2',
            filePath: file.path, addedAt: DateTime(2026),
            progressChapter: 1, progressBlock: 40, positionAt: 5,
            positionExternal: true));
      });
      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 30)));
          await tester.pump(const Duration(milliseconds: 200));
        }
      }

      await tester.pumpWidget(MultiRepositoryProvider(
        providers: [
          RepositoryProvider<LibraryStorage>.value(value: storage),
          RepositoryProvider(create: (_) => DictionaryService()),
          RepositoryProvider(create: (_) => TranslateService()),
        ],
        child: BlocProvider.value(
            value: settings,
            child: MaterialApp(
                home: ReaderPage(libraryBook: storage.getBook('1')!))),
      ));
      await settle();
      final cubit = tester
          .element(find.byType(Scaffold).first)
          .read<ReaderCubit>();
      expect(cubit.state.chapterIndex, 1);
      expect(cubit.state.targetBlock, -1);
      expect(find.textContaining('Абзац 1-41.').hitTestable(), findsWidgets);
      expect(cubit.currentBlock, 40);

      // дочитали в виджете, пока книга открыта в приложении
      await storage.putBook(storage.getBook('1')!.copyWith(
          progressChapter: 2, progressBlock: 20, positionAt: 9,
          positionExternal: true));
      await settle();
      expect(cubit.state.chapterIndex, 2);
      expect(find.textContaining('Абзац 2-21.').hitTestable(), findsWidgets);

      // закрыли читалку: место не сбросилось к началу главы
      await tester.pumpWidget(const SizedBox());
      await settle();
      final saved = storage.getBook('1')!;
      expect(saved.progressChapter, 2);
      expect(saved.progressBlock, 20);
      dir.deleteSync(recursive: true);
    });
  }
}
