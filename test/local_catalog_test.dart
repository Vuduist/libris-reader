import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:libris/cubits/catalog_cubit.dart';
import 'package:libris/cubits/search_cubit.dart';
import 'package:libris/models/opds_models.dart';
import 'package:libris/services/book_page_parser.dart';
import 'package:libris/services/local_catalog.dart';
import 'package:libris/services/opds_service.dart';

const csv = '''
Last Name;First Name;Middle Name;Title;Subtitle;Language;Year;Series;ID
Стругацкий;Аркадий;Натанович;Пикник на обочине;;ru;1972;Мир Полудня 0|S.T.A.L.K.E.R. 2;1
Стругацкий;Борис;Натанович;Пикник на обочине;;ru;1972;Мир Полудня 0|S.T.A.L.K.E.R. 2;1
Алферова;Марианна;;«Пикник на обочине» Братьев Стругацких;litres;ru;2025;S.T.A.L.K.E.R. 1;2
Лем;Станислав;;Солярис;;ru;1961;;3
Иванов;Пётр;;Племя;;ru;2001;;4
Lem;Stanislaw;;Solaris;;en;1970;;5
Чехов;Антон;Павлович;Ёлка;;ru;1884;;6
''';

List<int> zipOf(String text) {
  final bytes = utf8.encode(text);
  return ZipEncoder()
      .encode(Archive()..addFile(ArchiveFile('catalog.txt', bytes.length, bytes)));
}

