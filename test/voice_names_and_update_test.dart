import 'package:flutter_test/flutter_test.dart';
import 'package:libris/services/tts_service.dart';
import 'package:libris/services/tts_voice_names.dart';
import 'package:libris/services/update_service.dart';

void main() {
  test('человекочитаемые имена голосов', () {
    expect(displayName('ru-ru-x-ruf-network'), 'Dmitry Network');
    expect(displayName('ru-ru-x-rue-local'), 'Ulyana');
    expect(displayName('ru-ru-x-ruf-local'), 'Dmitry');
    expect(displayName('ru-RU-language'), 'Стандартный');
    expect(displayName('ru-RU-SMTm00'), 'Ivan');
    expect(displayName('Anna'), 'Anna');
  });

  test('сортировка: локальные русские → сетевые', () {
    final voices = [
      const TtsVoice('ru-ru-x-ruf-network', 'ru-RU', network: true),
      const TtsVoice('ru-ru-x-rue-local', 'ru-RU'),
      const TtsVoice('ru-ru-x-ruf-local', 'ru-RU'),
    ]..sort(compareVoices);
    expect(voices.map(displayNameOf), ['Dmitry', 'Ulyana', 'Dmitry Network']);
  });

  test('сохранённый голос находится; пропавший — замена того же языка', () {
    final voices = [
      const TtsVoice('ru-ru-x-rue-local', 'ru-RU'),
      const TtsVoice('ru-ru-x-ruf-network', 'ru-RU', network: true),
    ];
    expect(TtsService.resolveVoice(voices, 'ru-ru-x-ruf-network')!.name,
        'ru-ru-x-ruf-network');
    expect(TtsService.resolveVoice(voices, 'ru-ru-x-zzz-local')!.name,
        'ru-ru-x-rue-local');
  });

  test('сравнение версий', () {
    expect(UpdateService.compareVersions('1.3.0', '1.2.1'), greaterThan(0));
    expect(UpdateService.compareVersions('1.2.1', '1.2.1'), 0);
    expect(UpdateService.compareVersions('1.2.10', '1.2.9'), greaterThan(0));
    expect(UpdateService.compareVersions('1.2', '1.2.1'), lessThan(0));
    expect(UpdateService.stripVersionPrefix('v1.3.0'), '1.3.0');
  });
}
