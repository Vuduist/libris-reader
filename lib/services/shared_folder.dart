import 'package:flutter/services.dart';

/// Папка, которую видят и приложение, и виджет. Пути — относительно неё.
abstract class SharedFolder {
  /// Имя подключённой папки или null.
  Future<String?> current();

  /// Просит пользователя выбрать папку; null — отказался.
  Future<String?> pick();
  Future<void> forget();

  /// Копирует файл из папки в [target]; false — такого файла нет.
  Future<bool> copyOut(String path, String target);

  /// Копирует [source] в папку, заменяя прежний файл.
  Future<void> copyIn(String source, String path);
  Future<void> delete(String path);
}

/// Папка из системного окна выбора: доступ только к ней, без разрешений
/// на всё хранилище (см. SharedFolderChannel.kt).
class AndroidSharedFolder implements SharedFolder {
  static const _channel = MethodChannel('libris/shared_folder');

  @override
  Future<String?> current() => _channel.invokeMethod<String>('current');

  @override
  Future<String?> pick() => _channel.invokeMethod<String>('pick');

  @override
  Future<void> forget() => _channel.invokeMethod<void>('forget');

  @override
  Future<bool> copyOut(String path, String target) async =>
      await _channel.invokeMethod<bool>(
          'copyOut', {'path': path, 'file': target}) ??
      false;

  @override
  Future<void> copyIn(String source, String path) => _channel
      .invokeMethod<void>('copyIn', {'path': path, 'file': source});

  @override
  Future<void> delete(String path) =>
      _channel.invokeMethod<void>('delete', {'path': path});
}
