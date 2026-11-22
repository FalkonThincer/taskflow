import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/router.dart';
import '../../data/tasks_repository.dart';
import '../task_detail/task_detail_page.dart';
import '../task_edit/task_edit_page.dart';

/// Командная палитра (Ctrl+K): быстрый поиск задач и переходов по разделам
/// без мыши/навигации (идея из Notion/VSCode).
Future<void> showCommandPalette(BuildContext context) {
  return showDialog(
    context: context,
    builder: (_) => Dialog(
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 560, maxHeight: 480),
        child: _PaletteBody(),
      ),
    ),
  );
}

class _PaletteBody extends ConsumerStatefulWidget {
  const _PaletteBody();

  @override
  ConsumerState<_PaletteBody> createState() => _PaletteBodyState();
}

class _PaletteBodyState extends ConsumerState<_PaletteBody> {
  String _query = '';

  static const _commands = <(IconData, String, String)>[
    (Icons.add_task, 'Новая задача', 'new'),
    (Icons.bolt, 'Открыть Фокус', '/'),
    (Icons.folder, 'Открыть Пулы', '/pools'),
    (Icons.calendar_month, 'Открыть Календарь', '/calendar'),
    (Icons.archive, 'Открыть Архив', '/archive'),
    (Icons.settings, 'Открыть Настройки', '/settings'),
  ];

  @override
  Widget build(BuildContext context) {
    final tasks = ref.watch(activeTasksProvider).value ?? const [];
    final q = _query.trim().toLowerCase();

    final matchedTasks = q.isEmpty
        ? tasks.take(5).toList()
        : tasks
            .where((t) => t.title.toLowerCase().contains(q))
            .take(8)
            .toList();
    final matchedCommands = q.isEmpty
        ? _commands
        : _commands.where((c) => c.$2.toLowerCase().contains(q)).toList();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: TextField(
            autofocus: true,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              hintText: 'Задача или команда…',
              border: OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (v) => setState(() => _query = v),
          ),
        ),
        const Divider(height: 16),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            children: [
              if (matchedTasks.isNotEmpty) ...[
                const _SectionHeader('Задачи'),
                for (final t in matchedTasks)
                  ListTile(
                    dense: true,
                    leading: Icon(t.isEvent
                        ? Icons.event
                        : Icons.check_circle_outline),
                    title: Text(t.title,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    onTap: () {
                      Navigator.of(context).pop();
                      final ctx =
                          appRouter.routerDelegate.navigatorKey.currentContext;
                      if (ctx != null) showTaskDialog(ctx, t.id);
                    },
                  ),
              ],
              if (matchedCommands.isNotEmpty) ...[
                const _SectionHeader('Команды'),
                for (final c in matchedCommands)
                  ListTile(
                    dense: true,
                    leading: Icon(c.$1),
                    title: Text(c.$2),
                    onTap: () => _runCommand(c.$3),
                  ),
              ],
              if (matchedTasks.isEmpty && matchedCommands.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: Text('Ничего не найдено')),
                ),
            ],
          ),
        ),
      ],
    );
  }

  void _runCommand(String cmd) {
    Navigator.of(context).pop();
    // Контекст диалога после pop() невалиден — работаем через глобальный
    // роутер и его navigatorKey.
    if (cmd == 'new') {
      final ctx = appRouter.routerDelegate.navigatorKey.currentContext;
      if (ctx != null) showTaskEditDialog(ctx);
    } else {
      appRouter.go(cmd);
    }
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader(this.title);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Text(title,
          style: Theme.of(context)
              .textTheme
              .labelSmall
              ?.copyWith(color: Theme.of(context).colorScheme.outline)),
    );
  }
}
