import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/db/database.dart' show Project, Tag, TaskTag;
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

typedef _InboxFilterResult = ({Set<String> projects, Set<String> tags});

/// Базовый экран пула: поле ввода + фокус-блок + список (FR-3).
/// TagPoolView / ProjectPoolView / InboxPoolView — конфигурируемые
/// инстансы этого класса, дублирования кода нет.
class PoolView extends ConsumerStatefulWidget {
  final PoolConfig config;

  const PoolView({super.key, required this.config});

  @override
  ConsumerState<PoolView> createState() => _PoolViewState();
}

class _PoolViewState extends ConsumerState<PoolView> {
  late final Set<String> _excludedProjects;
  late final Set<String> _excludedTags;

  PoolConfig get config => widget.config;
  bool get _isInbox => config.projectId == null && config.tagId == null;
  int get _filterCount => _excludedProjects.length + _excludedTags.length;

  @override
  void initState() {
    super.initState();
    final prefs = ref.read(sharedPrefsProvider);
    _excludedProjects =
        (prefs.getStringList('inbox_excluded_projects') ?? const []).toSet();
    _excludedTags =
        (prefs.getStringList('inbox_excluded_tags') ?? const []).toSet();
  }

  @override
  Widget build(BuildContext context) {
    // Отображаемый порядок — фокус-очередь (FR-3.2).
    final queued = ref.watch(poolQueueProvider(config.key));
    final poolFocus = ref.watch(poolFocusProvider(config.key));
    final links = ref.watch(taskTagLinksProvider).value ?? const <TaskTag>[];

    // FR-3.6: общий пул может скрывать выбранные проекты и теги. Фильтр
    // применяется и к списку, и к фокусу, иначе сверху осталась бы скрытая
    // задача. В подпулах собственная выборка уже сделана провайдером.
    final hiddenByTag = <String>{};
    if (_isInbox && _excludedTags.isNotEmpty) {
      for (final link in links) {
        if (_excludedTags.contains(link.tagId)) hiddenByTag.add(link.taskId);
      }
    }
    final tasks = _isInbox && _filterCount > 0
        ? queued
            .where((t) =>
                !_excludedProjects.contains(t.projectId) &&
                !hiddenByTag.contains(t.id))
            .toList()
        : queued;
    final focus = _isInbox ? (tasks.isEmpty ? null : tasks.first) : poolFocus;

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
      appBar: AppBar(
        title: Text(title),
        // В Material 3 при scrolledUnder Flutter отдельно подставляет
        // surfaceContainer, даже с нулевым elevation и прозрачным tint.
        // Явный фон сохраняет один цвет заголовка в обоих состояниях.
        backgroundColor: Theme.of(context).colorScheme.surface,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        actions: [
          if (_isInbox)
            IconButton(
              tooltip: 'Исключить проекты и теги',
              icon: Badge(
                isLabelVisible: _filterCount > 0,
                label: Text('$_filterCount'),
                child: const Icon(Icons.filter_alt_outlined),
              ),
              onPressed: _showInboxFilter,
            ),
        ],
      ),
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
          Expanded(child: _buildTaskList(queued, tasks)),
        ],
      ),
    );
  }

  Widget _buildTaskList(List<TaskItem> queued, List<TaskItem> tasks) {
    if (tasks.isNotEmpty) {
      return ReorderableListView.builder(
        buildDefaultDragHandles: true,
        itemCount: tasks.length,
        itemBuilder: (_, i) => TaskListTile(
          key: ValueKey(tasks[i].id),
          task: tasks[i],
        ),
        onReorderItem: (oldIndex, newIndex) =>
            _reorder(ref, tasks, oldIndex, newIndex),
      );
    }
    if (_isInbox && queued.isNotEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Все задачи скрыты фильтром'),
            TextButton(
                onPressed: _clearInboxFilter,
                child: const Text('Сбросить фильтр')),
          ],
        ),
      );
    }
    return const Center(child: Text('Пул пуст'));
  }

  Future<void> _showInboxFilter() async {
    final result = await showDialog<_InboxFilterResult>(
      context: context,
      builder: (_) => _InboxFilterDialog(
        projects: ref.read(projectsProvider).value ?? const <Project>[],
        tags: ref.read(tagsProvider).value ?? const <Tag>[],
        excludedProjects: _excludedProjects,
        excludedTags: _excludedTags,
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      _excludedProjects
        ..clear()
        ..addAll(result.projects);
      _excludedTags
        ..clear()
        ..addAll(result.tags);
    });
    _saveInboxFilter();
  }

  void _clearInboxFilter() {
    setState(() {
      _excludedProjects.clear();
      _excludedTags.clear();
    });
    _saveInboxFilter();
  }

  void _saveInboxFilter() {
    final prefs = ref.read(sharedPrefsProvider);
    prefs.setStringList('inbox_excluded_projects', _excludedProjects.toList());
    prefs.setStringList('inbox_excluded_tags', _excludedTags.toList());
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
    double? score(TaskItem? t) => t == null ? null : primaryScore(t, now, cfg);
    final offset = offsetForPosition(
      // Ручное смещение относится к первичному скорингу, который
      // сравнивается до дедлайна и возрастного бонуса (FR-6).
      base: baseScoreOf(task, now, cfg) + task.poolBonus,
      above: score(above),
      below: score(below),
    );
    ref
        .read(tasksRepositoryProvider)
        .setScoreOffset(task.id, offset, endOfDay(now));
  }
}

/// FR-3.6: множественный выбор исключаемых проектов и тегов общего пула.
class _InboxFilterDialog extends StatefulWidget {
  final List<Project> projects;
  final List<Tag> tags;
  final Set<String> excludedProjects;
  final Set<String> excludedTags;

  const _InboxFilterDialog({
    required this.projects,
    required this.tags,
    required this.excludedProjects,
    required this.excludedTags,
  });

  @override
  State<_InboxFilterDialog> createState() => _InboxFilterDialogState();
}

class _InboxFilterDialogState extends State<_InboxFilterDialog> {
  late final Set<String> _projects = {...widget.excludedProjects};
  late final Set<String> _tags = {...widget.excludedTags};

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Фильтр общего пула'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Задачи выбранных пулов не попадут в список и фокус.'),
              if (widget.projects.isNotEmpty) ...[
                const SizedBox(height: 16),
                Text('Исключить проекты',
                    style: Theme.of(context).textTheme.labelLarge),
                for (final project in widget.projects)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(project.archived
                        ? '${project.name} (архив)'
                        : project.name),
                    value: _projects.contains(project.id),
                    onChanged: (selected) => setState(() {
                      if (selected ?? false) {
                        _projects.add(project.id);
                      } else {
                        _projects.remove(project.id);
                      }
                    }),
                  ),
              ],
              if (widget.tags.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('Исключить теги',
                    style: Theme.of(context).textTheme.labelLarge),
                for (final tag in widget.tags)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text('#${tag.name}'),
                    value: _tags.contains(tag.id),
                    onChanged: (selected) => setState(() {
                      if (selected ?? false) {
                        _tags.add(tag.id);
                      } else {
                        _tags.remove(tag.id);
                      }
                    }),
                  ),
              ],
              if (widget.projects.isEmpty && widget.tags.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(top: 16),
                  child: Text('Пока нет проектов и тегов для исключения.'),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => setState(() {
            _projects.clear();
            _tags.clear();
          }),
          child: const Text('Сбросить'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            (projects: _projects, tags: _tags),
          ),
          child: const Text('Применить'),
        ),
      ],
    );
  }
}
