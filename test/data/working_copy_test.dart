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
    expect(await sharedFile().readAsBytes(), await workingFile().readAsBytes());
  });

  test('importShared: формально новый номер не затирает другую ветку',
      () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);

    await repo.createTask(title: 'X');
    await sync.exportShared();
    final savedCopy = File('${shared.path}/saved.sqlite');
    await sharedFile().copy(savedCopy.path);

    await repo.createTask(title: 'Y');
    await sync.exportShared(); // общий файл: X + Y, ревизия 2

    // У старой ветки искусственно подняли номер, но хеши показывают, что
    // текущая X+Y от неё не произошла. Только номер не даёт права потерять Y.
    setRevision(savedCopy, 99);
    await savedCopy.copy(sharedFile().path);
    await savedCopy.delete();
    final outcome = await sync.importShared();

    expect(outcome, ImportOutcome.conflict);
    final titles =
        (await container.read(tasksRepositoryProvider).watchActive().first)
            .map((t) => t.title);
    expect(titles, containsAll(['X', 'Y']),
        reason: 'конфликт сохранён отдельно, рабочая копия не потеряла Y');
  });

  test('no-op экспорт не меняет содержимое, ревизию и mtime', () async {
    final sync = container.read(dbSyncServiceProvider);
    await container.read(tasksRepositoryProvider).createTask(title: 'X');
    await sync.exportShared();
    final fixedMtime = DateTime(2024, 1, 2, 3, 4, 5);
    await sharedFile().setLastModified(fixedMtime);
    final before = await sharedFile().readAsBytes();
    final revision = revisionOf(sharedFile());

    await sync.exportShared();

    expect(await sharedFile().readAsBytes(), before);
    expect(revisionOf(sharedFile()), revision);
    expect(sharedFile().lastModifiedSync(), fixedMtime);
  });

  test('параллельные экспорты сериализуются в одно поколение', () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);
    await repo.createTask(title: 'X');
    await sync.exportShared();
    await repo.createTask(title: 'Y');

    await Future.wait(List.generate(6, (_) => sync.exportShared()));

    expect(revisionOf(sharedFile()), 2);
    expect(await sync.importShared(), ImportOutcome.sameFile);
  });

  test('ошибка замены общего файла пробрасывается и сохраняется', () async {
    final sync = container.read(dbSyncServiceProvider);
    await container.read(tasksRepositoryProvider).createTask(title: 'X');
    await Directory(sharedFile().path).create();

    await expectLater(sync.exportShared(), throwsA(isA<FileSystemException>()));

    expect(sync.lastSyncError, isNotNull);
    expect(
      shared
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.tmp')),
      isEmpty,
      reason: 'неудачный временный файл не остаётся в Syncthing',
    );
  });

  test('backup создаётся только в приватном каталоге', () async {
    final sync = container.read(dbSyncServiceProvider);
    await container.read(tasksRepositoryProvider).createTask(title: 'X');

    final backup = await sync.backupNow();

    expect(backup.existsSync(), isTrue);
    expect(backup.parent.parent.path, docs.path);
    expect(backup.parent.path, (await sync.backupDirectory()).path);
    expect(
      shared.listSync().whereType<File>().where((file) =>
          file.path.contains('backup') || file.path.contains('manual')),
      isEmpty,
    );
  });

  test('.stignore сохраняет пользовательские правила без дублей', () async {
    final ignore = File('${shared.path}/.stignore');
    await ignore.writeAsString('// моё правило\n*.user.tmp\n');
    final sync = container.read(dbSyncServiceProvider);

    await sync.start();
    final once = await ignore.readAsString();
    await sync.start();
    final twice = await ignore.readAsString();

    expect(once, contains('// моё правило\n*.user.tmp'));
    expect(once, contains('taskflow.backup-*'));
    expect(once, contains('*.sqlite-wal'));
    expect(twice, once);
    expect('// TASKFLOW BEGIN'.allMatches(twice), hasLength(1));
  });
}
