/// Разбиение плоского списка блоков на главы (для DOC/DOCX, где
/// структуры глав, как в FB2/EPUB, нет).
library;

import '../../models/reader_models.dart';

int? _level(BlockType t) => switch (t) {
      BlockType.h1 => 1,
      BlockType.h2 => 2,
      BlockType.h3 => 3,
      _ => null,
    };

/// Режет блоки на главы по заголовкам.
///
/// Уровень разбиения — самый крупный заголовок, который встречается
/// хотя бы дважды: одинокий h1 обычно название документа, а не глава.
/// Заголовок главы уходит в её title (как в FB2); заголовки мельче
/// уровня разбиения остаются в тексте. Если заголовков нет, длинный
/// текст режется на фрагменты по [chunkSize] абзацев, чтобы читалка
/// и озвучка не работали с одной гигантской главой.
List<ReaderChapter> splitChapters(List<ReaderBlock> blocks,
    {int chunkSize = 250}) {
  final counts = <int, int>{};
  for (final b in blocks) {
    final l = _level(b.type);
    if (l != null) counts[l] = (counts[l] ?? 0) + 1;
  }
  int? splitLevel;
  for (final l in [1, 2, 3]) {
    if ((counts[l] ?? 0) >= 2) {
      splitLevel = l;
      break;
    }
  }

  if (splitLevel == null) return _chunk(blocks, chunkSize);

  final chapters = <ReaderChapter>[];
  var current = <ReaderBlock>[];
  ReaderBlock? heading; // заголовок собираемой главы
  // заголовки подряд без текста между ними («Часть первая» → «Глава 1»):
  // предыдущий не теряем, а оставляем блоком в начале следующей главы
  final pending = <ReaderBlock>[];

  void flush() {
    if (current.isEmpty) return;
    final title = heading?.plainText.trim() ?? '';
    chapters.add(ReaderChapter(
      title: title.isNotEmpty
          ? title
          : (chapters.isEmpty ? 'Начало' : 'Глава ${chapters.length + 1}'),
      href: '',
      blocks: current,
    ));
    current = [];
  }

  for (final b in blocks) {
    final l = _level(b.type);
    if (l != null && l <= splitLevel) {
      if (current.isEmpty) {
        if (heading != null) pending.add(ReaderBlock(BlockType.h2, heading.spans));
      } else {
        flush();
      }
      heading = b;
      continue;
    }
    if (pending.isNotEmpty) {
      current.addAll(pending);
      pending.clear();
    }
    current.add(b);
  }
  flush();
  if (chapters.isEmpty) return _chunk(blocks, chunkSize);
  return chapters;
}

List<ReaderChapter> _chunk(List<ReaderBlock> blocks, int chunkSize) {
  if (blocks.isEmpty) return const [];
  if (blocks.length <= chunkSize * 1.5) {
    return [ReaderChapter(title: 'Текст', href: '', blocks: blocks)];
  }
  final out = <ReaderChapter>[];
  for (var i = 0; i < blocks.length; i += chunkSize) {
    var end = i + chunkSize;
    // хвост меньше половины фрагмента — приклеиваем к последнему
    if (blocks.length - end < chunkSize ~/ 2) end = blocks.length;
    out.add(ReaderChapter(
        title: 'Фрагмент ${out.length + 1}',
        href: '',
        blocks: blocks.sublist(i, end)));
    if (end == blocks.length) break;
  }
  return out;
}

// ---- эвристика заголовков для текста без стилей (DOC, «ручной» DOCX) ----

const _ordinal =
    r'(\d{1,3}|[IVXLCDM]{1,7}|[а-яё]+(?:ая|ья|ый|ой|ий|ое|ье)|first|second|third|[a-z]+th|one|two|three)';
final _chapterRe = RegExp(
    '^(глава|часть|книга|том|chapter|part|book)\\s+$_ordinal(?=\$|[\\s.:!—–-])',
    caseSensitive: false,
    unicode: true);
final _namedRe = RegExp(
    r'^(пролог|эпилог|предисловие|послесловие|введение|вступление|заключение|от автора|prologue|epilogue|preface|introduction|afterword)(?=$|[\s.:!—–-])',
    caseSensitive: false,
    unicode: true);
final _romanRe = RegExp(r'^[IVXLCDM]{1,7}\.?$');
final _arabicRe = RegExp(r'^(\d{1,3})\.?$');

/// Помечает как h2 абзацы, похожие на заголовки глав
/// («Глава 1», «Часть первая», «Пролог», «XII»). Номера арабскими
/// цифрами принимаются, только если идут подряд с 1 — иначе это скорее
/// номера страниц из распознанного текста.
List<ReaderBlock> markHeuristicHeadings(List<ReaderBlock> blocks) {
  final marks = List<bool>.filled(blocks.length, false);
  final arabic = <int>[];
  for (var i = 0; i < blocks.length; i++) {
    final b = blocks[i];
    if (b.type != BlockType.paragraph) continue;
    final t = b.plainText.trim();
    if (t.isEmpty || t.length > 70 || t.contains('\n')) continue;
    if (_chapterRe.hasMatch(t) || _namedRe.hasMatch(t) || _romanRe.hasMatch(t)) {
      marks[i] = true;
    } else if (_arabicRe.hasMatch(t)) {
      arabic.add(i);
    }
  }
  if (arabic.length >= 2) {
    var expected = 1;
    var sequential = true;
    for (final i in arabic) {
      final n = int.parse(_arabicRe.firstMatch(blocks[i].plainText.trim())!.group(1)!);
      if (n != expected) {
        sequential = false;
        break;
      }
      expected++;
    }
    if (sequential) {
      for (final i in arabic) {
        marks[i] = true;
      }
    }
  }
  return [
    for (var i = 0; i < blocks.length; i++)
      marks[i] ? ReaderBlock(BlockType.h2, blocks[i].spans) : blocks[i],
  ];
}
