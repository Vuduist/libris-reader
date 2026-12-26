import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../cubits/settings_cubit.dart';
import '../models/library_models.dart';
import '../models/reader_models.dart';
import '../services/library_storage.dart';
import '../services/reader/book_loader.dart';
import '../ui/reader/paginator.dart';

class ReaderState extends Equatable {
  final bool loading;
  final String? error;
  final ReaderBook? book;
  final int chapterIndex;
  final int pageIndex; // paged-режим
  final double scrollOffset; // scroll-режим

  /// Абзац, к которому надо перейти вместо страницы и смещения; -1 — нет.
  final int targetBlock;
  final ReadingMode mode;
  final double fontSize;
  final int pagesInChapter; // заполняется после пагинации

  const ReaderState({
    this.loading = true,
    this.error,
    this.book,
    this.chapterIndex = 0,
    this.pageIndex = 0,
    this.scrollOffset = 0,
    this.targetBlock = -1,
    this.mode = ReadingMode.scroll,
    this.fontSize = 18,
    this.pagesInChapter = 0,
  });

  ReaderChapter? get currentChapter =>
      book == null || book!.chapters.isEmpty ? null : book!.chapters[chapterIndex];

  ReaderState copyWith({
    bool? loading,
    String? Function()? error,
    ReaderBook? book,
    int? chapterIndex,
    int? pageIndex,
    double? scrollOffset,
    int? targetBlock,
    ReadingMode? mode,
    double? fontSize,
    int? pagesInChapter,
  }) =>
      ReaderState(
        loading: loading ?? this.loading,
        error: error != null ? error() : this.error,
        book: book ?? this.book,
        chapterIndex: chapterIndex ?? this.chapterIndex,
        pageIndex: pageIndex ?? this.pageIndex,
        scrollOffset: scrollOffset ?? this.scrollOffset,
        targetBlock: targetBlock ?? this.targetBlock,
        mode: mode ?? this.mode,
        fontSize: fontSize ?? this.fontSize,
        pagesInChapter: pagesInChapter ?? this.pagesInChapter,
      );

  @override
  List<Object?> get props => [
        loading,
        error,
        book,
        chapterIndex,
        pageIndex,
        scrollOffset,
        targetBlock,
        mode,
        fontSize,
        pagesInChapter
      ];
}

class ReaderCubit extends Cubit<ReaderState> {
  final LibraryStorage _storage;
  final SettingsCubit _settings;
  final BookLoader _loader;
  final LibraryBook libraryBook;

  Timer? _saveTimer;
  StreamSubscription<void>? _libraryChanges;
  int _lastSavedChapter = -1;
  double _lastSavedOffset = -1;
  int _lastSavedPage = -1;
  int _lastSavedBlock = -1;

  ReaderCubit(this._storage, this._settings, this.libraryBook,
      {BookLoader? loader})
      : _loader = loader ?? BookLoader(),
        super(ReaderState(
          mode: _settings.state.readingMode,
          fontSize: _settings.state.fontSize,
        ));

  Future<void> open() async {
    try {
      final book = await _loader.load(libraryBook);
      if (isClosed) return; // читалку закрыли, пока книга грузилась
      if (book.chapters.isEmpty) {
        emit(state.copyWith(loading: false, error: () => 'Книга пуста'));
        return;
      }
      // Позиция — из хранилища, а не из переданного объекта: при прошлом
      // закрытии финальное сохранение случается уже после того, как
      // библиотека перечитала список, и там может быть старая позиция.
      final saved = _storage.getBook(libraryBook.id) ?? libraryBook;
      final chapter =
          saved.progressChapter.clamp(0, book.chapters.length - 1);
      emit(state.copyWith(
        loading: false,
        book: book,
        chapterIndex: chapter,
        pageIndex: saved.progressPage,
        scrollOffset: saved.progressOffset,
        targetBlock: saved.positionExternal ? saved.progressBlock : -1,
      ));
      // книгу дочитали в виджете, пока она открыта и здесь
      _libraryChanges = _storage.booksChanged.listen((_) {
        final now = _storage.getBook(libraryBook.id);
        if (now == null || !now.positionExternal || followingSpeech) return;
        if (now.progressChapter == state.chapterIndex &&
            now.progressBlock == state.targetBlock) {
          return;
        }
        _goTo(now.progressChapter, block: now.progressBlock);
      });
      await _storage.touchOpened(libraryBook.id);
      if (isClosed) return;
      _startTimer();
    } catch (e) {
      if (isClosed) return;
      emit(state.copyWith(
          loading: false, error: () => 'Не удалось открыть книгу: $e'));
    }
  }

