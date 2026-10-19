import 'dart:convert';
import 'dart:typed_data';

import '../../models/reader_models.dart';
import 'chapter_splitter.dart';
import 'cp1251.dart';

/// Загрузчик DOC (бинарный Word 97–2003 и, упрощённо, Word 6/95).
///
/// Достаёт текст по таблице фрагментов (piece table) из OLE2-контейнера,
/// плюс обычные и концевые сноски. Форматирование (жирный/курсив/стили)
/// не разбирается: главы находятся эвристикой («Глава 1», «Часть
/// первая», «Пролог», римские номера).
class DocLoader {
  Future<ReaderBook> load(List<int> bytes) async {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final cfb = Cfb(data);
    final word = cfb.stream('WordDocument');
    if (word == null) {
      throw StateError('В файле нет потока WordDocument — это не DOC');
    }
    final doc = _parseWordDocument(word, cfb);

    final blocks = _buildBlocks(doc);
    final chapters = splitChapters(markHeuristicHeadings(blocks));
    final title = cfb.summaryTitle() ??
        (chapters.isNotEmpty ? chapters.first.title : 'DOC');
    return ReaderBook(
      title: title,
      authors: '',
      chapters: chapters,
      footnotes: doc.notes,
    );
  }

  // ---------------------------------------------------------------------

  _WordText _parseWordDocument(Uint8List word, Cfb cfb) {
    if (word.length < 0x60) throw StateError('DOC: повреждённый заголовок');
    final fib = ByteData.sublistView(word);
    final wIdent = fib.getUint16(0, Endian.little);
    final nFib = fib.getUint16(2, Endian.little);
    final flags = fib.getUint16(0x0A, Endian.little);
    if (wIdent != 0xA5EC && wIdent != 0xA5DC) {
      throw StateError('DOC: неизвестный формат Word');
    }
    if (flags & 0x0100 != 0) {
      throw StateError('Документ защищён паролем');
    }
    if (nFib < 193 || wIdent == 0xA5DC) return _parseWord6(word, fib, cfb);

    // FibBase (32 байта) → fibRgW → fibRgLw → fibRgFcLcb
    var pos = 32;
    final csw = fib.getUint16(pos, Endian.little);
    pos += 2 + csw * 2;
    final cslw = fib.getUint16(pos, Endian.little);
    final rgLw = pos + 2;
    int lw(int i) => i < cslw ? fib.getInt32(rgLw + i * 4, Endian.little) : 0;
    final ccpText = lw(3);
    final ccpFtn = lw(4);
    final ccpHdd = lw(5);
    final ccpMcr = lw(6);
    final ccpAtn = lw(7);
    pos = rgLw + cslw * 4;
    final cbRgFcLcb = fib.getUint16(pos, Endian.little);
    final rgFcLcb = pos + 2;
    int fc(int i) => i < cbRgFcLcb && rgFcLcb + i * 8 + 4 <= word.length
        ? fib.getUint32(rgFcLcb + i * 8, Endian.little)
        : 0;
    int lcb(int i) => i < cbRgFcLcb && rgFcLcb + i * 8 + 8 <= word.length
        ? fib.getUint32(rgFcLcb + i * 8 + 4, Endian.little)
        : 0;

    final table = cfb.stream(flags & 0x0200 != 0 ? '1Table' : '0Table');
    if (table == null) throw StateError('DOC: нет потока таблиц');

    final all = _readPieces(word, table, fc(33), lcb(33));

    final mainEnd = ccpText.clamp(0, all.length);
    final result = _WordText(all.substring(0, mainEnd));

    // сноски: PlcfFndRef (2) / PlcfFndTxt (3), концевые: (46) / (47)
    final ftnStart = ccpText;
    final ednStart = ccpText + ccpFtn + ccpHdd + ccpMcr + ccpAtn;
    _readNotes(result, all, table,
        refFc: fc(2), refLcb: lcb(2), txtFc: fc(3), txtLcb: lcb(3),
        docStart: ftnStart, prefix: 'docfn');
    _readNotes(result, all, table,
        refFc: fc(46), refLcb: lcb(46), txtFc: fc(47), txtLcb: lcb(47),
        docStart: ednStart, prefix: 'docen');
    return result;
  }

