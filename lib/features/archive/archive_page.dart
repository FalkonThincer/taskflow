import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/tasks_repository.dart';
import '../../domain/models.dart';
import '../../ui/format.dart';

/// Архив (FR-9): скрытые выполненные/отменённые задачи.
/// Восстановление, окончательное удаление; автоочистка — в настройках.
class ArchivePage extends ConsumerWidget {
  const ArchivePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final archived =
        ref.watch(archivedTasksProvider).value ?? const <TaskItem>[];
    final repo = ref.read(tasksRepositoryProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('Архив')),
      body: archived.isEmpty
          ? const Center(child: Text('Архив пуст'))
          : ListView(
              children: [
                _WeekStats(tasks: archived),
                for (final t in archived)
                  ListTile(
                    leading: Icon(t.status == TaskStatus.done
                        ? Icons.check_circle
                        : Icons.cancel_outlined),
                    title: Text(
                      t.title,
                      style: TextStyle(
                        decoration: t.status == TaskStatus.done
                            ? TextDecoration.lineThrough
                            : null,
                      ),
                    ),
                    subtitle: Text(
                      '${t.status == TaskStatus.done ? 'Выполнена' : 'Отменена'}'
                      '${t.completedAt != null ? ' · ${fmtDt(t.completedAt)}' : ''}'
                      '${t.historyLabels.isEmpty ? '' : '\nИстория: ${t.historyLabels.join(', ')}'}',
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.undo),
                          tooltip: 'Вернуть в активные',
                          onPressed: () => repo.restoreTask(t.id),
                        ),
                        IconButton(
                          icon: const Icon(Icons.delete_forever_outlined),
                          tooltip: 'Удалить окончательно',
                          onPressed: () => _deleteForever(context, repo, t),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
    );
  }

  Future<void> _deleteForever(
      BuildContext context, TasksRepository repo, TaskItem t) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('Удалить окончательно?'),
        content: Text('«${t.title}» и её активные потомки будут удалены. '
            'Выполненные потомки останутся в архиве. Действие необратимо.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(dctx).pop(false),
              child: const Text('Отмена')),
          FilledButton(
              onPressed: () => Navigator.of(dctx).pop(true),
              child: const Text('Удалить')),
        ],
      ),
    );
    if (confirmed == true) await repo.deleteTask(t.id);
  }
}

/// Мини-аналитика (FR-9.1): сколько задач выполнено за каждый из
/// последних 7 дней — простая полосовая диаграмма без внешних пакетов.
class _WeekStats extends StatelessWidget {
  final List<TaskItem> tasks;

  const _WeekStats({required this.tasks});

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final counts = List<int>.filled(7, 0);
    var total = 0;
    for (final t in tasks) {
      if (t.status != TaskStatus.done || t.completedAt == null) continue;
      final c = t.completedAt!;
      final day = DateTime(c.year, c.month, c.day);
      final diff = today.difference(day).inDays;
      if (diff >= 0 && diff < 7) {
        counts[6 - diff]++;
        total++;
      }
    }
    if (total == 0) return const SizedBox.shrink();

    final max = counts.reduce((a, b) => a > b ? a : b);
    final scheme = Theme.of(context).colorScheme;
    const dayNames = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];

    return Card(
      margin: const EdgeInsets.all(12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Выполнено за 7 дней: $total',
                style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            // Высоты хватает на слот цифры (16) + максимальную полоску
            // (36) + подпись дня — иначе дни «разъезжаются» по вертикали.
            SizedBox(
              height: 84,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (var i = 0; i < 7; i++)
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          // Слот цифры фиксированной высоты: без него дни
                          // с нулём задач «проваливаются» ниже остальных.
                          SizedBox(
                            height: 16,
                            child: counts[i] > 0
                                ? Text('${counts[i]}',
                                    style:
                                        Theme.of(context).textTheme.labelSmall)
                                : null,
                          ),
                          Container(
                            height: max == 0 ? 2 : 2 + 34.0 * counts[i] / max,
                            margin: const EdgeInsets.symmetric(horizontal: 3),
                            decoration: BoxDecoration(
                              color: counts[i] > 0
                                  ? scheme.primary
                                  : scheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                          Text(
                            dayNames[
                                (today.subtract(Duration(days: 6 - i)).weekday -
                                        1) %
                                    7],
                            style: Theme.of(context).textTheme.labelSmall,
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
