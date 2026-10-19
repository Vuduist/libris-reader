import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

class ReleaseInfo {
  final String tag; // как в релизе, например v1.3.0
  final String version; // 1.3.0
  final String? apkUrl;
  final int apkSize;

  const ReleaseInfo({
    required this.tag,
    required this.version,
    this.apkUrl,
    this.apkSize = 0,
  });
}

/// Проверка и скачивание обновлений с GitHub Releases.
class UpdateService {
  static const releasesUrl =
      'https://api.github.com/repos/Vuduist/libris-reader/releases/latest';

  final http.Client _client;

  UpdateService({http.Client? client}) : _client = client ?? http.Client();

  /// Информация о последнем релизе; null при ошибке сети/парсинга.
  Future<ReleaseInfo?> fetchLatest() async {
    try {
      final resp = await _client.get(Uri.parse(releasesUrl), headers: {
        'User-Agent': 'Libris-Reader-App',
        'Accept': 'application/vnd.github+json',
      }).timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return null;
      final json = jsonDecode(resp.body) as Map<String, dynamic>;
      final tag = (json['tag_name'] as String?) ?? '';
      if (tag.isEmpty) return null;
      String? apkUrl;
      var apkSize = 0;
      for (final asset in (json['assets'] as List?) ?? const []) {
        final name = (asset['name'] as String?) ?? '';
        if (name.toLowerCase().endsWith('.apk')) {
          apkUrl = asset['browser_download_url'] as String?;
          apkSize = (asset['size'] as int?) ?? 0;
          break;
        }
      }
      return ReleaseInfo(
          tag: tag,
          version: stripVersionPrefix(tag),
          apkUrl: apkUrl,
          apkSize: apkSize);
    } catch (_) {
      return null;
    }
  }

  static String stripVersionPrefix(String tag) {
    var v = tag.trim();
    if (v.startsWith('v') || v.startsWith('V')) v = v.substring(1);
    return v;
  }

  /// Семантическое сравнение: >0 если a новее b.
  static int compareVersions(String a, String b) {
    List<int> parts(String v) => v
        .split(RegExp(r'[.\-+]'))
        .map((p) => int.tryParse(p.replaceAll(RegExp(r'\D'), '')) ?? 0)
        .toList();
    final pa = parts(a), pb = parts(b);
    final n = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < n; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x - y;
    }
    return 0;
  }

  /// Скачивает APK в кэш с колбэком прогресса (0..1).
  /// Недокачанный файл удаляется, чтобы не подсунуть установщику обрубок.
  Future<String> downloadApk(String url,
      {int expectedSize = 0, void Function(double progress)? onProgress}) async {
    final request = http.Request('GET', Uri.parse(url));
    final response =
        await _client.send(request).timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) {
      throw UpdateException('HTTP ${response.statusCode} при скачивании');
    }
    final total = response.contentLength ?? expectedSize;
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/libris-update.apk');
    final sink = file.openWrite();
    var received = 0;
    try {
      // таймаут между чанками: зависшее соединение не должно висеть вечно
      await for (final chunk
          in response.stream.timeout(const Duration(seconds: 60))) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) onProgress?.call((received / total).clamp(0.0, 1.0));
      }
      await sink.flush();
      await sink.close();
    } catch (e) {
      await sink.close().catchError((_) {});
      if (await file.exists()) await file.delete().catchError((_) => file);
      throw UpdateException(e is TimeoutException
          ? 'Соединение прервано (таймаут)'
          : 'Ошибка скачивания: $e');
    }
    if (total > 0 && received != total) {
      await file.delete().catchError((_) => file);
      throw UpdateException('Файл скачан не полностью');
    }
    return file.path;
  }

  void close() => _client.close();
}

class UpdateException implements Exception {
  final String message;
  UpdateException(this.message);
  @override
  String toString() => message;
}
