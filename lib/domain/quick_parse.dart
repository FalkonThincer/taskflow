/// Умный парсинг быстрого ввода (FR-1.1). Чистая функция, без зависимостей.
///
/// Поддерживаемые токены:
///   #тег  @проект  !приоритет(1-5)  ~трудоёмкость(1-5)
///   даты: сегодня | завтра | послезавтра | через N день/дня/дней |
///         дд.мм[.гггг] | чч:мм | (в|во) пн|вт|ср|чт|пт|сб|вс
///   событие — маркер: распознанное время становится scheduledAt.
class ParsedQuickInput {
  final String title;
  final List<String> tags;
  final String? project;
  final int? priority;
  final int? effort;
  final DateTime? deadline;
  final DateTime? scheduledAt;
  final bool isEvent;

  /// FR-5.2: дата задана без времени — дедлайн «до конца дня» (23:59)
  /// или событие на весь день.
  final bool allDay;

  const ParsedQuickInput({
    required this.title,
    this.tags = const [],
    this.project,
    this.priority,
    this.effort,
    this.deadline,
    this.scheduledAt,
    this.isEvent = false,
    this.allDay = false,
  });
}

final _tagRe = RegExp(r'^#([\p{L}\p{N}_-]+)$', unicode: true);
final _projectRe = RegExp(r'^@([\p{L}\p{N}_-]+)$', unicode: true);
final _priorityRe = RegExp(r'^!([1-5])$');
final _effortRe = RegExp(r'^~([1-5])$');
final _timeRe = RegExp(r'^(\d{1,2}):(\d{2})$');
final _dateRe = RegExp(r'^(\d{1,2})\.(\d{1,2})(?:\.(\d{2,4}))?$');
final _numberRe = RegExp(r'^\d+$');

const _weekdays = {
  'пн': DateTime.monday,
  'вт': DateTime.tuesday,
  'ср': DateTime.wednesday,
  'чт': DateTime.thursday,
  'пт': DateTime.friday,
  'сб': DateTime.saturday,
  'вс': DateTime.sunday,
};

ParsedQuickInput parseQuickInput(String raw, DateTime now) {
  final tokens = raw.trim().split(RegExp(r'\s+'));
  final titleParts = <String>[];
  final tags = <String>[];
  String? project;
  int? priority;
  int? effort;
  var isEvent = false;
  DateTime? date; // дата без времени
  int? hour;
  int? minute;

  DateTime today() => DateTime(now.year, now.month, now.day);

  var i = 0;
  while (i < tokens.length) {
    var token = tokens[i];
    final lower = token.toLowerCase();

    Match? m;
    if ((m = _tagRe.firstMatch(token)) != null) {
      tags.add(m!.group(1)!);
    } else if ((m = _projectRe.firstMatch(token)) != null) {
      project = m!.group(1)!;
    } else if ((m = _priorityRe.firstMatch(token)) != null) {
      priority = int.parse(m!.group(1)!);
    } else if ((m = _effortRe.firstMatch(token)) != null) {
      effort = int.parse(m!.group(1)!);
    } else if (lower == 'событие') {
      isEvent = true;
    } else if (lower == 'сегодня') {
      date = today();
    } else if (lower == 'завтра') {
      date = today().add(const Duration(days: 1));
    } else if (lower == 'послезавтра') {
      date = today().add(const Duration(days: 2));
    } else if (lower == 'через' &&
        i + 2 < tokens.length &&
        _numberRe.hasMatch(tokens[i + 1]) &&
        RegExp(r'^д(ень|ня|ней)$').hasMatch(tokens[i + 2].toLowerCase())) {
      date = today().add(Duration(days: int.parse(tokens[i + 1])));
      i += 2;
    } else if ((lower == 'в' || lower == 'во') &&
        i + 1 < tokens.length &&
        _weekdays.containsKey(tokens[i + 1].toLowerCase())) {
      date = _nextWeekday(today(), _weekdays[tokens[i + 1].toLowerCase()]!);
      i += 1;
    } else if (_weekdays.containsKey(lower)) {
      date = _nextWeekday(today(), _weekdays[lower]!);
    } else if ((m = _timeRe.firstMatch(token)) != null) {
      hour = int.parse(m!.group(1)!);
      minute = int.parse(m.group(2)!);
    } else if ((m = _dateRe.firstMatch(token)) != null) {
      final day = int.parse(m!.group(1)!);
      final month = int.parse(m.group(2)!);
      var year = m.group(3) != null ? int.parse(m.group(3)!) : now.year;
      if (year < 100) year += 2000;
      final candidate = DateTime(year, month, day);
      // без года: ближайшая такая дата в будущем
      date = (m.group(3) == null && candidate.isBefore(today()))
          ? DateTime(year + 1, month, day)
          : candidate;
    } else {
      titleParts.add(token);
    }
    i += 1;
  }

  DateTime? dateTime;
  if (date != null || hour != null) {
    var d = date ?? today();
    final h = hour ?? 0;
    final min = minute ?? 0;
    dateTime = DateTime(d.year, d.month, d.day, h, min);
    // Только время, и оно уже прошло сегодня — переносим на завтра.
    if (date == null && hour != null && !dateTime.isAfter(now)) {
      d = d.add(const Duration(days: 1));
      dateTime = DateTime(d.year, d.month, d.day, h, min);
    }
  }

  // FR-5.2: дата без времени. Дедлайн — до конца дня (23:59), событие —
  // на весь день (00:00 + флаг allDay).
  final allDay = date != null && hour == null;
  final effectiveDateTime = (allDay && !isEvent && dateTime != null)
      ? deadlineEndOfDay(dateTime)
      : dateTime;

  return ParsedQuickInput(
    title: titleParts.join(' '),
    tags: tags,
    project: project,
    priority: priority,
    effort: effort,
    isEvent: isEvent,
    allDay: allDay,
    scheduledAt: isEvent ? effectiveDateTime : null,
    deadline: isEvent ? null : effectiveDateTime,
  );
}

/// Конец дня для дедлайна без времени (FR-5.2): 23:59.
DateTime deadlineEndOfDay(DateTime d) => DateTime(d.year, d.month, d.day, 23, 59);

/// Ближайший следующий указанный день недели (если сегодня — то сегодня
/// не считается: берём следующий, т.к. «в пт» обычно про будущее).
DateTime _nextWeekday(DateTime from, int weekday) {
  var days = (weekday - from.weekday) % 7;
  if (days == 0) days = 7;
  return from.add(Duration(days: days));
}
