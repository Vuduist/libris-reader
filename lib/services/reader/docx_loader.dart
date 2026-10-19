import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

import '../../models/reader_models.dart';
import 'chapter_splitter.dart';

/// Загрузчик DOCX (zip: word/document.xml + стили, сноски, картинки).
class DocxLoader {
  Future<ReaderBook> load(List<int> bytes) async {
    final zip = ZipDecoder().decodeBytes(bytes);
    final files = <String, ArchiveFile>{
      for (final f in zip.files)
        if (f.isFile) f.name.replaceAll('\\', '/').toLowerCase(): f,
    };

    String? fileText(String name) {
      final f = files[name.toLowerCase()];
      if (f == null) return null;
      return utf8.decode(f.content, allowMalformed: true);
    }

    XmlDocument? parse(String name) {
      final text = fileText(name);
      if (text == null) return null;
      try {
        return XmlDocument.parse(text);
      } catch (_) {
        return null;
      }
    }

    final document = parse('word/document.xml');
    if (document == null) {
      throw StateError('В архиве нет word/document.xml — это не DOCX');
    }

    final ctx = _Context(
      headingStyles: _headingStyles(parse('word/styles.xml')),
      images: _images(parse('word/_rels/document.xml.rels'), files),
      footnotes: _notes(parse('word/footnotes.xml'), 'footnote'),
      endnotes: _notes(parse('word/endnotes.xml'), 'endnote'),
    );

    final body = document.rootElement.childElements
        .where((e) => e.name.local == 'body')
        .firstOrNull;
    if (body == null) throw StateError('DOCX: нет w:body');

    final blocks = <ReaderBlock>[];
    _walkBlocks(body, blocks, ctx);

    // нет стилей заголовков — ищем главы по тексту («Глава 1», «Пролог»…)
    final hasHeadings = blocks.any((b) =>
        b.type == BlockType.h1 ||
        b.type == BlockType.h2 ||
        b.type == BlockType.h3);
    final chapters =
        splitChapters(hasHeadings ? blocks : markHeuristicHeadings(blocks));

    return ReaderBook(
      title: _title(parse('docProps/core.xml')) ??
          (chapters.isNotEmpty ? chapters.first.title : 'DOCX'),
      authors: '',
      chapters: chapters,
      footnotes: ctx.usedNotes,
    );
  }

  // ---- метаданные и вспомогательные части ----

  String? _title(XmlDocument? core) {
    if (core == null) return null;
    for (final el in core.rootElement.childElements) {
      if (el.name.local == 'title') {
        final t = el.innerText.trim();
        if (t.isNotEmpty) return t;
      }
    }
    return null;
  }

  static final _headingName =
      RegExp(r'^(heading|заголовок)\s*([1-9])$', caseSensitive: false);

  /// styleId → уровень заголовка (1..3). В русском Word id стилей
  /// «Заголовок 1» — просто «1», поэтому смотрим имя, outlineLvl и
  /// наследование (basedOn), а не только id.
  Map<String, int> _headingStyles(XmlDocument? styles) {
    if (styles == null) return const {};
    final direct = <String, int>{};
    final basedOn = <String, String>{};
    for (final st in styles.rootElement.childElements) {
      if (st.name.local != 'style') continue;
      if (_attr(st, 'type') != 'paragraph') continue;
      final id = _attr(st, 'styleId');
      if (id == null) continue;
      int? level;
      for (final c in st.childElements) {
        switch (c.name.local) {
          case 'name':
            final name = (_attr(c, 'val') ?? '').trim().toLowerCase();
            final m = _headingName.firstMatch(name);
            if (m != null) {
              level = int.parse(m.group(2)!);
            } else if (name == 'title' || name == 'название') {
              level = 1;
            } else if (name == 'subtitle' || name == 'подзаголовок') {
              level = 2;
            }
            break;
          case 'basedOn':
            final b = _attr(c, 'val');
            if (b != null) basedOn[id] = b;
            break;
          case 'pPr':
            final lvl = _outlineLevel(c);
            if (lvl != null) level ??= lvl;
            break;
        }
      }
      if (level != null) direct[id] = level;
    }
    final out = <String, int>{};
    for (final id in {...direct.keys, ...basedOn.keys}) {
      var cur = id;
      for (var depth = 0; depth < 10; depth++) {
        final l = direct[cur];
        if (l != null) {
          out[id] = l;
          break;
        }
        final parent = basedOn[cur];
        if (parent == null) break;
        cur = parent;
      }
    }
    return out;
  }

