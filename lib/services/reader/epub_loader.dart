import 'dart:typed_data';

import 'package:epubx/epubx.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../../models/reader_models.dart';
import 'html_blocks_parser.dart';

/// Загрузчик EPUB на пакете epubx.
class EpubLoader {
  Future<ReaderBook> load(List<int> bytes) async {
    final book = await EpubReader.readBook(bytes);

    final images = <String, Uint8List>{};
    book.Content?.Images?.forEach((name, file) {
      final content = file.Content;
      if (content != null) images[name] = Uint8List.fromList(content);
    });

    Uint8List? resolveImage(String src) {
      if (images.isEmpty) return null;
      if (images.containsKey(src)) return images[src];
      final norm = src.replaceAll('\\', '/');
      final base = norm.split('/').last.toLowerCase();
      for (final entry in images.entries) {
        final key = entry.key.replaceAll('\\', '/').toLowerCase();
        // по имени файла целиком: «1.jpg» не должно совпасть с «11.jpg»
        if (key == base || key.endsWith('/$base')) return entry.value;
      }
      return null;
    }

    final parser = HtmlBlocksParser(imageResolver: resolveImage);
    final chapters = <ReaderChapter>[];
    final footnotes = <String, String>{};

    // Главы строим по spine (порядок чтения), а оглавление (TOC) даёт
    // только названия. Раньше главы брались из TOC: несколько пунктов
    // с якорями в одном файле давали N копий текста, а файлы, которых
    // нет в TOC (части *_split_001 от Calibre, титул), терялись.
    final tocFlat = _flatten(book.Chapters ?? const []);
    final toc = <String, List<EpubChapter>>{};
    for (final ch in tocFlat) {
      final file = ch.ContentFileName;
      if (file == null) continue;
      toc.putIfAbsent(_key(file), () => []).add(ch);
    }
    // Якоря глав из TOC — это навигация, а не сноски.
    final chapterAnchors = <String>{
      for (final ch in tocFlat)
        if ((ch.Anchor ?? '').isNotEmpty) ch.Anchor!,
    };

    var files = _spineFiles(book, toc.keys.toSet());
    if (files.isEmpty) {
      // нет spine — идём по TOC, по одному разу на файл
      final seen = <String>{};
      files = [
        for (final ch in tocFlat)
          if (ch.ContentFileName != null &&
              ch.HtmlContent != null &&
              seen.add(_key(ch.ContentFileName!)))
            (href: ch.ContentFileName!, content: ch.HtmlContent!),
      ];
    }

    for (final file in files) {
      if (file.content.trim().isEmpty) continue;
      final doc = html_parser.parse(_sanitizeXhtml(file.content));
      final body = doc.body;
      if (body == null) continue;
      _collectFootnotes(body, footnotes, chapterAnchors);
      for (final part in _splitByToc(body, toc[_key(file.href)] ?? const [])) {
        final blocks = parser.parse(part.root);
        if (blocks.isEmpty) continue;
        chapters.add(ReaderChapter(
          title: part.title ??
              _firstHeading(blocks) ??
              (chapters.isNotEmpty ? chapters.last.title : 'Начало'),
          href: file.href,
          blocks: blocks,
        ));
      }
    }

    // Сноски могут лежать в отдельных XHTML-файлах — сканируем всё содержимое.
    _collectAllFootnotes(book.Content?.Html ?? const {}, footnotes, chapterAnchors);

    return ReaderBook(
      title: book.Title ?? '',
      authors:
          (book.AuthorList ?? const []).whereType<String>().join(', '),
      chapters: chapters,
      footnotes: footnotes,
    );
  }

  static String _key(String href) {
    var h = href.replaceAll('\\', '/');
    try {
      h = Uri.decodeFull(h);
    } catch (_) {}
    return h.toLowerCase();
  }

  static String? _firstHeading(List<ReaderBlock> blocks) {
    for (final b in blocks.take(5)) {
      if (b.type == BlockType.h1 ||
          b.type == BlockType.h2 ||
          b.type == BlockType.h3) {
        final t = b.plainText.trim();
        if (t.isNotEmpty && t.length <= 120) return t;
      }
    }
    return null;
  }

  static String? _title(EpubChapter? ch) {
    final t = (ch?.Title ?? '').trim();
    return t.isEmpty ? null : t;
  }