  /// Текст всего документа по piece table (Clx → Pcdt → PlcPcd).
  String _readPieces(Uint8List word, Uint8List table, int fcClx, int lcbClx) {
    if (lcbClx == 0 || fcClx + lcbClx > table.length) {
      throw StateError('DOC: нет таблицы фрагментов текста');
    }
    final clx = ByteData.sublistView(table, fcClx, fcClx + lcbClx);
    var i = 0;
    while (i < clx.lengthInBytes) {
      final type = clx.getUint8(i);
      if (type == 0x01) {
        // Prc — модификаторы свойств, пропускаем
        i += 3 + clx.getUint16(i + 1, Endian.little);
      } else if (type == 0x02) {
        final lcb = clx.getUint32(i + 1, Endian.little);
        final start = i + 5;
        final end = (start + lcb).clamp(0, clx.lengthInBytes);
        return _decodePlcPcd(word, ByteData.sublistView(clx, start, end));
      } else {
        break;
      }
    }
    throw StateError('DOC: повреждённая таблица фрагментов');
  }

  String _decodePlcPcd(Uint8List word, ByteData plc) {
    final n = (plc.lengthInBytes - 4) ~/ 12;
    final buf = StringBuffer();
    for (var k = 0; k < n; k++) {
      final cpStart = plc.getUint32(k * 4, Endian.little);
      final cpEnd = plc.getUint32((k + 1) * 4, Endian.little);
      if (cpEnd <= cpStart) continue;
      final count = cpEnd - cpStart;
      final pcd = (n + 1) * 4 + k * 8;
      final fcRaw = plc.getUint32(pcd + 2, Endian.little);
      final compressed = fcRaw & 0x40000000 != 0;
      final fc = fcRaw & 0x3FFFFFFF;
      if (compressed) {
        final off = fc ~/ 2;
        final end = (off + count).clamp(0, word.length);
        if (off < end) buf.write(_decodeCp1252(word, off, end));
      } else {
        final end = (fc + count * 2).clamp(0, word.length);
        final codes = <int>[];
        for (var p = fc; p + 1 < end; p += 2) {
          codes.add(word[p] | (word[p + 1] << 8));
        }
        buf.write(String.fromCharCodes(codes));
      }
    }
    return buf.toString();
  }

  /// Word 6/95: текст 8-битный (кодировка системы — для русских
  /// документов cp1251), без Unicode-фрагментов.
  _WordText _parseWord6(Uint8List word, ByteData fib, Cfb cfb) {
    final lid = fib.getUint16(6, Endian.little);
    final fcMin = fib.getUint32(0x18, Endian.little);
    final fcMac = fib.getUint32(0x1C, Endian.little);
    var ccpText = fib.getInt32(0x34, Endian.little);
    if (ccpText <= 0 || fcMin + ccpText > fcMac) ccpText = fcMac - fcMin;
    final end = (fcMin + ccpText).clamp(0, word.length);
    if (fcMin >= end) throw StateError('DOC (Word 6/95): текст не найден');
    final raw = word.sublist(fcMin, end);
    return _WordText(_decode8bit(raw, lid));
  }

  String _decode8bit(List<int> raw, int lid) {
    // русский/украинский/белорусский/болгарский/сербский — cp1251;
    // для прочих языков смотрим, много ли «верхних» байтов
    const cyrLids = {0x0419, 0x0422, 0x0423, 0x0402, 0x0C1A, 0x042F};
    var high = 0;
    for (final b in raw) {
      if (b >= 0xC0) high++;
    }
    if (cyrLids.contains(lid) || high > raw.length ~/ 10) {
      return decodeCp1251(raw);
    }
    return _decodeCp1252(raw, 0, raw.length);
  }

  void _readNotes(_WordText out, String all, Uint8List table,
      {required int refFc,
      required int refLcb,
      required int txtFc,
      required int txtLcb,
      required int docStart,
      required String prefix}) {
    if (refLcb < 4 || txtLcb < 8) return;
    if (refFc + refLcb > table.length || txtFc + txtLcb > table.length) return;
    final ref = ByteData.sublistView(table, refFc, refFc + refLcb);
    final txt = ByteData.sublistView(table, txtFc, txtFc + txtLcb);
    final n = (refLcb - 4) ~/ 6; // (n+1) CP + n FRD по 2 байта
    final m = txtLcb ~/ 4; // CP-границы текстов сносок
    for (var k = 0; k < n && k + 1 < m; k++) {
      final refCp = ref.getUint32(k * 4, Endian.little);
      final from = docStart + txt.getUint32(k * 4, Endian.little);
      final to = docStart + txt.getUint32((k + 1) * 4, Endian.little);
      if (from < 0 || to > all.length || from >= to) continue;
      final text = _cleanNote(all.substring(from, to));
      if (text.isEmpty) continue;
      final id = '$prefix${k + 1}';
      out.notes[id] = text;
      out.noteRefs[refCp] = id;
    }
  }

