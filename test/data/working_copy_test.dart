import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/sync/db_sync.dart';
import 'package:taskflow/data/tasks_repository.dart';

import 'db_test_utils.dart';

/// FR-10.1: раздельный режим — приложение работает с приватной рабочей
/// копией, общий файл занят только на время экспорта/импорта.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docs;
  late ProviderContainer container;

  File sharedFile() => File('${shared.path}/taskflow.sqlite');
  File workingFile() => File('${docs.path}/taskflow.work.sqlite');

  setUp(() async {
    shared = await Directory.systemTemp.createTemp('taskflow_shared_');
    docs = await Directory.systemTemp.createTemp('taskflow_docs_');
    SharedPreferences.setMockInitialValues({'db_dir': shared.path});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docs),
    ]);
  });

  tearDown(() async {
    container.dispose();
    for (var i = 0; i < 10; i++) {
      try {
        if (shared.existsSync()) await shared.delete(recursive: true);
        if (docs.existsSync()) await docs.delete(recursive: true);
        break;
      } on PathAccessException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  test('записи идут в рабочую копию; exportShared переносит в общий файл',
      () async {
    final repo = container.read(tasksRepositoryProvider);
    await repo.createTask(title: 'X');
    // Данные — в рабочей копии, общий файл ещё не создан.
    expect(workingFile().existsSync(), isTrue);

    await container.read(dbSyncServiceProvider).exportShared();

    expect(sharedFile().existsSync(), isTrue,
        reason: 'общий файл создан экспортом');
    // После checkpoint + копии файлы побайтово совпадают.
    expect(await sharedFile().readAsBytes(),
        await workingFile().readAsBytes());
  });

  test('importShared: внешняя версия с более новым поколением заменяет '
      'рабочую копию', () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);

    await repo.createTask(title: 'X');
    await sync.exportShared();
    // «Другая машина»: версия общего файла только с X, но её поколение
    // НОВЕЕ нашего (см. revision_sync_test для устаревшего случая).
    final savedCopy = File('${shared.path}/saved.sqlite');
    await sharedFile().copy(savedCopy.path);

    await repo.createTask(title: 'Y');
    await sync.exportShared(); // общий файл: X + Y, ревизия 2

    // Внешняя замена: Syncthing притащил версию только с X, но её
    // поколение (99) новее нашего — ревизия решает, не mtime.
    setRevision(savedCopy, 99);
    await savedCopy.copy(sharedFile().path);
    await savedCopy.delete();
    await sync.importShared();

    // importShared пересоздаёт БД — читаем свежий репозиторий.
    final titles = (await container
            .read(tasksRepositoryProvider)
            .watchActive()
            .first)
        .map((t) => t.title);
    expect(titles, ['X'], reason: 'рабочая копия заменена внешней версией');
  });
}
