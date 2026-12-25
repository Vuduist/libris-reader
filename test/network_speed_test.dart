import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:libris/cubits/discover_cubit.dart';
import 'package:libris/cubits/search_cubit.dart';
import 'package:libris/services/livelib_service.dart';
import 'package:libris/services/opds_service.dart';

String feed(List<String> titles) => '''
<feed xmlns="http://www.w3.org/2005/Atom"><title>t</title>
${titles.map((t) => '<entry><title>$t</title><link href="/b/1/fb2" rel="http://opds-spec.org/acquisition/open-access" type="application/fb2+zip"/></entry>').join()}
</feed>''';

/// Отвечает по хостам: задержка (null — молчит, пока не оборвут), код, тело.
class FakeClient extends http.BaseClient {
  final Map<String, (Duration?, int, String)> hosts;
  final requests = <Uri>[];
  final aborted = <String>[];

  FakeClient(this.hosts);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    requests.add(request.url);
    final (delay, code, body) = hosts[request.url.host]!;
    final done = Completer<http.StreamedResponse>();
    if (delay != null) {
      Timer(delay, () {
        if (done.isCompleted) return;
        done.complete(http.StreamedResponse(
            Stream.value(utf8.encode(body)), code,
            headers: {'content-type': 'text/html; charset=utf-8'}));
      });
    }
    if (request is http.AbortableRequest) {
      request.abortTrigger?.then((_) {
        if (done.isCompleted) return;
        aborted.add(request.url.host);
        done.completeError(http.RequestAbortedException(request.url));
      });
    }
    return done.future;
  }
}

const ms = Duration(milliseconds: 1);
const main_ = 'm.flibusta.is';
const mirror = 'flibusta.site';

OpdsService service(FakeClient client, {String base = 'https://$main_'}) =>
    OpdsService(client: client, baseUrl: () => base, hedgeDelay: ms * 50);

void main() {
  test('основной адрес молчит — отвечает зеркало, запрос обрывается',
      () async {
    final c = FakeClient({
      main_: (null, 200, ''),
      mirror: (ms * 10, 200, feed(['A'])),
    });
    final result = await service(c).searchBooks('тест');
    expect(result.books.single.title, 'A');
    // скачивание остаётся на выбранном пользователем адресе
    expect(result.books.single.downloads.single.url,
        startsWith('https://$main_/'));
    await pumpEventQueue();
    expect(c.aborted, [main_]);
    expect(c.requests.last.query, c.requests.first.query);
  });

  test('основной адрес ответил быстро — зеркало не трогаем', () async {
    final c = FakeClient({
      main_: (ms * 5, 200, feed(['A'])),
      mirror: (ms * 5, 200, feed(['B'])),
    });
    await service(c).newReleases();
    await Future<void>.delayed(ms * 100);
    expect(c.requests.map((u) => u.host), [main_]);
  });

  test('ошибка основного адреса сразу запускает зеркало', () async {
    final c = FakeClient({
      main_: (ms, 503, ''),
      mirror: (ms, 200, feed(['B'])),
    });
    final opds = OpdsService(
        client: c,
        baseUrl: () => 'https://$main_',
        hedgeDelay: const Duration(minutes: 1));
    expect((await opds.newReleases()).books.single.title, 'B');
  });

  test('пустой ответ зеркала не опережает настоящий', () async {
    final c = FakeClient({
      main_: (ms * 200, 200, feed(['A'])),
      mirror: (ms, 200, feed([])),
    });
    expect((await service(c).searchBooks('x')).books, hasLength(1));
  });

  test('пусто везде — пустая лента, ошибка везде — ошибка', () async {
    final empty = FakeClient(
        {main_: (ms, 200, feed([])), mirror: (ms, 200, feed([]))});
    expect((await service(empty).searchBooks('x')).books, isEmpty);
    final broken = FakeClient({main_: (ms, 500, ''), mirror: (ms, 503, '')});
    await expectLater(service(broken).searchBooks('x'),
        throwsA(predicate((e) => '$e'.contains('HTTP 500'))));
  });

  test('у своего адреса каталога зеркал нет', () async {
    final c = FakeClient({'my.opds': (ms * 120, 200, feed(['A']))});
    await service(c, base: 'https://my.opds').newReleases();
    expect(c.requests, hasLength(1));
  });

  test('файл книги качается с зеркала, если основной адрес молчит', () async {
    final c = FakeClient({main_: (null, 200, ''), mirror: (ms, 200, 'книга')});
    final bytes = await service(c).downloadFile('https://$main_/b/1/fb2');
    expect(utf8.decode(bytes), 'книга');
    await pumpEventQueue();
    expect(c.aborted, [main_]);
  });

  test('новый поиск обрывает предыдущий', () async {
    final c = FakeClient(
        {main_: (null, 200, ''), mirror: (null, 200, '')});
    final cubit = SearchCubit(service(c));
    unawaited(cubit.search('перв'));
    unawaited(cubit.search('первый'));
    await pumpEventQueue();
    expect(c.requests, hasLength(2));
    expect(c.aborted, [main_]);
    expect(cubit.state.loading, isTrue);
    expect(cubit.state.error, isNull);
    await cubit.close();
    await pumpEventQueue();
    expect(c.aborted, [main_, main_]);
  });

  test('новинки показываются, не дожидаясь LiveLib', () async {
    final c = FakeClient({
      main_: (ms * 5, 200, feed(['A'])),
      'www.livelib.ru': (
        ms * 150,
        200,
        '<div><a class="book-item__title" href="/book/1" title="Автор - Книга">'
            'Книга</a><div class="book-item__rating">4,8</div></div>'
      ),
    });
    final cubit = DiscoverCubit(service(c), LiveLibService(client: c));
    final loading = cubit.load();
    await Future<void>.delayed(ms * 60);
    expect(cubit.state.newReleases, hasLength(1));
    expect(cubit.state.loading, isFalse);
    expect(cubit.state.bestsellers, isEmpty);
    await loading;
    expect(cubit.state.bestsellers.single.author, 'Автор');
    await cubit.close();
  });
}