  String _cleanNote(String raw) {
    final buf = StringBuffer();
    var codeDepth = 0;
    final codeStack = <bool>[];
    for (final c in raw.runes) {
      switch (c) {
        case 0x13:
          codeStack.add(true);
          codeDepth++;
          continue;
        case 0x14:
          if (codeStack.isNotEmpty && codeStack.last) {
            codeStack[codeStack.length - 1] = false;
            codeDepth--;
          }
          continue;
        case 0x15:
          if (codeStack.isNotEmpty && codeStack.removeLast()) codeDepth--;
          continue;
      }
      if (codeDepth > 0) continue;
      if (c == 0x0D || c == 0x0B || c == 0x07) {
        buf.write('\n');
      } else if (c == 0x09) {
        buf.write(' ');
      } else if (c == 0x1E) {
        buf.write('-');
      } else if (c >= 0x20) {
        buf.writeCharCode(c);
      }
    }
    return buf
        .toString()
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .join('\n');
  }

  // ---- текст → блоки ----

  List<ReaderBlock> _buildBlocks(_WordText doc) {
    final blocks = <ReaderBlock>[];
    final spans = <ReaderSpan>[];
    final buf = StringBuffer();
    final codeStack = <bool>[]; // поля Word: true — внутри кода поля
    var codeDepth = 0;
    var noteNo = 0;

    void flushText() {
      if (buf.isEmpty) return;
      spans.add(ReaderSpan(buf.toString()));
      buf.clear();
    }

    void endParagraph() {
      flushText();
      final trimmed = _trim(spans);
      spans.clear();
      if (trimmed.isEmpty) return;
      blocks.add(ReaderBlock(BlockType.paragraph, trimmed));
    }

    final text = doc.main;
    for (var cp = 0; cp < text.length; cp++) {
      final c = text.codeUnitAt(cp);
      switch (c) {
        case 0x13: // начало поля: дальше код поля (HYPERLINK, PAGEREF…)
          codeStack.add(true);
          codeDepth++;
          continue;
        case 0x14: // разделитель: дальше видимый результат поля
          if (codeStack.isNotEmpty && codeStack.last) {
            codeStack[codeStack.length - 1] = false;
            codeDepth--;
          }
          continue;
        case 0x15: // конец поля
          if (codeStack.isNotEmpty && codeStack.removeLast()) codeDepth--;
          continue;
      }
      if (codeDepth > 0) continue;

      final noteId = doc.noteRefs[cp];
      if (noteId != null) {
        flushText();
        noteNo++;
        spans.add(ReaderSpan('[$noteNo]', sup: true, linkHref: '#$noteId'));
        continue;
      }
      switch (c) {
        case 0x0D: // конец абзаца
        case 0x07: // конец ячейки/строки таблицы
        case 0x0C: // разрыв страницы/раздела
        case 0x0E: // разрыв колонки
          endParagraph();
          break;
        case 0x0B: // разрыв строки
          buf.write('\n');
          break;
        case 0x09:
          buf.write(' ');
          break;
        case 0x1E: // неразрывный дефис
          buf.write('-');
          break;
        default:
          // 0x01/0x08 — картинки, 0x02 — метка сноски без текста,
          // 0x05 — примечание, 0x1F — мягкий перенос и прочие служебные
          if (c >= 0x20) buf.writeCharCode(c);
      }
    }
    endParagraph();
    return blocks;
  }

  List<ReaderSpan> _trim(List<ReaderSpan> spans) {
    final list = spans.where((s) => s.text.isNotEmpty).toList();
    if (list.isEmpty) return list;
    ReaderSpan copy(ReaderSpan s, String text) => ReaderSpan(text,
        bold: s.bold, italic: s.italic, sup: s.sup, linkHref: s.linkHref);
    list[0] = copy(list.first, list.first.text.trimLeft());
    list[list.length - 1] = copy(list.last, list.last.text.trimRight());
    final out = list.where((s) => s.text.isNotEmpty).toList();
    // абзац только из ссылок на сноски — не абзац
    if (out.every((s) => s.linkHref != null)) return const [];
    return out;
  }
}

