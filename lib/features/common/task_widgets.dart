import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/tasks_repository.dart';
import '../../domain/focus_score.dart';
import '../../domain/models.dart';
import '../../domain/quick_parse.dart';
import '../../ui/format.dart';
import '../../ui/param_pickers.dart';
import '../task_detail/task_detail_page.dart';
import '../task_edit/task_edit_page.dart';
import 'close_parent_dialog.dart';

/// Поле быстрого ввода (FR-1, FR-1.1). Опционально принимает контекст
/// подпула для предзаполнения тега/проекта (FR-3). Иконка настройки
/// открывает полный редактор с предзаполнением из распознанных токенов.
/// FR-1.3: при вводе #тега/@проекта под полем показываются подсказки
/// существующих; FR-1.4: после сохранения через редактор строка
/// очищается, повторный Enter не создаёт дубль.
class QuickInputField extends ConsumerStatefulWidget {
  final PoolContext? pool;
  final String hint;

  /// Автофокус поднимает клавиатуру сразу — уместно только на стартовом
  /// экране десктопа. В пулах и на мобильных клавиатура не должна
  /// выскакивать сама (§5.4: вход в пул — это просмотр, а не ввод).
  final bool autofocus;

  const QuickInputField(
      {super.key,
      this.pool,
      this.hint = 'Новая задача…',
      this.autofocus = false});

  @override
  ConsumerState<QuickInputField> createState() => _QuickInputFieldState();
}

