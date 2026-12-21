import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory;

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../domain/focus_score.dart';
import '../domain/models.dart';
import '../domain/quick_parse.dart';
import '../domain/recurrence.dart';
import '../domain/tree_rules.dart';
import 'db/database.dart';

void _validateRecurrence(
  RecurrenceUnit? unit,
  int interval,
  DateTime? anchor,
) {
  if (unit == null) return;
  if (interval < 1) {
    throw StateError('Интервал повторения должен быть не меньше 1');
  }
  if (anchor == null) {
    throw StateError('Для повторения задайте дедлайн или начало события');
  }
}

/// Шина локальных записей: watcher синхронизации (FR-10) подписывается
/// на неё, чтобы не принимать собственные записи за внешнюю замену файла.
class LocalWriteBus {
  void Function()? listener;
  void notify() => listener?.call();
}

final localWriteBusProvider = Provider<LocalWriteBus>((ref) => LocalWriteBus());

/// Инициализируется в main() через override (SharedPreferences — async).
final sharedPrefsProvider = Provider<SharedPreferences>(
  (ref) => throw UnimplementedError(
      'sharedPrefsProvider: задайте override в main()'),
);

/// Папка данных (FR-10): null = папка документов по умолчанию.
/// Это папка ОБЩЕГО (синхронизируемого) файла.
final dbDirProvider = Provider<String?>((ref) {
  final dir = ref.watch(sharedPrefsProvider).getString('db_dir');
  return (dir == null || dir.trim().isEmpty) ? null : dir.trim();
});

/// Каталог документов приложения; задаётся override в main().
final docsDirProvider = Provider<Directory>(
  (ref) =>
      throw UnimplementedError('docsDirProvider: задайте override в main()'),
);

/// Путь рабочей копии БД (FR-10.1): при заданной общей папке приложение
/// работает с приватной копией, чтобы не держать общий файл заблокированным.
final workingDbPathProvider = Provider<String>((ref) {
  return p.join(ref.watch(docsDirProvider).path, kWorkingFileName);
});

final dbProvider = Provider<AppDatabase>((ref) {
  final custom = ref.watch(dbDirProvider);
  // Без общей папки — файл по умолчанию в documents (он же и есть общий).
  // С общей папкой — открываем только рабочую копию; синхронизацией
  // занимается DbSyncService (FR-10.1).
  final db = custom == null
      ? AppDatabase()
      : AppDatabase(ref.watch(workingDbPathProvider));
  ref.onDispose(() {
    // close() может вызываться повторно (например, при восстановлении
    // из бэкапа БД уже закрыта вручную) — это безопасно.
    db.close().catchError((_) {});
  });
  return db;
});

final tasksRepositoryProvider = Provider<TasksRepository>(
  (ref) =>
      TasksRepository(ref.watch(dbProvider), ref.watch(localWriteBusProvider)),
);

final activeTasksProvider = StreamProvider<List<TaskItem>>(
  (ref) => ref.watch(tasksRepositoryProvider).watchActive(),
);

/// Одна задача по id (для редактора и окна задачи).
final taskProvider = StreamProvider.autoDispose.family<TaskItem?, String>(
  (ref, id) => ref.watch(tasksRepositoryProvider).watchTask(id),
);

/// Активные события.
final eventsProvider = StreamProvider<List<TaskItem>>(
  (ref) => ref.watch(tasksRepositoryProvider).watchEvents(),
);

/// Все настройки key→value (таблица settings).
final settingsProvider = StreamProvider<Map<String, String>>((ref) {
  final db = ref.watch(dbProvider);
  return db.select(db.settings).watch().map(
        (rows) => {for (final r in rows) r.key: r.value},
      );
});

final settingsRepositoryProvider = Provider<SettingsRepository>(
  (ref) => SettingsRepository(
      ref.watch(dbProvider), ref.watch(localWriteBusProvider)),
);

class SettingsRepository {
  final AppDatabase db;
  final LocalWriteBus? _writes;
  SettingsRepository(this.db, [this._writes]);

  Future<void> set(String key, String value) async {
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion(key: Value(key), value: Value(value)));
    _writes?.notify();
  }

  Future<String?> get(String key) async {
    final row = await (db.select(db.settings)..where((s) => s.key.equals(key)))
        .getSingleOrNull();
    return row?.value;
  }
}

/// Конфигурация формулы фокуса из настроек (FR-6).
FocusConfig focusConfigFromSettings(Map<String, String> settings) {
  double value(String key, double fallback) =>
      double.tryParse(settings[key] ?? '') ?? fallback;
  final configuredFactor =
      double.tryParse(settings['focus_urgency_factor'] ?? '');
  final legacyWeight = double.tryParse(settings['focus_urgency_weight'] ?? '');
  // Старый вес 25 соответствует экспоненциальному коэффициенту 1.
  // Новый ключ имеет приоритет; старый остаётся только для совместимости.
  final urgencyFactor =
      configuredFactor ?? (legacyWeight == null ? 1.0 : legacyWeight / 25);
  return FocusConfig(
    priorityWeight: value('focus_priority_weight', 10),
    urgencyFactor: urgencyFactor,
    effortPenaltyPerPoint: value('focus_effort_penalty', 1),
    // FR-5.1: событие выходит в фокус одновременно с напоминанием о нём.
    eventBoostWindow: Duration(
        minutes: int.tryParse(settings['event_reminder_min'] ?? '') ?? 15),
  );
}

final focusConfigProvider = Provider<FocusConfig>((ref) {
  final settings =
      ref.watch(settingsProvider).value ?? const <String, String>{};
  return focusConfigFromSettings(settings);
});

/// Время для всех потребителей очереди. Timer инвалидирует только часы,
/// не перечитывая БД: событие, истечение offset и полночь не требуют
/// записи задачи, но меняют её место в фокусе.
final focusClockProvider = Provider<DateTime>((ref) {
  final now = DateTime.now();
  final tasks = ref.watch(activeTasksProvider).value ?? const <TaskItem>[];
  final cfg = ref.watch(focusConfigProvider);
  final next = nextFocusChange(tasks, now, cfg: cfg);
  if (next != null) {
    var delay = next.difference(now);
    if (delay.isNegative || delay == Duration.zero) {
      delay = const Duration(milliseconds: 1);
    }
    final timer = Timer(delay, ref.invalidateSelf);
    ref.onDispose(timer.cancel);
  }
  return now;
});