class _WordText {
  final String main;
  final Map<String, String> notes = {};
  final Map<int, String> noteRefs = {}; // CP ссылки → id сноски

  _WordText(this.main);
}

const _cp1252high = [
  0x20AC, 0xFFFD, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, // 80-87
  0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0xFFFD, 0x017D, 0xFFFD, // 88-8F
  0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, // 90-97
  0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0xFFFD, 0x017E, 0x0178, // 98-9F
];

String _decodeCp1252(List<int> bytes, int start, int end) {
  final codes = List<int>.generate(end - start, (i) {
    final b = bytes[start + i];
    return b >= 0x80 && b < 0xA0 ? _cp1252high[b - 0x80] : b;
  });
  return String.fromCharCodes(codes);
}

/// Минимальный разбор OLE2 Compound File (контейнер DOC/XLS/PPT).
class Cfb {
  final Uint8List data;
  final ByteData _bd;
  late final int _sectorSize;
  late final int _miniCutoff;
  late final List<int> _fat;
  late final List<int> _miniFat;
  late final List<_DirEntry> _entries;
  Uint8List? _miniStream;

  static const _endOfChain = 0xFFFFFFFE;

  static bool isCfb(List<int> b) =>
      b.length >= 8 &&
      b[0] == 0xD0 &&
      b[1] == 0xCF &&
      b[2] == 0x11 &&
      b[3] == 0xE0 &&
      b[4] == 0xA1 &&
      b[5] == 0xB1 &&
      b[6] == 0x1A &&
      b[7] == 0xE1;

  Cfb(this.data) : _bd = ByteData.sublistView(data) {
    if (data.length < 512 || !isCfb(data)) {
      throw StateError('Файл не является документом Word 97–2003');
    }
    final shift = _u16(0x1E);
    if (shift != 9 && shift != 12) {
      throw StateError('DOC: повреждённый контейнер OLE2');
    }
    _sectorSize = 1 << shift;
    _miniCutoff = _u32(0x38);
    final numFat = _u32(0x2C);
    final firstDir = _u32(0x30);
    final firstMiniFat = _u32(0x3C);
    var difat = _u32(0x44);
    final numDifat = _u32(0x48);

    final fatSectors = <int>[];
    for (var i = 0; i < 109 && fatSectors.length < numFat; i++) {
      fatSectors.add(_u32(0x4C + i * 4));
    }
    final perDifat = _sectorSize ~/ 4 - 1;
    for (var i = 0;
        i < numDifat && difat < 0xFFFFFFFA && fatSectors.length < numFat;
        i++) {
      final off = _sectorOffset(difat);
      if (off + _sectorSize > data.length) break;
      for (var j = 0; j < perDifat && fatSectors.length < numFat; j++) {
        fatSectors.add(_u32(off + j * 4));
      }
      difat = _u32(off + perDifat * 4);
    }

    final fat = <int>[];
    for (final s in fatSectors) {
      final off = _sectorOffset(s);
      if (off + _sectorSize > data.length) break;
      for (var j = 0; j < _sectorSize ~/ 4; j++) {
        fat.add(_u32(off + j * 4));
      }
    }
    _fat = fat;

    final miniFatBytes = firstMiniFat < 0xFFFFFFFA
        ? _readChain(firstMiniFat, -1)
        : Uint8List(0);
    final mbd = ByteData.sublistView(miniFatBytes);
    _miniFat = [
      for (var j = 0; j + 4 <= miniFatBytes.length; j += 4)
        mbd.getUint32(j, Endian.little),
    ];

    final dir = _readChain(firstDir, -1);
    final dbd = ByteData.sublistView(dir);
    final entries = <_DirEntry>[];
    for (var off = 0; off + 128 <= dir.length; off += 128) {
      final nameLen = dbd.getUint16(off + 0x40, Endian.little);
      final chars = ((nameLen - 2) ~/ 2).clamp(0, 31);
      final name = String.fromCharCodes([
        for (var k = 0; k < chars; k++)
          dbd.getUint16(off + k * 2, Endian.little),
      ]);
      entries.add(_DirEntry(
        name: name,
        type: dir[off + 0x42],
        start: dbd.getUint32(off + 0x74, Endian.little),
        size: dbd.getUint32(off + 0x78, Endian.little),
      ));
    }
    _entries = entries;
  }

