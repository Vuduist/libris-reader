import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'cubits/catalog_cubit.dart';
import 'cubits/library_cubit.dart';
import 'cubits/settings_cubit.dart';
import 'services/dictionary_service.dart';
import 'services/library_storage.dart';
import 'services/livelib_service.dart';
import 'services/local_catalog.dart';
import 'services/opds_service.dart';
import 'services/shared_folder.dart';
import 'services/shared_library_sync.dart';
import 'services/translate_service.dart';

Future<Directory> _catalogDir() async =>
    Directory('${(await getApplicationSupportDirectory()).path}/catalog');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  final storage = LibraryStorage();
  await storage.init();

  final settingsCubit = SettingsCubit(prefs);
  final catalog = LocalCatalog(_catalogDir);
  await catalog.init();
  final opds = OpdsService(
      baseUrl: () => settingsCubit.state.opdsBaseUrl, catalog: catalog);

  final sync = SharedLibrarySync(storage, AndroidSharedFolder())..start();

  runApp(
    MultiRepositoryProvider(
      providers: [
        RepositoryProvider.value(value: opds),
        RepositoryProvider.value(value: storage),
        RepositoryProvider.value(value: sync),
        RepositoryProvider(create: (_) => LiveLibService()),
        RepositoryProvider(create: (_) => DictionaryService()),
        RepositoryProvider(create: (_) => TranslateService()),
      ],
      child: MultiBlocProvider(
        providers: [
          BlocProvider.value(value: settingsCubit),
          BlocProvider(create: (_) => LibraryCubit(storage)..reload()),
          BlocProvider(create: (_) => CatalogCubit(catalog)),
        ],
        child: const LibrisApp(),
      ),
    ),
  );
}