  int? _outlineLevel(XmlElement pPr) {
    for (final c in pPr.childElements) {
      if (c.name.local == 'outlineLvl') {
        final v = int.tryParse(_attr(c, 'val') ?? '');
        // 0..8 — уровни структуры, 9 — обычный текст
        if (v != null && v < 9) return v + 1;
      }
    }
    return null;
  }

  /// rId → байты картинки (форматы, которые умеет Image.memory).
  Map<String, Uint8List> _images(
      XmlDocument? rels, Map<String, ArchiveFile> files) {
    if (rels == null) return const {};
    final out = <String, Uint8List>{};
    for (final r in rels.rootElement.childElements) {
      if (r.name.local != 'Relationship') continue;
      final type = r.getAttribute('Type') ?? '';
      if (!type.endsWith('/image')) continue;
      if (r.getAttribute('TargetMode') == 'External') continue;
      final id = r.getAttribute('Id');
      var target = r.getAttribute('Target');
      if (id == null || target == null) continue;
      final lower = target.toLowerCase();
      if (!RegExp(r'\.(png|jpe?g|gif|bmp|webp)$').hasMatch(lower)) continue;
      target = target.startsWith('/')
          ? target.substring(1)
          : _normalize('word/$target');
      final f = files[target.toLowerCase()];
      if (f != null) out[id] = f.content;
    }
    return out;
  }

