import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/update_service.dart';

const _kSkipVersion = 'updateSkipVersion';

/// Фоновая проверка обновления (один раз за сессию, после первого кадра).
/// Молчит при любых ошибках сети и если пользователь пропустил эту версию.
Future<void> checkForUpdatesBackground(BuildContext context) async {
  final service = UpdateService();
  try {
    final release = await service.fetchLatest();
    if (release == null || release.apkUrl == null) return;
    final current = await appVersion();
    if (UpdateService.compareVersions(release.version, current) <= 0) return;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_kSkipVersion) == release.version) return;
    if (!context.mounted) return;
    await showUpdateDialog(context, release, current);
  } finally {
    service.close();
  }
}

/// Ручная проверка из настроек: показывает результат в любом случае
/// (и игнорирует «Пропустить эту версию»).
Future<void> checkForUpdatesManual(BuildContext context) async {
  final messenger = ScaffoldMessenger.of(context);
  messenger.showSnackBar(
      const SnackBar(content: Text('Проверяем обновления…')));
  final service = UpdateService();
  final ReleaseInfo? release;
  try {
    release = await service.fetchLatest();
  } finally {
    service.close();
  }
  if (!context.mounted) return;
  messenger.hideCurrentSnackBar();
  if (release == null) {
    messenger.showSnackBar(
        const SnackBar(content: Text('Не удалось проверить обновления')));
    return;
  }
  final current = await appVersion();
  if (!context.mounted) return;
  if (UpdateService.compareVersions(release.version, current) <= 0) {
    messenger.showSnackBar(
        SnackBar(content: Text('У вас последняя версия ($current)')));
    return;
  }
  await showUpdateDialog(context, release, current);
}

/// Версия установленного приложения (versionName из pubspec).
Future<String> appVersion() async {
  final info = await PackageInfo.fromPlatform();
  return info.version;
}

/// Диалог «Доступна новая версия» со скачиванием и запуском установщика.
Future<void> showUpdateDialog(
    BuildContext context, ReleaseInfo release, String currentVersion) {
  return showDialog(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        _UpdateDialog(release: release, currentVersion: currentVersion),
  );
}

class _UpdateDialog extends StatefulWidget {
  final ReleaseInfo release;
  final String currentVersion;

  const _UpdateDialog({required this.release, required this.currentVersion});

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  final _service = UpdateService();
  bool _downloading = false;
  double _progress = 0;
  String? _error;

  @override
  void dispose() {
    _service.close();
    super.dispose();
  }

  void _later() => Navigator.of(context).pop();

  Future<void> _skip() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSkipVersion, widget.release.version);
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _update() async {
    final url = widget.release.apkUrl;
    if (url == null) {
      setState(() => _error = 'В релизе нет APK-файла');
      return;
    }
    setState(() {
      _downloading = true;
      _progress = 0;
      _error = null;
    });
    try {
      final path = await _service.downloadApk(url,
          expectedSize: widget.release.apkSize, onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      });
      if (!mounted) return;
      final result = await OpenFilex.open(path,
          type: 'application/vnd.android.package-archive');
      if (!mounted) return;
      if (result.type == ResultType.done) {
        // дальше — системный установщик (он сам попросит разрешение
        // «Установка неизвестных приложений», если его ещё нет)
        Navigator.of(context).pop();
      } else {
        setState(() {
          _downloading = false;
          _error = 'Не удалось открыть установщик: ${result.message}';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final release = widget.release;
    final sizeMb = release.apkSize > 0
        ? ' (${(release.apkSize / 1024 / 1024).toStringAsFixed(1)} МБ)'
        : '';
    return PopScope(
      // во время скачивания диалог не закрывается кнопкой «Назад»
      canPop: !_downloading,
      child: AlertDialog(
        title: Text('Доступна версия ${release.version}'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Установлена версия ${widget.currentVersion}.\n'
                'Скачать и установить обновление$sizeMb?'),
            if (_downloading) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(value: _progress > 0 ? _progress : null),
              const SizedBox(height: 8),
              Text('Скачивание… ${(_progress * 100).toStringAsFixed(0)}%'),
            ],
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(_error!,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
          ],
        ),
        actions: _downloading
            ? const []
            : [
                TextButton(
                    onPressed: _skip, child: const Text('Пропустить')),
                TextButton(onPressed: _later, child: const Text('Позже')),
                FilledButton(
                    onPressed: _update,
                    child: Text(_error == null ? 'Обновить' : 'Повторить')),
              ],
      ),
    );
  }
}
