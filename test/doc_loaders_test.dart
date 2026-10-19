import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:libris/models/reader_models.dart';
import 'package:libris/services/reader/doc_loader.dart';
import 'package:libris/services/reader/docx_loader.dart';

/// Фикстуры сгенерированы Microsoft Word: styled.* — стили «Заголовок 1»,
/// сноска, концевая сноска, гиперссылка, таблица; plain.* — главы только
/// текстом («Пролог», «Часть первая», «Глава 1», «II», «Эпилог»).
Future<ReaderBook> _load(String name) async {
  final bytes = await File('test/fixtures/$name').readAsBytes();
  return name.endsWith('.docx')
      ? DocxLoader().load(bytes)
      : DocLoader().load(bytes);
}

String _text(ReaderChapter ch) => ch.blocks.map((b) => b.plainText).join('\n');

void main() {
  for (final ext in ['doc', 'docx']) {
    group(ext, () {
      test('styled: главы, сноски, ссылки, таблица', () async {
        final book = await _load('styled.$ext');
        expect(book.title, 'Тестовая книга');
        final titles = book.chapters.map((c) => c.title).toList();
        // DOC без стилей: главы находятся эвристикой по тексту
        expect(titles, containsAllInOrder(
            ['Глава 1. Название', 'Глава 2. Название', 'Глава 3. Название']));
        final ch1 = book.chapters.firstWhere((c) => c.title == 'Глава 1. Название');
        expect(_text(ch1), contains('Первый абзац главы 1, с текстом на русском языке.'));
        expect(_text(ch1), contains('сайт примера'));
        expect(_text(ch1), isNot(contains('HYPERLINK')));
        // сноски
        final refs = book.chapters
            .expand((c) => c.blocks)
            .expand((b) => b.spans)
            .where((s) => s.linkHref != null && s.sup)
            .toList();
        expect(refs, hasLength(2));
        final notes = refs.map((s) => book.footnotes[s.linkHref!.substring(1)]).toList();
        expect(notes, ['Текст обычной сноски номер один.', 'Концевая сноска во второй главе.']);
        // таблица — каждая ячейка отдельным абзацем
        final last = _text(book.chapters.last);
        for (final cell in ['Ячейка А', 'Ячейка Б', 'Ячейка В', 'Ячейка Г']) {
          expect(last, contains(cell));
        }
        if (ext == 'docx') {
          final bold = ch1.blocks
              .expand((b) => b.spans)
              .where((s) => s.bold)
              .map((s) => s.text)
              .join();
          expect(bold, contains('Жирный фрагмент.'));
        }
      });

      test('plain: заголовки по тексту', () async {
        final book = await _load('plain.$ext');
        final titles = book.chapters.map((c) => c.title).toList();
        expect(titles, ['Пролог', 'Глава 1', 'Глава 2', 'II', 'Эпилог']);
        final ch1 = book.chapters[1];
        // «Часть первая» без текста не теряется — остаётся в начале главы
        expect(ch1.blocks.first.plainText, 'Часть первая');
        // «Глава семьи сказал…» — обычный абзац, а не заголовок
        expect(_text(ch1), contains('Глава семьи сказал своё слово.'));
      });
    });
  }

  test('большой DOC без глав режется на фрагменты', () async {
    final path = Platform.environment['LIBRIS_BIG_DOC'];
    if (path == null) return; // ad-hoc: сгенерированный Word файл на 3000 абзацев
    final book = await DocLoader().load(await File(path).readAsBytes());
    final total = book.chapters.fold<int>(0, (n, c) => n + c.blocks.length);
    expect(total, 3000);
    expect(book.chapters.length, greaterThan(5));
    expect(book.chapters.last.blocks.last.plainText,
        'Абзац номер 3000 длинного документа без глав.');
  });
}
