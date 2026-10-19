import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../models/library_models.dart';
import '../services/library_storage.dart';

class LibraryState extends Equatable {
  final List<LibraryBook> books;
  final String filter;

  const LibraryState({this.books = const [], this.filter = ''});

  List<LibraryBook> get visible {
    if (filter.isEmpty) return books;
    final f = filter.toLowerCase();
    return books
        .where((b) =>
            b.title.toLowerCase().contains(f) ||
            b.authorsText.toLowerCase().contains(f))
        .toList();
  }

  LibraryState copyWith({List<LibraryBook>? books, String? filter}) =>
      LibraryState(books: books ?? this.books, filter: filter ?? this.filter);

  @override
  List<Object?> get props => [books, filter];
}

class LibraryCubit extends Cubit<LibraryState> {
  final LibraryStorage _storage;
  StreamSubscription<void>? _changes;
  Timer? _debounce;

  LibraryCubit(this._storage) : super(const LibraryState()) {
    // Список обновляется сам при любых изменениях в хранилище: например,
    // книга докачалась, когда пользователь уже ушёл со страницы книги,
    // или читалка сохранила позицию уже после возврата в библиотеку.
    _changes = _storage.booksChanged.listen((_) {
      _debounce?.cancel();
      _debounce = Timer(const Duration(milliseconds: 300), () {
        if (!isClosed) reload();
      });
    });
  }

  void reload() => emit(state.copyWith(books: _storage.listBooks()));

  @override
  Future<void> close() {
    _debounce?.cancel();
    _changes?.cancel();
    return super.close();
  }

  void setFilter(String filter) => emit(state.copyWith(filter: filter));

  Future<void> togglePin(String id) async {
    await _storage.togglePin(id);
    reload();
  }

  Future<void> delete(String id) async {
    await _storage.deleteBook(id);
    reload();
  }
}