  /// Делит файл на части по якорям из TOC (`file.xhtml#ch2`).
  /// Без якорей — одна часть с названием пункта TOC для этого файла.
  List<({String? title, dom.Element root})> _splitByToc(
      dom.Element body, List<EpubChapter> entries) {
    String? fileTitle;
    final anchored = <EpubChapter>[];
    for (final e in entries) {
      if ((e.Anchor ?? '').isEmpty) {
        fileTitle ??= _title(e);
      } else {
        anchored.add(e);
      }
    }
    final whole = [
      (title: fileTitle ?? _title(entries.firstOrNull), root: body),
    ];
    if (anchored.isEmpty) return whole;

    final targets = <dom.Element, EpubChapter>{};
    for (final e in anchored) {
      final el = _findAnchor(body, e.Anchor!);
      if (el != null) targets.putIfAbsent(el, () => e);
    }
    if (targets.isEmpty) return whole;

    // спускаемся через обёртки (<div class="calibre">…всё…</div>),
    // пока все якоря внутри единственного ребёнка
    var container = body;
    while (true) {
      final kids = container.children;
      final hasText = container.nodes
          .any((n) => n is dom.Text && n.text.trim().isNotEmpty);
      if (kids.length != 1 || hasText || targets.containsKey(kids.first)) {
        break;
      }
      if (!targets.keys.every((t) => _contains(kids.first, t))) break;
      container = kids.first;
    }

    final nodes = container.nodes.toList();
    final cuts = <int, EpubChapter>{}; // индекс узла → пункт TOC
    for (final entry in targets.entries) {
      final idx = nodes
          .indexWhere((n) => n is dom.Element && _contains(n, entry.key));
      if (idx >= 0) cuts.putIfAbsent(idx, () => entry.value);
    }
    if (cuts.isEmpty) return whole;
    final starts = cuts.keys.toList()..sort();

    dom.Element slice(int from, int to) {
      final root = dom.Element.tag('div');
      for (var i = from; i < to; i++) {
        root.append(nodes[i].clone(true));
      }
      return root;
    }

    final parts = <({String? title, dom.Element root})>[];
    if (starts.first > 0) {
      parts.add((title: fileTitle, root: slice(0, starts.first)));
    }
    for (var k = 0; k < starts.length; k++) {
      final from = starts[k];
      final to = k + 1 < starts.length ? starts[k + 1] : nodes.length;
      parts.add((title: _title(cuts[from]), root: slice(from, to)));
    }
    return parts;
  }

  static dom.Element? _findAnchor(dom.Element body, String id) {
    for (final el in body.querySelectorAll('[id]')) {
      if (el.attributes['id'] == id) return el;
    }
    for (final el in body.querySelectorAll('a[name]')) {
      if (el.attributes['name'] == id) return el;
    }
    return null;
  }

  /// el совпадает с ancestor или лежит внутри него.
  static bool _contains(dom.Element ancestor, dom.Element el) {
    dom.Node? n = el;
    while (n != null) {
      if (identical(n, ancestor)) return true;
      n = n.parent;
    }
    return false;
  }

  /// HTML-парсер не понимает самозакрывающиеся raw-text теги XHTML
  /// (`<title/>` поглощает весь документ) — нормализуем их.
  static final _selfClosingRawText = RegExp(
      r'<(title|script|style|textarea|iframe|noembed|noframes|noscript|xmp|plaintext)(\s[^>]*)?/>',
      caseSensitive: false);

  String _sanitizeXhtml(String s) {
    var out = s.replaceAll(RegExp(r'<\?xml[^?]*\?>'), '');
    out = out.replaceAllMapped(
        _selfClosingRawText, (m) => '<${m[1]}${m[2] ?? ''}></${m[1]}>');
    return out;
  }

  List<EpubChapter> _flatten(List<EpubChapter> chapters) {
    final out = <EpubChapter>[];
    for (final ch in chapters) {
      out.add(ch);
      out.addAll(_flatten(ch.SubChapters ?? const []));
    }
    return out;
  }

  /// Файлы книги в порядке spine (reading order), без повторов.
  /// Нелинейные (linear="no": всплывающие примечания и т.п.) — только
  /// если на них есть пункт оглавления.
  List<({String href, String content})> _spineFiles(
      EpubBook book, Set<String> tocFiles) {
    final out = <({String href, String content})>[];
    final manifest = <String, EpubManifestItem>{};
    for (final item in book.Schema?.Package?.Manifest?.Items ?? const []) {
      final id = item.Id;
      if (id != null) manifest[id] = item;
    }
    final htmlFiles =
        book.Content?.Html ?? const <String, EpubTextContentFile>{};
    final byKey = {for (final e in htmlFiles.entries) _key(e.key): e};
    final seen = <String>{};
    for (final spineItem in book.Schema?.Package?.Spine?.Items ?? const []) {
      final href = manifest[spineItem.IdRef]?.Href;
      if (href == null) continue;
      var entry = byKey[_key(href)];
      if (entry == null) {
        final base = '/${_key(href).split('/').last}';
        for (final e in htmlFiles.entries) {
          if ('/${_key(e.key)}'.endsWith(base)) {
            entry = e;
            break;
          }
        }
      }
      final content = entry?.value.Content;
      if (entry == null || content == null) continue;
      if (spineItem.IsLinear == false && !tocFiles.contains(_key(entry.key))) {
        continue;
      }
      if (!seen.add(_key(entry.key))) continue;
      out.add((href: entry.key, content: content));
    }
    return out;
  }

