import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/tasks_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
      'миграции v6/v7 принимают файл с существующими колонками и user_version 5',
      () async {
    final dir = await Directory.systemTemp.createTemp('taskflow_migration_');
    final file = File('${dir.path}/taskflow.sqlite');
    addTearDown(() async {
      if (dir.existsSync()) await dir.delete(recursive: true);
    });

    // Создаём актуальную схему, затем воспроизводим состояние файла после
    // частично выполненной/синхронизированной миграции: обе колонки v6 уже
    // существуют, а служебная версия осталась 5.
    var db = AppDatabase(file.path);
    final repo = TasksRepository(db, LocalWriteBus());
    await repo.createTask(
      title: 'Сохранить данные',
      deadline: DateTime(2026, 12, 20),
    );
    await db.customStatement('PRAGMA user_version = 5');
    await db.close();

    db = AppDatabase(file.path);
    addTearDown(db.close);
    final reopenedRepo = TasksRepository(db, LocalWriteBus());
    final tasks = await reopenedRepo.getAll();
    expect(tasks.map((t) => t.title), contains('Сохранить данные'));

    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.data['user_version'], 7);
    expect(tasks.single.historyLabels, isEmpty);
  });
}
