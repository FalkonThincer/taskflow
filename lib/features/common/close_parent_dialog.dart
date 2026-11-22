import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/tasks_repository.dart';
import '../../domain/models.dart';
import '../../domain/tree_rules.dart';

/// Диалог закрытия родителя с живыми потомками (FR-4).
/// Для каждого потомка выбирается действие: закрыть каскадно или отвязать
/// в общий пул. Родитель закрывается, только когда обработаны все потомки.
/// Адаптивно (§5.4): модальное окно на desktop, bottom sheet на mobile.
Future<void> showCloseParentDialog(
  BuildContext context,
  WidgetRef ref,
  TaskItem parent,
) async {
  final repo = ref.read(tasksRepositoryProvider);
  final active = ref.read(activeTasksProvider).value ?? const <TaskItem>[];
  final blockers = activeDescendants(parent.id, active);

  if (blockers.isEmpty) {
    await repo.completeTask(parent.id);
    return;
  }

  final choices = <String, String>{}; // taskId -> 'close' | 'detach'

  // ВАЖНО: pop вызывается на контексте самого диалога [dctx],
  // а не на внешнем context — иначе снимается корневой маршрут
  // (чёрный экран) и колбэк подтверждения никогда не выполняется.
  Widget content(BuildContext dctx, StateSetter setState) {
    final allChosen = choices.length == blockers.length;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Нельзя закрыть «${parent.title}»',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        const Text('Есть активные потомки. Выберите действие для каждого:'),
        const SizedBox(height: 8),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final t in blockers)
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
                        title: const Text('Закрыть ветку каскадно'),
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
              child: const Text('Закрыть родителя'),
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
    await repo.completeWithPlan(
      parent.id,
      CloseParentPlan(cascadeCloseIds: close, detachIds: detach),
    );
  }
}