const onlineFeed = '''
<feed xmlns="http://www.w3.org/2005/Atom"><title>t</title>
<entry><title>Пикник на обочине</title><content type="text/html">Аннотация</content>
<link href="/b/1/fb2" rel="http://opds-spec.org/acquisition/open-access" type="application/fb2+zip"/></entry>
<entry><title>Новый пикник</title>
<link href="/b/99/fb2" rel="http://opds-spec.org/acquisition/open-access" type="application/fb2+zip"/></entry>
</feed>''';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('catalog'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<LocalCatalog> catalog({String text = csv}) async {
    final c = LocalCatalog(() async => dir,
        client: MockClient((_) async => http.Response.bytes(zipOf(text), 200)));
    await c.init();
    await c.download();
    return c;
  }

  test('книги: авторы склеены, точное название первым', () async {
    final books = (await (await catalog()).searchBooks('пикник на обочине')).books;
    expect(books.map((b) => b.id), ['1', '2']);
    expect(books.first.authorsText,
        'Стругацкий Аркадий Натанович, Стругацкий Борис Натанович');
    expect(books.first.partial, isTrue);
    expect(books.last.title, '«Пикник на обочине» Братьев Стругацких [litres]');
  });

  test('слова ищутся в любом порядке, с начала слова, без регистра и ё',
      () async {
    final c = await catalog();
    Future<List<String>> ids(String q) async =>
        (await c.searchBooks(q)).books.map((b) => b.id).toList();
    expect(await ids('СТРУГ пикник'), unorderedEquals(['1', '2']));
    expect(await ids('лем'), ['3']); // не «пЛЕМя»
    expect(await ids('елка'), ['6']);
    expect(await ids('Ёлка Чехов'), ['6']);
    expect(await ids('LEM'), ['5']);
    expect(await ids('ru'), isEmpty); // язык — не название
    expect(await ids('1972'), isEmpty);
    expect(await ids(';'), isEmpty);
    expect(await ids('а'), isEmpty);
  });

  test('автор и название в одном запросе: само произведение первым', () async {
    final c = await catalog(
        text: '$csv'
            'Толстой;Лев;Николаевич;Альбом к роману «Война и мир»;;ru;1893;;7\n'
            'Толстой;Лев;Николаевич;Война и мир;;ru;1869;;8\n');
    final books = (await c.searchBooks('толстой война и мир')).books;
    expect(books.map((b) => b.id), ['8', '7']);
  });

  test('авторы и серии открываются без сети', () async {
    final c = await catalog();
    final authors = (await c.searchAuthors('стругацкий')).navs;
    expect(authors.map((n) => n.title),
        ['Стругацкий Аркадий Натанович', 'Стругацкий Борис Натанович']);
    expect((await c.open(authors.first.href)).books.single.id, '1');

    final series = (await c.searchSequences('stalker')).navs;
    expect(series, isEmpty); // в названии точки: S.T.A.L.K.E.R.
    final found = (await c.searchSequences('s.t.a.l.k.e.r.')).navs;
    expect(found, isEmpty); // одни отдельные буквы не ищем
    final noon = (await c.searchSequences('полудня')).navs.single;
    expect(noon.title, 'Мир Полудня');
    expect((await c.open(noon.href)).books.single.id, '1');
  });

  test('строки на границе кусков файла не теряются', () async {
    final text = StringBuffer(csv);
    for (var i = 100; i < 120100; i++) {
      text.write('Автор;Имя;;Книга номер$i;;ru;2000;;$i\n');
    }
    final c = await catalog(text: '$text');
    expect((await c.searchBooks('книга')).books, hasLength(300));
    for (final i in [100, 66666, 90909, 120099]) {
      expect((await c.searchBooks('номер$i')).books.first.id, '$i');
    }
    final counted = (await c.searchAuthors('чехов')).navs.single;
    expect(counted.note, 'Книг: 1');
  });

  test('повреждённый архив не портит рабочий список', () async {
    var body = zipOf(csv);
    final c = LocalCatalog(() async => dir,
        client: MockClient((_) async => http.Response.bytes(body, 200)));
    await c.init();
    expect(c.isReady, isFalse);
    await c.download();
    body = zipOf('<html>ошибка</html>, а вовсе не список книг библиотеки');
    await expectLater(c.download(), throwsA(anything));
    expect((await c.searchBooks('солярис')).books, hasLength(1));
    expect(dir.listSync(), hasLength(1));
  });

  test('CatalogCubit: включить, выключить', () async {
    final c = LocalCatalog(() async => dir,
        client: MockClient((_) async => http.Response.bytes(zipOf(csv), 200)));
    await c.init();
    final cubit = CatalogCubit(c);
    await cubit.download();
    expect(cubit.state.updatedAt, isNotNull);
    expect(cubit.state.downloading, isFalse);
    await cubit.remove();
    expect(cubit.state.updatedAt, isNull);
    expect(dir.listSync(), isEmpty);
    await cubit.close();
  });

  test('локальные результаты сразу, ответ сервера дополняет их', () async {
    final answer = Completer<http.Response>();
    final cubit = SearchCubit(OpdsService(
        client: MockClient((_) => answer.future),
        baseUrl: () => 'https://m.flibusta.is',
        catalog: await catalog()));
    final done = cubit.search('пикник');
    await cubit.stream.firstWhere((s) => !s.loading);
    expect(cubit.state.books.map((b) => b.id), ['2', '1']);
    answer.complete(http.Response.bytes(utf8.encode(onlineFeed), 200));
    await done;
    expect(cubit.state.books.map((b) => b.id), ['2', '1', '99']);
    expect(cubit.state.books[1].partial, isFalse);
    expect(cubit.state.books[1].downloads, hasLength(1));
    await cubit.close();
  });

  test('сервер лежит — локальные результаты остаются; для чужого каталога '
      'список не используется', () async {
    final c = await catalog();
    final broken = MockClient((_) async => http.Response('', 502));
    final cubit = SearchCubit(OpdsService(
        client: broken, baseUrl: () => 'https://m.flibusta.is', catalog: c));
    await cubit.search('солярис');
    expect(cubit.state.books, hasLength(1));
    expect(cubit.state.error, isNull);
    await cubit.close();
    expect(
        OpdsService(client: broken, baseUrl: () => 'https://my.opds', catalog: c)
            .localCatalog,
        isNull);
  });

  test('страница книги: форматы, обложка, авторы без переводчиков', () {
    const book = BookEntry(id: '7', title: 'Книга', partial: true);
    String page(String title, String links) => '''
<div id="main"><h1 class="title">$title</h1><script>var bookId = 7</script>
<a href="/a/1">Айлз Френсис</a> &nbsp; (перевод: <a href="/a/2">И. Моничев</a>)
<div><p class="genre"><a href="/g/24" class="genre">Детективы</a></p>$links</div>
<img src="/i/7/7/cover.jpg" title="Cover image"/><h2>Аннотация</h2>
<p>Первый</p><p>Второй</p><br><hr/><form></form></div>''';
    String resolve(String h) => 'https://x$h';

    final pdf = parseBookPage(
        page('Книга (pdf)', '<a href="/b/7/download">(скачать pdf)</a>'),
        book, resolve);
    expect(pdf.downloads.single.format, 'pdf');
    expect(pdf.downloads.single.url, 'https://x/b/7/download');
    expect(pdf.coverUrl, 'https://x/i/7/7/cover.jpg');
    expect(pdf.authors.single.id, '1');
    expect(pdf.genres, ['Детективы']);
    expect(pdf.annotation, contains('Второй'));
    expect(pdf.partial, isFalse);

    final fb2 = parseBookPage(
        page('Книга (fb2)',
            '<a href="/b/7/read">(читать)</a><a href="/b/7/fb2">(fb2)</a><a href="/b/7/epub">(epub)</a>'),
        book, resolve);
    expect(fb2.downloads.map((d) => d.format), ['fb2', 'epub']);

    expect(() => parseBookPage('<html>502</html>', book, resolve),
        throwsFormatException);
  });
}
