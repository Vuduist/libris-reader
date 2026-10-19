import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libris/models/reader_models.dart';
import 'package:libris/services/reader/epub_loader.dart';

// 1×1 PNG
final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

List<int> _epub() {
  final files = <String, List<int>>{
    'mimetype': utf8.encode('application/epub+zip'),
    'META-INF/container.xml': utf8.encode('''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>'''),
    'OEBPS/content.opf': utf8.encode('''<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="id">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Тест</dc:title><dc:identifier id="id">x</dc:identifier><dc:language>ru</dc:language>
  </metadata>
  <manifest>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="a" href="Text/part_split_000.xhtml" media-type="application/xhtml+xml"/>
    <item id="b" href="Text/part_split_001.xhtml" media-type="application/xhtml+xml"/>
    <item id="img" href="Images/1.png" media-type="image/png"/>
    <item id="img11" href="Images/11.png" media-type="image/png"/>
  </manifest>
  <spine toc="ncx"><itemref idref="a"/><itemref idref="b"/></spine>
</package>'''),
    'OEBPS/toc.ncx': utf8.encode('''<?xml version="1.0" encoding="UTF-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head/><docTitle><text>Тест</text></docTitle>
  <navMap>
    <navPoint id="n1" playOrder="1"><navLabel><text>Глава 1</text></navLabel><content src="Text/part_split_000.xhtml#c1"/></navPoint>
    <navPoint id="n2" playOrder="2"><navLabel><text>Глава 2</text></navLabel><content src="Text/part_split_000.xhtml#c2"/></navPoint>
    <navPoint id="n3" playOrder="3"><navLabel><text>Глава 3</text></navLabel><content src="Text/part_split_000.xhtml#c3"/></navPoint>
  </navMap>
</ncx>'''),
    'OEBPS/Text/part_split_000.xhtml': utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml"><head><title/></head><body>
<div class="calibre">
  <h2 id="c1">Глава 1</h2>
  <p>Текст первой
  главы.</p>
  <h2 id="c2">Глава 2</h2>
  <div class="para">Текст <i>второй</i> главы!</div>
  <p class="calibre"><img src="../Images/1.png"/></p>
  <h2 id="c3">Глава 3</h2>
  <p>Текст третьей главы.</p>
</div>
</body></html>'''),
    'OEBPS/Text/part_split_001.xhtml': utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml"><head><title>x</title></head><body>
  <p>Продолжение третьей главы.</p>
</body></html>'''),
    'OEBPS/Images/1.png': _png,
    'OEBPS/Images/11.png': [..._png, 0],
  };
  final archive = Archive();
  files.forEach((name, data) => archive.addFile(ArchiveFile.bytes(name, data)));
  return ZipEncoder().encode(archive);
}

void main() {
  test('EPUB: главы по spine, якоря TOC режут файл без дублей', () async {
    final book = await EpubLoader().load(_epub());
    final titles = book.chapters.map((c) => c.title).toList();
    // 3 главы из одного файла + файл вне TOC (продолжение главы 3)
    expect(titles, ['Глава 1', 'Глава 2', 'Глава 3', 'Глава 3']);

    String text(ReaderChapter c) => c.blocks
        .where((b) => b.type != BlockType.image)
        .map((b) => b.plainText)
        .join(' | ');
    // переводы строк в исходнике — пробел
    expect(text(book.chapters[0]), contains('Текст первой главы.'));
    expect(text(book.chapters[0]), isNot(contains('второй')));
    // inline-содержимое div — один абзац
    expect(text(book.chapters[1]), contains('Текст второй главы!'));
    // картинка внутри <p> — блок-картинка, нужный файл (1.png, не 11.png)
    final img = book.chapters[1].blocks
        .firstWhere((b) => b.type == BlockType.image)
        .imageBytes!;
    expect(img, Uint8List.fromList(_png));
    expect(text(book.chapters[3]), 'Продолжение третьей главы.');
  });
}