class _QuickInputFieldState extends ConsumerState<QuickInputField> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// FR-5.1: у события приоритет и трудоёмкость не действуют — токены
  /// принимаем, но честно предупреждаем.
  void _warnIfEventParams(ParsedQuickInput parsed) {
    if (parsed.isEvent && (parsed.priority != null || parsed.effort != null)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('У события приоритет и трудоёмкость не действуют')));
    }
  }

  Future<void> _submit() async {
    final text = _controller.text;
    if (text.trim().isEmpty) return;
    final parsed = parseQuickInput(text, DateTime.now());
    _warnIfEventParams(parsed);
    try {
      await ref
          .read(tasksRepositoryProvider)
          .quickCreate(parsed, pool: widget.pool);
      _controller.clear();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  Future<void> _openEditor() async {
    final parsed = parseQuickInput(_controller.text, DateTime.now());
    _warnIfEventParams(parsed);
    final saved =
        await showTaskEditDialog(context, prefill: parsed, pool: widget.pool);
    // FR-1.4: задача сохранена через редактор — исходная строка больше
    // не нужна; иначе Enter по ней создавал дубль.
    if (saved == true) _controller.clear();
  }

  /// FR-1.3: последний токен вида #.../@... → подсказки существующих
  /// тегов/проектов (префикс без учёта регистра).
  List<String> _suggestions() {
    final text = _controller.text;
    final match = RegExp(r'([#@])([\p{L}\p{N}_-]*)$', unicode: true)
        .firstMatch(text.trimRight());
    if (match == null) return const [];
    final prefix = match.group(2)!.toLowerCase();
    if (match.group(1) == '#') {
      final tags = ref.read(tagsProvider).value ?? const [];
      return [
        for (final t in tags)
          if (t.name.toLowerCase().startsWith(prefix)) t.name,
      ].take(5).toList();
    }
    final projects = ref.read(projectsProvider).value ?? const [];
    return [
      for (final p in projects)
        if (!p.archived && p.name.toLowerCase().startsWith(prefix)) p.name,
    ].take(5).toList();
  }

  void _applySuggestion(String name) {
    final text = _controller.text.trimRight();
    final match = RegExp(r'([#@])([\p{L}\p{N}_-]*)$', unicode: true)
        .firstMatch(text);
    if (match == null) return;
    _controller.text =
        '${text.substring(0, match.start)}${match.group(1)}$name ';
    _controller.selection =
        TextSelection.collapsed(offset: _controller.text.length);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final suggestions = _suggestions();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _controller,
          autofocus: widget.autofocus,
          textInputAction: TextInputAction.done,
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => _submit(),
          decoration: InputDecoration(
            hintText: widget.hint,
            helperText:
                '#тег @проект !приоритет ~трудоёмкость дата «событие»',
            helperMaxLines: 2,
            border: const OutlineInputBorder(),
            suffixIcon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: const Icon(Icons.tune),
                  tooltip: 'Открыть в редакторе',
                  onPressed: _openEditor,
                ),
                IconButton(
                  icon: const Icon(Icons.add),
                  onPressed: _submit,
                  tooltip: 'Сохранить',
                ),
              ],
            ),
          ),
        ),
        if (suggestions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Wrap(
              spacing: 6,
              children: [
                for (final s in suggestions)
                  ActionChip(
                    label: Text(s),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _applySuggestion(s),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Название задачи, редактируемое прямо на месте (без диалогов).
/// Общий виджет: окно задачи, фокус-карточка. Принимает только строку
/// названия, стиль и колбэк сохранения — ничего не знает о репозитории.
class InlineTitle extends StatefulWidget {
  final String title;
  final TextStyle? style;
  final ValueChanged<String> onSave;

  const InlineTitle({
    super.key,
    required this.title,
    required this.onSave,
    this.style,
  });

  @override
  State<InlineTitle> createState() => _InlineTitleState();
}

class _InlineTitleState extends State<InlineTitle> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.title);
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus) _save();
    });
  }

  @override
  void didUpdateWidget(InlineTitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Задача обновилась снаружи (другой фокус, синхронизация, полный
    // редактор) — контроллер обязан показывать актуальное название,
    // иначе при потере фокуса старый текст затрёт новое название,
    // а родительская замыкание запишет устаревший снимок задачи.
    if (oldWidget.title != widget.title && _controller.text != widget.title) {
      _controller.text = widget.title;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _save() {
    final value = _controller.text.trim();
    if (value.isEmpty || value == widget.title) return;
    widget.onSave(value);
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _controller,
      focusNode: _focus,
      style: widget.style ?? Theme.of(context).textTheme.headlineSmall,
      // Многострочное название: карточка растёт в высоту (§5.4),
      // сохранение — по потере фокуса.
      maxLines: null,
      keyboardType: TextInputType.multiline,
      decoration: const InputDecoration(
        border: InputBorder.none,
        isDense: true,
        hintText: 'Название задачи',
      ),
      onSubmitted: (_) => _save(),
    );
  }
}

/// Редактируемые параметры задачи «по нажатию» (приоритет, трудоёмкость,
/// дедлайн/событие). Используется в фокус-карточке и окне задачи.
/// FR-5.1: у события приоритета и трудоёмкости нет. FR-4.1: дедлайн
/// дочерней задачи редактируется, но ограничен границей родителя
/// (поджатие выполняет репозиторий).
class EditableParams extends ConsumerWidget {
  final TaskItem task;

  const EditableParams({super.key, required this.task});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.read(tasksRepositoryProvider);

    Future<void> save(TaskItem Function() edit) async {
      final updated = edit();
      await repo.updateTask(updated.copyWith(
        updatedAt: DateTime.now(),
        version: task.version + 1,
      ));
    }

    final offset = effectiveScoreOffset(task, DateTime.now());

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        if (offset != 0)
          ActionChip(
            avatar: Icon(offset < 0 ? Icons.south : Icons.north, size: 16),
            label: Text(
                '${offset < 0 ? 'Понижена' : 'Повышена'} до ${fmtDt(task.scoreOffsetUntil)}'),
            tooltip: 'Снять смещение в очереди',
            onPressed: () => repo.setScoreOffset(task.id, 0, null),
          ),
        if (!task.isEvent) ...[
          ActionChip(
            avatar: const Icon(Icons.priority_high, size: 16),
            label: Text('Приоритет ${task.priority}'),
            onPressed: () async {
              final v = await pickLevel(context, 'Приоритет', task.priority);
              if (v != null) await save(() => task.copyWith(priority: v));
            },
          ),
          ActionChip(
            avatar: const Icon(Icons.fitness_center, size: 16),
            label: Text('Трудоёмкость ${task.effort}'),
            onPressed: () async {
              final v = await pickLevel(context, 'Трудоёмкость', task.effort);
              if (v != null) await save(() => task.copyWith(effort: v));
            },
          ),
        ],
        if (task.scheduledAt != null)
          ActionChip(
            avatar: const Icon(Icons.event, size: 16),
            label: Text(task.allDay
                ? 'Событие: ${fmtDate(task.scheduledAt)} (весь день)'
                : 'Событие: ${fmtDt(task.scheduledAt)}'),
            tooltip: 'Изменить время события',
            onPressed: () async {
              final r = await pickDateTimeOrClear(context, task.scheduledAt);
              if (r == null) return;
              await save(() => task.copyWith(
                    scheduledAt: () => r.cleared ? null : r.value,
                    allDay: !r.cleared && r.allDay,
                  ));
            },
          )
        else
          ActionChip(
            avatar: const Icon(Icons.flag_outlined, size: 16),
            label: Text(task.deadline == null
                ? 'Дедлайн'
                : task.allDay
                    ? 'Дедлайн: ${fmtDate(task.deadline)}'
                    : 'Дедлайн: ${fmtDt(task.deadline)}'),
            onPressed: () async {
              final r = await pickDateTimeOrClear(context, task.deadline);
              if (r == null) return;
              await save(() => task.copyWith(
                    deadline: () => r.cleared
                        ? null
                        : r.allDay
                            ? deadlineEndOfDay(r.value!)
                            : r.value,
                    allDay: !r.cleared && r.allDay,
                  ));
            },
          ),
      ],
    );
  }
}

