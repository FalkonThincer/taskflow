// Доменные модели (DTO). Не зависят от Flutter и БД.

import 'recurrence.dart';

enum TaskStatus { active, done, cancelled }

class TaskItem {
  final String id;
  final String title;
  final String notes;
  final TaskStatus status;

  /// 1..5, 5 — выше.
  final int priority;

  /// 1..5, 5 — тяжелее.
  final int effort;
  final DateTime? deadline;

  /// Время начала события; != null => задача является событием.
  final DateTime? scheduledAt;
  final int? durationMin;
  final String? parentId;
  final String? prepForId;
  final String? projectId;
  final int snoozedCount;
  final DateTime? boostUntil;
  final DateTime? boostedAt;

  /// «Отложить до» (legacy, заменено ручным смещением score offset, FR-6.3).
  final DateTime? snoozedUntil;

  /// Ручное смещение скоринга (FR-6.3): положительное — буст,
  /// отрицательное — дебуст. Действует до [scoreOffsetUntil].
  final double scoreOffset;
  final DateTime? scoreOffsetUntil;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? completedAt;
  final int version;

  /// Бонус пулов к фокус-скору (FR-3.3): сумма бонусов проекта и тегов
  /// задачи. Не хранится в БД — вычисляется провайдером при построении
  /// очереди; вне очереди всегда 0.
  final double poolBonus;

  /// FR-5.2: «дата без времени». Дедлайн — до конца дня (хранится 23:59),
  /// событие — на весь день (хранится 00:00).
  final bool allDay;

  /// FR-12: правило повторения. NULL — разовая задача.
  final RecurrenceUnit? recurrenceUnit;
  final int recurrenceInterval;

  /// Названия удалённых пулов, сохранённые для истории (FR-9).
  /// Это снимок, а не живые ссылки: восстановление задачи не возвращает пул.
  final List<String> historyLabels;

  const TaskItem({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    this.notes = '',
    this.status = TaskStatus.active,
    this.priority = 3,
    this.effort = 3,
    this.deadline,
    this.scheduledAt,
    this.durationMin,
    this.parentId,
    this.prepForId,
    this.projectId,
    this.snoozedCount = 0,
    this.boostUntil,
    this.boostedAt,
    this.snoozedUntil,
    this.scoreOffset = 0,
    this.scoreOffsetUntil,
    this.completedAt,
    this.version = 1,
    this.poolBonus = 0,
    this.allDay = false,
    this.recurrenceUnit,
    this.recurrenceInterval = 1,
    this.historyLabels = const [],
  });

  bool get isEvent => scheduledAt != null;
  bool get isRecurring => recurrenceUnit != null;

  /// Буст (FR-6.3): поднять задачу в очереди на [offset] до [until].
  TaskItem applyBoost(double offset, DateTime until) => copyWith(
        scoreOffset: offset,
        scoreOffsetUntil: () => until,
      );

  /// Дебуст (FR-6.3): опустить задачу в очереди на [offset] до [until].
  TaskItem applyDeboost(double offset, DateTime until) =>
      applyBoost(-offset.abs(), until);

  /// Снять ручное смещение.
  TaskItem clearScoreOffset() =>
      copyWith(scoreOffset: 0, scoreOffsetUntil: () => null);

  TaskItem copyWith({
    String? title,
    String? notes,
    TaskStatus? status,
    int? priority,
    int? effort,
    DateTime? Function()? deadline,
    DateTime? Function()? scheduledAt,
    int? durationMin,
    String? Function()? parentId,
    String? Function()? prepForId,
    String? Function()? projectId,
    int? snoozedCount,
    DateTime? Function()? boostUntil,
    DateTime? Function()? boostedAt,
    DateTime? Function()? snoozedUntil,
    double? scoreOffset,
    DateTime? Function()? scoreOffsetUntil,
    DateTime? updatedAt,
    DateTime? Function()? completedAt,
    int? version,
    double? poolBonus,
    bool? allDay,
    RecurrenceUnit? Function()? recurrenceUnit,
    int? recurrenceInterval,
    List<String>? historyLabels,
  }) {
    return TaskItem(
      id: id,
      title: title ?? this.title,
      notes: notes ?? this.notes,
      status: status ?? this.status,
      priority: priority ?? this.priority,
      effort: effort ?? this.effort,
      deadline: deadline != null ? deadline() : this.deadline,
      scheduledAt: scheduledAt != null ? scheduledAt() : this.scheduledAt,
      durationMin: durationMin ?? this.durationMin,
      parentId: parentId != null ? parentId() : this.parentId,
      prepForId: prepForId != null ? prepForId() : this.prepForId,
      projectId: projectId != null ? projectId() : this.projectId,
      snoozedCount: snoozedCount ?? this.snoozedCount,
      boostUntil: boostUntil != null ? boostUntil() : this.boostUntil,
      boostedAt: boostedAt != null ? boostedAt() : this.boostedAt,
      snoozedUntil: snoozedUntil != null ? snoozedUntil() : this.snoozedUntil,
      scoreOffset: scoreOffset ?? this.scoreOffset,
      scoreOffsetUntil:
          scoreOffsetUntil != null ? scoreOffsetUntil() : this.scoreOffsetUntil,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      completedAt: completedAt != null ? completedAt() : this.completedAt,
      version: version ?? this.version,
      poolBonus: poolBonus ?? this.poolBonus,
      allDay: allDay ?? this.allDay,
      recurrenceUnit:
          recurrenceUnit != null ? recurrenceUnit() : this.recurrenceUnit,
      recurrenceInterval: recurrenceInterval ?? this.recurrenceInterval,
      historyLabels: historyLabels ?? this.historyLabels,
    );
  }
}
