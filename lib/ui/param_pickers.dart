import 'package:flutter/material.dart';

/// Общие пикеры для редактирования параметров задачи «по нажатию».

/// Выбор уровня 1–5 (приоритет, трудоёмкость).
Future<int?> pickLevel(BuildContext context, String title, int current) {
  return showDialog<int>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: Text(title),
      children: [
        for (var i = 1; i <= 5; i++)
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop(i),
            child: Row(
              children: [
                if (i == current)
                  const Icon(Icons.check, size: 18)
                else
                  const SizedBox(width: 18),
                const SizedBox(width: 8),
                Text('$i'),
              ],
            ),
          ),
      ],
    ),
  );
}

class DatePickResult {
  final DateTime? value;
  final bool cleared;

  /// FR-5.2: выбрана «только дата» — без времени. Дедлайн трактуется
  /// как «до конца дня», событие — как событие на весь день.
  final bool allDay;

  const DatePickResult.set(this.value, {this.allDay = false}) : cleared = false;
  const DatePickResult.cleared()
      : value = null,
        cleared = true,
        allDay = false;
}

/// Выбор даты и времени; есть явное «Убрать» и «Только дата» (FR-5.2).
Future<DatePickResult?> pickDateTimeOrClear(
    BuildContext context, DateTime? current) async {
  final action = await showDialog<String>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: const Text('Дата и время'),
      children: [
        SimpleDialogOption(
          onPressed: () => Navigator.of(ctx).pop('pick'),
          child: const Text('Дата и время…'),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.of(ctx).pop('day'),
          child: const Text('Только дата (без времени)…'),
        ),
        if (current != null)
          SimpleDialogOption(
            onPressed: () => Navigator.of(ctx).pop('clear'),
            child: const Text('Убрать'),
          ),
        SimpleDialogOption(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('Отмена'),
        ),
      ],
    ),
  );
  if (action == null) return null;
  if (action == 'clear') return const DatePickResult.cleared();
  if (!context.mounted) return null;

  final now = DateTime.now();
  final date = await showDatePicker(
    context: context,
    initialDate: current ?? now,
    firstDate: DateTime(now.year - 1),
    lastDate: DateTime(now.year + 5),
  );
  if (date == null || !context.mounted) return null;
  if (action == 'day') {
    return DatePickResult.set(DateTime(date.year, date.month, date.day),
        allDay: true);
  }
  final time = await showTimePicker(
    context: context,
    initialTime: TimeOfDay.fromDateTime(current ?? now),
  );
  return DatePickResult.set(DateTime(
      date.year, date.month, date.day, time?.hour ?? 0, time?.minute ?? 0));
}
