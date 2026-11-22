import 'models.dart';

/// Правила событий и подготовительных задач (FR-5). Чистые функции.

/// Сдвиг события: дедлайны всех подготовительных задач пересчитываются
/// на новое время начала. Возвращает обновлённые копии подготовительных задач.
List<TaskItem> shiftEvent(
  DateTime newStart,
  List<TaskItem> prepTasks,
  DateTime now,
) {
  return [
    for (final t in prepTasks)
      t.copyWith(
        deadline: () => newStart,
        updatedAt: now,
        version: t.version + 1,
      ),
  ];
}

/// Завершение/отмена события: подготовительные задачи не удаляются,
/// их дедлайн снимается, приоритет сохраняется.
List<TaskItem> releasePrepTasks(List<TaskItem> prepTasks, DateTime now) {
  return [
    for (final t in prepTasks)
      t.copyWith(
        deadline: () => null,
        prepForId: () => null,
        updatedAt: now,
        version: t.version + 1,
      ),
  ];
}
