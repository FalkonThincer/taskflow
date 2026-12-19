import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/db/database.dart';
import '../../data/tasks_repository.dart';
import '../../domain/models.dart';
import '../../domain/quick_parse.dart';
import '../../domain/recurrence.dart';
import '../../domain/tree_rules.dart';
import '../../ui/format.dart';
import '../task_detail/task_detail_page.dart';

/// Полный редактор во всплывающем окне (не отдельный экран).
/// [id] == null — режим создания (с предзаполнением из быстрого ввода).
/// [parentId] — создание сразу как дочерней задачи (FR-4): наследование
/// проекта/тегов/дедлайна применит репозиторий (FR-4.1).
/// Возвращает true, если задача была сохранена/создана (FR-1.4: быстрая
/// строка по этому флагу очищается, чтобы не плодить дубли).
Future<bool?> showTaskEditDialog(BuildContext context,
    {String? id,
    ParsedQuickInput? prefill,
    PoolContext? pool,
    String? parentId}) {
  return showDialog<bool>(
    context: context,
    builder: (_) => Dialog(
      // На телефоне стандартные отступы (40) съедают треть ширины (§5.4).
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720, maxHeight: 820),
        child: TaskEditPage(
            id: id, prefill: prefill, pool: pool, parentId: parentId),
      ),
    ),
  );
}

/// Полный редактор задачи (FR-2). Все атрибуты настраиваются через GUI —
/// спецсимволы быстрого ввода (FR-1.1) здесь не нужны.
/// Режим создания: [id] == null, поля предзаполнены из [prefill].
/// FR-2.1: «Сохранить» применяет изменения, не закрывая окно; закрытие —
/// крестом, при несохранённых изменениях — с вопросом.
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

/// Снимок полей для отслеживания несохранённых изменений (FR-2.1).
typedef _Snapshot = ({
  String title,
  String notes,
  int priority,
  int effort,
  DateTime? deadline,
  DateTime? scheduledAt,
  bool allDay,
  String project,
  String? parentId,
  Set<String> tags,
  RecurrenceUnit? recurrenceUnit,
  int recurrenceInterval,
});

class _TaskEditPageState extends ConsumerState<TaskEditPage> {
  final _title = TextEditingController();
  final _notes = TextEditingController();
  final _projectInput = TextEditingController();
  final _childInput = TextEditingController();
  final _recurrenceInterval = TextEditingController(text: '1');

  int _priority = 3;
  int _effort = 3;
  DateTime? _deadline;
  DateTime? _scheduledAt;
  bool _allDay = false;
  String? _parentId;
  RecurrenceUnit? _recurrenceUnit;
  final List<String> _tags = [];

  bool _loaded = false;
  _Snapshot? _orig;
  TextEditingController? _acProjectCtrl;

  bool get _isCreate => widget.id == null;
  int get _interval => int.tryParse(_recurrenceInterval.text.trim()) ?? 0;

  @override
  void dispose() {
    _title.dispose();
    _notes.dispose();
    _projectInput.dispose();
    _childInput.dispose();
    _recurrenceInterval.dispose();
    super.dispose();
  }

  _Snapshot _current() => (
        title: _title.text,
        notes: _notes.text,
        priority: _priority,
        effort: _effort,
        deadline: _deadline,
        scheduledAt: _scheduledAt,
        allDay: _allDay,
        project: _projectInput.text,
        parentId: _parentId,
        tags: _tags.toSet(),
        recurrenceUnit: _recurrenceUnit,
        recurrenceInterval: _interval,
      );

  bool _isDirty() {
    final o = _orig;
    if (o == null) return false;
    final c = _current();
    return o.title != c.title ||
        o.notes != c.notes ||
        o.priority != c.priority ||
        o.effort != c.effort ||
        o.deadline != c.deadline ||
        o.scheduledAt != c.scheduledAt ||
        o.allDay != c.allDay ||
        o.project != c.project ||
        o.parentId != c.parentId ||
        o.recurrenceUnit != c.recurrenceUnit ||
        o.recurrenceInterval != c.recurrenceInterval ||
        o.tags.length != c.tags.length ||
        !o.tags.containsAll(c.tags);
  }

