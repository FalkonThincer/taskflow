import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/tasks_repository.dart';
import '../../domain/models.dart';
import '../../domain/quick_parse.dart';
import '../../domain/tree_rules.dart';
import '../../ui/format.dart';
import '../task_detail/task_detail_page.dart';

/// Полный редактор во всплывающем окне (не отдельный экран).
/// [id] == null — режим создания (с предзаполнением из быстрого ввода).
/// [parentId] — создание сразу как дочерней задачи (FR-4): наследование
/// проекта/тегов/дедлайна события применит репозиторий.
Future<void> showTaskEditDialog(BuildContext context,
    {String? id,
    ParsedQuickInput? prefill,
    PoolContext? pool,
    String? parentId}) {
  return showDialog(
    context: context,
    builder: (_) => Dialog(
      // На телефоне стандартные отступы (40) съедают треть ширины (§5.4).
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720, maxHeight: 820),
        child: TaskEditPage(id: id, prefill: prefill, pool: pool, parentId: parentId),
      ),
    ),
  );
}

/// Полный редактор задачи (FR-2). Все атрибуты настраиваются через GUI —
/// спецсимволы быстрого ввода (FR-1.1) здесь не нужны.
/// Режим создания: [id] == null, поля предзаполнены из [prefill].
class TaskEditPage extends ConsumerStatefulWidget {
  final String? id;
  final ParsedQuickInput? prefill;
  final PoolContext? pool;
  final String? parentId;

  const TaskEditPage(
      {super.key, this.id, this.prefill, this.pool, this.parentId});

  @override
  ConsumerState<TaskEditPage> createState() => _TaskEditPageState();
}

class _TaskEditPageState extends ConsumerState<TaskEditPage> {
  final _title = TextEditingController();
  final _notes = TextEditingController();
  final _tagInput = TextEditingController();
  final _childInput = TextEditingController();

  int _priority = 3;
  int _effort = 3;
  DateTime? _deadline;
  DateTime? _scheduledAt;
  String? _projectId;
  String? _projectName; // новый проект из парсера (режим создания)
  String? _parentId;
  final List<String> _tags = [];

  bool _loaded = false;

  bool get _isCreate => widget.id == null;

  @override
  void dispose() {
    _title.dispose();
    _notes.dispose();
    _tagInput.dispose();
    _childInput.dispose();
    super.dispose();
  }