/// Единая очередь общего пула для UI, виджета и диагностики.
final focusQueueProvider = Provider<List<TaskItem>>((ref) {
  final tasks = ref.watch(activeTasksProvider).value ?? const <TaskItem>[];
  return focusQueue(
    withPoolBonuses(tasks, ref),
    ref.watch(focusClockProvider),
    cfg: ref.watch(focusConfigProvider),
  );
});

/// Фокус-задача общего пула — вершина фокус-очереди (FR-6).
final focusTaskProvider = Provider<TaskItem?>((ref) {
  final queue = ref.watch(focusQueueProvider);
  return queue.isEmpty ? null : queue.first;
});

/// Бонус пулов по задаче (FR-3.3): taskId → сумма бонусов проекта и
/// тегов. Архивные проекты бонуса не дают.
Map<String, double> calculatePoolBonuses(
  List<TaskItem> tasks,
  List<Project> projects,
  List<Tag> tags,
  List<TaskTag> links,
) {
  final projBonus = {
    for (final p in projects)
      if (!p.archived) p.id: p.scoreBonus.toDouble(),
  };
  final tagBonus = {for (final t in tags) t.id: t.scoreBonus.toDouble()};
  final byTask = <String, double>{};
  for (final l in links) {
    final b = tagBonus[l.tagId] ?? 0;
    if (b != 0) byTask.update(l.taskId, (v) => v + b, ifAbsent: () => b);
  }
  return {
    for (final t in tasks)
      t.id: (projBonus[t.projectId] ?? 0) + (byTask[t.id] ?? 0),
  };
}

List<TaskItem> tasksWithPoolBonuses(
  List<TaskItem> tasks,
  Map<String, double> bonuses,
) {
  if (bonuses.values.every((b) => b == 0)) return tasks;
  return [
    for (final t in tasks)
      if ((bonuses[t.id] ?? 0) != 0)
        t.copyWith(poolBonus: bonuses[t.id]!)
      else
        t,
  ];
}

/// Синхронная часть единого движка: одинаково применяется к живым
/// провайдерам, API и уведомлениям, включая все внешние бонусы и настройки.
List<TaskItem> rankFocusTasks({
  required List<TaskItem> tasks,
  required Map<String, String> settings,
  required List<Project> projects,
  required List<Tag> tags,
  required List<TaskTag> links,
  DateTime? now,
}) {
  final bonuses = calculatePoolBonuses(tasks, projects, tags, links);
  return focusQueue(
    tasksWithPoolBonuses(tasks, bonuses),
    now ?? DateTime.now(),
    cfg: focusConfigFromSettings(settings),
  );
}

final poolBonusesProvider = Provider<Map<String, double>>((ref) {
  final projects = ref.watch(projectsProvider).value ?? const <Project>[];
  final tags = ref.watch(tagsProvider).value ?? const <Tag>[];
  final links = ref.watch(taskTagLinksProvider).value ?? const <TaskTag>[];
  final tasks = ref.watch(activeTasksProvider).value ?? const <TaskItem>[];
  return calculatePoolBonuses(tasks, projects, tags, links);
});

/// Задачи с проставленным бонусом пулов (FR-3.3) — вход для очередей.
List<TaskItem> withPoolBonuses(List<TaskItem> tasks, Ref ref) =>
    tasksWithPoolBonuses(tasks, ref.watch(poolBonusesProvider));

final tagsProvider = StreamProvider<List<Tag>>((ref) {
  final db = ref.watch(dbProvider);
  return (db.select(db.tags)
        ..orderBy([
          (t) => OrderingTerm.asc(t.sortIndex),
          (t) => OrderingTerm.asc(t.createdAt),
        ]))
      .watch();
});

final projectsProvider = StreamProvider<List<Project>>((ref) {
  final db = ref.watch(dbProvider);
  return (db.select(db.projects)
        ..orderBy([
          (p) => OrderingTerm.asc(p.sortIndex),
          (p) => OrderingTerm.asc(p.createdAt),
        ]))
      .watch();
});

/// Все связи задача↔тег (для бонуса пулов FR-3.3 и отображения).
final taskTagLinksProvider = StreamProvider<List<TaskTag>>((ref) {
  final db = ref.watch(dbProvider);
  return db.select(db.taskTags).watch();
});

/// Действие с активными задачами при окончательном удалении пула (FR-3.1).
/// Выполненные задачи сохраняются при любом варианте.
enum PoolActiveAction { delete, detach }

List<String> _historyLabelsFromJson(String source) {
  try {
    final decoded = jsonDecode(source);
    if (decoded is List) return decoded.whereType<String>().toList();
  } on FormatException {
    // Повреждённый необязательный снимок не должен скрывать саму задачу.
  }
  return const [];
}

/// Контекст подпула для предзаполнения быстрого ввода (FR-3).
class PoolContext {
  final String? projectId;
  final String? tagId;
  const PoolContext({this.projectId, this.tagId});
}

class TasksRepository {
  final AppDatabase db;
  final LocalWriteBus _writes;
  static const _uuid = Uuid();

  TasksRepository(this.db, this._writes);

  // --- mapping -----------------------------------------------------------

  TaskItem toDomain(Task row) => TaskItem(
        id: row.id,
        title: row.title,
        notes: row.notes,
        status: TaskStatus.values.byName(row.status),
        priority: row.priority,
        effort: row.effort,
        deadline: _fromMs(row.deadline),
        scheduledAt: _fromMs(row.scheduledAt),
        durationMin: row.durationMin,
        parentId: row.parentId,
        projectId: row.projectId,
        snoozedCount: row.snoozedCount,
        boostUntil: _fromMs(row.boostUntil),
        boostedAt: _fromMs(row.boostedAt),
        snoozedUntil: _fromMs(row.snoozedUntil),
        scoreOffset: row.scoreOffset,
        scoreOffsetUntil: _fromMs(row.scoreOffsetUntil),
        createdAt: _fromMs(row.createdAt)!,
        updatedAt: _fromMs(row.updatedAt)!,
        completedAt: _fromMs(row.completedAt),
        version: row.version,
        allDay: row.allDay,
        recurrenceUnit: row.recurrenceUnit == null
            ? null
            : RecurrenceUnit.values.byName(row.recurrenceUnit!),
        recurrenceInterval: row.recurrenceInterval,
        historyLabels: _historyLabelsFromJson(row.historyLabels),
      );

