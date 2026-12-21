import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:table_calendar/table_calendar.dart';

import '../../data/tasks_repository.dart';
import '../../domain/models.dart';
import '../../domain/quick_parse.dart';
import '../../ui/format.dart';
import '../common/task_widgets.dart';

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

/// Календарь (FR-7): месяц/2 недели/неделя, события и дедлайны,
/// тап по дню — задачи дня, долгий тап — создание события.
class CalendarPage extends ConsumerStatefulWidget {
  const CalendarPage({super.key});

  @override
  ConsumerState<CalendarPage> createState() => _CalendarPageState();
}

class _CalendarPageState extends ConsumerState<CalendarPage> {
  /// Порядок переключения форматов стрелками (в обе стороны, циклично).
  static const _formatOrder = [
    CalendarFormat.month,
    CalendarFormat.twoWeeks,
    CalendarFormat.week,
  ];
  static const _formatNames = {
    CalendarFormat.month: 'Месяц',
    CalendarFormat.twoWeeks: '2 недели',
    CalendarFormat.week: 'Неделя',
  };
  static const _calendarStyle = CalendarStyle();

  /// Стандартная ячейка table_calendar + desktop-жест правой кнопкой.
  /// Стили берутся из того же CalendarStyle, поэтому оформление календаря
  /// не меняется; первичный тап по-прежнему обрабатывает сам TableCalendar.
  Widget _dayCell(
    DateTime day,
    Decoration decoration,
    TextStyle textStyle,
  ) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTap: () => _createEvent(day),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 250),
        margin: _calendarStyle.cellMargin,
        padding: _calendarStyle.cellPadding,
        decoration: decoration,
        alignment: _calendarStyle.cellAlignment,
        child: Text('${day.day}', style: textStyle),
      ),
    );
  }

  CalendarFormat _format = CalendarFormat.month;
  DateTime _focusedDay = DateTime.now();
  DateTime _selectedDay = DateTime.now();

  void _shiftFormat(int delta) {
    final i = _formatOrder.indexOf(_format);
    final next = (i + delta) % _formatOrder.length;
    setState(() => _format =
        _formatOrder[(next + _formatOrder.length) % _formatOrder.length]);
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux ||
        defaultTargetPlatform == TargetPlatform.macOS;
    final tasks = ref.watch(activeTasksProvider).value ?? const <TaskItem>[];

    final byDay = <DateTime, List<TaskItem>>{};
    for (final t in tasks) {
      final d = t.scheduledAt ?? t.deadline;
      if (d != null) byDay.putIfAbsent(_day(d), () => []).add(t);
    }
    final selected = byDay[_day(_selectedDay)] ?? const <TaskItem>[];

    return Scaffold(
      appBar: AppBar(title: const Text('Календарь')),
      body: Column(
        children: [
          // Переключатель формата: ‹ Месяц › — видно текущий режим,
          // стрелки листают в обе стороны.
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                icon: const Icon(Icons.chevron_left),
                tooltip: 'Предыдущий формат',
                onPressed: () => _shiftFormat(-1),
              ),
              SizedBox(
                width: 110,
                child: Text(
                  _formatNames[_format]!,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              IconButton(
                icon: const Icon(Icons.chevron_right),
                tooltip: 'Следующий формат',
                onPressed: () => _shiftFormat(1),
              ),
            ],
          ),
          TableCalendar<TaskItem>(
            firstDay: DateTime(2020),
            lastDay: DateTime(2036),
            focusedDay: _focusedDay,
            locale: 'ru_RU',
            startingDayOfWeek: StartingDayOfWeek.monday,
            calendarFormat: _format,
            availableCalendarFormats: _formatNames,
            // На desktop месяцы листаются стрелками. Стабильная сетка не даёт
            // PageView и AnimatedSize сдвигать hit-test при коротких pan-жестах.
            availableGestures:
                isDesktop ? AvailableGestures.none : AvailableGestures.all,
            sixWeekMonthsEnforced: isDesktop,
            calendarStyle: _calendarStyle,
            calendarBuilders: CalendarBuilders<TaskItem>(
              selectedBuilder: (_, day, __) => _dayCell(
                  day,
                  _calendarStyle.selectedDecoration,
                  _calendarStyle.selectedTextStyle),
              todayBuilder: (_, day, __) => _dayCell(
                  day,
                  _calendarStyle.todayDecoration,
                  _calendarStyle.todayTextStyle),
              outsideBuilder: (_, day, __) => _dayCell(
                  day,
                  _calendarStyle.outsideDecoration,
                  _calendarStyle.outsideTextStyle),
              disabledBuilder: (_, day, __) => _dayCell(
                  day,
                  _calendarStyle.disabledDecoration,
                  _calendarStyle.disabledTextStyle),
              defaultBuilder: (_, day, __) {
                final weekend = day.weekday == DateTime.saturday ||
                    day.weekday == DateTime.sunday;
                return _dayCell(
                  day,
                  weekend
                      ? _calendarStyle.weekendDecoration
                      : _calendarStyle.defaultDecoration,
                  weekend
                      ? _calendarStyle.weekendTextStyle
                      : _calendarStyle.defaultTextStyle,
                );
              },
            ),
            headerStyle: const HeaderStyle(formatButtonVisible: false),
            onFormatChanged: (f) => setState(() => _format = f),
            selectedDayPredicate: (d) => isSameDay(d, _selectedDay),
            onDaySelected: (sel, foc) => setState(() {
              _selectedDay = sel;
              _focusedDay = foc;
            }),
            onDayLongPressed: (sel, foc) => _createEvent(sel),
            onPageChanged: (f) => _focusedDay = f,
            eventLoader: (d) => byDay[_day(d)] ?? const [],
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text(fmtDate(_selectedDay),
                style: Theme.of(context).textTheme.titleSmall),
          ),
          Expanded(
            child: selected.isEmpty
                ? const Center(child: Text('На этот день задач нет'))
                : ListView(
                    children: [
                      for (final t in selected) TaskListTile(task: t),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  /// Создание события долгим тапом по дню (FR-7).
  Future<void> _createEvent(DateTime day) async {
    final controller = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: Text('Событие на ${fmtDate(day)}'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
              labelText: 'Название', border: OutlineInputBorder()),
          onSubmitted: (_) => Navigator.of(dctx).pop(true),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(dctx).pop(false),
              child: const Text('Отмена')),
          FilledButton(
              onPressed: () => Navigator.of(dctx).pop(true),
              child: const Text('Далее')),
        ],
      ),
    );
    if (confirmed != true || !mounted || controller.text.trim().isEmpty) {
      return;
    }
    final time = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 12, minute: 0),
    );
    if (time == null || !mounted) return;

    await ref.read(tasksRepositoryProvider).quickCreate(ParsedQuickInput(
          title: controller.text.trim(),
          isEvent: true,
          scheduledAt:
              DateTime(day.year, day.month, day.day, time.hour, time.minute),
        ));
  }
}
