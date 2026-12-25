import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../models/opds_models.dart';
import 'book_page_parser.dart';
import 'local_catalog.dart';
import 'opds_parser.dart';

/// Клиент OPDS-каталога Флибусты.
class OpdsService {
  final http.Client _client;
  final String Function() _baseUrl;

  /// Через сколько подключать зеркало, если основной адрес ещё не ответил.
  /// Готовая (закэшированная сервером) страница приходит за 0,2–0,4 с,
  /// а запрос, дошедший до базы Флибусты, — за секунды.
  final Duration hedgeDelay;

  /// Список книг на устройстве; null или не скачан — только сеть.
  final LocalCatalog? _catalog;

  static const _requestTimeout = Duration(seconds: 25);

  /// Адреса одного сервера: спрашивать их наперегонки бессмысленно.
  static const _primaryHosts = {
    'flibusta.is',
    'm.flibusta.is',
    'www.flibusta.is',
  };
  static const _mirrorHosts = {'flibusta.site', 'www.flibusta.site'};

  OpdsService({
    http.Client? client,
    required String Function() baseUrl,
    LocalCatalog? catalog,
    this.hedgeDelay = const Duration(milliseconds: 500),
  })  : _client = client ?? _defaultClient(),
        // ignore: prefer_initializing_formals
        _baseUrl = baseUrl,
        // ignore: prefer_initializing_formals
        _catalog = catalog;

  /// Рукопожатие TLS с Флибустой занимает 0,7–3 с, а по умолчанию Dart
  /// закрывает простаивающее соединение через 15 с — держим его дольше.
  static http.Client _defaultClient() => IOClient(HttpClient()
    ..idleTimeout = const Duration(seconds: 90)
    ..connectionTimeout = const Duration(seconds: 10));

  String get base => _baseUrl();

  /// Локальный список, если он скачан. Номера книг в нём — Флибусты,
  /// для другого каталога они не годятся.
  LocalCatalog? get localCatalog {
    final catalog = _catalog;
    if (catalog == null || !catalog.isReady) return null;
    final host = Uri.tryParse(base)?.host;
    return _primaryHosts.contains(host) || _mirrorHosts.contains(host)
        ? catalog
        : null;
  }

  /// Загружает ленту наперегонки с зеркалом, см. [_race].
  /// [cancel] обрывает загрузку целиком.
  Future<OpdsFeed> fetchFeed(String pathOrUrl, {Future<void>? cancel}) {
    if (pathOrUrl.startsWith(LocalCatalog.scheme)) {
      return _catalog!.open(pathOrUrl);
    }
    final parser = OpdsParser(base);
    return _race(
      _candidates(Uri.parse(parser.resolve(pathOrUrl))),
      (url, abort) async => parser.parseFeed(await _get(url, abort)),
      // перегруженное зеркало может ответить пустой лентой —
      // верим ей, только если остальные не нашли ничего лучше
      isEmpty: (feed) => feed.books.isEmpty && feed.navs.isEmpty,
      cancel: cancel,
    );
  }

  /// Запрашивает первый адрес, а если он не ответил за [hedgeDelay] или
  /// вернул ошибку — ещё и следующий. Побеждает первый непустой ответ,
  /// остальные запросы обрываются.
  Future<T> _race<T>(
    List<Uri> urls,
    Future<T> Function(Uri url, Completer<void> abort) load, {
    bool Function(T value)? isEmpty,
    Future<void>? cancel,
  }) {
    final result = Completer<T>();
    final aborts = <Completer<void>>[];
    void Function()? completeEmpty;
    Object? firstError;
    var finished = 0;
    Timer? hedge;

    void finish(void Function() complete, {Completer<void>? winner}) {
      if (result.isCompleted) return;
      hedge?.cancel();
      complete();
      for (final a in aborts) {
        if (a != winner && !a.isCompleted) a.complete();
      }
    }

    late final void Function() startNext;

    Future<void> attempt(Uri url, Completer<void> abort) async {
      try {
        final value = await load(url, abort);
        if (!(isEmpty?.call(value) ?? false)) {
          finish(() => result.complete(value), winner: abort);
          return;
        }
        completeEmpty ??= () => result.complete(value);
      } catch (e) {
        firstError ??= e;
      }
      finished++;
      if (finished == urls.length) {
        finish(completeEmpty ?? () => result.completeError(firstError!));
      } else {
        startNext(); // не ждём таймера: этот адрес уже не поможет
      }
    }

    startNext = () {
      hedge?.cancel();
      if (result.isCompleted || aborts.length >= urls.length) return;
      final abort = Completer<void>();
      aborts.add(abort);
      if (aborts.length < urls.length) hedge = Timer(hedgeDelay, startNext);
      attempt(urls[aborts.length - 1], abort);
    };

    cancel?.then((_) =>
        finish(() => result.completeError(OpdsException('Запрос отменён'))));
    startNext();
    return result.future;
  }

