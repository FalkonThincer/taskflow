import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/tasks_repository.dart';
import 'package:taskflow/domain/models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late File file;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('taskflow_migration_');
    file = File('${dir.path}/taskflow.sqlite');
  });

  tearDown(() async {
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  test('миграции принимают файл с существующими колонками и user_version 5',
      () async {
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
    expect(version.data['user_version'], 8);
    expect(tasks.single.historyLabels, isEmpty);
  });

  test('v7 → v8 сохраняет задачи, чинит повреждения и включает SQL-инварианты',
      () async {
    final raw = sqlite.sqlite3.open(file.path);
    raw.execute('''
      CREATE TABLE tasks (
        id TEXT NOT NULL PRIMARY KEY,
        title TEXT NOT NULL,
        notes TEXT NOT NULL DEFAULT '',
        status TEXT NOT NULL DEFAULT 'active',
        priority INTEGER NOT NULL DEFAULT 3,
        effort INTEGER NOT NULL DEFAULT 3,
        deadline INTEGER,
        scheduled_at INTEGER,
        duration_min INTEGER,
        parent_id TEXT,
        prep_for_id TEXT,
        project_id TEXT,
        snoozed_count INTEGER NOT NULL DEFAULT 0,
        boost_until INTEGER,
        boosted_at INTEGER,
        snoozed_until INTEGER,
        score_offset REAL NOT NULL DEFAULT 0,
        score_offset_until INTEGER,
        sort_index INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        completed_at INTEGER,
        version INTEGER NOT NULL DEFAULT 1,
        all_day INTEGER NOT NULL DEFAULT 0 CHECK (all_day IN (0, 1)),
        recurrence_unit TEXT,
        recurrence_interval INTEGER NOT NULL DEFAULT 1,
        history_labels TEXT NOT NULL DEFAULT '[]'
      );
      CREATE TABLE projects (
        id TEXT NOT NULL PRIMARY KEY,
        name TEXT NOT NULL UNIQUE,
        color TEXT,
        archived INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        score_bonus INTEGER NOT NULL DEFAULT 0,
        sort_index INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE tags (
        id TEXT NOT NULL PRIMARY KEY,
        name TEXT NOT NULL UNIQUE,
        color TEXT,
        created_at INTEGER NOT NULL,
        score_bonus INTEGER NOT NULL DEFAULT 0,
        sort_index INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE task_tags (
        task_id TEXT NOT NULL,
        tag_id TEXT NOT NULL,
        PRIMARY KEY (task_id, tag_id)
      );
      CREATE TABLE reminders (
        id TEXT NOT NULL PRIMARY KEY,
        task_id TEXT NOT NULL,
        offset_min INTEGER NOT NULL,
        kind TEXT NOT NULL
      );
      CREATE TABLE change_logs (
        seq INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
        task_id TEXT NOT NULL,
        op TEXT NOT NULL,
        payload TEXT,
        at INTEGER NOT NULL
      );
      CREATE TABLE settings (
        key TEXT NOT NULL PRIMARY KEY,
        value TEXT NOT NULL
      );
    ''');
    raw.execute(
        "INSERT INTO tasks (id, title, created_at, updated_at) VALUES ('parent', 'Родитель', 1, 1)");
    raw.execute(
        'INSERT INTO tasks (id, title, status, priority, effort, deadline, scheduled_at, duration_min, parent_id, prep_for_id, project_id, recurrence_unit, recurrence_interval, created_at, updated_at) '
        "VALUES ('bad', '  ', 'broken', 99, 0, 1, 2, -5, 'missing', 'missing', 'missing', 'sometimes', 0, 1, 1)");
    raw.execute(
        "INSERT INTO tags (id, name, created_at) VALUES ('tag', 'Тег', 1)");
    raw.execute(
        "INSERT INTO task_tags (task_id, tag_id) VALUES ('parent', 'tag'), ('missing', 'tag'), ('parent', 'missing')");
    raw.execute(
        "INSERT INTO reminders (id, task_id, offset_min, kind) VALUES ('reminder', 'parent', -5, 'broken'), ('orphan', 'missing', 1, 'event')");
    raw.execute('PRAGMA user_version = 7');
    raw.close();

    final db = AppDatabase(file.path);
    addTearDown(db.close);
    final tasks = await TasksRepository(db, LocalWriteBus()).getAll();
    final bad = tasks.singleWhere((task) => task.id == 'bad');

    expect(tasks, hasLength(2));
    expect(bad.title, 'Без названия');
    expect(bad.status, TaskStatus.active);
    expect(bad.priority, 5);
    expect(bad.effort, 1);
    expect(bad.deadline, isNull);
    expect(bad.scheduledAt, isNotNull);
    expect(bad.durationMin, isNull);
    expect(bad.parentId, isNull);
    expect(bad.projectId, isNull);
    expect(bad.recurrenceUnit, isNull);
    expect(bad.recurrenceInterval, 1);
    expect(
        (await db.customSelect('SELECT * FROM task_tags').get()), hasLength(1));
    expect(
        (await db.customSelect('SELECT * FROM reminders').get()), hasLength(1));
    final reminder =
        await db.customSelect('SELECT * FROM reminders').getSingle();
    expect(reminder.data['offset_min'], 0);
    expect(reminder.data['kind'], 'deadline');
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    expect(
        (await db.customSelect('PRAGMA user_version').getSingle())
            .data['user_version'],
        8);

    final indexes = await db
        .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
        .get();
    expect(
        indexes.map((row) => row.data['name']),
        containsAll([
          'tasks_status_idx',
          'tasks_parent_id_idx',
          'tasks_deadline_idx',
          'tasks_project_id_idx',
        ]));

    await expectLater(
      db.customStatement("UPDATE tasks SET priority = 99 WHERE id = 'parent'"),
      throwsA(predicate((error) => '$error'.contains('CHECK'))),
    );
    await expectLater(
      db.customStatement(
          "INSERT INTO task_tags (task_id, tag_id) VALUES ('missing', 'tag')"),
      throwsA(predicate((error) => '$error'.contains('FOREIGN KEY'))),
    );

    await db.customStatement("DELETE FROM tasks WHERE id = 'parent'");
    expect(await db.customSelect('SELECT * FROM task_tags').get(), isEmpty);
    expect(await db.customSelect('SELECT * FROM reminders').get(), isEmpty);
  });
}
