import 'dart:async';

import 'package:flutter_tts/flutter_tts.dart';

import 'tts_voice_names.dart';

class TtsVoice {
  final String name;
  final String locale;

  /// Голос синтезируется на серверах (нужен интернет).
  final bool network;

  const TtsVoice(this.name, this.locale, {this.network = false});

  /// Язык голоса: `ru` для `ru-RU`.
  String get language => locale.split(RegExp('[-_]')).first.toLowerCase();

  Map<String, String> toMap() => {'name': name, 'locale': locale};

  @override
  String toString() => '$name ($locale)';
}

/// Обёртка над flutter_tts: инициализация, язык, скорость, голоса.
class TtsService {
  FlutterTts? _tts;
  bool _initialized = false;
  double _rate = 0.8;
  TtsVoice? _voice; // выбранный пользователем голос
  String? _language; // язык текущей главы (ru-RU / en-US)
  final _errorController = StreamController<String>.broadcast();

  /// Ошибки синтеза (setErrorHandler) — speak() завершается ими тоже.
  Stream<String> get errors => _errorController.stream;

  /// Максимальная длина одного utterance (Android TTS падает на длинных).
  static const maxUtteranceLength = 3000;

  Future<void> _ensureInit() async {
    if (_initialized) return;
    final tts = FlutterTts();
    tts.setErrorHandler((msg) {
      _errorController.add(msg?.toString() ?? 'unknown TTS error');
    });
    await tts.awaitSpeakCompletion(true);
    await tts.setVolume(1.0);
    _tts = tts;
    _initialized = true;
  }

  Future<void> dispose() async {
    try {
      await _tts?.stop();
    } catch (_) {}
    _initialized = false;
    _tts = null;
  }

  /// Язык озвучиваемого текста. Применяется вместе с голосом перед
  /// каждым utterance (см. [_applyVoice]).
  void setLanguage(String language) => _language = language;

  Future<void> setRate(double rate) async {
    _rate = rate;
    await _ensureInit();
    try {
      await _tts!.setSpeechRate(rate);
    } catch (_) {}
  }

  /// Запоминает голос; на движок он ставится перед каждым utterance.
  void setVoice(TtsVoice? voice) => _voice = voice;

  /// Ставит на движок голос пользователя или — если язык текста другой —
  /// язык с голосом по умолчанию.
  ///
  /// Важно: Android `TextToSpeech.setLanguage()` всегда сбрасывает голос
  /// на дефолтный для локали (тот самый «стоковый женский»). Раньше язык
  /// выставлялся при каждой смене главы, и выбранный голос терялся.
  /// Теперь setLanguage вызывается, только если выбранный голос не
  /// подходит к языку текста. Применяем перед каждым speak(): движок
  /// может переподключиться (и сбросить параметры) в любой момент.
  Future<void> _applyVoice() async {
    final voice = _voice;
    final language = _language;
    final langCode = language?.split('-').first.toLowerCase();
    try {
      if (voice != null && (langCode == null || voice.language == langCode)) {
        await _tts!.setVoice(voice.toMap());
      } else if (language != null) {
        await _tts!.setLanguage(language);
      }
    } catch (_) {}
  }

