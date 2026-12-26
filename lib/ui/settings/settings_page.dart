import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:intl/intl.dart';

import '../../cubits/catalog_cubit.dart';
import '../../cubits/settings_cubit.dart';
import '../../services/shared_library_sync.dart';
import '../update/update_dialog.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _urlController;
  final _versionFuture = appVersion();

  @override
  void initState() {
    super.initState();
    _urlController = TextEditingController(
        text: context.read<SettingsCubit>().state.opdsBaseUrl);
  }

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<SettingsCubit, SettingsState>(
      builder: (context, state) {
        return Scaffold(
          appBar: AppBar(title: const Text('Настройки')),
          body: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              _section(
                context,
                'Оформление',
                RadioGroup<AppThemeMode>(
                  groupValue: state.themeMode,
                  onChanged: (v) {
                    if (v != null) {
                      context.read<SettingsCubit>().setThemeMode(v);
                    }
                  },
                  child: Column(children: const [
                    RadioListTile(
                        value: AppThemeMode.system, title: Text('Системная')),
                    RadioListTile(
                        value: AppThemeMode.light, title: Text('Светлая')),
                    RadioListTile(
                        value: AppThemeMode.dark, title: Text('Темная')),
                    RadioListTile(
                        value: AppThemeMode.sepia,
                        title: Text('Сепия (Охра)')),
                  ]),
                ),
              ),
              _section(
                context,
                'Режим чтения',
                RadioGroup<ReadingMode>(
                  groupValue: state.readingMode,
                  onChanged: (v) {
                    if (v != null) {
                      context.read<SettingsCubit>().setReadingMode(v);
                    }
                  },
                  child: Column(children: const [
                    RadioListTile(
                        value: ReadingMode.paged,
                        title: Text('По страницам (горизонтально)')),
                    RadioListTile(
                        value: ReadingMode.scroll,
                        title: Text('Скролл (вертикально)')),
                  ]),
                ),
              ),
              _section(
                context,
                'Каталог',
                Column(children: [
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: TextField(
                      controller: _urlController,
                      decoration: const InputDecoration(
                          labelText: 'Адрес каталога OPDS',
                          hintText: 'https://m.flibusta.is'),
                      onSubmitted: (v) =>
                          context.read<SettingsCubit>().setOpdsBaseUrl(v),
                    ),
                  ),
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                    child: Row(children: [
                      FilledButton.tonal(
                        onPressed: () => context
                            .read<SettingsCubit>()
                            .setOpdsBaseUrl(_urlController.text),
                        child: const Text('Сохранить'),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: () {
                          context.read<SettingsCubit>().resetOpdsBaseUrl();
                          _urlController.text = SettingsCubit.defaultBaseUrl;
                        },
                        child: const Text('Сбросить'),
                      ),
                    ]),
                  ),
                ]),
              ),
              _section(context, 'Быстрый поиск', const _LocalCatalogTile()),
              _section(context, 'Общая библиотека', const _SharedLibraryTile()),
              _section(
                context,
                'О приложении',
                Column(children: [
                  FutureBuilder<String>(
                    future: _versionFuture,
                    builder: (context, snap) => ListTile(
                      leading: const Icon(Icons.menu_book_outlined),
                      title: const Text('Libris Reader Beta'),
                      subtitle: Text(snap.hasData ? 'Версия ${snap.data}' : ''),
                    ),
                  ),
                  ListTile(
                    leading: const Icon(Icons.system_update_alt),
                    title: const Text('Проверить обновления'),
                    onTap: () => checkForUpdatesManual(context),
                  ),
                ]),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _section(BuildContext context, String title, Widget child) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text(title,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: Theme.of(context).colorScheme.primary)),
        ),
        Card(child: child),
      ],
    );
  }
}

/// Поиск по списку книг на устройстве: включить, обновить, удалить.
class _LocalCatalogTile extends StatelessWidget {
  const _LocalCatalogTile();

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<CatalogCubit, CatalogState>(builder: (context, state) {
      final cubit = context.read<CatalogCubit>();
      final updatedAt = state.updatedAt;
      final progress = state.progress;
      final String status;
      if (state.downloading) {
        status = progress == null
            ? 'Распаковка…'
            : 'Скачивание… ${(progress * 100).toStringAsFixed(0)}%';
      } else if (updatedAt != null) {
        status = 'Список книг от ${DateFormat('dd.MM.yyyy').format(updatedAt)}';
      } else {
        status = 'Скачает список книг Флибусты (около 30 МБ, '
            'на устройстве займёт 120 МБ)';
      }
      return Column(children: [
        SwitchListTile(
          value: state.downloading || updatedAt != null,
          onChanged: (on) => on ? cubit.download() : cubit.remove(),
          title: const Text('Искать без сервера'),
          subtitle: Text(status),
        ),
        if (state.downloading) LinearProgressIndicator(value: progress),
        if (state.error != null)
          ListTile(
            leading: const Icon(Icons.error_outline),
            title: Text(state.error!),
          ),
        if (updatedAt != null && !state.downloading)
          ListTile(
            leading: const Icon(Icons.refresh),
            title: const Text('Обновить список'),
            onTap: cubit.download,
          ),
      ]);
    });
  }
}

/// Общая библиотека с виджетом Omalauncher: выбрать папку, отключить.
class _SharedLibraryTile extends StatelessWidget {
  const _SharedLibraryTile();

  @override
  Widget build(BuildContext context) {
    final sync = context.read<SharedLibrarySync>();
    return ValueListenableBuilder(
      valueListenable: sync.status,
      builder: (context, status, _) => Column(children: [
        SwitchListTile(
          value: status.folder != null,
          onChanged: (on) => on ? sync.connect() : sync.disconnect(),
          title: const Text('Виджет Omalauncher'),
          subtitle: Text(status.folder == null
              ? 'Общие книги и место чтения. Выберите папку Documents/Libris'
              : 'Папка ${status.folder}'),
        ),
        if (status.busy) const LinearProgressIndicator(),
        if (status.error != null)
          ListTile(
            leading: const Icon(Icons.error_outline),
            title: Text(status.error!),
          ),
        if (status.folder != null && !status.busy)
          ListTile(
            leading: const Icon(Icons.sync),
            title: const Text('Синхронизировать сейчас'),
            onTap: sync.sync,
          ),
      ]),
    );
  }
}