  static DateTime? _fromMs(int? ms) =>
      ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  static int _ms(DateTime dt) => dt.millisecondsSinceEpoch;

  // --- queries -----------------------------------------------------------

  Stream<List<TaskItem>> watchActive() =>
      (db.select(db.tasks)..where((t) => t.status.equals('active')))
          .watch()
          .map((rows) => rows.map(toDomain).toList());

  Stream<TaskItem?> watchTask(String id) =>
      (db.select(db.tasks)..where((t) => t.id.equals(id)))
          .watchSingleOrNull()
          .map((row) => row == null ? null : toDomain(row));

  /// Активные события.
  Stream<List<TaskItem>> watchEvents() => (db.select(db.tasks)
        ..where((t) => t.status.equals('active') & t.scheduledAt.isNotNull()))
      .watch()
      .map((rows) => rows.map(toDomain).toList());

  /// Задачи подпула (FR-3). Без фильтров — общий пул.
  /// Сырой порядок — по созданию; отображаемый порядок очереди считает
  /// слой домена (focusQueue, FR-3.2).
  Stream<List<TaskItem>> watchPool({String? projectId, String? tagId}) {
    if (tagId != null) {
      final query = db.select(db.tasks).join([
        innerJoin(db.taskTags, db.taskTags.taskId.equalsExp(db.tasks.id)),
      ])
        ..where(
            db.tasks.status.equals('active') & db.taskTags.tagId.equals(tagId))
        ..orderBy([OrderingTerm.asc(db.tasks.createdAt)]);
      return query.watch().map(
          (rows) => rows.map((r) => toDomain(r.readTable(db.tasks))).toList());
    }
    final query = db.select(db.tasks)
      ..where((t) => t.status.equals('active'))
      ..orderBy([
        (t) => OrderingTerm.asc(t.createdAt),
      ]);
    if (projectId != null) {
      query.where((t) => t.projectId.equals(projectId));
    }
    return query.watch().map((rows) => rows.map(toDomain).toList());
  }

  /// Имена тегов задачи.
  Future<List<String>> getTagNames(String taskId) async {
    final query = db.select(db.taskTags).join([
      innerJoin(db.tags, db.tags.id.equalsExp(db.taskTags.tagId)),
    ])
      ..where(db.taskTags.taskId.equals(taskId));
    final rows = await query.get();
    return rows.map((r) => r.readTable(db.tags).name).toList();
  }

  Future<List<TaskItem>> getAll() => _allTasks();

  // --- commands ----------------------------------------------------------

  /// Быстрое создание из строки ввода (FR-1, FR-1.1) с учётом контекста
  /// подпула (FR-3). Нераспознанный текст становится названием.
  Future<String> quickCreate(ParsedQuickInput parsed,
      {PoolContext? pool}) async {
    return createTask(
      title: parsed.title,
      priority: parsed.priority ?? 3,
      effort: parsed.effort ?? 3,
      deadline: parsed.deadline,
      scheduledAt: parsed.scheduledAt,
      allDay: parsed.allDay,
      projectName: parsed.project,
      tagNames: parsed.tags,
      pool: pool,
    );
  }

  /// Полное создание задачи (из редактора или быстрого ввода).
  /// После вставки применяются доменные правила updateTask
  /// (наследование от родителя, взаимоисключение дедлайна/события).
  Future<String> createTask({
    required String title,
    String notes = '',
    int priority = 3,
    int effort = 3,
    DateTime? deadline,
    DateTime? scheduledAt,
    bool allDay = false,
    String? projectId,
    String? projectName,
    String? parentId,
    List<String> tagNames = const [],
    PoolContext? pool,
    RecurrenceUnit? recurrenceUnit,
    int recurrenceInterval = 1,
  }) async {
    final now = DateTime.now();
    if (title.trim().isEmpty) {
      throw ArgumentError('Название задачи пустое');
    }
    if (recurrenceUnit != null) {
      var anchor = scheduledAt ?? deadline;
      if (anchor == null && parentId != null) {
        final parent = await (db.select(db.tasks)
              ..where((t) => t.id.equals(parentId)))
            .getSingleOrNull();
        if (parent != null) {
          anchor = _fromMs(parent.scheduledAt ?? parent.deadline);
        }
      }
      _validateRecurrence(recurrenceUnit, recurrenceInterval, anchor);
    }
    final id = _uuid.v4();
    await db.transaction(() async {
      var effectiveProjectId = projectId ?? pool?.projectId;
      if (effectiveProjectId == null && projectName != null) {
        effectiveProjectId = await _ensureProject(projectName, now);
      }

      await db.into(db.tasks).insert(TasksCompanion(
            id: Value(id),
            title: Value(title.trim()),
            notes: Value(notes),
            status: const Value('active'),
            priority: Value(priority),
            effort: Value(effort),
            deadline: Value(deadline != null ? _ms(deadline) : null),
            scheduledAt: Value(scheduledAt != null ? _ms(scheduledAt) : null),
            allDay: Value(allDay),
            projectId: Value(effectiveProjectId),
            parentId: Value(parentId),
            createdAt: Value(_ms(now)),
            updatedAt: Value(_ms(now)),
            recurrenceUnit: Value(recurrenceUnit?.name),
            recurrenceInterval: Value(recurrenceInterval),
          ));

      final tagIds = <String>{
        if (pool?.tagId != null) pool!.tagId!,
        for (final name in tagNames) await _ensureTag(name, now),
      };
      for (final tagId in tagIds) {
        await db
            .into(db.taskTags)
            .insert(TaskTagsCompanion(taskId: Value(id), tagId: Value(tagId)));
      }

      final row = await (db.select(db.tasks)..where((t) => t.id.equals(id)))
          .getSingle();
      await _updateTaskInTransaction(
        toDomain(row),
        tagNames: null,
        creating: true,
        now: now,
      );
    });

    _writes.notify();
    return id;
  }

