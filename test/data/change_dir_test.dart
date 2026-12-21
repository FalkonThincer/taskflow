import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/sync/db_sync.dart';
import 'package:taskflow/data/tasks_repository.dart';

/// Воспроизведение бага: смена папки данных на НЕсуществующую папку
/// (и на существующую пустую) должна создать папку и перенести БД.
/// Резервные копии живут в приватном каталоге, независимо от общей папки.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dirA;
  late Directory dirB;
  late Directory docs;
  late ProviderContainer container;

  setUp(() async {
    dirA = await Directory.systemTemp.createTemp('taskflow_sync_a_');
    dirB = Directory('${dirA.path}_b'); // пока не существует
    docs = await Directory.systemTemp.createTemp('taskflow_docs_');
    SharedPreferences.setMockInitialValues({'db_dir': dirA.path});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docs),
    ]);
  });

  tearDown(() async {
    container.dispose();
    // Файлы БД могут быть ещё заняты асинхронным close() — повторяем.
    for (var i = 0; i < 10; i++) {
      try {
        if (dirA.existsSync()) await dirA.delete(recursive: true);
        if (dirB.existsSync()) await dirB.delete(recursive: true);
        if (docs.existsSync()) await docs.delete(recursive: true);
        break;
      } on PathAccessException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  test('changeDir в несуществующую папку: создаёт её и переносит БД', () async {
    final sync = container.read(dbSyncServiceProvider);
    // Создаём рабочую БД в папке A (как делает приложение).
    final db = container.read(dbProvider);
    await db.customSelect('SELECT 1').get();

    await sync.changeDir(dirB.path).timeout(const Duration(seconds: 15),
        onTimeout: () => throw StateError('changeDir ЗАВИС'));

    expect(dirB.existsSync(), isTrue, reason: 'папка должна быть создана');
    expect(File('${dirB.path}/taskflow.sqlite').existsSync(), isTrue,
        reason: 'БД должна быть перенесена');
    final prefs = container.read(sharedPrefsProvider);
    expect(prefs.getString('db_dir'), dirB.path);
  });

  test('changeDir не переносит legacy-бэкапы в общую папку', () async {
    final sync = container.read(dbSyncServiceProvider);
    final db = container.read(dbProvider);
    await db.customSelect('SELECT 1').get();
    // Бэкап в A и одноимённый (другой) бэкап в B.
    await File('${dirA.path}/taskflow.backup-1.sqlite')
        .writeAsString('backup-A');
    await dirB.create(recursive: true);
    await File('${dirB.path}/taskflow.backup-1.sqlite')
        .writeAsString('backup-B');
    await File('${dirA.path}/taskflow.manual-20260101-000000.sqlite')
        .writeAsString('manual-A');

    await sync.changeDir(dirB.path, ifExists: ExistingFileAction.useExisting);

    expect(await File('${dirB.path}/taskflow.backup-1.sqlite').readAsString(),
        'backup-B',
        reason: 'существующий в B не затираем');
    expect(
        File('${dirB.path}/taskflow.manual-20260101-000000.sqlite')
            .existsSync(),
        isFalse,
        reason: 'новые ручные копии остаются вне Syncthing');
    expect(
        await File('${dirA.path}/taskflow.manual-20260101-000000.sqlite')
            .readAsString(),
        'manual-A',
        reason: 'legacy-файл в старой папке не изменён');
  });

  test('changeDir при активных подписках UI (стримы слушают БД)', () async {
    final sync = container.read(dbSyncServiceProvider);
    final db = container.read(dbProvider);
    await db.customSelect('SELECT 1').get();
    // Имитация реального приложения: домашний экран слушает стрим задач.
    final sub = container.listen(activeTasksProvider, (_, __) {});
    addTearDown(sub.close);
    // Даём стриму подписаться на запрос.
    await Future<void>.delayed(const Duration(milliseconds: 300));

    await sync.changeDir(dirB.path).timeout(const Duration(seconds: 15),
        onTimeout: () => throw StateError('changeDir ЗАВИС при активных '
            'подписках UI'));

    expect(File('${dirB.path}/taskflow.sqlite').existsSync(), isTrue);
  });

  test('changeDir: битый чужой файл не принимается, overwrite затирает',
      () async {
    final sync = container.read(dbSyncServiceProvider);
    final db = container.read(dbProvider);
    await db.customSelect('SELECT 1').get();
    await dirB.create(recursive: true);
    await File('${dirB.path}/taskflow.sqlite').writeAsString('CHUZHOY');

    // useExisting на битом файле — явная ошибка, папка НЕ меняется.
    await expectLater(
      sync.changeDir(dirB.path, ifExists: ExistingFileAction.useExisting),
      throwsStateError,
    );
    expect(container.read(sharedPrefsProvider).getString('db_dir'), dirA.path,
        reason: 'при ошибке папка остаётся прежней');

    // overwrite — затирает чужой файл своими данными.
    await sync.changeDir(dirB.path, ifExists: ExistingFileAction.overwrite);
    final bytes = await File('${dirB.path}/taskflow.sqlite').readAsBytes();
    // SQLite-файл начинается с сигнатуры 'SQLite format 3'.
    expect(String.fromCharCodes(bytes.take(6)), 'SQLite',
        reason: 'файл замещён нашей БД');
    // WAL-хвосты чужого файла не должны остаться рядом с нашей копией.
    expect(File('${dirB.path}/taskflow.sqlite-wal').existsSync(), isFalse);
  });
}
