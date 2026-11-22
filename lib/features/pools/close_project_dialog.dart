import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/db/database.dart' show Project;
import '../../data/tasks_repository.dart';
import '../../domain/models.dart';

/// Диалог закрытия проекта с активными задачами (FR-3.1) — по аналогии
/// с закрытием родительской задачи (FR-4): для каждой активной задачи
/// выбирается действие (закрыть / отвязать в общий пул), затем проект
/// уходит в архив. Адаптивно (§5.4): диалог на desktop, sheet на mobile.
Future<void> showCloseProjectDialog(
  BuildContext context,
  WidgetRef ref,
  Project project,
) async {
  final repo = ref.read(tasksRepositoryProvider);
  final active = (ref.read(activeTasksProvider).value ?? const <TaskItem>[])
      .where((t) => t.projectId == project.id)
      .toList();

  if (active.isEmpty) {
    await repo.archiveProject(project.id);
    return;
  }

  final choices = <String, String>{}; // taskId -> 'close' | 'detach'

  // ВАЖНО: pop — на контексте самого диалога [dctx] (см. close_parent_dialog).
  Widget content(BuildContext dctx, StateSetter setState) {
    final allChosen = choices.length == active.length;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Завершить проект «${project.name}»?',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        const Text(
            'В проекте есть активные задачи. Выберите действие для каждой:'),
        const SizedBox(height: 8),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final t in active)
                Card(
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: Text(t.title,
                            style: Theme.of(context).textTheme.bodyLarge),
                      ),
                      RadioListTile<String>(
                        dense: true,
                        title: const Text('Закрыть задачу'),
                        value: 'close',
                        // ignore: deprecated_member_use
                        groupValue: choices[t.id],
                        // ignore: deprecated_member_use
                        onChanged: (v) =>
                            setState(() => choices[t.id] = v!),
                      ),
                      RadioListTile<String>(
                        dense: true,
                        title: const Text('Отвязать в общий пул'),
                        value: 'detach',
                        // ignore: deprecated_member_use
                        groupValue: choices[t.id],
                        // ignore: deprecated_member_use
                        onChanged: (v) =>
                            setState(() => choices[t.id] = v!),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton(
              onPressed: () => Navigator.of(dctx).pop(false),
              child: const Text('Отмена'),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed:
                  allChosen ? () => Navigator.of(dctx).pop(true) : null,
              child: const Text('Завершить проект'),
            ),
          ],
        ),
      ],
    );
  }

  final wide = MediaQuery.sizeOf(context).width >= 720;
  bool? confirmed;
  if (wide) {
    confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        content: SizedBox(
          width: 480,
          child:
              StatefulBuilder(builder: (_, setState) => content(dctx, setState)),
        ),
      ),
    );
  } else {
    confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (dctx) => Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 16,
          bottom: MediaQuery.viewInsetsOf(dctx).bottom + 16,
        ),
        child:
            StatefulBuilder(builder: (_, setState) => content(dctx, setState)),
      ),
    );
  }

  if (confirmed == true) {
    final close = choices.entries
        .where((e) => e.value == 'close')
        .map((e) => e.key)
        .toSet();
    final detach = choices.entries
        .where((e) => e.value == 'detach')
        .map((e) => e.key)
        .toSet();
    await repo.closeProject(project.id, closeIds: close, detachIds: detach);
  }
}
