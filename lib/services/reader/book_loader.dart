import 'dart:io';

import 'package:archive/archive.dart';

import '../../models/library_models.dart';
import '../../models/reader_models.dart';
import 'doc_loader.dart';
import 'docx_loader.dart';
import 'epub_loader.dart';
import 'fb2_loader.dart';

/// Выбор загрузчика по формату и содержимому файла.
class BookLoader {
  final _epub = EpubLoader();
  final _fb2 = Fb2Loader();
  final _docx = DocxLoader();
  final _doc = DocLoader();

  Future<ReaderBook> load(LibraryBook book) async {
    final bytes = await File(book.filePath).readAsBytes();
    // DOC (OLE2) узнаём по сигнатуре: под видом doc с сайтов иногда
    // приходит docx, а под видом docx — старый doc
    if (Cfb.isCfb(bytes)) return _doc.load(bytes);
    switch (book.format) {
      case 'fb2':
        return _fb2.load(bytes);
      case 'epub':
        return _epub.load(bytes);
      case 'docx':
        return _docx.load(bytes);
      case 'doc':
        if (_isZip(bytes)) {
          final inner = unpackBookArchive(bytes, 'doc');
          if (Cfb.isCfb(inner)) return _doc.load(inner);
          return _docx.load(bytes);
        }
        if (_isRtf(bytes)) {
          throw StateError('Файл в формате RTF — откройте его в другом приложении');
        }
        throw StateError('Файл не похож на документ Word');
    }
    // автоопределение
    if (_isZip(bytes)) {
      final names = _zipNames(bytes);
      if (names.contains('word/document.xml')) return _docx.load(bytes);
      if (names.any((n) => n.endsWith('.fb2'))) return _fb2.load(bytes);
      return _epub.load(bytes);
    }
    return _fb2.load(bytes);
  }

  static bool _isZip(List<int> b) =>
      b.length >= 4 && b[0] == 0x50 && b[1] == 0x4B && b[2] == 0x03 && b[3] == 0x04;

  static bool _isRtf(List<int> b) =>
      b.length >= 5 && String.fromCharCodes(b.take(5)) == r'{\rtf';

  static List<String> _zipNames(List<int> bytes) {
    try {
      return ZipDecoder()
          .decodeBytes(bytes)
          .files
          .map((f) => f.name.toLowerCase())
          .toList();
    } catch (_) {
      return const [];
    }
  }
}

/// Форматы, которые сами являются zip-архивом: их не распаковываем.
const _zipNativeFormats = {'epub', 'docx'};

/// Флибуста отдаёт многие файлы упакованными (fb2+zip, djvu+zip,
/// doc+zip, pdf+zip). Достаём из архива сам файл книги, чтобы на диске
/// лежал настоящий .djvu/.doc/.pdf — его можно прочитать встроенной
/// читалкой или открыть в другом приложении. Не архив / не удалось —
/// возвращаем исходные байты.
List<int> unpackBookArchive(List<int> bytes, String format) {
  if (_zipNativeFormats.contains(format) || !BookLoader._isZip(bytes)) {
    return bytes;
  }
  try {
    final files =
        ZipDecoder().decodeBytes(bytes).files.where((f) => f.isFile).toList();
    if (files.isEmpty) return bytes;
    // docx внутри «doc+zip» оставляем архивом как есть
    if (files.any((f) => f.name.toLowerCase() == 'word/document.xml')) {
      return bytes;
    }
    final ext = '.$format';
    final match =
        files.where((f) => f.name.toLowerCase().endsWith(ext)).firstOrNull;
    final pick = match ??
        files.reduce((a, b) => a.size >= b.size ? a : b); // самый большой
    final content = pick.content;
    return content.isEmpty ? bytes : content;
  } catch (_) {
    return bytes;
  }
}
