import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/tasks_repository.dart';
import '../../domain/models.dart';
import '../../ui/format.dart';
import '../common/close_parent_dialog.dart';
import '../common/task_widgets.dart';
import '../task_edit/task_edit_page.dart';

/// Окно задачи поверх приложения: просмотр + редактирование параметров
/// на месте (название, приоритет, трудоёмкость, дедлайн). Карандаш
/// в правом верхнем углу сразу открывает полный редактор.
Future<void> showTaskDialog(BuildContext context, String id) {
  return showDialog(
    context: context,
    builder: (_) => Dialog(
      // На телефоне стандартные отступы (40) съедают треть ширины —
      // делаем окно почти во весь экран (§5.4).
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 760),
        child: TaskDetailView(id: id),
      ),
    ),
  );
}

/// Содержимое окна задачи (без Scaffold — встраивается в диалог).
class TaskDetailView extends ConsumerWidget {
  final String id;

  const TaskDetailView({super.key, required this.id});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final task = ref.watch(taskProvider(id)).value;
    final all = ref.watch(activeTasksProvider).value ?? const <TaskItem>[];
    final repo = ref.read(tasksRepositoryProvider);

    if (task == null) {
      return const Padding(
        padding: EdgeInsets.all(48),
        child: Center(child: Text('Задача не найдена')),
      );
    }

    final childrenByParent = <String?, List<TaskItem>>{};
    for (final t in all) {
      childrenByParent.putIfAbsent(t.parentId, () => []).add(t);
    }
    final children = childrenByParent[id] ?? const <TaskItem>[];

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // Кнопки над названием: на телефоне названию достаётся вся
              // ширина и оно переносится по строкам (§5.4).
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  IconButton(
                    icon: const Icon(Icons.edit_outlined),
                    tooltip: 'Полный редактор',
                    onPressed: () => showTaskEditDialog(context, id: id),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: 'Закрыть окно',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              // Название редактируется на месте, переносится по строкам.
              InlineTitle(
                key: ValueKey(task.id),
                title: task.title,
                style: Theme.of(context).textTheme.titleLarge,
                onSave: (value) => repo.updateTask(task.copyWith(
                      title: value,
                      updatedAt: DateTime.now(),
                      version: task.version + 1,
                    )),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(16),
            children: [
              // Приоритет, трудоёмкость, дедлайн — по нажатию.
              EditableParams(task: task),
              if (task.notes.isNotEmpty) ...[
                const SizedBox(height: 12),
                // Описание читается не хуже чипов параметров (bodyLarge).
                Text(task.notes,
                    style: Theme.of(context).textTheme.bodyLarge),
              ],
              const SizedBox(height: 16),
              FilledButton.icon(
                icon: const Icon(Icons.check),
                label: const Text('Выполнено'),
                onPressed: () async {
                  try {
                    await repo.completeTask(id);
                    if (context.mounted) Navigator.of(context).pop();
                  } on StateError {
                    if (context.mounted) {
                      await showCloseParentDialog(context, ref, task);
                    }
                  }
                },
              ),
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      // Дочерняя задача события = подготовка к нему (FR-5).
                      task.isEvent
                          ? 'Подготовка к событию (${children.length})'
                          : 'Дочерние задачи (${children.length})',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.add),
                    tooltip: task.isEvent
                        ? 'Добавить шаг подготовки'
                        : 'Добавить дочернюю задачу',
                    onPressed: () =>
                        showTaskEditDialog(context, parentId: id),
                  ),
                ],
              ),
              if (children.isNotEmpty)
                ..._buildTree(context, id, childrenByParent, 0),
            ],
          ),
        ),
      ],
    );
  }

  List<Widget> _buildTree(
    BuildContext context,
    String parentId,
    Map<String?, List<TaskItem>> byParent,
    int depth,
  ) {
    final widgets = <Widget>[];
    for (final child in byParent[parentId] ?? const <TaskItem>[]) {
      widgets.add(Padding(
        padding: EdgeInsets.only(left: 16.0 * depth),
        child: ListTile(
          dense: true,
          leading: const Icon(Icons.subdirectory_arrow_right),
          title: Text(child.title),
          subtitle: child.deadline != null
              ? Text('до ${fmtDt(child.deadline)}')
              : null,
          onTap: () => showTaskDialog(context, child.id),
        ),
      ));
      widgets.addAll(_buildTree(context, child.id, byParent, depth + 1));
    }
    return widgets;
  }
}