  /// Быстрое создание дочерней задачи из редактора (FR-4): наследование
  /// проекта, тегов и дедлайна события применяет репозиторий.
  Future<void> _addChild() async {
    final title = _childInput.text.trim();
    if (title.isEmpty || widget.id == null) return;
    try {
      await ref
          .read(tasksRepositoryProvider)
          .createTask(title: title, parentId: widget.id);
      _childInput.clear();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  void _initCreate() {
    _loaded = true;
    _parentId = widget.parentId; // создание дочерней задачи (FR-4)
    final p = widget.prefill;
    if (p != null) {
      _title.text = p.title;
      _priority = p.priority ?? 3;
      _effort = p.effort ?? 3;
      _deadline = p.deadline;
      _scheduledAt = p.scheduledAt;
      _projectName = p.project;
      _tags.addAll(p.tags);
    }
  }

  void _load(TaskItem t) {
    _loaded = true;
    _title.text = t.title;
    _notes.text = t.notes;
    _priority = t.priority;
    _effort = t.effort;
    _deadline = t.deadline;
    _scheduledAt = t.scheduledAt;
    _projectId = t.projectId;
    _parentId = t.parentId;
    // Теги подгружаем из связующей таблицы — иначе сохранение их затирало.
    ref.read(tasksRepositoryProvider).getTagNames(t.id).then((names) {
      if (mounted) {
        setState(() {
          _tags
            ..clear()
            ..addAll(names);
        });
      }
    });
  }

  Future<DateTime?> _pickDateTime(DateTime? initial) async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: initial ?? now,
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 5),
    );
    if (date == null || !mounted) return null;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial ?? now),
    );
    return DateTime(
        date.year, date.month, date.day, time?.hour ?? 0, time?.minute ?? 0);
  }

  Future<void> _save(TaskItem? base) async {
    final repo = ref.read(tasksRepositoryProvider);
    final title = _title.text.trim();
    if (title.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Введите название')));
      return;
    }
    try {
      if (_isCreate) {
        await repo.createTask(
          title: title,
          notes: _notes.text,
          priority: _priority,
          effort: _effort,
          deadline:
              (_scheduledAt != null || _parentIsEvent) ? null : _deadline,
          scheduledAt: _scheduledAt,
          projectId: _projectId,
          projectName: _projectName,
          parentId: _parentId,
          tagNames: _tags,
          pool: widget.pool,
        );
      } else {
        await repo.updateTask(
          base!.copyWith(
            title: title,
            notes: _notes.text,
            priority: _priority,
            effort: _effort,
            // Дедлайн дочерней задачи события и собственного события
            // задаётся автоматически.
            deadline: () =>
                (_scheduledAt != null || _parentIsEvent) ? null : _deadline,
            scheduledAt: () => _scheduledAt,
            projectId: () => _projectId,
            parentId: () => _parentId,
            updatedAt: DateTime.now(),
            version: base.version + 1,
          ),
          tagNames: _tags,
        );
      }
      if (mounted) context.pop();
    } on StateError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    }
  }

  Future<void> _delete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('Удалить задачу окончательно?'),
        content: const Text(
            'Потомки будут отвязаны в общий пул. Действие необратимо.'),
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
      await ref.read(tasksRepositoryProvider).deleteTask(widget.id!);
      if (mounted) context.pop();
    }
  }

  bool _parentIsEvent = false;

  /// Значение дропдауна должно присутствовать в items, иначе Flutter роняет
  /// виджет. Добавляем заглушку для значений, выпавших из списка.
  List<DropdownMenuItem<String?>> _items(
    List<TaskItem> candidates,
    String? current,
  ) {
    final items = <DropdownMenuItem<String?>>[
      const DropdownMenuItem(value: null, child: Text('—')),
      for (final t in candidates)
        DropdownMenuItem(
            value: t.id,
            child:
                Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis)),
    ];
    if (current != null && candidates.every((t) => t.id != current)) {
      items.add(DropdownMenuItem(
          value: current, child: const Text('(недоступна)')));
    }
    return items;
  }

  @override
  Widget build(BuildContext context) {
    TaskItem? task;
    if (!_isCreate) {
      task = ref.watch(taskProvider(widget.id!)).value;
      if (task != null && !_loaded) _load(task);
    } else if (!_loaded) {
      _initCreate();
    }

    final all = ref.watch(activeTasksProvider).value ?? const <TaskItem>[];
    final projects = ref.watch(projectsProvider).value ?? const [];

    // Кандидаты в родители: активные, без самой задачи и её потомков (FR-4).
    final descendants = (_isCreate || task == null)
        ? const <String>{}
        : descendantsOf(task.id, all).map((t) => t.id).toSet();
    final parentCandidates = all
        .where((t) => t.id != widget.id && !descendants.contains(t.id))
        .toList();

    _parentIsEvent = false;
    if (_parentId != null) {
      for (final t in all) {
        if (t.id == _parentId && t.scheduledAt != null) _parentIsEvent = true;
      }
    }

    final children = _isCreate
        ? const <TaskItem>[]
        : all.where((t) => t.parentId == widget.id).toList();

    final isEvent = _scheduledAt != null;

    return Scaffold(
      appBar: AppBar(
        title: Text(_isCreate ? 'Новая задача' : 'Редактирование задачи'),
        actions: [
          if (!_isCreate)
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: 'Удалить окончательно',
              onPressed: task == null ? null : _delete,
            ),
          TextButton(
            onPressed: (_isCreate || task != null) ? () => _save(task) : null,
            child: const Text('Сохранить'),
          ),
        ],
      ),
      body: (!_isCreate && task == null)
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                TextField(
                  controller: _title,
                  decoration: const InputDecoration(
                      labelText: 'Название', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _notes,
                  minLines: 3,
                  maxLines: 8,
                  decoration: const InputDecoration(
                      labelText: 'Заметки', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 16),
                Text('Приоритет',
                    style: Theme.of(context).textTheme.labelLarge),
                SegmentedButton<int>(
                  segments: [
                    for (var i = 1; i <= 5; i++)
                      ButtonSegment(value: i, label: Text('$i')),
                  ],
                  selected: {_priority},
                  onSelectionChanged: (s) =>
                      setState(() => _priority = s.first),
                ),
                const SizedBox(height: 12),
                Text('Трудоёмкость',
                    style: Theme.of(context).textTheme.labelLarge),
                SegmentedButton<int>(
                  segments: [
                    for (var i = 1; i <= 5; i++)
                      ButtonSegment(value: i, label: Text('$i')),
                  ],
                  selected: {_effort},
                  onSelectionChanged: (s) =>
                      setState(() => _effort = s.first),
                ),
                const SizedBox(height: 16),
                SwitchListTile(
                  title: const Text('Это событие'),
                  subtitle:
                      const Text('Исполняется строго в конкретное время'),
                  value: isEvent,
                  onChanged: (v) async {
                    if (v) {
                      final dt = await _pickDateTime(_scheduledAt);
                      if (dt != null) {
                        setState(() {
                          _scheduledAt = dt;
                          _deadline = null; // взаимоисключение
                        });
                      }
                    } else {
                      setState(() => _scheduledAt = null);
                    }
                  },
                ),
                if (isEvent)
                  ListTile(
                    leading: const Icon(Icons.event),
                    title: Text('Начало: ${fmtDt(_scheduledAt)}'),
                    trailing: IconButton(
                      icon: const Icon(Icons.edit),
                      onPressed: () async {
                        final dt = await _pickDateTime(_scheduledAt);
                        if (dt != null) setState(() => _scheduledAt = dt);
                      },
                    ),
                  ),
                if (!isEvent)
                  ListTile(
                    leading: const Icon(Icons.flag_outlined),
                    title: Text(_parentIsEvent
                        ? 'Дедлайн = начало родительского события (авто)'
                        : _deadline == null
                            ? 'Дедлайн не задан'
                            : 'Дедлайн: ${fmtDt(_deadline)}'),
                    enabled: !_parentIsEvent,
                    onTap: _parentIsEvent
                        ? null
                        : () async {
                            final dt = await _pickDateTime(_deadline);
                            if (dt != null) setState(() => _deadline = dt);
                          },
                    trailing: _deadline != null && !_parentIsEvent
                        ? IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () =>
                                setState(() => _deadline = null),
                          )
                        : null,
                  ),
                const Divider(),
                DropdownButtonFormField<String?>(
                  initialValue: _projectId ??
                      (_projectName != null ? '__new__' : null),
                  decoration: const InputDecoration(labelText: 'Проект'),
                  items: [
                    const DropdownMenuItem(value: null, child: Text('—')),
                    if (_projectName != null &&
                        projects.every((p) => p.name != _projectName))
                      DropdownMenuItem(
                          value: '__new__',
                          child: Text('$_projectName (новый)')),
                    for (final p in projects)
                      // Архивные проекты не предлагаем, но текущий
                      // (если он архивный) показываем с пометкой.
                      if (!p.archived || p.id == _projectId)
                        DropdownMenuItem(
                            value: p.id,
                            child: Text(
                                p.archived ? '${p.name} (архив)' : p.name)),
                  ],
                  onChanged: (v) => setState(() {
                    if (v == '__new__') {
                      _projectId = null; // имя останется в _projectName
                    } else {
                      _projectId = v;
                      _projectName = null;
                    }
                  }),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String?>(
                  initialValue: _parentId,
                  decoration: const InputDecoration(
                      labelText: 'Родительская задача'),
                  items: _items(parentCandidates, _parentId),
                  onChanged: (v) => setState(() => _parentId = v),
                ),
                const Divider(),
                Text('Теги', style: Theme.of(context).textTheme.labelLarge),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final tag in _tags)
                      Chip(
                        label: Text('#$tag'),
                        onDeleted: () => setState(() => _tags.remove(tag)),
                      ),
                  ],
                ),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _tagInput,
                        decoration:
                            const InputDecoration(hintText: 'Новый тег'),
                        onSubmitted: (_) => _addTag(),
                      ),
                    ),
                    IconButton(
                        icon: const Icon(Icons.add), onPressed: _addTag),
                  ],
                ),
                if (!_isCreate) ...[
                  const Divider(),
                  Text(
                      isEvent
                          ? 'Подготовительные задачи'
                          : 'Дочерние задачи',
                      style: Theme.of(context).textTheme.labelLarge),
                  if (isEvent)
                    const Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: Text(
                        'Дочерние задачи события — подготовка к нему; '
                        'дедлайн каждой автоматически равен началу события.',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  for (final c in children)
                    ListTile(
                      dense: true,
                      leading:
                          const Icon(Icons.subdirectory_arrow_right),
                      title: Text(c.title),
                      onTap: () => showTaskDialog(context, c.id),
                    ),
                  // Быстрое создание дочерней задачи прямо из редактора
                  // (FR-4): проект/теги/дедлайн наследуются автоматически.
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _childInput,
                          decoration: InputDecoration(
                            hintText: isEvent
                                ? 'Шаг подготовки…'
                                : 'Новая подзадача…',
                            isDense: true,
                          ),
                          onSubmitted: (_) => _addChild(),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.add),
                        tooltip: 'Добавить подзадачу',
                        onPressed: _addChild,
                      ),
                      IconButton(
                        icon: const Icon(Icons.tune),
                        tooltip: 'Подзадача с параметрами',
                        onPressed: () => showTaskEditDialog(context,
                            parentId: widget.id),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 32),
              ],
            ),
    );
  }

  void _addTag() {
    final name = _tagInput.text.trim();
    if (name.isNotEmpty && !_tags.contains(name)) {
      setState(() {
        _tags.add(name);
        _tagInput.clear();
      });
    }
  }
}
