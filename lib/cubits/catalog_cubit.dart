import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../services/local_catalog.dart';

class CatalogState extends Equatable {
  final DateTime? updatedAt; // null — каталог не скачан
  final bool downloading;
  final double? progress; // null — распаковка или размер неизвестен
  final String? error;

  const CatalogState(
      {this.updatedAt, this.downloading = false, this.progress, this.error});

  @override
  List<Object?> get props => [updatedAt, downloading, progress, error];
}

/// Включение, обновление и удаление локального списка книг.
class CatalogCubit extends Cubit<CatalogState> {
  final LocalCatalog _catalog;
  Completer<void>? _cancel;

  CatalogCubit(this._catalog)
      : super(CatalogState(updatedAt: _catalog.updatedAt));

  Future<void> download() async {
    if (_cancel != null) return;
    final cancel = _cancel = Completer<void>();
    emit(CatalogState(
        updatedAt: _catalog.updatedAt, downloading: true, progress: 0));
    String? error;
    var percent = 0;
    try {
      await _catalog.download(
        cancel: cancel.future,
        onProgress: (p) {
          if (isClosed || cancel.isCompleted) return;
          // не чаще раза на процент: кусков приходят тысячи
          final next = p == null ? null : (p * 100).floor();
          if (next == percent) return;
          percent = next ?? -1;
          emit(CatalogState(
              updatedAt: _catalog.updatedAt, downloading: true, progress: p));
        },
      );
    } catch (e) {
      if (!cancel.isCompleted) error = 'Не удалось скачать список: $e';
    }
    // отменили во время распаковки — готовый файл уже не нужен
    if (cancel.isCompleted) await _catalog.delete();
    _cancel = null;
    if (!isClosed) {
      emit(CatalogState(updatedAt: _catalog.updatedAt, error: error));
    }
  }

  /// Выключает поиск по списку и освобождает место.
  Future<void> remove() async {
    final cancel = _cancel;
    if (cancel != null) {
      if (!cancel.isCompleted) cancel.complete();
      return; // download() сам всё удалит
    }
    await _catalog.delete();
    emit(const CatalogState());
  }
}
