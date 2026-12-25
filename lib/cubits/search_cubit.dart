import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../models/opds_models.dart';
import '../services/local_catalog.dart';
import '../services/opds_service.dart';

enum SearchTab { books, authors, sequences }

class SearchState extends Equatable {
  final String query;
  final SearchTab tab;
  final bool loading;
  final bool loadingMore;
  final String? error;
  final List<BookEntry> books;
  final List<NavEntry> navs;
  final String? nextUrl;

  const SearchState({
    this.query = '',
    this.tab = SearchTab.books,
    this.loading = false,
    this.loadingMore = false,
    this.error,
    this.books = const [],
    this.navs = const [],
    this.nextUrl,
  });

  bool get hasResults => books.isNotEmpty || navs.isNotEmpty;

  SearchState copyWith({
    String? query,
    SearchTab? tab,
    bool? loading,
    bool? loadingMore,
    String? Function()? error,
    List<BookEntry>? books,
    List<NavEntry>? navs,
    String? Function()? nextUrl,
  }) =>
      SearchState(
        query: query ?? this.query,
        tab: tab ?? this.tab,
        loading: loading ?? this.loading,
        loadingMore: loadingMore ?? this.loadingMore,
        error: error != null ? error() : this.error,
        books: books ?? this.books,
        navs: navs ?? this.navs,
        nextUrl: nextUrl != null ? nextUrl() : this.nextUrl,
      );

  @override
  List<Object?> get props =>
      [query, tab, loading, loadingMore, error, books, navs, nextUrl];
}

class SearchCubit extends Cubit<SearchState> {
  final OpdsService _opds;

  SearchCubit(this._opds) : super(const SearchState());

  int _requestId = 0;
  Completer<void>? _inFlight;

  /// Обрывает прошлый запрос: ответ уже не нужен, а серверу он стоит секунд.
  Future<void> _replaceInFlight() {
    _cancelInFlight();
    return (_inFlight = Completer<void>()).future;
  }

  void _cancelInFlight() {
    final previous = _inFlight;
    if (previous != null && !previous.isCompleted) previous.complete();
    _inFlight = null;
  }

  @override
  Future<void> close() {
    _cancelInFlight();
    return super.close();
  }

  Future<void> search(String query) async {
    final q = query.trim();
    if (q.isEmpty) {
      _requestId++; // инвалидируем летящие search/loadMore
      _cancelInFlight();
      emit(const SearchState());
      return;
    }
    final id = ++_requestId;
    // сбрасываем и «Ещё»: летящий loadMore старого запроса проигнорирует
    // результат и не снимет флаг сам — спиннер завис бы навсегда
    emit(state.copyWith(
        query: q,
        loading: true,
        loadingMore: false,
        nextUrl: () => null,
        error: () => null,
        books: [],
        navs: []));
    final tab = state.tab;
    // сервер спрашиваем сразу, не дожидаясь локального поиска
    final online = _fetch(q, tab, _replaceInFlight())
        .then<(OpdsFeed?, Object?)>((feed) => (feed, null),
            onError: (Object e) => (null, e));

    final local = await _searchLocal(q, tab);
    if (id != _requestId || isClosed) return;
    if (local != null) {
      emit(state.copyWith(
          loading: false, books: local.books, navs: local.navs));
    }

    final (feed, error) = await online;
    if (id != _requestId || isClosed) return;
    if (local != null) {
      if (feed != null) {
        emit(state.copyWith(
          books: _merge(local.books, feed.books, (b) => b.id),
          navs: _merge(local.navs, feed.navs, (n) => n.title),
        ));
      }
      return; // ошибка сервера не мешает: результаты уже на экране
    }
    if (feed == null) {
      emit(state.copyWith(loading: false, error: () => error.toString()));
      return;
    }
    emit(state.copyWith(
      loading: false,
      books: feed.books,
      navs: feed.navs,
      nextUrl: () => feed.nextUrl,
    ));
  }

  /// null — локального списка нет или в нём ничего не нашлось.
  Future<OpdsFeed?> _searchLocal(String q, SearchTab tab) async {
    final LocalCatalog? catalog = _opds.localCatalog;
    if (catalog == null) return null;
    try {
      final feed = await switch (tab) {
        SearchTab.books => catalog.searchBooks(q),
        SearchTab.authors => catalog.searchAuthors(q),
        SearchTab.sequences => catalog.searchSequences(q),
      };
      return feed.books.isEmpty && feed.navs.isEmpty ? null : feed;
    } catch (_) {
      return null; // список повреждён или удалён — ждём сервер
    }
  }

  /// Записи сервера полнее (обложка, аннотация, форматы): заменяем ими
  /// локальные на тех же местах, а новые добавляем в конец.
  static List<T> _merge<T>(
      List<T> local, List<T> online, String Function(T) key) {
    final fresh = {for (final item in online) key(item): item};
    return [
      for (final item in local) fresh.remove(key(item)) ?? item,
      ...fresh.values,
    ];
  }

  Future<void> setTab(SearchTab tab) async {
    if (tab == state.tab) return;
    emit(state.copyWith(tab: tab));
    if (state.query.isNotEmpty) {
      await search(state.query);
    }
  }

  Future<void> loadMore() async {
    final next = state.nextUrl;
    if (next == null || state.loading || state.loadingMore) return;
    final id = _requestId;
    emit(state.copyWith(loadingMore: true));
    try {
      final feed = await _opds.fetchFeed(next, cancel: _replaceInFlight());
      // за время полёта мог начаться новый поиск — результат игнорируем
      if (id != _requestId || isClosed) return;
      emit(state.copyWith(
        loadingMore: false,
        books: [...state.books, ...feed.books],
        navs: [...state.navs, ...feed.navs],
        nextUrl: () => feed.nextUrl,
      ));
    } catch (_) {
      if (id != _requestId || isClosed) return;
      emit(state.copyWith(loadingMore: false));
    }
  }

  Future<OpdsFeed> _fetch(String q, SearchTab tab, Future<void> cancel) {
    switch (tab) {
      case SearchTab.books:
        return _opds.searchBooks(q, cancel: cancel);
      case SearchTab.authors:
        return _opds.searchAuthors(q, cancel: cancel);
      case SearchTab.sequences:
        return _opds.searchSequences(q, cancel: cancel);
    }
  }
}