  int _u16(int off) => _bd.getUint16(off, Endian.little);
  int _u32(int off) => _bd.getUint32(off, Endian.little);
  int _sectorOffset(int sector) => (sector + 1) * _sectorSize;

  /// Цепочка секторов по FAT; size < 0 — до конца цепочки.
  Uint8List _readChain(int start, int size) {
    final out = BytesBuilder(copy: false);
    var s = start;
    var guard = 0;
    while (s < _fat.length && s != _endOfChain && guard++ <= _fat.length) {
      final off = _sectorOffset(s);
      if (off >= data.length) break;
      final end = (off + _sectorSize).clamp(0, data.length);
      out.add(Uint8List.sublistView(data, off, end));
      if (size >= 0 && out.length >= size) break;
      s = _fat[s];
    }
    final bytes = out.takeBytes();
    return size >= 0 && bytes.length > size
        ? Uint8List.sublistView(bytes, 0, size)
        : bytes;
  }

  Uint8List _readMiniChain(int start, int size) {
    final mini = _miniStream ??= () {
      final root = _entries.isNotEmpty ? _entries.first : null;
      if (root == null || root.type != 5) return Uint8List(0);
      return _readChain(root.start, root.size);
    }();
    const miniSize = 64;
    final out = BytesBuilder(copy: false);
    var s = start;
    var guard = 0;
    while (s < _miniFat.length &&
        s != _endOfChain &&
        out.length < size &&
        guard++ <= _miniFat.length) {
      final off = s * miniSize;
      if (off >= mini.length) break;
      out.add(Uint8List.sublistView(
          mini, off, (off + miniSize).clamp(0, mini.length)));
      s = _miniFat[s];
    }
    final bytes = out.takeBytes();
    return bytes.length > size ? Uint8List.sublistView(bytes, 0, size) : bytes;
  }

  /// Содержимое потока по имени (без учёта регистра) или null.
  Uint8List? stream(String name) {
    final lower = name.toLowerCase();
    for (final e in _entries) {
      if (e.type != 2 || e.name.toLowerCase() != lower) continue;
      return e.size < _miniCutoff
          ? _readMiniChain(e.start, e.size)
          : _readChain(e.start, e.size);
    }
    return null;
  }

  /// Название из \x05SummaryInformation (PIDSI_TITLE), если задано.
  String? summaryTitle() {
    try {
      final s = stream('\u0005SummaryInformation');
      if (s == null || s.length < 48) return null;
      final bd = ByteData.sublistView(s);
      final sectionOff = bd.getUint32(44, Endian.little);
      final count = bd.getUint32(sectionOff + 4, Endian.little);
      var codepage = 1252;
      int? titleOff;
      for (var i = 0; i < count && i < 64; i++) {
        final id = bd.getUint32(sectionOff + 8 + i * 8, Endian.little);
        final off = bd.getUint32(sectionOff + 12 + i * 8, Endian.little);
        if (id == 1) {
          codepage = bd.getInt16(sectionOff + off + 4, Endian.little) & 0xFFFF;
        } else if (id == 2) {
          titleOff = sectionOff + off;
        }
      }
      if (titleOff == null) return null;
      final type = bd.getUint32(titleOff, Endian.little);
      final len = bd.getUint32(titleOff + 4, Endian.little);
      final start = titleOff + 8;
      String title;
      if (type == 0x1F) {
        // VT_LPWSTR: длина в символах
        title = String.fromCharCodes([
          for (var k = 0; k < len && start + k * 2 + 1 < s.length; k++)
            bd.getUint16(start + k * 2, Endian.little),
        ]);
      } else if (type == 0x1E) {
        // VT_LPSTR: длина в байтах, кодировка — из PIDSI_CODEPAGE
        final end = (start + len).clamp(0, s.length);
        final raw = s.sublist(start, end);
        title = switch (codepage) {
          1251 => decodeCp1251(raw),
          65001 => utf8.decode(raw, allowMalformed: true),
          _ => _decodeCp1252(raw, 0, raw.length),
        };
      } else {
        return null;
      }
      title = title.replaceAll('\u0000', '').trim();
      return title.isEmpty ? null : title;
    } catch (_) {
      return null;
    }
  }
}

class _DirEntry {
  final String name;
  final int type; // 1 — storage, 2 — stream, 5 — root
  final int start;
  final int size;

  const _DirEntry(
      {required this.name,
      required this.type,
      required this.start,
      required this.size});
}