  /// Обновление задачи из редактора (FR-2).
  ///
  /// [tagNames]: null — теги не трогать; список — заменить теги целиком.
  /// [creating]: вызов из createTask — теги наследуются только здесь (FR-4.1).
  ///
  /// Правила:
  /// - цикл дерева запрещён (FR-4);
  /// - наследование от родителя (FR-4.1): проект — жёстко (всегда
  ///   перезаписывается родительским); теги — мягко (только при создании);
  ///   дедлайн — ограничение: по умолчанию равен родительской границе
  ///   (дедлайну или началу события), можно раньше, позже — поджимается;
  ///   у родителя без дедлайна ограничений нет;
  /// - дедлайн и начало события взаимоисключающи;
  /// - изменение границы/проекта распространяется на всех активных
  ///   потомков (FR-4.1): дедлайны позже новой границы поджимаются,
  ///   проект перезаписывается рекурсивно.
  Future<void> updateTask(TaskItem t,
      {List<String>? tagNames, bool creating = false}) async {
    final now = DateTime.now();
    await db.transaction(() => _updateTaskInTransaction(
          t,
          tagNames: tagNames,
          creating: creating,
          now: now,
        ));
    _writes.notify();
  }

  /// Единая транзакционная часть create/update. Вызывается только внутри
  /// `db.transaction`: собственная запись, теги, журнал и активные потомки
  /// фиксируются или откатываются вместе.
  Future<void> _updateTaskInTransaction(
    TaskItem t, {
    required List<String>? tagNames,
    required bool creating,
    required DateTime now,
  }) async {
    if (t.parentId != null) {
      final all = await _allTasks();
      if (wouldCreateCycle(t.id, t.parentId!, all)) {
        throw StateError('Нельзя назначить родителя: образуется цикл');
      }
    }

    var effective = t;
    final inheritedTags = <String>[];

    // FR-4.1: наследование от родителя.
    if (t.parentId != null) {
      final parent = await (db.select(db.tasks)
            ..where((x) => x.id.equals(t.parentId!)))
          .getSingleOrNull();
      if (parent != null) {
        // Проект — жёсткая привязка, включая его отсутствие у родителя.
        effective = effective.copyWith(projectId: () => parent.projectId);
        // Теги — мягкое наследование: копируются только при создании,
        // дальше у родителя и дочерней живут независимо.
        if (creating) {
          inheritedTags.addAll(await getTagNames(parent.id));
        }
        // Дедлайн — ограничение сверху (граница = дедлайн родителя или
        // начало его события). Пустой дедлайн дочерней = «наследовать».
        if (effective.scheduledAt == null) {
          final boundMs = parent.scheduledAt ?? parent.deadline;
          if (boundMs != null) {
            final bound = _fromMs(boundMs)!;
            if (effective.deadline == null) {
              effective = effective.copyWith(deadline: () => bound);
            } else if (effective.deadline!.isAfter(bound)) {
              effective = effective.copyWith(deadline: () => bound);
            }
          }
        }
      }
    }

    // Дедлайн и начало события взаимоисключающи.
    if (effective.scheduledAt != null) {
      effective = effective.copyWith(deadline: () => null);
    }
    _validateRecurrence(
      effective.recurrenceUnit,
      effective.recurrenceInterval,
      effective.scheduledAt ?? effective.deadline,
    );

    await (db.update(db.tasks)..where((x) => x.id.equals(effective.id)))
        .write(TasksCompanion(
      title: Value(effective.title),
      notes: Value(effective.notes),
      priority: Value(effective.priority),
      effort: Value(effective.effort),
      deadline:
          Value(effective.deadline != null ? _ms(effective.deadline!) : null),
      scheduledAt: Value(
          effective.scheduledAt != null ? _ms(effective.scheduledAt!) : null),
      durationMin: Value(effective.durationMin),
      allDay: Value(effective.allDay),
      parentId: Value(effective.parentId),
      prepForId: const Value(null), // legacy-поле больше не используется
      projectId: Value(effective.projectId),
      updatedAt: Value(_ms(now)),
      recurrenceUnit: Value(effective.recurrenceUnit?.name),
      recurrenceInterval: Value(effective.recurrenceInterval),
    ));

    // Теги: полная замена, если передан список; при создании дочерней
    // добавляем унаследованные от родителя (FR-4.1).
    if (tagNames != null || inheritedTags.isNotEmpty) {
      final base = tagNames ?? await getTagNames(effective.id);
      final merged = <String>{...base, ...inheritedTags};
      await (db.delete(db.taskTags)
            ..where((x) => x.taskId.equals(effective.id)))
          .go();
      for (final name in merged) {
        final tagId = await _ensureTag(name, now);
        await db.into(db.taskTags).insert(TaskTagsCompanion(
            taskId: Value(effective.id), tagId: Value(tagId)));
      }
    }

    await _log(effective.id, 'upsert', null, now);

    // FR-4.1: распространение на активных потомков в той же транзакции.
    // Отсутствие проекта — тоже значение: очистка распространяется вниз.
    final bound = effective.scheduledAt ?? effective.deadline;
    final all = await _allTasks();
    final descendants = descendantsOf(effective.id, all)
        .where((d) => d.status == TaskStatus.active);
    for (final d in descendants) {
      DateTime? newDeadline = d.deadline;
      var changed = false;
      if (bound != null && d.scheduledAt == null) {
        if (d.deadline == null || d.deadline!.isAfter(bound)) {
          newDeadline = bound;
          changed = true;
        }
      }
      if (d.projectId != effective.projectId) changed = true;
      if (!changed) continue;
      await (db.update(db.tasks)..where((x) => x.id.equals(d.id))).write(
        TasksCompanion(
          deadline: Value(newDeadline != null ? _ms(newDeadline) : null),
          projectId: Value(effective.projectId),
          updatedAt: Value(_ms(now)),
        ),
      );
      await _log(d.id, 'upsert', null, now);
    }
  }

