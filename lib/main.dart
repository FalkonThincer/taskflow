import 'dart:io' show Directory, File, Platform;

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:windows_single_instance/windows_single_instance.dart';

import 'app/app.dart';
import 'app/router.dart';
import 'app/tray.dart';
import 'data/api/api_server.dart';
import 'data/db/database.dart';
import 'data/notifications/notification_service.dart';
import 'data/sync/db_sync.dart';
import 'data/tasks_repository.dart';
import 'features/common/conflict_file_dialog.dart';
import 'features/task_edit/task_edit_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Один экземпляр (Windows): повторный запуск exe/ярлыка не открывает
  // вторую копию (она бы заблокировала БД и удвоила уведомления), а
  // разворачивает окно уже работающего приложения из трея. Второй
  // процесс завершается внутри ensureSingleInstance до открытия БД.
  if (Platform.isWindows) {
    await WindowsSingleInstance.ensureSingleInstance(
      const [],
      'taskflow_single_instance',
      onSecondWindow: (_) => TrayController.instance.showWindow(),
    );
  }

  await initializeDateFormatting('ru_RU');

  // Пересоздание БД при смене папки/восстановлении/подхвате синхронизации
  // намеренное: старый инстанс закрывается асинхронно, новый открывается
  // сразу — drift считает это «несколькими базами» и предупреждает.
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  final prefs = await SharedPreferences.getInstance();
  // FR-10.2: стабильный идентификатор устройства — записывается в
  // settings.db_writer при каждом экспорте (метка писателя поколения,
  // помогает разбирать конфликты синхронизации).
  if ((prefs.getString('device_id') ?? '').isEmpty) {
    await prefs.setString('device_id', const Uuid().v4());
  }
  final docsDir = await getApplicationDocumentsDirectory();
  final container = ProviderContainer(overrides: [
    sharedPrefsProvider.overrideWithValue(prefs),
    docsDirProvider.overrideWithValue(docsDir),
  ]);
  await container.read(notificationServiceProvider).init();

  // Самолечение (FR-10): если заданная пользователем общая папка недоступна
  // (например, Android scoped storage), сбрасываем db_dir на папку по
  // умолчанию, перенеся данные из рабочей копии. БД при этом ещё не
  // открыта — работаем только с файлами.
  final customDir = prefs.getString('db_dir');
  if (customDir != null && customDir.trim().isNotEmpty) {
    try {
      final dir = Directory(customDir.trim());
      if (!dir.existsSync()) throw StateError('папка не существует');
      final probe = File(p.join(dir.path, '.taskflow_write_test'));
      await probe.writeAsString('ok');
      await probe.delete();
    } catch (e) {
      debugPrint('[db] общая папка недоступна ($e) — '
          'сбрасываю на папку по умолчанию');
      final work = File(p.join(docsDir.path, kWorkingFileName));
      final def = File(p.join(docsDir.path, 'taskflow.sqlite'));
      if (work.existsSync() && work.path != def.path) {
        await work.copy(def.path);
      }
      await prefs.remove('db_dir');
    }
  }

  // FR-10/FR-10.1: ротация бэкапов общего файла и стартовое рукопожатие
  // (импорт общего файла в рабочую копию) ДО открытия БД.
  final sync = container.read(dbSyncServiceProvider);
  await sync.rotateBackups();
  await sync.startupHandshake();

  final db = container.read(dbProvider);
  await db.customSelect('SELECT 1').get();
  final db2 = container.read(dbProvider);

  // FR-10: WAL-режим до любых записей.
  await db2.customStatement('PRAGMA journal_mode=WAL');

  // Автоочистка архива при старте (FR-9): 0/отсутствует = выключена.
  final settingsRows = await db2.select(db2.settings).get();
  final settings = {for (final r in settingsRows) r.key: r.value};
  final days = int.tryParse(settings['archive_autoclean_days'] ?? '') ?? 0;
  if (days > 0) {
    await container.read(tasksRepositoryProvider).purgeArchived(days);
  }

  // FR-8.4: на десктопе закрытие окна сворачивает приложение в трей,
  // чтобы встроенный планировщик продолжал показывать напоминания.
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    final tray = TrayController.instance;
    await tray.init(enabled: settings['tray_on_close'] != '0');
    // Репозиторий читаем из контейнера на каждый вызов, а не захватываем
    // раз и навсегда: при подхвате внешней синхронизации БД пересоздаётся,
    // и захваченный инстанс указывал бы на закрытое соединение — меню
    // трея переставало бы открываться.
    tray.isDebugMode = () async =>
        (await container.read(settingsRepositoryProvider).get('debug_mode')) ==
        '1';
    tray.setDebugMode = (v) =>
        container.read(settingsRepositoryProvider).set('debug_mode', v ? '1' : '0');
    tray.onQuickAdd = () async {
      final ctx = appRouter.routerDelegate.navigatorKey.currentContext;
      if (ctx != null) await showTaskEditDialog(ctx);
    };
  }

  // FR-10.2: конфликтная копия синхронизатора → диалог выбора версии.
  // Если контекста навигатора ещё нет (ранний старт), файл остаётся
  // необработанным — скан повторяется из app.dart после первого кадра.
  sync.onConflictFile = (f, diff) async {
    final ctx = appRouter.routerDelegate.navigatorKey.currentContext;
    if (ctx == null) return;
    await showConflictFileDialog(ctx, sync, f, diff);
  };

  // FR-10: watcher внешней замены файла (Syncthing и т.п.).
  await sync.start();

  // FR-11: локальный API (loopback + токен), если включён в настройках.
  await container.read(apiServerProvider).applyConfig();

  runApp(UncontrolledProviderScope(
    container: container,
    child: const TaskflowApp(),
  ));
}
