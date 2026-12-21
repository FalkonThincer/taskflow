import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/sync/db_sync.dart';
import 'package:taskflow/data/tasks_repository.dart';

import 'db_test_utils.dart';

/// FR-10.1/FR-10.2: сквозной прогон «два устройства, одна общая папка».
/// Каждое «устройство» — отдельный ProviderContainer со своей приватной
/// рабочей копией; общая папка одна, роль Syncthing играют файловый
/// watcher и явные вызовы импорта/экспорта.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docsA;
  late Directory docsB;
  late ProviderContainer devA;
  late ProviderContainer devB;

  File sharedFile() => File(p.join(shared.path, 'taskflow.sqlite'));

  setUp(() async {
    shared = await Directory.systemTemp.createTemp('taskflow_shared_');
    docsA = await Directory.systemTemp.createTemp('taskflow_docsA_');
    docsB = await Directory.systemTemp.createTemp('taskflow_docsB_');
    SharedPreferences.setMockInitialValues({
      'db_dir': shared.path,
      'device_id': 'test-device',
    });
    final prefs = await SharedPreferences.getInstance();
    devA = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docsA),
    ]);
    devB = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docsB),
    ]);
  });

  tearDown(() async {
    devA.dispose();
    devB.dispose();
    for (var i = 0; i < 10; i++) {
      try {
        if (shared.existsSync()) await shared.delete(recursive: true);
        if (docsA.existsSync()) await docsA.delete(recursive: true);
        if (docsB.existsSync()) await docsB.delete(recursive: true);
        break;
      } on PathAccessException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  Future<List<String>> titles(ProviderContainer dev) async =>
      (await dev.read(tasksRepositoryProvider).watchActive().first)
          .map((t) => t.title)
          .toList();

  /// Ждём, пока устройство не увидит [expected] (watcher + debounce).
  /// StateError («No element») — переходное окно импорта: старый
  /// репозиторий закрыт, новый ещё не отдан; следующая итерация получит
  /// актуальный (UI перестраивается тем же путём).
  Future<List<String>> waitForTitles(
      ProviderContainer dev, List<String> expected,
      {int seconds = 25}) async {
    var t = <String>[];
    final e = [...expected]..sort();
    for (var i = 0; i < seconds; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      try {
        t = await titles(dev);
        t.sort();
      } catch (error) {
        if (isDatabaseReplacementError(error)) continue;
        rethrow;
      }
      if (t.join(',') == e.join(',')) break;
    }
    return t;
  }

  test('A пишет → B подхватывает на лету через watcher (без перезапуска)',
      () async {
    final syncA = devA.read(dbSyncServiceProvider);
    final syncB = devB.read(dbSyncServiceProvider);
    final repoA = devA.read(tasksRepositoryProvider);

    await syncB.start(); // watcher устройства B

    await repoA.createTask(title: 'A1');
    await syncA.exportShared();
    expect(revisionOf(sharedFile()), 1);

    // Стартовый импорт B (устройство «включилось»).
    expect(await syncB.importShared(), ImportOutcome.imported);
    expect(await titles(devB), ['A1']);

    // A дописала вторую задачу — B узнаёт сам, по событию файла.
    await repoA.createTask(title: 'A2');
    await syncA.exportShared();
    expect(revisionOf(sharedFile()), 2);

    final seen = await waitForTitles(devB, ['A1', 'A2']);
    expect(seen, ['A1', 'A2'],
        reason: 'B подхватил новое поколение на лету, без перезапуска');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('одновременная запись создаёт конфликт, выбор пользователя сходится',
      () async {
    final syncA = devA.read(dbSyncServiceProvider);
    final syncB = devB.read(dbSyncServiceProvider);
    TasksRepository repo(ProviderContainer dev) =>
        dev.read(tasksRepositoryProvider);

    await repo(devA).createTask(title: 'A1');
    await syncA.exportShared();
    expect(await syncB.importShared(), ImportOutcome.imported);

    // Обе стороны независимо изменили общего предка. B выгрузилась первой;
    // A не имеет права молча перезаписать её равной по номеру ревизией.
    await repo(devB).createTask(title: 'B1');
    await syncB.exportShared();
    await repo(devA).createTask(title: 'A2');
    await syncA.exportShared();
    expect(await titles(devA), containsAll(['A1', 'A2']));
    expect(revisionOf(sharedFile()), 2);
    expect(await syncB.importShared(), ImportOutcome.sameFile);

    File? gotConflict;
    ConflictDiff? gotDiff;
    syncA.onConflictFile = (f, d) async {
      gotConflict = f;
      gotDiff = d;
    };
    await syncA.scanConflictFiles();
    expect(gotConflict, isNotNull);
    expect(gotDiff!.onlyInConflict.join(), contains('B1'));
    expect(gotDiff!.onlyInCurrent.join(), contains('A2'));

    await syncA.restoreFromBackup(gotConflict!);
    await syncA.markConflictHandled(gotConflict!);
    await syncA.purgeConflictFiles();
    expect(gotConflict!.existsSync(), isFalse);

    final titlesA = await titles(devA);
    expect(titlesA, containsAll(['A1', 'B1']));
    expect(revisionOf(sharedFile()), 3);

    // Признак явного разрешения позволяет B принять выбранную версию,
    // хотя её собственная ветка тоже отличалась от общего предка.
    // Содержимое выбранной ветки на B уже есть, поэтому файл не заменяется;
    // достаточно принять новые служебные метаданные разрешения.
    expect(await syncB.importShared(), ImportOutcome.sameFile);
    final titlesB = await titles(devB);
    expect(titlesB, containsAll(['A1', 'B1']));
    expect(titlesB, isNot(contains('A2')));
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('повторный экспорт без изменений не создаёт новое поколение', () async {
    final syncA = devA.read(dbSyncServiceProvider);
    await devA.read(tasksRepositoryProvider).createTask(title: 'A1');
    await syncA.exportShared();
    expect(revisionOf(sharedFile()), 1);

    await syncA.exportShared();

    expect(revisionOf(sharedFile()), 1,
        reason: 'служебный экспорт не должен делать старое содержимое новее');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('устаревшее устройство не воскрешает удаление при равной ревизии',
      () async {
    final syncA = devA.read(dbSyncServiceProvider);
    final syncB = devB.read(dbSyncServiceProvider);
    final repoA = devA.read(tasksRepositoryProvider);
    await repoA.createTask(title: 'Оставить');
    await repoA.createTask(title: 'Удалить');
    await syncA.exportShared();
    expect(await syncB.importShared(), ImportOutcome.imported);

    await repoA.deleteTask(
        (await devA.read(tasksRepositoryProvider).watchActive().first)
            .firstWhere((task) => task.title == 'Удалить')
            .id);
    await syncA.exportShared();
    expect(revisionOf(sharedFile()), 2);

    // B пропустил пакет A, но его служебные экспорты уже подняли локальную
    // ревизию до того же номера. Содержимое B при этом осталось старым.
    await devB.read(dbProvider).customStatement(
        "UPDATE settings SET value = '2' WHERE key = 'db_revision'");
    await syncB.exportShared();

    // На B конфликт ещё предстоит разрешить, но общая версия с удалением
    // осталась нетронутой и A ничего не воскресила обратно.
    expect(await titles(devB), contains('Удалить'));
    expect(revisionOf(sharedFile()), 2);
    expect(await syncA.importShared(), isNot(ImportOutcome.imported));
    expect(await titles(devA), ['Оставить']);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('tombstone удаляет задачу из формально более новой legacy-ветки',
      () async {
    final syncA = devA.read(dbSyncServiceProvider);
    final syncB = devB.read(dbSyncServiceProvider);
    final repoA = devA.read(tasksRepositoryProvider);
    await repoA.createTask(title: 'Оставить');
    await repoA.createTask(title: 'Удалить');
    await syncA.exportShared();
    expect(await syncB.importShared(), ImportOutcome.imported);

    await repoA.deleteTask(
        (await devA.read(tasksRepositoryProvider).watchActive().first)
            .firstWhere((task) => task.title == 'Удалить')
            .id);
    await syncA.exportShared();

    // Имитация старого приложения на B: номер искусственно выше, контентных
    // метаданных ещё нет, а удалённая строка осталась в файле.
    final dbB = devB.read(dbProvider);
    await dbB.customStatement(
        "UPDATE settings SET value = '3' WHERE key = 'db_revision'");
    await dbB.customStatement(
        "DELETE FROM settings WHERE key IN ('db_content_hash', 'db_base_hash', 'db_resolution')");
    await dbB.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    await (await syncB.workingFile()).copy(sharedFile().path);

    expect(await syncA.importShared(), ImportOutcome.imported);
    expect(await titles(devA), ['Оставить']);
    await syncA.exportShared();
    expect(revisionOf(sharedFile()), 4);

    expect(await syncB.importShared(), ImportOutcome.imported);
    expect(await titles(devB), ['Оставить']);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('устаревшая на несколько экспортов копия не считается конфликтом',
      () async {
    final syncA = devA.read(dbSyncServiceProvider);
    final syncB = devB.read(dbSyncServiceProvider);
    final repoA = devA.read(tasksRepositoryProvider);

    await repoA.createTask(title: 'A1');
    await syncA.exportShared();
    expect(await syncB.importShared(), ImportOutcome.imported);
    final stale = File(p.join(docsA.path, 'stale.sqlite'));
    await sharedFile().copy(stale.path);

    // B не писала в БД, а A успела создать два новых поколения. Возврат
    // файла rev1 — отставание на два шага, а не параллельная правка на B.
    await repoA.createTask(title: 'A2');
    await syncA.exportShared();
    await repoA.createTask(title: 'A3');
    await syncA.exportShared();
    expect(revisionOf(sharedFile()), 3);

    await stale.copy(sharedFile().path);
    expect(await syncA.importShared(), ImportOutcome.outdated);
    expect(await titles(devA), containsAll(['A1', 'A2', 'A3']));

    await syncA.exportShared();
    expect(revisionOf(sharedFile()), 3);
    expect(await syncB.importShared(), ImportOutcome.imported);
    expect(await titles(devB), containsAll(['A1', 'A2', 'A3']));
  }, timeout: const Timeout(Duration(seconds: 60)));
}