  /// Дополняет книгу из локального списка обложкой, аннотацией и форматами
  /// с её страницы на сайте.
  Future<BookEntry> fetchDetails(BookEntry book) {
    final parser = OpdsParser(base);
    return _race(
      _candidates(Uri.parse(parser.resolve('/b/${book.id}'))),
      (url, abort) async =>
          parseBookPage(await _get(url, abort), book, parser.resolve),
    );
  }

  /// Первая книга с таким названием: из локального списка или с сервера.
  Future<BookEntry?> findBook(String title) async {
    try {
      final local = await localCatalog?.searchBooks(title);
      if (local != null && local.books.isNotEmpty) return local.books.first;
    } catch (_) {
      // список повреждён или удалён — спросим сервер
    }
    return (await searchBooks(title)).books.firstOrNull;
  }

  Future<String> _get(Uri url, Completer<void> abort) async {
    final request =
        http.AbortableRequest('GET', url, abortTrigger: abort.future);
    try {
      final resp = await _client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(_requestTimeout);
      if (resp.statusCode != 200) {
        throw OpdsException('HTTP ${resp.statusCode} для $url');
      }
      return utf8.decode(resp.bodyBytes);
    } on TimeoutException {
      if (!abort.isCompleted) abort.complete();
      rethrow;
    }
  }

  /// Адреса, по которым можно получить [url]: он сам и, если это Флибуста,
  /// зеркало. Для своего адреса каталога зеркал нет.
  List<Uri> _candidates(Uri url) {
    if (_primaryHosts.contains(url.host)) {
      return [url, url.replace(host: _mirrorHosts.first)];
    }
    if (_mirrorHosts.contains(url.host)) {
      return [url, url.replace(host: _primaryHosts.first)];
    }
    return [url];
  }

  /// Заранее открывает соединения, чтобы поиск не ждал TLS-рукопожатия.
  void warmUp() {
    for (final url in _candidates(
        Uri.parse(OpdsParser(base).resolve('/favicon.ico')))) {
      _client.get(url).timeout(_requestTimeout).then((_) {}, onError: (_) {});
    }
  }

  Future<OpdsFeed> newReleases() => fetchFeed('/opds/new/0/new');

  Future<OpdsFeed> searchBooks(String query, {Future<void>? cancel}) => fetchFeed(
      '/opds/opensearch?searchType=books&searchTerm=${Uri.encodeComponent(query)}',
      cancel: cancel);

  Future<OpdsFeed> searchAuthors(String query, {Future<void>? cancel}) => fetchFeed(
      '/opds/search?searchType=authors&searchTerm=${Uri.encodeComponent(query)}',
      cancel: cancel);

  Future<OpdsFeed> searchSequences(String query, {Future<void>? cancel}) => fetchFeed(
      '/opds/search?searchType=sequences&searchTerm=${Uri.encodeComponent(query)}',
      cancel: cancel);

  Future<OpdsFeed> authorPage(String authorId) =>
      fetchFeed('/opds/author/$authorId');

  /// Потоковое скачивание файла книги с колбэком прогресса
  /// (null — размер неизвестен, индикатор indeterminate).
  Future<List<int>> downloadFile(
    String url, {
    void Function(double? progress)? onProgress,
  }) async {
    // гонка только за начало ответа; тело качаем с победителя
    final response = await _race(_candidates(Uri.parse(url)), (u, abort) async {
      final r = await _client
          .send(http.AbortableRequest('GET', u, abortTrigger: abort.future))
          .timeout(const Duration(minutes: 5));
      if (r.statusCode != 200) {
        if (!abort.isCompleted) abort.complete();
        throw OpdsException('HTTP ${r.statusCode} при скачивании');
      }
      return r;
    });
    final total = response.contentLength ?? 0;
    // BytesBuilder, а не List<int>: в growable-списке каждый байт
    // занимает 8 байт памяти — PDF/DjVu на 80 МБ клали приложение по OOM
    final chunks = BytesBuilder(copy: false);
    var received = 0;
    await for (final chunk
        in response.stream.timeout(const Duration(minutes: 2))) {
      chunks.add(chunk);
      received += chunk.length;
      if (total > 0) {
        onProgress?.call((received / total).clamp(0.0, 1.0));
      } else {
        onProgress?.call(null);
      }
    }
    return chunks.takeBytes();
  }
}

class OpdsException implements Exception {
  final String message;
  OpdsException(this.message);
  @override
  String toString() => message;
}
