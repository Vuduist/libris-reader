/// Человекочитаемые имена TTS-голосов и их сортировка.
///
/// Технические id Google TTS выглядят как `ru-ru-x-ruf-local`,
/// `ru-ru-x-rud-network` и т.п. Правило: имя + « Network» для сетевых
/// голосов, просто имя — для локальных. Таблица ниже правится вручную.
library;

import 'tts_service.dart';

/// Известные голоса Google (`ru-ru-x-КОД-local/network`): код → имя.
/// Имя подобрано под пол голоса.
const _googleVoiceNames = {
  'ruf': 'Dmitry', // мужской
  'rue': 'Ulyana', // женский
  'rud': 'Sergey', // мужской
  'ruc': 'Maria', // женский
  'rub': 'Ivan', // мужской
  'rua': 'Anna', // женский
  'dfc': 'Alina', // женский
  'ree': 'Elena', // женский
};

/// Для голосов с неизвестным полом — имена, подходящие обоим полам,
/// чтобы не назвать мужской голос женским именем и наоборот.
const _unisexNames = ['Sasha', 'Zhenya', 'Valya', 'Slava', 'Shura', 'Yasya'];
const _femaleNames = ['Anna', 'Maria', 'Olga', 'Vera', 'Elena', 'Irina'];
const _maleNames = ['Ivan', 'Sergey', 'Alexey', 'Pavel', 'Oleg', 'Boris'];

final _googleRe =
    RegExp(r'^[a-z]{2,3}-[a-z]{2,3}-x-([a-z0-9]{3,})', caseSensitive: false);
final _samsungRe = RegExp(r'SMT([fm])(\d+)', caseSensitive: false);

int _hash(String s) => s.codeUnits.fold(7, (a, b) => (a * 31 + b) & 0x7fffffff);

String _pick(List<String> pool, String key) => pool[_hash(key) % pool.length];

/// Человекочитаемое имя голоса по техническому id.
String displayName(String voiceId, {bool? network}) {
  final lower = voiceId.toLowerCase();
  final isNetwork = network ?? lower.contains('network');
  final suffix = isNetwork ? ' Network' : '';

  // Стандартный голос языка (ru-RU-language) — тот, что движок берёт
  // по умолчанию.
  if (lower.endsWith('-language')) return 'Стандартный$suffix';

  // Google: ru-ru-x-ruf-network → код ruf
  final g = _googleRe.firstMatch(voiceId);
  if (g != null) {
    final code = g.group(1)!.toLowerCase();
    final name = _googleVoiceNames[code] ?? _pick(_unisexNames, code);
    return '$name$suffix';
  }

  // Samsung: ru-RU-SMTf00 / SMTm01 — пол зашит в id
  final s = _samsungRe.firstMatch(voiceId);
  if (s != null) {
    final female = s.group(1)!.toLowerCase() == 'f';
    final idx = int.tryParse(s.group(2)!) ?? 0;
    final pool = female ? _femaleNames : _maleNames;
    return '${pool[idx % pool.length]}$suffix';
  }

  // Прочие движки (RHVoice и т.п.) обычно уже называют голоса по-людски:
  // убираем префикс локали и служебные слова, делаем заглавные буквы.
  var name = voiceId
      .replaceAll(
          RegExp(r'^[a-z]{2,3}[-_][a-z]{2,3}([-_]|$)', caseSensitive: false), '')
      .replaceAll(RegExp(r'(network|local)', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'[-_#]+'), ' ')
      .trim();
  if (name.isEmpty) return '${_pick(_unisexNames, voiceId)}$suffix';
  name = name
      .split(RegExp(r'\s+'))
      .map((w) => w[0].toUpperCase() + w.substring(1))
      .join(' ');
  return '$name$suffix';
}

String displayNameOf(TtsVoice voice) =>
    displayName(voice.name, network: voice.network);

/// Имена для списка голосов; совпадающие имена нумеруются («Sasha 2»).
Map<String, String> displayNamesFor(List<TtsVoice> voices) {
  final out = <String, String>{};
  final used = <String, int>{};
  for (final v in voices) {
    final base = displayNameOf(v);
    final n = (used[base] ?? 0) + 1;
    used[base] = n;
    out[v.name] = n == 1 ? base : '$base $n';
  }
  return out;
}

/// Сортировка: русские локальные → русские сетевые → остальные;
/// внутри группы — по имени.
int compareVoices(TtsVoice a, TtsVoice b) {
  int group(TtsVoice v) {
    if (v.language != 'ru') return 2;
    return v.network ? 1 : 0;
  }

  final g = group(a) - group(b);
  if (g != 0) return g;
  final byName = displayNameOf(a).compareTo(displayNameOf(b));
  return byName != 0 ? byName : a.name.compareTo(b.name);
}