  void _startTimer() {
    _saveTimer?.cancel();
    _saveTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      saveProgress();
    });
  }

  /// Эпизод навигации: инкрементируется при каждом явном переходе
  /// (глава/TOC/закладка), чтобы UI пересоздал вьюпорт даже при той же главе.
  int navigationEpoch = 0;

  /// Идёт озвучка: позицию ведёт она.
  bool followingSpeech = false;

  /// Верхний видимый абзац в режиме прокрутки (обновляет вьюпорт).
  int visibleBlock = 0;

  /// Абзац, на котором остановился читатель.
  int get currentBlock {
    if (state.targetBlock >= 0) return state.targetBlock;
    if (state.mode == ReadingMode.scroll) return visibleBlock;
    final pages = currentPages;
    if (pages == null || state.pageIndex >= pages.length) return 0;
    // страница начинается раньше абзаца, к которому пришли: пока её не
    // перелистнули, место не сползает назад
    if (_reached case (final page, final block) when page == state.pageIndex) {
      return block;
    }
    return pages[state.pageIndex].slices.firstOrNull?.blockIndex ?? 0;
  }

  (int, int)? _reached; // страница и абзац последнего такого перехода

  /// Вьюпорт перешёл к [ReaderState.targetBlock].
  void targetReached() {
    if (state.targetBlock >= 0 && !isClosed) {
      _reached = (state.pageIndex, state.targetBlock);
      emit(state.copyWith(targetBlock: -1));
    }
  }

  /// Страницы текущей главы в paged-режиме (заполняет вьюпорт после пагинации).
  List<ReaderPageData>? currentPages;

  /// Сниппет для закладки: текст текущей страницы (paged) или начало главы.
  String currentSnippet() {
    final ch = state.currentChapter;
    if (ch == null) return '';
    final pages = currentPages;
    if (state.mode == ReadingMode.paged &&
        pages != null &&
        state.pageIndex < pages.length) {
      final buf = StringBuffer();
      for (final s in pages[state.pageIndex].slices) {
        if (s.isImage) continue;
        final plain = ch.blocks[s.blockIndex].plainText;
        final from = s.start.clamp(0, plain.length);
        final to = s.end.clamp(0, plain.length);
        if (to > from) buf.write(plain.substring(from, to));
      }
      final text = buf.toString().trim();
      if (text.isNotEmpty) return text;
    }
    return ch.firstParagraphText;
  }

  void goToChapter(int index, {int page = 0, double offset = 0}) {
    final book = state.book;
    if (book == null) return;
    saveProgress();
    _goTo(index, page: page, offset: offset);
    saveProgress();
  }

  void _goTo(int index, {int page = 0, double offset = 0, int block = -1}) {
    final clamped = index.clamp(0, state.book!.chapters.length - 1);
    navigationEpoch++;
    currentPages = null;
    _reached = null;
    visibleBlock = 0;
    emit(state.copyWith(
        chapterIndex: clamped,
        pageIndex: page,
        scrollOffset: offset,
        targetBlock: block,
        pagesInChapter: 0));
    _pendingOffset = offset;
  }

  void nextChapter() => goToChapter(state.chapterIndex + 1);
  void prevChapter() => goToChapter(state.chapterIndex - 1);

  void setPageIndex(int page) {
    emit(state.copyWith(pageIndex: page));
  }

  void setScrollOffset(double offset) {
    // частые события скролла не эмитим, чтобы не перерисовывать UI
    _pendingOffset = offset;
  }

  double _pendingOffset = -1;

  /// Актуальная позиция скролла (state может отставать).
  double get currentOffset =>
      _pendingOffset >= 0 ? _pendingOffset : state.scrollOffset;

  void setPagesInChapter(int count) {
    if (count != state.pagesInChapter) {
      var page = state.pageIndex;
      if (page >= count) page = count - 1;
      if (page < 0) page = 0;
      emit(state.copyWith(pagesInChapter: count, pageIndex: page));
    }
  }

  void setMode(ReadingMode mode) {
    _reached = null;
    _settings.setReadingMode(mode);
    emit(state.copyWith(mode: mode, pagesInChapter: 0));
    saveProgress();
  }

  void setFontSize(double size) {
    final clamped = size.clamp(12.0, 32.0);
    _reached = null;
    _settings.setFontSize(clamped);
    emit(state.copyWith(fontSize: clamped, pagesInChapter: 0));
    saveProgress();
  }

  /// Найти главу по имени файла (для внутренних ссылок epub).
  int chapterIndexForHref(String href) {
    final book = state.book;
    if (book == null) return -1;
    final file = href.split('#').first.split('/').last.toLowerCase();
    if (file.isEmpty) return -1;
    for (var i = 0; i < book.chapters.length; i++) {
      final chHref = book.chapters[i].href.toLowerCase();
      // по имени файла целиком: «ch1.xhtml» ≠ «xch1.xhtml»
      if (chHref == file || chHref.endsWith('/$file')) return i;
    }
    return -1;
  }

  Future<void> saveProgress() async {
    if (state.book == null) return;
    final offset = _pendingOffset >= 0 ? _pendingOffset : state.scrollOffset;
    if (state.chapterIndex == _lastSavedChapter &&
        offset == _lastSavedOffset &&
        state.pageIndex == _lastSavedPage &&
        currentBlock == _lastSavedBlock) {
      return;
    }
    _lastSavedChapter = state.chapterIndex;
    _lastSavedOffset = offset;
    _lastSavedPage = state.pageIndex;
    _lastSavedBlock = currentBlock;
    await _storage.saveProgress(libraryBook.id,
        chapter: state.chapterIndex,
        offset: offset,
        page: state.pageIndex,
        block: currentBlock);
  }

  Future<void> shutdown() async {
    _saveTimer?.cancel();
    await saveProgress();
  }

  @override
  Future<void> close() async {
    _saveTimer?.cancel();
    _libraryChanges?.cancel();
    await saveProgress();
    return super.close();
  }
}
