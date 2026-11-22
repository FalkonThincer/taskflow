import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/db/database.dart' show Project;
import '../../data/tasks_repository.dart';
import 'close_project_dialog.dart';

/// Список подпулов: общий пул, проекты, теги (FR-3).
/// Управление пулами (FR-3.1): проект можно завершить (в архив, с
/// обработкой активных задач — как у родительской задачи, FR-4), вернуть
/// из архива или удалить; тег можно удалить (задачи остаются в пулах).
class PoolsPage extends ConsumerWidget {
  const PoolsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final allProjects = ref.watch(projectsProvider).value ?? const [];
    final tags = ref.watch(tagsProvider).value ?? const [];
    final projects = allProjects.where((p) => !p.archived).toList();
    final archived = allProjects.where((p) => p.archived).toList();

    return Scaffold(
      appBar: AppBar(title: const Text('Пулы')),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(Icons.inbox),
            title: const Text('Входящие (общий пул)'),
            onTap: () => context.go('/pools/inbox'),
          ),
          if (projects.isNotEmpty) const Divider(),
          for (final p in projects)
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: Text(p.name),
              onTap: () => context.go('/pools/project/${p.id}'),
              trailing: _ProjectMenu(project: p),
            ),
          if (tags.isNotEmpty) const Divider(),
          for (final t in tags)
            ListTile(
              leading: const Icon(Icons.tag),
              title: Text('#${t.name}'),
              onTap: () => context.go('/pools/tag/${t.id}'),
              trailing: IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: 'Удалить тег',
                onPressed: () => _deleteTag(context, ref, t.id, t.name),
              ),
            ),
          if (archived.isNotEmpty) ...[
            const Divider(),
            ExpansionTile(
              leading: const Icon(Icons.archive_outlined),
              title: Text('Архивные проекты (${archived.length})'),
              children: [
                for (final p in archived)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.folder_off_outlined),
                    title: Text(p.name),
                    onTap: () => context.go('/pools/project/${p.id}'),
                    trailing: _ProjectMenu(project: p, archived: true),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _deleteTag(
      BuildContext context, WidgetRef ref, String id, String name) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: Text('Удалить тег «#$name»?'),
        content: const Text(
            'Тег будет снят со всех задач, сами задачи останутся в пулах.'),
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
    if (confirmed == true) {
      await ref.read(tasksRepositoryProvider).deleteTag(id);
    }
  }
}

/// Меню действий проекта (FR-3.1): завершить/вернуть, удалить.
class _ProjectMenu extends ConsumerWidget {
  final Project project;
  final bool archived;

  const _ProjectMenu({required this.project, this.archived = false});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.read(tasksRepositoryProvider);
    return PopupMenuButton<String>(
      tooltip: 'Действия с проектом',
      onSelected: (action) async {
        switch (action) {
          case 'close':
            if (context.mounted) {
              await showCloseProjectDialog(context, ref, project);
            }
          case 'unarchive':
            await repo.unarchiveProject(project.id);
          case 'delete':
            if (context.mounted) {
              await _deleteProject(context, repo);
            }
        }
      },
      itemBuilder: (context) => [
        if (!archived)
          const PopupMenuItem(
            value: 'close',
            child: ListTile(
              dense: true,
              leading: Icon(Icons.archive_outlined),
              title: Text('Завершить (в архив)'),
              contentPadding: EdgeInsets.zero,
            ),
          )
        else
          const PopupMenuItem(
            value: 'unarchive',
            child: ListTile(
              dense: true,
              leading: Icon(Icons.unarchive_outlined),
              title: Text('Вернуть из архива'),
              contentPadding: EdgeInsets.zero,
            ),
          ),
        const PopupMenuItem(
          value: 'delete',
          child: ListTile(
            dense: true,
            leading: Icon(Icons.delete_outline),
            title: Text('Удалить окончательно'),
            contentPadding: EdgeInsets.zero,
          ),
        ),
      ],
    );
  }

  Future<void> _deleteProject(
      BuildContext context, TasksRepository repo) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: Text('Удалить проект «${project.name}»?'),
        content: const Text('Задачи проекта будут отвязаны в общий пул '
            '(выполненные останутся выполненными). Действие необратимо.'),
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
    if (confirmed == true) {
      await repo.deleteProject(project.id);
    }
  }
}
