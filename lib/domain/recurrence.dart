/// Правила повторения задач и событий (FR-12). Чистый доменный код:
/// следующий экземпляр рассчитывается от даты предыдущего, а не от даты
/// фактического выполнения, поэтому просрочка не сдвигает расписание.
library;

enum RecurrenceUnit { day, week, month, year }

DateTime nextRecurrenceDate(
  DateTime previous,
  RecurrenceUnit unit,
  int interval,
) {
  if (interval < 1) throw ArgumentError('Интервал повторения должен быть ≥ 1');
  switch (unit) {
    case RecurrenceUnit.day:
      return previous.add(Duration(days: interval));
    case RecurrenceUnit.week:
      return previous.add(Duration(days: 7 * interval));
    case RecurrenceUnit.month:
      return _addMonths(previous, interval);
    case RecurrenceUnit.year:
      return _addMonths(previous, 12 * interval);
  }
}

/// Календарное добавление месяцев с ограничением дня концом месяца:
/// 31 января + 1 месяц = 28/29 февраля, 29 февраля + 1 год = 28 февраля.
DateTime _addMonths(DateTime value, int months) {
  final monthIndex = value.month - 1 + months;
  final year = value.year + monthIndex ~/ 12;
  final month = monthIndex % 12 + 1;
  final lastDay = DateTime(year, month + 1, 0).day;
  final day = value.day <= lastDay ? value.day : lastDay;
  return DateTime(
    year,
    month,
    day,
    value.hour,
    value.minute,
    value.second,
    value.millisecond,
    value.microsecond,
  );
}
