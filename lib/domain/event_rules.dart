import 'models.dart';

/// Правила событий и подготовительных задач (FR-5). Чистые функции.

/// Сдвиг события (FR-4.1): начало события — верхняя граница дедлайнов
/// подготовительных задач. Поджимаются только те, чей дедлайн позже
/// нового начала; более ранние дедлайны сохраняются.
List<TaskItem> shiftEvent(
  DateTime newStart,
  List<TaskItem> prepTasks,
  DateTime now,
) {
  return [
    for (final t in prepTasks)
      if (t.deadline == null || t.deadline!.isAfter(newStart))
        t.copyWith(
          deadline: () => newStart,
          updatedAt: now,
          version: t.version + 1,
        )
      else
        t,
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
