import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/db/database.dart' show Project, Tag;
import '../../data/tasks_repository.dart';
import 'close_project_dialog.dart';

/// Список подпулов: общий пул, проекты, теги (FR-3).
/// Управление пулами (FR-3.1): проект можно завершить (в архив, с
/// обработкой активных задач — как у родительской задачи, FR-4), вернуть
/// из архива или удалить. При удалении проекта/тега пользователь выбирает,
/// удалить активные задачи или отвязать их; завершённые сохраняются с
/// историческим названием пула (FR-9).
/// FR-3.4: создание, переименование и перетаскивание пулов; FR-3.3:
/// бонус пула к фокус-скору его задач (диалог «Изменить»).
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
      floatingActionButton: FloatingActionButton(
        tooltip: 'Новый пул',
        onPressed: () => _createPool(context, ref),
        child: const Icon(Icons.add),
      ),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(Icons.inbox),
            title: const Text('Входящие (общий пул)'),
            onTap: () => context.go('/pools/inbox'),
          ),
          if (projects.isNotEmpty) ...[
            const Divider(),
            // Своя ReorderableListView на секцию (shrinkWrap): общий
            // скролл страницы сохраняется, порядок меняется внутри секции.
            ReorderableListView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              onReorderItem: (oldI, newI) =>
                  _reorder(ref, projects, oldI, newI, isProject: true),
              children: [
                for (final p in projects)
                  ListTile(
                    key: ValueKey(p.id),
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(p.name),
                    subtitle: p.scoreBonus != 0
                        ? Text('Бонус к скору: ${p.scoreBonus > 0 ? '+' : ''}'
                            '${p.scoreBonus}')
                        : null,
                    onTap: () => context.go('/pools/project/${p.id}'),
                    trailing: _ProjectMenu(project: p),
                  ),
              ],
            ),
          ],
          if (tags.isNotEmpty) ...[
            const Divider(),
            ReorderableListView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              onReorderItem: (oldI, newI) =>
                  _reorder(ref, tags, oldI, newI, isProject: false),
              children: [
                for (final t in tags)
                  ListTile(
                    key: ValueKey(t.id),
                    leading: const Icon(Icons.tag),
                    title: Text('#${t.name}'),
                    subtitle: t.scoreBonus != 0
                        ? Text('Бонус к скору: ${t.scoreBonus > 0 ? '+' : ''}'
                            '${t.scoreBonus}')
                        : null,
                    onTap: () => context.go('/pools/tag/${t.id}'),
                    trailing: _TagMenu(tag: t),
                  ),
              ],
            ),
          ],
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

  /// Перетаскивание пула (FR-3.4): новый порядок секции сохраняется
  /// в sortIndex. onReorderItem уже отдаёт newIndex с поправкой на
  /// изъятый элемент — дополнительная коррекция не нужна.
  void _reorder(WidgetRef ref, List<dynamic> items, int oldIndex, int newIndex,
      {required bool isProject}) {
    final ids = [for (final p in items) p.id as String];
    final id = ids.removeAt(oldIndex);
    ids.insert(newIndex, id);
    final repo = ref.read(tasksRepositoryProvider);
    if (isProject) {
      repo.reorderProjects(ids);
    } else {
      repo.reorderTags(ids);
    }
  }

  Future<void> _createPool(BuildContext context, WidgetRef ref) async {
    final result = await showDialog<({String name, bool isProject, int bonus})>(
      context: context,
      builder: (dctx) => const _PoolEditDialog(create: true),
    );
    if (result == null) return;
    final repo = ref.read(tasksRepositoryProvider);
    try {
      final id = result.isProject
          ? await repo.createProject(result.name)
          : await repo.createTag(result.name);
      if (result.bonus != 0) {
        if (result.isProject) {
          await repo.setProjectBonus(id, result.bonus);
        } else {
          await repo.setTagBonus(id, result.bonus);
        }
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }
}

/// Меню действий проекта (FR-3.1, FR-3.4): изменить, завершить/вернуть,
/// удалить.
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
          case 'edit':
            final result =
                await showDialog<({String name, bool isProject, int bonus})>(
              context: context,
              builder: (dctx) => _PoolEditDialog(
                  isProject: true,
                  initialName: project.name,
                  initialBonus: project.scoreBonus),
            );
            if (result != null) {
              try {
                if (result.name != project.name) {
                  await repo.renameProject(project.id, result.name);
                }
                if (result.bonus != project.scoreBonus) {
                  await repo.setProjectBonus(project.id, result.bonus);
                }
              } catch (e) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text('$e')));
                }
              }
            }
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
        const PopupMenuItem(
          value: 'edit',
          child: ListTile(
            dense: true,
            leading: Icon(Icons.edit_outlined),
            title: Text('Изменить'),
            contentPadding: EdgeInsets.zero,
          ),
        ),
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
    final action = await _confirmPoolDeletion(
      context,
      title: 'Удалить проект «${project.name}»?',
    );
    if (action != null) {
      await repo.deleteProject(project.id, activeAction: action);
    }
  }
}

