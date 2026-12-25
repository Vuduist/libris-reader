import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../models/opds_models.dart';

/// Форматы, у которых на странице книги своя ссылка `/b/{id}/{формат}`.
const _linkFormats = {'fb2', 'epub', 'mobi'};

/// Дополняет [book] данными с её HTML-страницы `/b/{id}`.
/// Бросает [FormatException], если это не страница этой книги.
BookEntry parseBookPage(
    String html, BookEntry book, String Function(String href) resolve) {
  final doc = html_parser.parse(html);
  final main = doc.querySelector('#main');
  final heading = main?.querySelector('h1.title');
  if (main == null ||
      heading == null ||
      !html.contains('var bookId = ${book.id}')) {
    throw const FormatException('Страница книги не распознана');
  }

  // «Название (pdf)» — формат оригинала
  final format =
      RegExp(r'\((\w+)\)\s*$').firstMatch(heading.text)?.group(1)?.toLowerCase();

  final downloads = <DownloadLink>[];
  void add(String? f, String href) {
    if (f != null && !downloads.any((d) => d.format == f)) {
      downloads.add(DownloadLink(f, resolve(href)));
    }
  }

  for (final a in main.querySelectorAll('a[href^="/b/${book.id}/"]')) {
    final href = a.attributes['href']!;
    final kind = href.split('/').last;
    if (_linkFormats.contains(kind)) add(kind, href);
    if (kind == 'download') add(format, href);
  }

  // авторы идут сразу после заголовка, до жанров; в скобках — переводчики
  final authors = <OpdsAuthor>[];
  var node = _next(heading);
  while (node != null && !(node is dom.Element && node.localName == 'div')) {
    if (node is dom.Text && node.text.contains('(')) break;
    if (node is dom.Element && node.localName == 'a') {
      final href = node.attributes['href'] ?? '';
      if (href.startsWith('/a/')) {
        authors.add(OpdsAuthor(node.text.trim(), href));
      }
    }
    node = _next(node);
  }

  final annotation = StringBuffer();
  final title = main
      .querySelectorAll('h2')
      .where((h) => h.text.trim() == 'Аннотация')
      .firstOrNull;
  var part = title == null ? null : _next(title);
  while (part != null &&
      !(part is dom.Element && const {'form', 'hr', 'h2'}.contains(part.localName))) {
    annotation.write(part is dom.Element ? part.outerHtml : part.text);
    part = _next(part);
  }

  final cover = main
      .querySelector('img[title="Cover image"]')
      ?.attributes['src'];
  return BookEntry(
    id: book.id,
    title: book.title,
    authors: authors.isEmpty ? book.authors : authors,
    genres: main.querySelectorAll('a.genre').map((g) => g.text.trim()).toList(),
    language: book.language,
    format: format,
    issued: book.issued,
    annotation: annotation.toString().trim(),
    coverUrl: cover == null ? null : resolve(cover),
    downloads: downloads,
  );
}

dom.Node? _next(dom.Node node) {
  final siblings = node.parentNode?.nodes;
  if (siblings == null) return null;
  final i = siblings.indexOf(node) + 1;
  return i < siblings.length ? siblings[i] : null;
}