  static const _headingTags = {'h1', 'h2', 'h3', 'h4', 'h5', 'h6'};

  /// Собирает карту сносок по одному документу.
  void _collectFootnotes(
      dom.Element body, Map<String, String> out, Set<String> skip) {
    final ids = <String, dom.Element>{};
    for (final el in body.querySelectorAll('[id]')) {
      ids[el.attributes['id']!] = el;
    }
    if (ids.isEmpty) return;
    for (final a in body.querySelectorAll('a')) {
      final href = a.attributes['href'] ?? '';
      final isNoteref =
          (a.attributes['epub:type'] ?? a.attributes['type'] ?? '') ==
              'noteref';
      final frag = href.contains('#') ? href.split('#').last : '';
      if (frag.isEmpty || skip.contains(frag)) continue;
      final target = ids[frag];
      if (target == null || out.containsKey(frag)) continue;
      if (_footnoteText(target, href, isNoteref) case final text?) {
        out[frag] = text;
      }
    }
  }

  /// Решает, является ли target сноской, и возвращает её текст.
  /// Явные признаки: noteref-ссылка, epub:type=note/footnote/rearnote, aside.
  /// Эвристика для генераторов без epub:type (Флибуста): небольшой
  /// незаголовочный элемент, причём cross-file ссылки (отдельный файл сносок)
  /// считаем сносками всегда, same-file — только «листовые» элементы.
  String? _footnoteText(dom.Element target, String href, bool isNoteref) {
    if (_headingTags.contains(target.localName)) return null;
    final text = target.text.trim();
    if (text.isEmpty || text.length >= 5000) return null;
    if (isNoteref || _isNoteElement(target)) return text;
    final crossFile = !href.startsWith('#');
    if (crossFile) return text;
    if (text.length < 2000 && target.children.isEmpty) return text;
    return null;
  }

  static final _hrefFragRe =
      RegExp(r'''href="([^"]*)#([A-Za-z0-9_\-]+)"''');
  static final _noterefRe = RegExp(
      r'''<a\b[^>]*(?:epub:type="noteref"[^>]*href="[^"]*#([A-Za-z0-9_\-]+)"|href="[^"]*#([A-Za-z0-9_\-]+)"[^>]*epub:type="noteref")''');

  static bool _isNoteElement(dom.Element el) {
    final type = el.attributes['epub:type'] ?? el.attributes['type'] ?? '';
    return type == 'note' ||
        type == 'footnote' ||
        type == 'rearnote' ||
        el.localName == 'aside';
  }

  /// Сноски могут быть в других файлах книги: сначала собираем все
  /// используемые фрагменты #id (и отдельно noteref), затем вытаскиваем
  /// тексты note-элементов из всех XHTML.
  void _collectAllFootnotes(Map<String, EpubTextContentFile> htmlFiles,
      Map<String, String> out, Set<String> skip) {
    final wanted = <String, bool>{}; // id -> была ли cross-file ссылка
    final noterefIds = <String>{};
    for (final file in htmlFiles.values) {
      final content = file.Content;
      if (content == null) continue;
      for (final m in _hrefFragRe.allMatches(content)) {
        final id = m.group(2)!;
        final crossFile = (m.group(1) ?? '').isNotEmpty;
        wanted[id] = (wanted[id] ?? false) || crossFile;
      }
      for (final m in _noterefRe.allMatches(content)) {
        noterefIds.add(m.group(1) ?? m.group(2)!);
      }
    }
    wanted.removeWhere((id, _) => out.containsKey(id) || skip.contains(id));
    if (wanted.isEmpty) return;
    for (final file in htmlFiles.values) {
      if (wanted.isEmpty) break;
      final content = file.Content;
      if (content == null) continue;
      // быстрый фильтр: есть ли в файле хоть один нужный id
      final hits =
          wanted.keys.where((id) => content.contains('id="$id"')).toList();
      if (hits.isEmpty) continue;
      final doc = html_parser.parse(_sanitizeXhtml(content));
      final body = doc.body;
      if (body == null) continue;
      for (final el in body.querySelectorAll('[id]')) {
        final id = el.attributes['id']!;
        final crossFile = wanted[id];
        if (crossFile == null || out.containsKey(id)) continue;
        final text = _footnoteText(el, crossFile ? 'x#$id' : '#$id',
            noterefIds.contains(id));
        if (text != null) {
          out[id] = text;
          wanted.remove(id);
        }
      }
    }
  }
}
