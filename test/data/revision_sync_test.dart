import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/sync/db_sync.dart';
import 'package:taskflow/data/tasks_repository.dart';

import 'db_test_utils.dart';

/// FR-10.1/FR-10.2: монотонная ревизия БД решает направление синхронизации
/// (mtime синхронизатора неаккуратен — «новейший по дате» файл может быть
/// устаревшим по данным), конфликтные копии подхватываются отдельно.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docs;
  late ProviderContainer container;

  File sharedFile() => File(p.join(shared.path, 'taskflow.sqlite'));

  setUp(() async {
    shared = await Directory.systemTemp.createTemp('taskflow_shared_');
    docs = await Directory.systemTemp.createTemp('taskflow_docs_');
    SharedPreferences.setMockInitialValues({
      'db_dir': shared.path,
      'device_id': 'test-device',
    });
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

  test('экспорт инкрементирует ревизию и пишет метку устройства', () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);

    await repo.createTask(title: 'X');
    await sync.exportShared();
    expect(revisionOf(sharedFile()), 1);
    expect(writerOf(sharedFile()), 'test-device');

    await repo.createTask(title: 'Y');
    await sync.exportShared();
    expect(revisionOf(sharedFile()), 2);
  });

  test('устаревшая по поколению версия отклоняется и затирается актуальной',
      () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);

    await repo.createTask(title: 'X');
    await sync.exportShared(); // rev 1, общий файл: X
    final stale = File(p.join(shared.path, 'stale.sqlite'));
    await sharedFile().copy(stale.path);

    await repo.createTask(title: 'Y');
    await sync.exportShared(); // rev 2, общий файл: X+Y

    // Syncthing притащил устаревшую версию (rev 1) со свежим mtime —
    // классическая гонка, ради которой введены ревизии.
    await stale.copy(sharedFile().path);
    await stale.delete();

    final outcome = await sync.importShared();
    expect(outcome, ImportOutcome.outdated);

    // Рабочая копия не тронута: X+Y на месте.
    final titles =
        (await container.read(tasksRepositoryProvider).watchActive().first)
            .map((t) => t.title);
    expect(titles, containsAll(['X', 'Y']));

    // Следующий экспорт затирает общий файл актуальным содержимым. Номер
    // остаётся rev 2: восстановление уже выгруженных данных — не новая правка.
    await sync.exportShared();
    expect(revisionOf(sharedFile()), 2);
    // Теперь общий файл совпадает с нашим — импортировать нечего.
    expect(await sync.importShared(), ImportOutcome.sameFile);
  });

  test('importShared(force: true) принимает версию независимо от ревизии',
      () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);

    await repo.createTask(title: 'X');
    await sync.exportShared(); // rev 1
    final older = File(p.join(shared.path, 'older.sqlite'));
    await sharedFile().copy(older.path);

    await repo.createTask(title: 'Y');
    await sync.exportShared(); // rev 2

    // Пользователь явно выбрал восстановление из старой копии.
    await older.copy(sharedFile().path);
    await older.delete();
    final outcome = await sync.importShared(force: true);
    expect(outcome, ImportOutcome.imported);

    final titles =
        (await container.read(tasksRepositoryProvider).watchActive().first)
            .map((t) => t.title);
    expect(titles, ['X']);
  });

  test('файл без ревизии (до её введения) принимается всегда', () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);

    await repo.createTask(title: 'X');
    await sync.exportShared(); // rev 1
    final legacy = File(p.join(shared.path, 'legacy.sqlite'));
    await sharedFile().copy(legacy.path);
    // Откатываем «до ревизий»: удаляем ключ и чистим WAL.
    setRevision(legacy, 0);
    // setRevision пишет '0', а договор — 0 = файл до ревизий.

    await repo.createTask(title: 'Y');
    await sync.exportShared(); // rev 2

    await legacy.copy(sharedFile().path);
    await legacy.delete();
    final outcome = await sync.importShared();
    expect(outcome, ImportOutcome.imported,
        reason: 'ревизия 0 — обратная совместимость, файл принимается');
  });

  /// Конфликтная копия «другого устройства»: общий файл + лишняя задача
  /// (создаётся отдельным соединением — как сделал бы соседний клиент).
  Future<File> makeConflictCopy(String stamp, String extraTitle) async {
    final f = File(
        p.join(shared.path, 'taskflow.sync-conflict-$stamp-DEVICEID.sqlite'));
    await sharedFile().copy(f.path);
    final db = AppDatabase(f.path);
    final repo = TasksRepository(db, LocalWriteBus());
    await repo.createTask(title: extraTitle);
    await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    await db.close();
    for (final suffix in ['-wal', '-shm']) {
      final tail = File('${f.path}$suffix');
      if (tail.existsSync()) await tail.delete();
    }
    return f;
  }

  test('конфликт с отличием: колбэк с diff, после разрешения копии чистятся',
      () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);
    await repo.createTask(title: 'X');
    await sync.exportShared();

    final conflict = await makeConflictCopy('20261122-120000', 'Чужая');

    final seen = <String>[];
    ConflictDiff? gotDiff;
    sync.onConflictFile = (f, d) async {
      seen.add(p.basename(f.path));
      gotDiff = d;
    };

    await sync.scanConflictFiles();
    expect(seen, [p.basename(conflict.path)]);
    expect(gotDiff!.onlyInConflict.join(), contains('Чужая'));
    expect(gotDiff!.onlyInCurrent, isEmpty,
        reason: 'конфликтная версия — надмножество текущей');

    // Выбор пользователя зафиксирован, копии вычищены — повторно не
    // спрашиваем, файл не копится.
    await sync.markConflictHandled(conflict);
    await sync.purgeConflictFiles();
    expect(conflict.existsSync(), isFalse);
    await sync.scanConflictFiles();
    expect(seen, hasLength(1));
  });

  test('конфликтная копия без отличий удаляется молча (без диалога)', () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);
    await repo.createTask(title: 'X');
    await sync.exportShared();

    // Точная копия общего файла — брать нечего.
    final conflict = File(p.join(
        shared.path, 'taskflow.sync-conflict-20261122-120000-DEVICEID.sqlite'));
    await sharedFile().copy(conflict.path);

    var called = 0;
    sync.onConflictFile = (f, d) async => called++;
    await sync.scanConflictFiles();
    expect(called, 0, reason: 'diff пуст — диалог не нужен');
    expect(conflict.existsSync(), isFalse, reason: 'копия вычищена');
  });

  test('все разные ветки сохраняются и показываются по очереди', () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);
    await repo.createTask(title: 'X');
    await sync.exportShared();

    final older = await makeConflictCopy('20261122-120000', 'Старая');
    final newer = await makeConflictCopy('20261123-090000', 'Новая');
    older.setLastModifiedSync(DateTime(2026, 11, 22, 12));
    newer.setLastModifiedSync(DateTime(2026, 11, 23, 9));

    final seen = <String>[];
    sync.onConflictFile = (f, d) async => seen.add(p.basename(f.path));
    await sync.scanConflictFiles();

    expect(seen, [p.basename(older.path)]);
    expect(older.existsSync(), isTrue);
    expect(newer.existsSync(), isTrue,
        reason: 'непросмотренная новая ветка не удаляется');

    await sync.markConflictHandled(older);
    await sync.purgeConflictFiles();
    await sync.scanConflictFiles();
    expect(seen, [p.basename(older.path), p.basename(newer.path)]);
    expect(newer.existsSync(), isTrue);
  });

  test('битая конфликтная копия сохраняется без колбэка', () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);
    await repo.createTask(title: 'X');
    await sync.exportShared();

    final broken = File(p.join(
        shared.path, 'taskflow.sync-conflict-20261122-130000-DEVICEID.sqlite'));
    await broken.writeAsBytes([1, 2, 3, 4]); // не SQLite

    var called = 0;
    sync.onConflictFile = (f, d) async => called++;
    await sync.scanConflictFiles();
    expect(called, 0, reason: 'битый файл пользователю не показываем');
    expect(broken.existsSync(), isTrue,
        reason: 'приложение не удаляет файл, который не смогло проверить');

    // Повторный скан — тоже тишина.
    await sync.scanConflictFiles();
    expect(called, 0);
  });

  test('diff видит дедлайн, проекты, теги, связи и настройки', () async {
    final sync = container.read(dbSyncServiceProvider);
    final repo = container.read(tasksRepositoryProvider);
    await repo.createTask(title: 'X');
    final task = (await repo.watchActive().first).single;
    await sync.exportShared();
    final conflict = File(p.join(
        shared.path, 'taskflow.sync-conflict-20261124-100000-DEVICEID.sqlite'));
    await sharedFile().copy(conflict.path);
    final other = AppDatabase(conflict.path);
    await other.customStatement(
        'UPDATE tasks SET deadline = 1767225600000 WHERE id = ?', [task.id]);
    await other.customStatement(
        "INSERT INTO projects (id, name, created_at) VALUES ('p1', 'Проект', 1)");
    await other.customStatement(
        "INSERT INTO tags (id, name, created_at) VALUES ('t1', 'Тег', 1)");
    await other.customStatement(
        'INSERT INTO task_tags (task_id, tag_id) VALUES (?, ?)',
        [task.id, 't1']);
    await other.customStatement(
        "INSERT INTO settings (key, value) VALUES ('user_setting', 'new')");
    await other.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    await other.close();

    final diff = await sync.diffConflictFile(conflict);

    expect(diff.changed.join('\n'), contains('дедлайн'));
    expect(diff.otherChanges.join('\n'), contains('Проект'));
    expect(diff.otherChanges.join('\n'), contains('Тег'));
    expect(diff.otherChanges.join('\n'), contains('Связь задача–тег'));
    expect(diff.otherChanges.join('\n'), contains('Настройка'));
  });
}