  /// Закрытие задачи с проверкой инварианта дерева (FR-4).
  /// Бросает [StateError], если есть активные потомки, — UI показывает
  /// диалог выбора (каскад/отвязка, см. close_parent_dialog).
  /// Для повторяющейся задачи следующий экземпляр создаётся в той же
  /// транзакции (FR-12). Повторное закрытие уже скрытой задачи — no-op.
  Future<void> completeTask(String id) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final all = await _allTasks();
      final current = all.where((t) => t.id == id).firstOrNull;
      if (current == null || current.status != TaskStatus.active) return;
      if (!canClose(id, all)) {
        final blockers = activeDescendants(id, all);
        throw StateError(
            'Задача имеет активных потомков: ${blockers.map((t) => t.title).join(', ')}');
      }
      await (db.update(db.tasks)..where((t) => t.id.equals(id))).write(
        TasksCompanion(
          status: const Value('done'),
          completedAt: Value(_ms(now)),
          updatedAt: Value(_ms(now)),
        ),
      );
      await _log(id, 'upsert', null, now);
      await _spawnRecurrences(all, {id}, const {}, now);
    });
    _writes.notify();
  }

  /// Применение плана закрытия родителя (FR-4): каскад + отвязка,
  /// одной атомарной транзакции. Повторения создаются только для активных
  /// закрываемых задач; отвязанные поддеревья в новую серию не попадают.
  Future<void> completeWithPlan(String parentId, CloseParentPlan plan) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final all = await _allTasks();
      final byId = {for (final t in all) t.id: t};
      if (byId[parentId]?.status != TaskStatus.active) return;
      final error = plan.validate(parentId, all);
      if (error != null) throw StateError(error);

      final closeIds = plan.allCloseTargets(all)..add(parentId);
      final activeCloseIds =
          closeIds.where((id) => byId[id]?.status == TaskStatus.active).toSet();
      for (final id in activeCloseIds) {
        await (db.update(db.tasks)..where((t) => t.id.equals(id))).write(
          TasksCompanion(
            status: const Value('done'),
            completedAt: Value(_ms(now)),
            updatedAt: Value(_ms(now)),
          ),
        );
        await _log(id, 'upsert', null, now);
      }
      for (final id in plan.detachIds) {
        await (db.update(db.tasks)..where((t) => t.id.equals(id))).write(
          TasksCompanion(
            parentId: const Value(null),
            updatedAt: Value(_ms(now)),
          ),
        );
        await _log(id, 'upsert', null, now);
      }
      await _spawnRecurrences(all, activeCloseIds, plan.detachIds, now);
    });
    _writes.notify();
  }

  /// FR-12: создаёт следующий экземпляр каждой независимой серии.
  /// Если повторяющийся родитель закрыт каскадно, его повторяющиеся потомки
  /// копируются вместе с его деревом и отдельно второй раз не создаются.
  Future<void> _spawnRecurrences(
    List<TaskItem> all,
    Set<String> closedIds,
    Set<String> detachIds,
    DateTime now,
  ) async {
    final byId = {for (final t in all) t.id: t};
    final excluded = <String>{};
    for (final id in detachIds) {
      excluded.add(id);
      excluded.addAll(descendantsOf(id, all).map((t) => t.id));
    }

    bool hasClosedRecurringAncestor(TaskItem task) {
      var parentId = task.parentId;
      while (parentId != null) {
        final parent = byId[parentId];
        if (parent == null) return false;
        if (closedIds.contains(parent.id) && parent.isRecurring) return true;
        parentId = parent.parentId;
      }
      return false;
    }

    final roots = all.where((t) =>
        closedIds.contains(t.id) &&
        t.status == TaskStatus.active &&
        t.isRecurring &&
        !excluded.contains(t.id) &&
        !hasClosedRecurringAncestor(t));
    for (final root in roots) {
      await _cloneNextInstance(root, all, closedIds, excluded, now);
    }
  }

  /// Копирует серию и её поддерево. Все даты сдвигаются на один delta,
  /// поэтому подготовительные задачи сохраняют относительные сроки.
  Future<void> _cloneNextInstance(
    TaskItem root,
    List<TaskItem> all,
    Set<String> closedIds,
    Set<String> excluded,
    DateTime now,
  ) async {
    final unit = root.recurrenceUnit!;
    final anchor = root.scheduledAt ?? root.deadline;
    _validateRecurrence(unit, root.recurrenceInterval, anchor);
    final nextAnchor =
        nextRecurrenceDate(anchor!, unit, root.recurrenceInterval);
    final delta = nextAnchor.difference(anchor);
    final nodes = [
      root,
      ...descendantsOf(root.id, all).where((t) => !excluded.contains(t.id)),
    ];
    final newIds = {for (final old in nodes) old.id: _uuid.v4()};
    DateTime? shifted(DateTime? value) => value?.add(delta);

    for (final old in nodes) {
      final newId = newIds[old.id]!;
      final newParentId = newIds[old.parentId] ??
          (identical(old, root) && !closedIds.contains(old.parentId)
              ? old.parentId
              : null);
      final timestamp = now.add(Duration(milliseconds: nodes.indexOf(old)));
      await db.into(db.tasks).insert(TasksCompanion(
            id: Value(newId),
            title: Value(old.title),
            notes: Value(old.notes),
            status: const Value('active'),
            priority: Value(old.priority),
            effort: Value(old.effort),
            deadline: Value(shifted(old.deadline) == null
                ? null
                : _ms(shifted(old.deadline)!)),
            scheduledAt: Value(shifted(old.scheduledAt) == null
                ? null
                : _ms(shifted(old.scheduledAt)!)),
            durationMin: Value(old.durationMin),
            parentId: Value(newParentId),
            prepForId: const Value(null),
            projectId: Value(old.projectId),
            allDay: Value(old.allDay),
            recurrenceUnit: Value(old.recurrenceUnit?.name),
            recurrenceInterval: Value(old.recurrenceInterval),
            createdAt: Value(_ms(timestamp)),
            updatedAt: Value(_ms(timestamp)),
          ));

      final oldTags = await (db.select(db.taskTags)
            ..where((link) => link.taskId.equals(old.id)))
          .get();
      for (final link in oldTags) {
        await db.into(db.taskTags).insert(
            TaskTagsCompanion(taskId: Value(newId), tagId: Value(link.tagId)));
      }
      final oldReminders = await (db.select(db.reminders)
            ..where((reminder) => reminder.taskId.equals(old.id)))
          .get();
      for (final reminder in oldReminders) {
        await db.into(db.reminders).insert(RemindersCompanion(
              id: Value(_uuid.v4()),
              taskId: Value(newId),
              offsetMin: Value(reminder.offsetMin),
              kind: Value(reminder.kind),
            ));
      }
      await _log(newId, 'upsert', null, timestamp);
    }
  }

  /// Все id поддерева, включая корни. Множество найденных id также
  /// защищает обход от цикла при повреждённых данных.
  Future<Set<String>> _subtreeIds(Set<String> roots) async {
    final found = <String>{};
    var frontier = roots.difference(found);
    while (frontier.isNotEmpty) {
      found.addAll(frontier);
      final children = await (db.select(db.tasks)
            ..where((t) => t.parentId.isIn(frontier)))
          .get();
      frontier = children.map((t) => t.id).toSet().difference(found);
    }
    return found;
  }

  /// Удаляет активные задачи во всех поддеревьях [roots]. Корни из
  /// [alwaysDelete] удаляются даже если уже выполнены. Остальные
  /// выполненные/отменённые задачи сохраняются и отвязываются от удалённых
  /// родителей, поэтому в архиве не остаётся битых ссылок (FR-4, FR-9).
  Future<void> _deleteActiveTrees(Set<String> roots, DateTime now,
      {Set<String> alwaysDelete = const {}}) async {
    if (roots.isEmpty) return;
    final treeIds = await _subtreeIds(roots);
    final rows =
        await (db.select(db.tasks)..where((t) => t.id.isIn(treeIds))).get();
    final deleteIds = rows
        .where((t) => t.status == 'active' || alwaysDelete.contains(t.id))
        .map((t) => t.id)
        .toSet();
    if (deleteIds.isEmpty) return;

    final retained = rows
        .where((t) =>
            !deleteIds.contains(t.id) &&
            t.parentId != null &&
            deleteIds.contains(t.parentId))
        .toList();
    for (final task in retained) {
      await (db.update(db.tasks)..where((t) => t.id.equals(task.id))).write(
        TasksCompanion(parentId: const Value(null), updatedAt: Value(_ms(now))),
      );
      await _log(task.id, 'upsert', null, now);
    }
    await (db.delete(db.taskTags)..where((x) => x.taskId.isIn(deleteIds))).go();
    await (db.delete(db.reminders)..where((x) => x.taskId.isIn(deleteIds)))
        .go();
    await (db.delete(db.tasks)..where((x) => x.id.isIn(deleteIds))).go();
    for (final taskId in deleteIds) {
      await _log(taskId, 'delete', null, now);
    }
  }

  /// Окончательное удаление задачи (FR-9): активные потомки удаляются
  /// вместе с ней, выполненные сохраняются в архиве и отвязываются.
  /// [cascade] == false оставлено для точечной автоочистки архива.
  Future<void> deleteTask(String id, {bool cascade = true}) async {
    final now = DateTime.now();
    await db.transaction(() async {
      if (cascade) {
        await _deleteActiveTrees({id}, now, alwaysDelete: {id});
        return;
      }
      await (db.delete(db.taskTags)..where((x) => x.taskId.equals(id))).go();
      await (db.delete(db.reminders)..where((x) => x.taskId.equals(id))).go();
      await (db.update(db.tasks)..where((x) => x.parentId.equals(id))).write(
        TasksCompanion(parentId: const Value(null), updatedAt: Value(_ms(now))),
      );
      await (db.delete(db.tasks)..where((x) => x.id.equals(id))).go();
      await _log(id, 'delete', null, now);
    });
    _writes.notify();
  }

  /// Восстановить задачу из архива (FR-9). Исторические названия пулов
  /// сохраняются как метаданные и не превращаются обратно в живые связи.
  Future<void> restoreTask(String id) async {
    final now = DateTime.now();
    await (db.update(db.tasks)..where((t) => t.id.equals(id))).write(
      TasksCompanion(
        status: const Value('active'),
        completedAt: const Value(null),
        updatedAt: Value(_ms(now)),
      ),
    );
    await _log(id, 'upsert', null, now);
    _writes.notify();
  }

  /// Скрытые (выполненные/отменённые) задачи для архива (FR-9).
  Stream<List<TaskItem>> watchArchived() => (db.select(db.tasks)
        ..where((t) => t.status.equals('active').not())
        ..orderBy([(t) => OrderingTerm.desc(t.completedAt)]))
      .watch()
      .map((rows) => rows.map(toDomain).toList());

  /// Автоочистка архива (FR-9): окончательно удалить задачи,
  /// завершённые раньше N дней назад. Активные потомки не затрагиваются.
  Future<void> purgeArchived(int olderThanDays) async {
    final cutoff = _ms(DateTime.now().subtract(Duration(days: olderThanDays)));
    final rows = await (db.select(db.tasks)
          ..where((t) =>
              t.status.equals('active').not() &
              t.completedAt.isSmallerThanValue(cutoff)))
        .get();
    for (final r in rows) {
      await deleteTask(r.id, cascade: false);
    }
  }

  // --- пулы: проекты и теги (FR-3.1) -------------------------------------

  /// Архивация проекта без обработки задач (когда активных задач нет).
  Future<void> archiveProject(String id) async {
    final now = DateTime.now();
    await (db.update(db.projects)..where((p) => p.id.equals(id))).write(
      ProjectsCompanion(archived: const Value(true)),
    );
    await _log('project:$id', 'upsert', {'archived': true}, now);
    _writes.notify();
  }

  /// Вернуть проект из архива.
  Future<void> unarchiveProject(String id) async {
    final now = DateTime.now();
    await (db.update(db.projects)..where((p) => p.id.equals(id))).write(
      ProjectsCompanion(archived: const Value(false)),
    );
    await _log('project:$id', 'upsert', {'archived': false}, now);
    _writes.notify();
  }

  /// Закрытие проекта по аналогии с закрытием родительской задачи (FR-4):
  /// для каждой активной задачи проекта выбирается действие — закрыть
  /// ([closeIds]) или отвязать в общий пул ([detachIds]); затем проект
  /// уходит в архив. Если активная задача не обработана — StateError.
  Future<void> closeProject(String id,
      {required Set<String> closeIds, required Set<String> detachIds}) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final active = await (db.select(db.tasks)
            ..where((t) => t.projectId.equals(id) & t.status.equals('active')))
          .get();
      final unhandled = active
          .where((t) => !closeIds.contains(t.id) && !detachIds.contains(t.id));
      if (unhandled.isNotEmpty) {
        throw StateError('Не обработаны задачи проекта: '
            '${unhandled.map((t) => t.title).join(', ')}');
      }
      final all = await _allTasks();
      final parentDetachIds = <String>{
        for (final parentId in closeIds)
          for (final candidate in all)
            if (candidate.parentId == parentId &&
                candidate.status == TaskStatus.active &&
                !closeIds.contains(candidate.id))
              candidate.id,
      };
      final idsToWrite = <String>{
        ...active.map((row) => row.id),
        ...parentDetachIds,
      };
      for (final taskId in idsToWrite) {
        final closing = closeIds.contains(taskId);
        await (db.update(db.tasks)..where((x) => x.id.equals(taskId))).write(
          TasksCompanion(
            status: closing ? const Value('done') : const Value.absent(),
            completedAt: closing ? Value(_ms(now)) : const Value.absent(),
            parentId: parentDetachIds.contains(taskId)
                ? const Value(null)
                : const Value.absent(),
            projectId: detachIds.contains(taskId)
                ? const Value(null)
                : const Value.absent(),
            updatedAt: Value(_ms(now)),
          ),
        );
        await _log(taskId, 'upsert', null, now);
      }
      await (db.update(db.projects)..where((p) => p.id.equals(id))).write(
        ProjectsCompanion(archived: const Value(true)),
      );
      await _log('project:$id', 'upsert', {'archived': true}, now);
    });
    _writes.notify();
  }

  /// Добавляет название удалённого пула в снимок истории без дубликатов.
  Future<void> _appendHistoryLabel(Task row, String label, DateTime now,
      {bool clearProject = false}) async {
    final labels = [..._historyLabelsFromJson(row.historyLabels)];
    if (!labels.contains(label)) labels.add(label);
    await (db.update(db.tasks)..where((t) => t.id.equals(row.id))).write(
      TasksCompanion(
        historyLabels: Value(jsonEncode(labels)),
        projectId: clearProject ? const Value(null) : const Value.absent(),
        updatedAt: Value(_ms(now)),
      ),
    );
    await _log(row.id, 'upsert', null, now);
  }

  /// Окончательное удаление проекта (FR-3.1): активные задачи удаляются
  /// или отвязываются по выбору пользователя. Выполненные остаются в архиве
  /// и получают снимок названия проекта перед удалением живой связи.
  Future<void> deleteProject(String id,
      {required PoolActiveAction activeAction}) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final project = await (db.select(db.projects)
            ..where((p) => p.id.equals(id)))
          .getSingleOrNull();
      if (project == null) return;
      final direct = await (db.select(db.tasks)
            ..where((t) => t.projectId.equals(id)))
          .get();
      final active = direct.where((t) => t.status == 'active').toList();
      if (activeAction == PoolActiveAction.delete) {
        await _deleteActiveTrees(active.map((t) => t.id).toSet(), now);
      } else {
        for (final task in active) {
          await (db.update(db.tasks)..where((t) => t.id.equals(task.id))).write(
            TasksCompanion(
                projectId: const Value(null), updatedAt: Value(_ms(now))),
          );
          await _log(task.id, 'upsert', null, now);
        }
      }
      for (final task in direct.where((t) => t.status != 'active')) {
        await _appendHistoryLabel(task, project.name, now, clearProject: true);
      }
      await (db.delete(db.projects)..where((p) => p.id.equals(id))).go();
      await _log('project:$id', 'delete', null, now);
    });
    _writes.notify();
  }

  /// Окончательное удаление тега (FR-3.1): активные задачи удаляются
  /// или отвязываются по выбору пользователя. У выполненных сохраняется
  /// историческая метка с именем тега, хотя сам тег исчезает.
  Future<void> deleteTag(String id,
      {required PoolActiveAction activeAction}) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final tag = await (db.select(db.tags)..where((t) => t.id.equals(id)))
          .getSingleOrNull();
      if (tag == null) return;
      final links = await (db.select(db.taskTags)
            ..where((t) => t.tagId.equals(id)))
          .get();
      final directIds = links.map((t) => t.taskId).toSet();
      final direct = directIds.isEmpty
          ? <Task>[]
          : await (db.select(db.tasks)..where((t) => t.id.isIn(directIds)))
              .get();
      if (activeAction == PoolActiveAction.delete) {
        final activeRoots =
            direct.where((t) => t.status == 'active').map((t) => t.id).toSet();
        await _deleteActiveTrees(activeRoots, now);
      }
      for (final task in direct.where((t) => t.status != 'active')) {
        await _appendHistoryLabel(task, '#${tag.name}', now);
      }
      await (db.delete(db.taskTags)..where((x) => x.tagId.equals(id))).go();
      await (db.delete(db.tags)..where((t) => t.id.equals(id))).go();
      await _log('tag:$id', 'delete', null, now);
    });
    _writes.notify();
  }

  /// Создание пула со страницы пулов (FR-3.4). Имя уникально в своём
  /// виде пулов (уникальный индекс), дубликат — понятная ошибка.
  Future<String> createProject(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw StateError('Имя проекта не может быть пустым');
    final now = DateTime.now();
    final id = await _ensureProject(trimmed, now);
    await _log('project:$id', 'upsert', {'name': trimmed}, now);
    _writes.notify();
    return id;
  }

  /// Создание тега со страницы пулов (FR-3.4).
  Future<String> createTag(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw StateError('Имя тега не может быть пустым');
    final now = DateTime.now();
    final id = await _ensureTag(trimmed, now);
    await _log('tag:$id', 'upsert', {'name': trimmed}, now);
    _writes.notify();
    return id;
  }

  /// Переименование проекта (FR-3.4). Задачи не трогаются — ссылка по id.
  Future<void> renameProject(String id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw StateError('Имя проекта не может быть пустым');
    final now = DateTime.now();
    await (db.update(db.projects)..where((p) => p.id.equals(id))).write(
      ProjectsCompanion(name: Value(trimmed)),
    );
    await _log('project:$id', 'upsert', {'name': trimmed}, now);
    _writes.notify();
  }

  /// Переименование тега (FR-3.4).
  Future<void> renameTag(String id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw StateError('Имя тега не может быть пустым');
    final now = DateTime.now();
    await (db.update(db.tags)..where((t) => t.id.equals(id))).write(
      TagsCompanion(name: Value(trimmed)),
    );
    await _log('tag:$id', 'upsert', {'name': trimmed}, now);
    _writes.notify();
  }

  /// Бонус пула к фокус-скору его задач (FR-3.3): >0 — задачи пула
  /// важнее, <0 — менее важны, 0 — без изменений.
  Future<void> setProjectBonus(String id, int bonus) async {
    await (db.update(db.projects)..where((p) => p.id.equals(id))).write(
      ProjectsCompanion(scoreBonus: Value(bonus)),
    );
    await _log('project:$id', 'upsert', {'score_bonus': bonus}, DateTime.now());
    _writes.notify();
  }

  /// Бонус тега к фокус-скору (FR-3.3).
  Future<void> setTagBonus(String id, int bonus) async {
    await (db.update(db.tags)..where((t) => t.id.equals(id))).write(
      TagsCompanion(scoreBonus: Value(bonus)),
    );
    await _log('tag:$id', 'upsert', {'score_bonus': bonus}, DateTime.now());
    _writes.notify();
  }

  /// Ручной порядок пулов на странице «Пулы» (FR-3.4): [ids] — новый
  /// порядок; позиция в списке становится sortIndex.
  Future<void> reorderProjects(List<String> ids) => _reorderPools(
        ids,
        (id, i) => (db.update(db.projects)..where((p) => p.id.equals(id)))
            .write(ProjectsCompanion(sortIndex: Value(i))),
        (id) => 'project:$id',
      );

  /// Ручной порядок тегов (FR-3.4).
  Future<void> reorderTags(List<String> ids) => _reorderPools(
        ids,
        (id, i) => (db.update(db.tags)..where((t) => t.id.equals(id)))
            .write(TagsCompanion(sortIndex: Value(i))),
        (id) => 'tag:$id',
      );

  Future<void> _reorderPools(
      List<String> ids,
      Future<void> Function(String id, int index) write,
      String Function(String id) logKey) async {
    final now = DateTime.now();
    await db.transaction(() async {
      for (var i = 0; i < ids.length; i++) {
        await write(ids[i], i);
        await _log(logKey(ids[i]), 'upsert', {'sort_index': i}, now);
      }
    });
    _writes.notify();
  }

  /// Ручное смещение скоринга (FR-6.3): [offset] > 0 — буст, < 0 — дебуст,
  /// действует до [until] (null — снять смещение). UI получает offset из
  /// доменной функции offsetForPosition (перетаскивание в очереди) или
  /// использует фиксированный focusSnoozeOffset (кнопка «Отложить» у
  /// фокус-задачи).
  Future<void> setScoreOffset(String id, double offset, DateTime? until) async {
    final now = DateTime.now();
    await (db.update(db.tasks)..where((t) => t.id.equals(id))).write(
      TasksCompanion(
        scoreOffset: Value(until == null ? 0 : offset),
        scoreOffsetUntil: Value(until == null ? null : _ms(until)),
        updatedAt: Value(_ms(now)),
      ),
    );
    await _log(id, 'upsert', null, now);
    _writes.notify();
  }

  // --- internals ---------------------------------------------------------

  Future<String> _ensureTag(String name, DateTime now) async {
    final existing = await (db.select(db.tags)
          ..where((t) => t.name.equals(name)))
        .getSingleOrNull();
    if (existing != null) return existing.id;
    final id = _uuid.v4();
    await db.into(db.tags).insert(TagsCompanion(
        id: Value(id), name: Value(name), createdAt: Value(_ms(now))));
    return id;
  }

  Future<String> _ensureProject(String name, DateTime now) async {
    final existing = await (db.select(db.projects)
          ..where((p) => p.name.equals(name)))
        .getSingleOrNull();
    if (existing != null) return existing.id;
    final id = _uuid.v4();
    await db.into(db.projects).insert(ProjectsCompanion(
        id: Value(id), name: Value(name), createdAt: Value(_ms(now))));
    return id;
  }

  Future<List<TaskItem>> _allTasks() async =>
      (await db.select(db.tasks).get()).map(toDomain).toList();

  Future<void> _log(String taskId, String op, Object? payload, DateTime now) {
    return db.into(db.changeLogs).insert(ChangeLogsCompanion(
          taskId: Value(taskId),
          op: Value(op),
          payload: Value(payload == null ? null : jsonEncode(payload)),
          at: Value(_ms(now)),
        ));
  }
}

