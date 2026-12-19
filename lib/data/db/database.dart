import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:drift_flutter/drift_flutter.dart';

part 'database.g.dart';

/// Имя рабочей копии БД (FR-10.1): когда задана общая синхронизируемая
/// папка, приложение работает с приватной копией в documents, а общий
/// файл открывается только на время чтения/записи копии — так он не
/// заблокирован для Syncthing и прочих средств синхронизации.
const kWorkingFileName = 'taskflow.work.sqlite';

/// Открытие БД: [filePath] == null — файл по умолчанию в documents
/// через drift_flutter; иначе — конкретный файл (рабочая копия).
QueryExecutor _openDatabase(String? filePath) {
  if (filePath == null || filePath.isEmpty) {
    return driftDatabase(name: 'taskflow');
  }
  return NativeDatabase.createInBackground(File(filePath));
}

/// Схема соответствует ARCHITECTURE.md (раздел 3). Время — unix ms (int).
class Tasks extends Table {
  TextColumn get id => text()();
  TextColumn get title => text()();
  TextColumn get notes => text().withDefault(const Constant(''))();
  TextColumn get status => text().withDefault(const Constant('active'))();
  IntColumn get priority => integer().withDefault(const Constant(3))();
  IntColumn get effort => integer().withDefault(const Constant(3))();
  IntColumn get deadline => integer().nullable()();
  IntColumn get scheduledAt => integer().nullable()();
  IntColumn get durationMin => integer().nullable()();
  TextColumn get parentId => text().nullable()();
  TextColumn get prepForId => text().nullable()();
  TextColumn get projectId => text().nullable()();
  IntColumn get snoozedCount => integer().withDefault(const Constant(0))();
  IntColumn get boostUntil => integer().nullable()();
  IntColumn get boostedAt => integer().nullable()();
  IntColumn get snoozedUntil =>
      integer().nullable()(); // v2: «отложить до» (legacy с v3)
  RealColumn get scoreOffset =>
      real().withDefault(const Constant(0))(); // v3: ручной буст/дебуст
  IntColumn get scoreOffsetUntil => integer().nullable()(); // v3: срок offset
  IntColumn get sortIndex => integer().withDefault(const Constant(0))();
  IntColumn get createdAt => integer()();
  IntColumn get updatedAt => integer()();
  IntColumn get completedAt => integer().nullable()();
  IntColumn get version => integer().withDefault(const Constant(1))();

  /// FR-5.2 (v5): «дата без времени». Для дедлайна — «до конца дня»
  /// (в БД 23:59), для события — событие на весь день (в БД 00:00).
  BoolColumn get allDay => boolean().withDefault(const Constant(false))();

  /// FR-12 (v6): повторение от предыдущего дедлайна/начала события.
  /// NULL — разовая задача; interval ≥ 1.
  TextColumn get recurrenceUnit => text().nullable()();
  IntColumn get recurrenceInterval =>
      integer().withDefault(const Constant(1))();

  /// FR-9 (v7): JSON-массив названий удалённых проектов/тегов.
  /// Нужен только для истории выполненных задач, не является живой связью.
  TextColumn get historyLabels => text().withDefault(const Constant('[]'))();

  @override
  Set<Column> get primaryKey => {id};
}

class Tags extends Table {
  TextColumn get id => text()();
  TextColumn get name => text().unique()();
  TextColumn get color => text().nullable()();
  IntColumn get createdAt => integer()();

  /// Бонус пула к фокус-скору задач с этим тегом (FR-3.3, v4).
  IntColumn get scoreBonus => integer().withDefault(const Constant(0))();

  /// Ручной порядок пула в списке (FR-3.4, v4).
  IntColumn get sortIndex => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

class TaskTags extends Table {
  TextColumn get taskId => text()();
  TextColumn get tagId => text()();

  @override
  Set<Column> get primaryKey => {taskId, tagId};
}

class Projects extends Table {
  TextColumn get id => text()();
  TextColumn get name => text().unique()();
  TextColumn get color => text().nullable()();
  BoolColumn get archived => boolean().withDefault(const Constant(false))();
  IntColumn get createdAt => integer()();

  /// Бонус пула к фокус-скору задач этого проекта (FR-3.3, v4).
  IntColumn get scoreBonus => integer().withDefault(const Constant(0))();

  /// Ручной порядок пула в списке (FR-3.4, v4).
  IntColumn get sortIndex => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

class Reminders extends Table {
  TextColumn get id => text()();
  TextColumn get taskId => text()();
  IntColumn get offsetMin => integer()();
  TextColumn get kind => text()(); // 'deadline' | 'event'

  @override
  Set<Column> get primaryKey => {id};
}

class ChangeLogs extends Table {
  IntColumn get seq => integer().autoIncrement()();
  TextColumn get taskId => text()();
  TextColumn get op => text()(); // 'upsert' | 'delete'
  TextColumn get payload => text().nullable()();
  IntColumn get at => integer()();
}

class Settings extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

@DriftDatabase(
    tables: [Tasks, Tags, TaskTags, Projects, Reminders, ChangeLogs, Settings])
class AppDatabase extends _$AppDatabase {
  AppDatabase([String? dir]) : super(_openDatabase(dir));

  /// Конструктор для тестов (in-memory).
  AppDatabase.forTesting(super.executor);

  @override
  int get schemaVersion => 7;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onUpgrade: (migrator, from, to) async {
          // v1 → v2 (FR-6.2): поле «отложить до» (snoozed_until).
          if (from < 2) {
            await migrator.addColumn(tasks, tasks.snoozedUntil);
          }
          // v2 → v3 (FR-6.3): ручное смещение скоринга вместо буста и
          // snooze-to-date — score_offset + score_offset_until.
          if (from < 3) {
            await migrator.addColumn(tasks, tasks.scoreOffset);
            await migrator.addColumn(tasks, tasks.scoreOffsetUntil);
          }
          // v3 → v4 (FR-3.3/FR-3.4): бонус пула к скору и ручной
          // порядок пулов — score_bonus + sort_index у тегов и проектов.
          if (from < 4) {
            await migrator.addColumn(tags, tags.scoreBonus);
            await migrator.addColumn(tags, tags.sortIndex);
            await migrator.addColumn(projects, projects.scoreBonus);
            await migrator.addColumn(projects, projects.sortIndex);
          }
          // v4 → v5 (FR-5.2): «дата без времени» — all_day у задач.
          if (from < 5) {
            await migrator.addColumn(tasks, tasks.allDay);
          }
          // v5 → v6 (FR-12): правило повторения задачи/события.
          if (from < 6) {
            // Файл мог прийти по синхронизации с уже добавленными колонками,
            // но старым user_version (например, после прерванной миграции).
            // Сверяемся с фактической схемой и не добавляем их повторно.
            final columns =
                await customSelect('PRAGMA table_info(tasks)').get();
            bool hasColumn(String name) =>
                columns.any((row) => row.data['name'] == name);
            if (!hasColumn('recurrence_unit')) {
              await migrator.addColumn(tasks, tasks.recurrenceUnit);
            }
            if (!hasColumn('recurrence_interval')) {
              await migrator.addColumn(tasks, tasks.recurrenceInterval);
            }
          }
          // v6 → v7 (FR-9): снимки названий удалённых пулов для архива.
          if (from < 7) {
            final columns =
                await customSelect('PRAGMA table_info(tasks)').get();
            final hasColumn =
                columns.any((row) => row.data['name'] == 'history_labels');
            if (!hasColumn) {
              await migrator.addColumn(tasks, tasks.historyLabels);
            }
          }
        },
      );
}