  /// Быстрое создание дочерней задачи из редактора (FR-4): наследование
  /// проекта, тегов и дедлайна применяет репозиторий (FR-4.1).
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
      _allDay = p.allDay;
      _projectInput.text = p.project ?? '';
      _tags.addAll(p.tags);
    }
    _orig = _current();
  }

  void _load(TaskItem t) {
    _loaded = true;
    _title.text = t.title;
    _notes.text = t.notes;
    _priority = t.priority;
    _effort = t.effort;
    _deadline = t.deadline;
    _scheduledAt = t.scheduledAt;
    _allDay = t.allDay;
    _parentId = t.parentId;
    _recurrenceUnit = t.recurrenceUnit;
    _recurrenceInterval.text = '${t.recurrenceInterval}';
    final projects = ref.read(projectsProvider).value ?? const <Project>[];
    for (final p in projects) {
      if (p.id == t.projectId) _projectInput.text = p.name;
    }
    // Теги подгружаем из связующей таблицы — иначе сохранение их затирало.
    ref.read(tasksRepositoryProvider).getTagNames(t.id).then((names) {
      if (mounted) {
        setState(() {
          _tags
            ..clear()
            ..addAll(names);
          _orig = _current();
        });
      }
    });
  }

  /// FR-5.2: в режиме «без времени» время не запрашивается.
  Future<DateTime?> _pickDateTime(DateTime? initial) async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: initial ?? now,
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 5),
    );
    if (date == null || !mounted) return null;
    if (_allDay) return DateTime(date.year, date.month, date.day);
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial ?? now),
    );
    return DateTime(
        date.year, date.month, date.day, time?.hour ?? 0, time?.minute ?? 0);
  }

  /// FR-4.1: дедлайн «без времени» хранится как 23:59 того же дня.
  DateTime? get _effectiveDeadline => _deadline == null
      ? null
      : _allDay
          ? deadlineEndOfDay(_deadline!)
          : _deadline;

  Future<bool> _save(TaskItem? base, {required bool close}) async {
    final repo = ref.read(tasksRepositoryProvider);
    final title = _title.text.trim();
    if (title.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Введите название')));
      return false;
    }
    // Проект: свободный ввод с автодополнением (FR-1.3). Совпадение с
    // существующим (без учёта регистра) → его id, иначе — новый проект.
    final projectText = _projectInput.text.trim();
    String? projectId;
    String? projectName;
    if (projectText.isNotEmpty) {
      final projects = ref.read(projectsProvider).value ?? const <Project>[];
      for (final p in projects) {
        if (p.name.toLowerCase() == projectText.toLowerCase()) {
          projectId = p.id;
        }
      }
      if (projectId == null) projectName = projectText;
    }
    // Редактирование существующей задачи: новое имя проекта создаём
    // заранее — updateTask работает только с id (FR-1.3).
    if (!_isCreate && projectName != null) {
      projectId =
          await ref.read(tasksRepositoryProvider).createProject(projectName);
      projectName = null;
    }
    try {
      if (_isCreate) {
        await repo.createTask(
          title: title,
          notes: _notes.text,
          priority: _priority,
          effort: _effort,
          deadline: _scheduledAt != null ? null : _effectiveDeadline,
          scheduledAt: _scheduledAt,
          allDay: _allDay,
          projectId: projectId,
          projectName: projectName,
          parentId: _parentId,
          tagNames: _tags,
          pool: widget.pool,
          recurrenceUnit: _recurrenceUnit,
          recurrenceInterval: _interval,
        );
        if (mounted) context.pop(true);
        return true;
      }
      await repo.updateTask(
        base!.copyWith(
          title: title,
          notes: _notes.text,
          priority: _priority,
          effort: _effort,
          deadline: () => _scheduledAt != null ? null : _effectiveDeadline,
          scheduledAt: () => _scheduledAt,
          allDay: _allDay,
          projectId: () => projectId,
          parentId: () => _parentId,
          recurrenceUnit: () => _recurrenceUnit,
          recurrenceInterval: _interval,
          updatedAt: DateTime.now(),
          version: base.version + 1,
        ),
        tagNames: _tags,
      );
      if (mounted) {
        if (close) {
          context.pop(true);
        } else {
          // FR-2.1: сохранение без закрытия — фиксируем новый снимок.
          setState(() => _orig = _current());
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('Сохранено')));
        }
      }
      return true;
    } on StateError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
      return false;
    }
  }

  /// FR-2.1: закрытие крестом; при несохранённых изменениях — вопрос.
  Future<void> _close(TaskItem? base) async {
    if (!_isDirty()) {
      if (mounted) context.pop(false);
      return;
    }
    final action = await showDialog<String>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('Сохранить перед закрытием?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(dctx).pop('cancel'),
              child: const Text('Отмена')),
          TextButton(
              onPressed: () => Navigator.of(dctx).pop('discard'),
              child: const Text('Без сохранения')),
          FilledButton(
              onPressed: () => Navigator.of(dctx).pop('save'),
              child: const Text('Сохранить')),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'discard') context.pop(false);
    if (action == 'save') await _save(base, close: true);
  }

  Future<void> _delete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('Удалить задачу окончательно?'),
        content: const Text(
            'Активные потомки будут удалены вместе с задачей. Выполненные '
            'останутся в архиве и будут отвязаны от удалённого родителя. '
            'Действие необратимо.'),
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
      if (mounted) context.pop(true);
    }
  }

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
            child: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis)),
    ];
    if (current != null && candidates.every((t) => t.id != current)) {
      items.add(
          DropdownMenuItem(value: current, child: const Text('(недоступна)')));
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
    final projects = ref.watch(projectsProvider).value ?? const <Project>[];
    final allTags = ref.watch(tagsProvider).value ?? const [];

    // Кандидаты в родители: активные, без самой задачи и её потомков (FR-4).
    final descendants = (_isCreate || task == null)
        ? const <String>{}
        : descendantsOf(task.id, all).map((t) => t.id).toSet();
    final parentCandidates = all
        .where((t) => t.id != widget.id && !descendants.contains(t.id))
        .toList();

    TaskItem? parent;
    for (final t in all) {
      if (t.id == _parentId) parent = t;
    }
    final parentBound = parent?.scheduledAt ?? parent?.deadline;

    final children = _isCreate
        ? const <TaskItem>[]
        : all.where((t) => t.parentId == widget.id).toList();

    final isEvent = _scheduledAt != null;
    final canRecur = isEvent || _deadline != null || parentBound != null;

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
          // FR-2.1: «Сохранить» не закрывает окно; закрытие — крестом.
          TextButton(
            onPressed: (_isCreate || task != null)
                ? () => _save(task, close: _isCreate)
                : null,
            child: Text(_isCreate ? 'Создать' : 'Сохранить'),
          ),
          IconButton(
            icon: const Icon(Icons.close),
            tooltip: 'Закрыть',
            onPressed: () => _close(task),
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
                // FR-5.1: у события нет приоритета и трудоёмкости.
                if (!isEvent) ...[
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
                ],
                SwitchListTile(
                  title: const Text('Это событие'),
                  subtitle: const Text('Исполняется строго в конкретное время'),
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
                      setState(() {
                        _scheduledAt = null;
                        if (parentBound == null) _recurrenceUnit = null;
                      });
                    }
                  },
                ),
                if (isEvent)
                  ListTile(
                    leading: const Icon(Icons.event),
                    title: Text(_allDay
                        ? 'Дата: ${fmtDate(_scheduledAt)} (весь день)'
                        : 'Начало: ${fmtDt(_scheduledAt)}'),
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
                    title: Text(_deadline == null
                        ? 'Дедлайн не задан'
                        : _allDay
                            ? 'Дедлайн: ${fmtDate(_deadline)} (до конца дня)'
                            : 'Дедлайн: ${fmtDt(_deadline)}'),
                    // FR-4.1: дедлайн дочерней редактируется, но ограничен
                    // границей родителя (поджатие — в репозитории).
                    subtitle: parentBound == null
                        ? null
                        : Text('Не позже ${fmtDt(parentBound)} — '
                            'ограничение родителя'),
                    onTap: () async {
                      final dt = await _pickDateTime(_deadline);
                      if (dt != null) setState(() => _deadline = dt);
                    },
                    trailing: _deadline != null
                        ? IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () => setState(() {
                              _deadline = null;
                              if (parentBound == null) _recurrenceUnit = null;
                            }),
                          )
                        : null,
                  ),
                // FR-5.2: «без времени» — дедлайн до конца дня / событие
                // на весь день.
                if (isEvent || _deadline != null)
                  CheckboxListTile(
                    title: Text(isEvent
                        ? 'Событие на весь день'
                        : 'Без времени (до конца дня)'),
                    value: _allDay,
                    onChanged: (v) => setState(() => _allDay = v ?? false),
                    dense: true,
                  ),
                const SizedBox(height: 8),
                Text('Повторение',
                    style: Theme.of(context).textTheme.labelLarge),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(
                      width: 260,
                      child: DropdownButtonFormField<RecurrenceUnit?>(
                        key: ValueKey(_recurrenceUnit),
                        initialValue: _recurrenceUnit,
                        decoration: const InputDecoration(
                          labelText: 'Период',
                          border: OutlineInputBorder(),
                        ),
                        items: const [
                          DropdownMenuItem(
                              value: null, child: Text('Не повторять')),
                          DropdownMenuItem(
                              value: RecurrenceUnit.day, child: Text('Дни')),
                          DropdownMenuItem(
                              value: RecurrenceUnit.week,
                              child: Text('Недели')),
                          DropdownMenuItem(
                              value: RecurrenceUnit.month,
                              child: Text('Месяцы')),
                          DropdownMenuItem(
                              value: RecurrenceUnit.year, child: Text('Годы')),
                        ],
                        onChanged: canRecur
                            ? (unit) => setState(() => _recurrenceUnit = unit)
                            : null,
                      ),
                    ),
                    SizedBox(
                      width: 110,
                      child: TextField(
                        controller: _recurrenceInterval,
                        enabled: canRecur && _recurrenceUnit != null,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Интервал',
                          border: OutlineInputBorder(),
                        ),
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    canRecur
                        ? 'После выполнения появится следующий экземпляр; '
                            'дата считается от предыдущего срока.'
                        : 'Сначала задайте дедлайн или начало события.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                const Divider(),
                // FR-4.1: проект дочерней задачи жёстко наследуется —
                // поле недоступно.
                if (_parentId != null)
                  TextFormField(
                    enabled: false,
                    decoration: const InputDecoration(
                        labelText: 'Проект',
                        helperText: 'Проект наследуется от родителя'),
                    controller: _projectInput,
                  )
                else
                  Autocomplete<String>(
                    initialValue: TextEditingValue(text: _projectInput.text),
                    optionsBuilder: (v) {
                      final q = v.text.trim().toLowerCase();
                      if (q.isEmpty) return const <String>[];
                      return [
                        for (final p in projects)
                          if (!p.archived && p.name.toLowerCase().startsWith(q))
                            p.name,
                      ];
                    },
                    onSelected: (name) => _projectInput.text = name,
                    fieldViewBuilder:
                        (fctx, controller, focusNode, onSubmitted) {
                      // Слушатель вешаем один раз на контроллер —
                      // fieldViewBuilder вызывается при каждой перестройке.
                      if (!identical(_acProjectCtrl, controller)) {
                        _acProjectCtrl = controller;
                        controller.addListener(() {
                          _projectInput.text = controller.text;
                        });
                      }
                      return TextField(
                        controller: controller,
                        focusNode: focusNode,
                        decoration: const InputDecoration(
                            labelText: 'Проект',
                            helperText: 'Начните вводить — подскажем '
                                'существующие; новое имя создаст проект'),
                      );
                    },
                  ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String?>(
                  initialValue: _parentId,
                  decoration:
                      const InputDecoration(labelText: 'Родительская задача'),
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
                // FR-1.3: автодополнение существующих тегов.
                Autocomplete<String>(
                  optionsBuilder: (v) {
                    final q = v.text.trim().toLowerCase();
                    if (q.isEmpty) return const <String>[];
                    return [
                      for (final t in allTags)
                        if (!_tags.contains(t.name) &&
                            t.name.toLowerCase().startsWith(q))
                          t.name,
                    ];
                  },
                  onSelected: (name) => setState(() => _tags.add(name)),
                  fieldViewBuilder: (fctx, controller, focusNode, onSubmitted) {
                    return TextField(
                      controller: controller,
                      focusNode: focusNode,
                      decoration: const InputDecoration(hintText: 'Новый тег'),
                      onSubmitted: (value) {
                        final name = value.trim();
                        if (name.isNotEmpty && !_tags.contains(name)) {
                          setState(() => _tags.add(name));
                        }
                        controller.clear();
                      },
                    );
                  },
                ),
                if (!_isCreate) ...[
                  const Divider(),
                  Text(isEvent ? 'Подготовительные задачи' : 'Дочерние задачи',
                      style: Theme.of(context).textTheme.labelLarge),
                  if (isEvent)
                    const Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: Text(
                        'Дочерние задачи события — подготовка к нему; '
                        'дедлайн по умолчанию равен началу события, '
                        'можно раньше (FR-4.1).',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  for (final c in children)
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.subdirectory_arrow_right),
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
                        onPressed: () =>
                            showTaskEditDialog(context, parentId: widget.id),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 32),
              ],
            ),
    );
  }
}