  String _normalize(String path) {
    final parts = <String>[];
    for (final p in path.split('/')) {
      if (p == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else if (p.isNotEmpty && p != '.') {
        parts.add(p);
      }
    }
    return parts.join('/');
  }

  /// id → текст сноски (обычной или концевой); служебные разделители
  /// (w:type="separator" и т.п.) пропускаем.
  Map<String, String> _notes(XmlDocument? doc, String tag) {
    if (doc == null) return const {};
    final out = <String, String>{};
    for (final fn in doc.rootElement.childElements) {
      if (fn.name.local != tag) continue;
      if (_attr(fn, 'type') != null) continue;
      final id = _attr(fn, 'id');
      if (id == null) continue;
      final lines = <String>[];
      for (final p in fn.descendantElements) {
        if (p.name.local != 'p') continue;
        final t = _plainText(p).trim();
        if (t.isNotEmpty) lines.add(t);
      }
      if (lines.isNotEmpty) out[id] = lines.join('\n');
    }
    return out;
  }

  String _plainText(XmlElement p) {
    final buf = StringBuffer();
    for (final t in p.descendantElements) {
      switch (t.name.local) {
        case 't':
          buf.write(t.innerText);
          break;
        case 'tab':
          buf.write(' ');
          break;
        case 'noBreakHyphen':
          buf.write('-');
          break;
      }
    }
    return buf.toString();
  }

  /// Атрибут по локальному имени (w:val, w:id… — префикс бывает разный).
  static String? _attr(XmlElement el, String local) {
    for (final a in el.attributes) {
      if (a.name.local == local) return a.value;
    }
    return null;
  }

  // ---- основной текст ----

  void _walkBlocks(XmlElement parent, List<ReaderBlock> out, _Context ctx) {
    for (final el in parent.childElements) {
      switch (el.name.local) {
        case 'p':
          _parseParagraph(el, out, ctx);
          break;
        case 'tbl':
        case 'tr':
        case 'tc':
        case 'sdt':
        case 'sdtContent':
        case 'customXml':
        case 'ins':
        case 'smartTag':
          _walkBlocks(el, out, ctx);
          break;
        // sectPr, bookmarkStart, del и пр. — без текста
      }
    }
  }

  BlockType _blockTypeOf(XmlElement p, _Context ctx) {
    for (final pPr in p.childElements) {
      if (pPr.name.local != 'pPr') continue;
      int? level = _outlineLevel(pPr);
      for (final style in pPr.childElements) {
        if (style.name.local != 'pStyle') continue;
        final val = _attr(style, 'val') ?? '';
        level ??= ctx.headingStyles[val];
        if (level == null) {
          final m = RegExp(r'heading\s*_?([1-9])', caseSensitive: false)
              .firstMatch(val);
          if (m != null) level = int.parse(m.group(1)!);
        }
      }
      switch (level) {
        case 1:
          return BlockType.h1;
        case 2:
          return BlockType.h2;
        case null:
          break;
        default:
          return BlockType.h3;
      }
    }
    return BlockType.paragraph;
  }

  void _parseParagraph(XmlElement p, List<ReaderBlock> out, _Context ctx) {
    final spans = <ReaderSpan>[];
    final images = <Uint8List>[];
    for (final node in p.childElements) {
      _walkRun(node, spans, images, ctx);
    }
    final trimmed = _trim(spans);
    if (trimmed.isNotEmpty) out.add(ReaderBlock(_blockTypeOf(p, ctx), trimmed));
    for (final img in images) {
      out.add(ReaderBlock(BlockType.image, const [], img));
    }
  }

  void _walkRun(XmlElement el, List<ReaderSpan> out, List<Uint8List> images,
      _Context ctx,
      {bool bold = false, bool italic = false}) {
    switch (el.name.local) {
      case 'pPr':
      case 'rPr':
      case 'delText':
      case 'instrText':
      case 'del':
      case 'moveFrom':
      case 'object':
        return;
      case 'r':
        var b = bold, i = italic;
        for (final child in el.childElements) {
          if (child.name.local != 'rPr') continue;
          for (final prop in child.childElements) {
            final v = _attr(prop, 'val');
            final on = v == null || (v != '0' && v != 'false' && v != 'none');
            if (prop.name.local == 'b') b = on;
            if (prop.name.local == 'i') i = on;
          }
        }
        for (final child in el.childElements) {
          _walkRun(child, out, images, ctx, bold: b, italic: i);
        }
        return;
      case 't':
        final t = el.innerText;
        if (t.isNotEmpty) out.add(ReaderSpan(t, bold: bold, italic: italic));
        return;
      case 'tab':
        out.add(ReaderSpan(' ', bold: bold, italic: italic));
        return;
      case 'noBreakHyphen':
        out.add(ReaderSpan('-', bold: bold, italic: italic));
        return;
      case 'br':
      case 'cr':
        out.add(ReaderSpan('\n', bold: bold, italic: italic));
        return;
      case 'footnoteReference':
      case 'endnoteReference':
        final endnote = el.name.local == 'endnoteReference';
        final id = _attr(el, 'id');
        final text =
            id == null ? null : (endnote ? ctx.endnotes : ctx.footnotes)[id];
        if (text != null) {
          final key = '${endnote ? 'docxen' : 'docxfn'}$id';
          ctx.usedNotes[key] = text;
          ctx.noteCounter++;
          out.add(ReaderSpan('[${ctx.noteCounter}]',
              sup: true, linkHref: '#$key'));
        }
        return;
      case 'AlternateContent':
        // mc:Choice и mc:Fallback — одно и то же содержимое в двух
        // вариантах; берём только первый, иначе текст задвоится
        final choice = el.childElements
                .where((e) => e.name.local == 'Choice')
                .firstOrNull ??
            el.childElements
                .where((e) => e.name.local == 'Fallback')
                .firstOrNull;
        if (choice != null) {
          for (final child in choice.childElements) {
            _walkRun(child, out, images, ctx, bold: bold, italic: italic);
          }
        }
        return;
      case 'drawing':
      case 'pict':
        // картинки: a:blip r:embed / v:imagedata r:id; текст надписей
        // (text box) не вклеиваем в абзац
        for (final d in el.descendantElements) {
          final local = d.name.local;
          if (local == 'blip' || local == 'imagedata') {
            final rid = _attr(d, 'embed') ?? _attr(d, 'id');
            final img = rid == null ? null : ctx.images[rid];
            if (img != null) images.add(img);
          }
        }
        return;
      default:
        // hyperlink, smartTag, fldSimple, ins, sdt и т.п. — внутрь
        for (final child in el.childElements) {
          _walkRun(child, out, images, ctx, bold: bold, italic: italic);
        }
    }
  }

  List<ReaderSpan> _trim(List<ReaderSpan> spans) {
    final list = spans.where((s) => s.text.isNotEmpty).toList();
    if (list.isEmpty) return list;
    ReaderSpan copy(ReaderSpan s, String text) => ReaderSpan(text,
        bold: s.bold, italic: s.italic, sup: s.sup, linkHref: s.linkHref);
    list[0] = copy(list.first, list.first.text.trimLeft());
    list[list.length - 1] = copy(list.last, list.last.text.trimRight());
    return list.where((s) => s.text.isNotEmpty).toList();
  }
}

class _Context {
  final Map<String, int> headingStyles;
  final Map<String, Uint8List> images;
  final Map<String, String> footnotes;
  final Map<String, String> endnotes;
  final Map<String, String> usedNotes = {};
  int noteCounter = 0;

  _Context({
    required this.headingStyles,
    required this.images,
    required this.footnotes,
    required this.endnotes,
  });
}