  /// true, если есть хотя бы один TTS-движок.
  Future<bool> engineAvailable() async {
    await _ensureInit();
    try {
      final engines = await _tts!.getEngines;
      return engines is List && engines.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Голоса: русские, если они есть, иначе все доступные.
  /// Голоса, данные которых не скачаны (`notInstalled`), скрываем:
  /// при выборе такого движок молча читает дефолтным голосом.
  Future<List<TtsVoice>> voices() async {
    await _ensureInit();
    final out = <TtsVoice>[];
    final notInstalled = <TtsVoice>[];
    try {
      final raw = await _tts!.getVoices;
      if (raw is List) {
        for (final v in raw) {
          if (v is Map) {
            final name = v['name']?.toString() ?? '';
            final locale = v['locale']?.toString() ?? '';
            if (name.isEmpty) continue;
            final features = v['features']?.toString() ?? '';
            final voice = TtsVoice(name, locale,
                network: v['network_required']?.toString() == '1' ||
                    name.toLowerCase().contains('network'));
            if (features.contains('notInstalled')) {
              notInstalled.add(voice);
            } else {
              out.add(voice);
            }
          }
        }
      }
    } catch (_) {}
    final all = out.isNotEmpty ? out : notInstalled;
    final ru = all.where((v) => v.language == 'ru').toList();
    final result = ru.isNotEmpty ? ru : all;
    result.sort(compareVoices);
    return result;
  }

  /// Подбор голоса по сохранённому имени: точное совпадение →
  /// лучший голос того же языка → первый в списке (уже отсортирован:
  /// русские локальные, затем сетевые).
  static TtsVoice? resolveVoice(List<TtsVoice> voices, String? savedName) {
    if (voices.isEmpty) return null;
    if (savedName != null) {
      for (final v in voices) {
        if (v.name == savedName) return v;
      }
      final m = RegExp(r'^([a-z]{2,3})[-_]', caseSensitive: false)
          .firstMatch(savedName);
      if (m != null) {
        final lang = m.group(1)!.toLowerCase();
        for (final v in voices) {
          if (v.language == lang) return v;
        }
      }
    }
    return voices.first;
  }

  Future<bool> languageAvailable(String language) async {
    await _ensureInit();
    try {
      final res = await _tts!.isLanguageAvailable(language);
      return res == 1 || res == true;
    } catch (_) {
      return false;
    }
  }

  /// Озвучить текст; future завершается по окончании utterance.
  /// При ошибке синтеза бросает [TtsException]; сторожевой таймаут —
  /// на случай, если движок завис и не прислал ни completion, ни error.
  Future<void> speak(String text) async {
    await _ensureInit();
    // Движки Android читают speechRate/voice в момент speak() —
    // задаём их перед каждым utterance.
    try {
      await _tts!.setSpeechRate(_rate);
    } catch (_) {}
    await _applyVoice();
    final timeout = Duration(
        seconds: 20 + (text.length / 10).ceil().clamp(0, 120));
    await Future.any([
      _tts!.speak(text),
      _errorController.stream.first
          .then((msg) => throw TtsException(msg)),
    ]).timeout(timeout, onTimeout: () {
      throw TtsException('TTS не отвечает (таймаут)');
    });
  }

  Future<void> stop() async {
    if (!_initialized) return;
    try {
      await _tts!.stop();
    } catch (_) {}
  }

  /// Делит длинный абзац на куски по предложениям (≤ [maxUtteranceLength]).
  static List<String> splitForTts(String text) {
    final t = text.trim();
    if (t.length <= maxUtteranceLength) return [t];
    final parts = <String>[];
    final sentenceEnd = RegExp(r'(?<=[.!?…])\s+');
    final sentences = t.split(sentenceEnd);
    final buf = StringBuffer();
    void flush() {
      final s = buf.toString().trim();
      if (s.isNotEmpty) parts.add(s);
      buf.clear();
    }

    for (final sentence in sentences) {
      if (sentence.length > maxUtteranceLength) {
        flush();
        // режем принудительно по пробелам
        var rest = sentence;
        while (rest.length > maxUtteranceLength) {
          var cut = rest.lastIndexOf(' ', maxUtteranceLength);
          if (cut < maxUtteranceLength ~/ 2) cut = maxUtteranceLength;
          parts.add(rest.substring(0, cut).trim());
          rest = rest.substring(cut).trimLeft();
        }
        if (rest.isNotEmpty) buf.write(rest);
        continue;
      }
      if (buf.length + sentence.length + 1 > maxUtteranceLength) flush();
      if (buf.isNotEmpty) buf.write(' ');
      buf.write(sentence);
    }
    flush();
    return parts;
  }
}

class TtsException implements Exception {
  final String message;
  TtsException(this.message);
  @override
  String toString() => message;
}
