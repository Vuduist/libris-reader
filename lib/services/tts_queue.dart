import '../models/reader_models.dart';

/// Кусок текста для озвучки и номер абзаца, из которого он взят.
class TtsItem {
  final int blockIndex;
  final String text;

  const TtsItem(this.blockIndex, this.text);
}

/// Очередь озвучки главы: абзацы и заголовки, длинные — по предложениям.
List<TtsItem> buildTtsQueue(ReaderChapter chapter, {required int maxLength}) {
  final out = <TtsItem>[];
  for (var i = 0; i < chapter.blocks.length; i++) {
    final block = chapter.blocks[i];
    switch (block.type) {
      case BlockType.h1:
      case BlockType.h2:
      case BlockType.h3:
      case BlockType.paragraph:
      case BlockType.epigraph:
        final text = block.plainText.trim();
        if (text.isEmpty) continue;
        for (final part in splitForTts(text, maxLength)) {
          out.add(TtsItem(i, part));
        }
      case BlockType.image:
      case BlockType.spacer:
        break;
    }
  }
  return out;
}

/// Делит длинный абзац на куски по предложениям (≤ [maxLength]).
List<String> splitForTts(String text, int maxLength) {
  final t = text.trim();
  if (t.length <= maxLength) return [t];
  final parts = <String>[];
  final sentenceEnd = RegExp(r'(?<=[.!?…])\s+');
  final sentences = t.split(sentenceEnd);
  final buf = StringBuffer();
  void flush() {
    final s = buf.toString().trim();
    if (s.isNotEmpty) parts.add(s);
    buf.clear();
  }

  for (final sentence in sentences) {
    if (sentence.length > maxLength) {
      flush();
      // режем принудительно по пробелам
      var rest = sentence;
      while (rest.length > maxLength) {
        var cut = rest.lastIndexOf(' ', maxLength);
        if (cut < maxLength ~/ 2) cut = maxLength;
        parts.add(rest.substring(0, cut).trim());
        rest = rest.substring(cut).trimLeft();
      }
      if (rest.isNotEmpty) buf.write(rest);
      continue;
    }
    if (buf.length + sentence.length + 1 > maxLength) flush();
    if (buf.isNotEmpty) buf.write(' ');
    buf.write(sentence);
  }
  flush();
  return parts;
}

final _cyrillic = RegExp(r'[а-яА-ЯёЁ]');
final _latin = RegExp(r'[a-zA-Z]');

/// Язык текста глав (первые [limit] символов); null — букв слишком мало.
String? detectLanguage(List<ReaderChapter> chapters, int limit,
    {int minLetters = 1}) {
  var cyr = 0, lat = 0, seen = 0;
  outer:
  for (final ch in chapters) {
    for (final b in ch.blocks) {
      final text = b.plainText;
      cyr += _cyrillic.allMatches(text).length;
      lat += _latin.allMatches(text).length;
      seen += text.length;
      if (seen > limit) break outer;
    }
  }
  if (cyr + lat < minLetters) return null;
  // русский, если кириллицы хотя бы четверть от латиницы (термины,
  // цитаты и имена латиницей не должны переключать язык)
  return cyr * 4 >= lat ? 'ru-RU' : 'en-US';
}
