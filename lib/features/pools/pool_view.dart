import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/tasks_repository.dart';
import '../../domain/focus_score.dart';
import '../../domain/models.dart';
import '../common/task_widgets.dart';

/// Конфигурация пула: подпул — частный случай базового пула (FR-3).
/// Inbox — общий пул без предзаполнения; tag/project — подпулы
/// с собственным полем ввода и фокус-блоком.
class PoolConfig {
  final String title;
  final String? projectId;
  final String? tagId;

  const PoolConfig.inbox()
      : title = 'Входящие',
        projectId = null,
        tagId = null;

  const PoolConfig.project(this.projectId, {this.title = 'Проект'})
      : tagId = null;

  const PoolConfig.tag(this.tagId, {this.title = 'Тег'}) : projectId = null;

  PoolContext get context => PoolContext(projectId: projectId, tagId: tagId);
  ({String? projectId, String? tagId}) get key =>
      (projectId: projectId, tagId: tagId);
}

/// Базовый экран пула: поле ввода + фокус-блок + список (FR-3).
/// TagPoolView / ProjectPoolView / InboxPoolView — конфигурируемые
/// инстансы этого класса, дублирования кода нет.
class PoolView extends ConsumerWidget {
  final PoolConfig config;

  const PoolView({super.key, required this.config});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Отображаемый порядок — фокус-очередь (FR-3.2).
    final tasks = ref.watch(poolQueueProvider(config.key));
    final focus = ref.watch(poolFocusProvider(config.key));

    // Настоящее название подпула из БД, а не тип («Тег»/«Проект»).
    var title = config.title;
    if (config.tagId != null) {
      final tags = ref.watch(tagsProvider).value ?? const [];
      for (final t in tags) {
        if (t.id == config.tagId) title = '#${t.name}';
      }
    } else if (config.projectId != null) {
      final projects = ref.watch(projectsProvider).value ?? const [];
      for (final p in projects) {
        if (p.id == config.projectId) title = p.name;
      }
    }

    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                QuickInputField(
                  pool: config.context,
                  hint: 'Новая задача в «$title»…',
                ),
                const SizedBox(height: 12),
                // FR-3.5: в пулах фокус-карточка компактная (≤ ¼ экрана).
                FocusCard(task: focus, compact: true),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: tasks.isEmpty
                ? const Center(child: Text('Пул пуст'))
                : ReorderableListView.builder(
                    buildDefaultDragHandles: true,
                    itemCount: tasks.length,
                    itemBuilder: (_, i) => TaskListTile(
                      key: ValueKey(tasks[i].id),
                      task: tasks[i],
                    ),
                    onReorderItem: (oldIndex, newIndex) =>
                        _reorder(ref, tasks, oldIndex, newIndex),
                  ),
          ),
        ],
      ),
    );
  }

  /// Ручное перемещение в очереди (FR-3.2/FR-6.3): задача получает
  /// score offset, ставящий её точно между новыми соседями, — до конца
  /// текущих суток. onReorderItem уже пересчитал newIndex с учётом
  /// изъятого элемента.
  void _reorder(
      WidgetRef ref, List<TaskItem> tasks, int oldIndex, int newIndex) {
    if (oldIndex == newIndex) return;
    final now = DateTime.now();
    final cfg = ref.read(focusConfigProvider);
    final task = tasks[oldIndex];
    final rest = [...tasks]..removeAt(oldIndex);
    final above = newIndex > 0 ? rest[newIndex - 1] : null;
    final below = newIndex < rest.length ? rest[newIndex] : null;
    double? score(TaskItem? t) =>
        t == null ? null : effectiveScore(t, now, cfg);
    final offset = offsetForPosition(
      // База включает бонус пула (FR-3.3): offset компенсирует именно
      // разницу с соседями, бонус не должен «съедаться» перетаскиванием.
      base: scoreOf(task, now, cfg) + task.poolBonus,
      above: score(above),
      below: score(below),
    );
    ref
        .read(tasksRepositoryProvider)
        .setScoreOffset(task.id, offset, endOfDay(now));
  }
}