/// Задачи конкретного подпула (FR-3).
final poolTasksProvider = StreamProvider.autoDispose
    .family<List<TaskItem>, ({String? projectId, String? tagId})>((ref, key) {
  return ref
      .watch(tasksRepositoryProvider)
      .watchPool(projectId: key.projectId, tagId: key.tagId);
});

/// Фокус-задача конкретного подпула (FR-3).
final poolFocusProvider = Provider.autoDispose
    .family<TaskItem?, ({String? projectId, String? tagId})>((ref, key) {
  final queue = ref.watch(poolQueueProvider(key));
  return queue.isEmpty ? null : queue.first;
});

/// Отображаемый порядок задач пула — фокус-очередь (FR-3.2): чем ближе
/// задача к фокусной, тем выше в списке. Ручное перетаскивание меняет
/// score offset задачи, порядок пересчитывается сам.
final poolQueueProvider = Provider.autoDispose
    .family<List<TaskItem>, ({String? projectId, String? tagId})>((ref, key) {
  final tasks = ref.watch(poolTasksProvider(key)).value ?? const <TaskItem>[];
  return focusQueue(withPoolBonuses(tasks, ref), ref.watch(focusClockProvider),
      cfg: ref.watch(focusConfigProvider));
});

/// Архив: скрытые выполненные/отменённые задачи (FR-9).
final archivedTasksProvider = StreamProvider<List<TaskItem>>(
  (ref) => ref.watch(tasksRepositoryProvider).watchArchived(),
);
