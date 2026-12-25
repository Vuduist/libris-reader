import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../models/opds_models.dart';
import '../services/livelib_service.dart';
import '../services/opds_service.dart';

class DiscoverState extends Equatable {
  final bool loading; // грузятся новинки
  final String? error;
  final List<BookEntry> newReleases;
  final List<LiveLibBook> bestsellers;

  const DiscoverState({
    this.loading = false,
    this.error,
    this.newReleases = const [],
    this.bestsellers = const [],
  });

  DiscoverState copyWith({
    bool? loading,
    String? Function()? error,
    List<BookEntry>? newReleases,
    List<LiveLibBook>? bestsellers,
  }) =>
      DiscoverState(
        loading: loading ?? this.loading,
        error: error != null ? error() : this.error,
        newReleases: newReleases ?? this.newReleases,
        bestsellers: bestsellers ?? this.bestsellers,
      );

  @override
  List<Object?> get props => [loading, error, newReleases, bestsellers];
}

class DiscoverCubit extends Cubit<DiscoverState> {
  final OpdsService _opds;
  final LiveLibService _livelib;

  DiscoverCubit(this._opds, this._livelib) : super(const DiscoverState());

  int _requestId = 0;

  /// Секции грузятся одновременно и показываются по мере готовности:
  /// медленный LiveLib не держит новинки, и наоборот.
  Future<void> load() async {
    final id = ++_requestId;
    emit(state.copyWith(loading: true, error: () => null));
    await Future.wait([_loadReleases(id), _loadBestsellers(id)]);
  }

  bool _isStale(int id) => isClosed || id != _requestId;

  Future<void> _loadReleases(int id) async {
    try {
      final feed = await _opds.newReleases();
      if (_isStale(id)) return;
      emit(state.copyWith(loading: false, newReleases: feed.books));
    } catch (e) {
      if (_isStale(id)) return;
      emit(state.copyWith(loading: false, error: () => e.toString()));
    }
  }

  Future<void> _loadBestsellers(int id) async {
    List<LiveLibBook> top;
    try {
      top = await _livelib.fetchTop(limit: 20);
    } catch (_) {
      // при любой ошибке секция бестселлеров просто скрывается
      top = const [];
    }
    if (_isStale(id)) return;
    emit(state.copyWith(bestsellers: top));
  }
}