/// Меню действий тега (FR-3.1, FR-3.4): изменить, удалить.
class _TagMenu extends ConsumerWidget {
  final Tag tag;

  const _TagMenu({required this.tag});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.read(tasksRepositoryProvider);
    return PopupMenuButton<String>(
      tooltip: 'Действия с тегом',
      onSelected: (action) async {
        switch (action) {
          case 'edit':
            final result =
                await showDialog<({String name, bool isProject, int bonus})>(
              context: context,
              builder: (dctx) => _PoolEditDialog(
                  isProject: false,
                  initialName: tag.name,
                  initialBonus: tag.scoreBonus),
            );
            if (result != null) {
              try {
                if (result.name != tag.name) {
                  await repo.renameTag(tag.id, result.name);
                }
                if (result.bonus != tag.scoreBonus) {
                  await repo.setTagBonus(tag.id, result.bonus);
                }
              } catch (e) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text('$e')));
                }
              }
            }
          case 'delete':
            if (context.mounted) {
              await _deleteTag(context, repo);
            }
        }
      },
      itemBuilder: (context) => [
        const PopupMenuItem(
          value: 'edit',
          child: ListTile(
            dense: true,
            leading: Icon(Icons.edit_outlined),
            title: Text('Изменить'),
            contentPadding: EdgeInsets.zero,
          ),
        ),
        const PopupMenuItem(
          value: 'delete',
          child: ListTile(
            dense: true,
            leading: Icon(Icons.delete_outline),
            title: Text('Удалить тег'),
            contentPadding: EdgeInsets.zero,
          ),
        ),
      ],
    );
  }

  Future<void> _deleteTag(BuildContext context, TasksRepository repo) async {
    final action = await _confirmPoolDeletion(
      context,
      title: 'Удалить тег «#${tag.name}»?',
    );
    if (action != null) {
      await repo.deleteTag(tag.id, activeAction: action);
    }
  }
}

/// Единый диалог окончательного удаления проекта/тега (FR-3.1, FR-9).
/// Выполненные задачи не удаляются и сохраняют название пула в истории.
Future<PoolActiveAction?> _confirmPoolDeletion(
  BuildContext context, {
  required String title,
}) {
  return showDialog<PoolActiveAction>(
    context: context,
    builder: (dctx) => AlertDialog(
      title: Text(title),
      content: const Text(
        'Выберите, что сделать с активными задачами. Выполненные останутся '
        'в архиве и сохранят название пула в истории. Действие необратимо.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dctx).pop(),
          child: const Text('Отмена'),
        ),
        TextButton(
          onPressed: () => Navigator.of(dctx).pop(PoolActiveAction.detach),
          child: const Text('Отвязать активные'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dctx).pop(PoolActiveAction.delete),
          child: const Text('Удалить активные'),
        ),
      ],
    ),
  );
}

/// Диалог создания/редактирования пула (FR-3.3, FR-3.4): название,
/// вид (при создании) и бонус к фокус-скору задач пула.
class _PoolEditDialog extends StatefulWidget {
  final bool create;
  final bool? isProject; // null при создании — пользователь выбирает вид
  final String initialName;
  final int initialBonus;

  const _PoolEditDialog({
    this.create = false,
    this.isProject,
    this.initialName = '',
    this.initialBonus = 0,
  });

  @override
  State<_PoolEditDialog> createState() => _PoolEditDialogState();
}

class _PoolEditDialogState extends State<_PoolEditDialog> {
  late final TextEditingController _name =
      TextEditingController(text: widget.initialName);
  late final TextEditingController _bonus = TextEditingController(
      text: widget.initialBonus == 0 ? '' : '${widget.initialBonus}');
  late bool _isProject = widget.isProject ?? true;

  @override
  void dispose() {
    _name.dispose();
    _bonus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.create ? 'Новый пул' : 'Изменить пул'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.create)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(
                      value: true,
                      label: Text('Проект'),
                      icon: Icon(Icons.folder_outlined)),
                  ButtonSegment(
                      value: false, label: Text('Тег'), icon: Icon(Icons.tag)),
                ],
                selected: {_isProject},
                onSelectionChanged: (s) => setState(() => _isProject = s.first),
              ),
            ),
          TextField(
            controller: _name,
            autofocus: true,
            decoration: InputDecoration(
                labelText: _isProject ? 'Название проекта' : 'Название тега'),
            textCapitalization: TextCapitalization.sentences,
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _bonus,
            decoration: const InputDecoration(
              labelText: 'Бонус к скору задач пула',
              hintText: '0 — без бонуса, например +100',
              helperText: 'Прибавляется к фокус-скору каждой задачи пула',
            ),
            keyboardType: const TextInputType.numberWithOptions(signed: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9+-]')),
            ],
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: () {
            final name = _name.text.trim();
            if (name.isEmpty) return;
            Navigator.of(context).pop((
              name: name,
              isProject: _isProject,
              bonus: int.tryParse(_bonus.text.trim()) ?? 0,
            ));
          },
          child: Text(widget.create ? 'Создать' : 'Сохранить'),
        ),
      ],
    );
  }
}
