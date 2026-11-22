import 'models.dart';

/// Правила дерева задач (FR-4). Чистые функции над списком задач.

/// Все потомки задачи [rootId] (любой глубины), в порядке обхода.
List<TaskItem> descendantsOf(String rootId, List<TaskItem> all) {
  final byParent = <String?, List<TaskItem>>{};
  for (final t in all) {
    byParent.putIfAbsent(t.parentId, () => []).add(t);
  }
  final result = <TaskItem>[];
  final queue = [rootId];
  while (queue.isNotEmpty) {
    final current = queue.removeAt(0);
    for (final child in byParent[current] ?? const <TaskItem>[]) {
      result.add(child);
      queue.add(child.id);
    }
  }
  return result;
}

/// Активные потомки — блокираторы закрытия родителя.
List<TaskItem> activeDescendants(String rootId, List<TaskItem> all) =>
    descendantsOf(rootId, all)
        .where((t) => t.status == TaskStatus.active)
        .toList();

/// Инвариант закрытия: родителя нельзя закрыть при живых потомках.
bool canClose(String taskId, List<TaskItem> all) =>
    activeDescendants(taskId, all).isEmpty;

/// Проверка цикла: нельзя назначить [newParentId] родителем задачи [childId],
/// если newParent — сам child или один из его потомков.
bool wouldCreateCycle(
  String childId,
  String newParentId,
  List<TaskItem> all,
) {
  if (childId == newParentId) return true;
  return descendantsOf(childId, all).any((t) => t.id == newParentId);
}

/// План закрытия родителя (FR-4): часть потомков закрыть каскадно,
/// часть — отвязать в общий пул. Выполняется атомарной транзакцией.
class CloseParentPlan {
  /// Потомки, выбранные для каскадного закрытия (закрываются со своими
  /// поддеревьями).
  final Set<String> cascadeCloseIds;

  /// Потомки, выбранные для отвязки (parentId -> null, уходят в общий пул).
  final Set<String> detachIds;

  const CloseParentPlan({
    this.cascadeCloseIds = const {},
    this.detachIds = const {},
  });

  /// Все задачи, которых план закроет (выбранные + их поддеревья).
  Set<String> allCloseTargets(List<TaskItem> all) {
    final targets = <String>{};
    for (final id in cascadeCloseIds) {
      targets.add(id);
      targets.addAll(descendantsOf(id, all).map((t) => t.id));
    }
    return targets;
  }

  /// null, если план валиден: после его применения у родителя [parentId]
  /// не останется активных привязанных потомков. Иначе — текст ошибки.
  String? validate(String parentId, List<TaskItem> all) {
    final handled = allCloseTargets(all);
    // Отвязанный узел уносит всё своё поддерево — его потомки больше
    // не привязаны к родителю.
    for (final id in detachIds) {
      handled.add(id);
      handled.addAll(descendantsOf(id, all).map((t) => t.id));
    }
    final unhandled = activeDescendants(parentId, all)
        .where((t) => !handled.contains(t.id))
        .toList();
    if (unhandled.isEmpty) return null;
    return 'Активные потомки без обработки: '
        '${unhandled.map((t) => t.title).join(', ')}';
  }
}