/// Карточка фокус-задачи (FR-1). Панель действий — вертикальная колонка
/// у правого края (выполнить / отложить / редактор), названию и заметкам
/// достаётся вся остальная ширина и они переносятся по строкам; высота
/// карточки подстраивается под содержимое, но не выше половины экрана —
/// дальше скролл. Редактирование параметров — по нажатию на сами
/// параметры.
/// FR-3.5: [compact] — вариант для экранов пулов: не выше четверти
/// экрана, название обрезается многоточием, заметки — одна строка,
/// компактные кнопки.
class FocusCard extends ConsumerWidget {
  final TaskItem? task;
  final bool compact;

  const FocusCard({super.key, required this.task, this.compact = false});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (task == null) {
      return const Card(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Center(child: Text('Нет активных задач')),
        ),
      );
    }
    final repo = ref.read(tasksRepositoryProvider);
    final t = task!;
    final cs = Theme.of(context).colorScheme;
    // Фокус выделяется визуально: тонированный фон + окантовка,
    // без слова «Фокус».
    return Card(
      elevation: 2,
      color: cs.secondaryContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.primary, width: 1.5),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight:
              MediaQuery.of(context).size.height * (compact ? 0.25 : 0.5),
        ),
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 4, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (compact)
                        Text(
                          t.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium,
                        )
                      else
                        InlineTitle(
                          key: ValueKey(t.id),
                          title: t.title,
                          style: Theme.of(context).textTheme.titleLarge,
                          onSave: (value) => repo.updateTask(t.copyWith(
                                title: value,
                                updatedAt: DateTime.now(),
                                version: t.version + 1,
                              )),
                        ),
                      if (t.notes.isNotEmpty)
                        Text(
                          t.notes,
                          maxLines: compact ? 1 : null,
                          overflow: compact ? TextOverflow.ellipsis : null,
                          style: (compact
                                  ? Theme.of(context).textTheme.bodyMedium
                                  : Theme.of(context).textTheme.bodyLarge)
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      const SizedBox(height: 8),
                      EditableParams(task: t),
                    ],
                  ),
                ),
                // Панель управления: вертикально сверху вниз.
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton.filled(
                      icon: Icon(Icons.check, size: compact ? 18 : 20),
                      visualDensity:
                          compact ? VisualDensity.compact : null,
                      tooltip: 'Выполнено',
                      onPressed: () => _complete(context, ref, t),
                    ),
                    IconButton(
                      icon: Icon(Icons.snooze_outlined,
                          size: compact ? 18 : 20),
                      visualDensity:
                          compact ? VisualDensity.compact : null,
                      tooltip: 'Отложить',
                      onPressed: () {
                        final now = DateTime.now();
                        repo.setScoreOffset(
                            t.id, focusSnoozeOffset, endOfDay(now));
                      },
                    ),
                    IconButton(
                      icon: Icon(Icons.edit_outlined,
                          size: compact ? 18 : 20),
                      visualDensity:
                          compact ? VisualDensity.compact : null,
                      tooltip: 'Открыть в редакторе',
                      onPressed: () => showTaskEditDialog(context, id: t.id),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Закрытие задачи с обработкой инварианта дерева (FR-4).
Future<void> _complete(
    BuildContext context, WidgetRef ref, TaskItem task) async {
  final repo = ref.read(tasksRepositoryProvider);
  try {
    await repo.completeTask(task.id);
  } on StateError {
    if (context.mounted) await showCloseParentDialog(context, ref, task);
  }
}

/// Плитка задачи в списке пула. Тап — окно задачи (FR-2, FR-4).
/// FR-5.1: у события нет приоритета — показывается время начала.
class TaskListTile extends ConsumerWidget {
  final TaskItem task;

  const TaskListTile({super.key, required this.task});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final subtitle = <String>[
      if (!task.isEvent) '!${task.priority}',
      if (task.deadline != null)
        task.allDay ? 'до ${fmtDate(task.deadline)}' : 'до ${fmtDt(task.deadline)}',
      if (task.isEvent)
        task.allDay
            ? '${fmtDate(task.scheduledAt)} (весь день)'
            : fmtDt(task.scheduledAt),
    ].join(' · ');
    return ListTile(
      title: Text(task.title),
      subtitle: Text(subtitle),
      leading: Icon(task.isEvent ? Icons.event : Icons.task_alt),
      onTap: () => showTaskDialog(context, task.id),
      trailing: IconButton(
        icon: const Icon(Icons.check_circle_outline),
        tooltip: 'Выполнено',
        onPressed: () => _complete(context, ref, task),
      ),
    );
  }
}
