import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/sync/db_sync.dart';
import 'package:taskflow/data/tasks_repository.dart';

import 'db_test_utils.dart';

/// FR-10/FR-10.1: замена в окне подавления собственных записей не должна
/// быть затёрта отложенным экспортом. Сценарий выделен в отдельный набор,
/// чтобы watcher и отложенные операции предыдущего теста не влияли на него.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docs;
  late ProviderContainer container;

  File sharedFile() => File('${shared.path}/taskflow.sqlite');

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

  Future<File> makeForeignDb(String title) async {
    final file = File(
        '${docs.parent.path}/foreign_${DateTime.now().microsecondsSinceEpoch}.sqlite');
    final db = AppDatabase(file.path);
    final repo = TasksRepository(db, LocalWriteBus());
    await repo.createTask(title: title);
    await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    await db.close();
    return file;
  }

  Future<List<String>> waitForTitles(List<String> expected,
      {int seconds = 40}) async {
    var titles = <String>[];
    for (var i = 0; i < seconds; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      try {
        final tasks =
            await container.read(tasksRepositoryProvider).watchActive().first;
        titles = tasks.map((task) => task.title).toList();
      } catch (error) {
        if (isDatabaseReplacementError(error)) continue;
        rethrow;
      }
      if (titles.join(',') == expected.join(',')) break;
    }
    return titles;
  }

  test('экспорт не затирает внешнюю замену в окне подавления', () async {
    final sync = container.read(dbSyncServiceProvider);
    await sync.start();
    await container
        .read(tasksRepositoryProvider)
        .createTask(title: 'Локальная');

    // Общий файл заменяется сразу после записи: отложенный экспорт ещё не
    // сработал и обязан обнаружить чужое содержимое по отпечатку.
    final foreign = await makeForeignDb('Внешняя');
    await sharedFile().delete().catchError((_) => sharedFile());
    await foreign.copy(sharedFile().path);
    await foreign.delete();

    final titles = await waitForTitles(['Внешняя']);
    expect(titles, ['Внешняя'],
        reason: 'экспорт импортировал внешнюю версию вместо её затирания');
  }, timeout: const Timeout(Duration(seconds: 90)));
}
