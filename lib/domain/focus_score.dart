import 'dart:math' as math;

import 'models.dart';

/// Конфигурация формулы фокуса (FR-6). Все коэффициенты редактируемы
/// пользователем в настройках.
class FocusConfig {
  final double priorityWeight; // 10
  final double urgencyFactor; // 1
  final double ageBonusPerDay; // 0.1
  final double ageBonusCap; // 5
  final double effortPenaltyPerPoint; // 1
  final double eventBoostScore; // 1000

  /// FR-5.1: окно выхода события в фокус = окно напоминания о нём
  /// (настройка event_reminder_min, по умолчанию 15 минут до начала).
  final Duration eventBoostWindow;

  const FocusConfig({
    this.priorityWeight = 10,
    this.urgencyFactor = 1,
    this.ageBonusPerDay = 0.1,
    this.ageBonusCap = 5,
    this.effortPenaltyPerPoint = 1,
    this.eventBoostScore = 1000,
    this.eventBoostWindow = const Duration(minutes: 15),
  });
}

/// Фиксированный дебуст кнопки «Отложить» у фокус-задачи (FR-6.3).
const double focusSnoozeOffset = -1000;

/// Конец текущих суток — срок действия ручного смещения (буст/дебуст).
DateTime endOfDay(DateTime now) => DateTime(now.year, now.month, now.day + 1);

/// Непрерывная экспоненциальная срочность (ARCHITECTURE.md, FR-6).
/// За 30 суток до срока равна 1, дальше плавно стремится к нулю, ближе —
/// растёт. Ограничение показателя не даёт просрочке расти бесконечно.
/// Отсутствие дедлайна — нейтральный уровень 1: дальний срок не даёт задаче
/// преимущества, а наступающий в течение 30 суток — даёт.
double urgency(DateTime? deadline, DateTime now) {
  if (deadline == null) return 1;
  final days =
      deadline.difference(now).inMicroseconds / Duration.microsecondsPerDay;
  final exponent = math.min(40.0, 30.0 - days);
  return math.pow(1.1, exponent).toDouble();
}

double ageBonus(DateTime createdAt, DateTime now, FocusConfig cfg) {
  final days = now.difference(createdAt).inHours / 24.0;
  final bonus = days * cfg.ageBonusPerDay;
  return bonus > cfg.ageBonusCap ? cfg.ageBonusCap : bonus;
}

/// Событие «наступило»: окно eventBoostWindow до начала и далее до закрытия.
/// Событие на весь день (FR-5.2) — в фокус-окне весь свой день.
bool inEventWindow(TaskItem t, DateTime now, FocusConfig cfg) {
  final start = t.scheduledAt;
  if (start == null) return false;
  if (t.allDay) {
    return now.year == start.year &&
        now.month == start.month &&
        now.day == start.day;
  }
  return !now.isBefore(start.subtract(cfg.eventBoostWindow));
}

/// Основной скоринг без возрастного бонуса и внешних добавок.
/// FR-6: именно он сравнивается до точного дедлайна, чтобы возраст задачи
/// не мог поставить более поздний дедлайн выше при прочих равных.
double baseScoreOf(TaskItem t, DateTime now,
    [FocusConfig cfg = const FocusConfig()]) {
  if (t.isEvent) return 0;
  return cfg.priorityWeight * t.priority +
      cfg.urgencyFactor * urgency(t.deadline, now) -
      cfg.effortPenaltyPerPoint * t.effort;
}

/// Полный скоринг задачи, включая возрастной бонус. Используется после
/// сравнения основного скоринга и точного дедлайна.
double scoreOf(TaskItem t, DateTime now,
        [FocusConfig cfg = const FocusConfig()]) =>
    baseScoreOf(t, now, cfg) + ageBonus(t.createdAt, now, cfg);

/// Активное ручное смещение (FR-6.3): 0, если не задано или истекло.
double effectiveScoreOffset(TaskItem t, DateTime now) =>
    (t.scoreOffsetUntil != null && t.scoreOffsetUntil!.isAfter(now))
        ? t.scoreOffset
        : 0;

/// Первичный скоринг очереди: без возрастного бонуса, но с бонусом пулов
/// и ручным смещением. При равенстве сравнивается точный дедлайн.
double primaryScore(TaskItem t, DateTime now,
        [FocusConfig cfg = const FocusConfig()]) =>
    baseScoreOf(t, now, cfg) + t.poolBonus + effectiveScoreOffset(t, now);

/// Итоговый скоринг с возрастным бонусом, бонусом пулов и смещением.
double effectiveScore(TaskItem t, DateTime now,
        [FocusConfig cfg = const FocusConfig()]) =>
    scoreOf(t, now, cfg) + t.poolBonus + effectiveScoreOffset(t, now);

/// Какое смещение нужно задаче с базовым скорингом [base], чтобы встать
/// между соседями с итоговыми скорингами [above] (выше) и [below] (ниже).
/// null — край очереди: ставим на 1 выше верхней / на 1 ниже нижней.
double offsetForPosition({
  required double base,
  double? above,
  double? below,
}) {
  final double target;
  if (above == null && below == null) {
    return 0;
  } else if (above == null) {
    target = below! + 1;
  } else if (below == null) {
    target = above - 1;
  } else {
    target = (above + below) / 2;
  }
  return target - base;
}

/// Ближайший момент, когда очередь может измениться без записи в БД.
/// Экспонента непрерывна, поэтому отдельно обновляем её на границе суток;
/// дискретные переходы (событие и истечение offset) планируются точно.
DateTime? nextFocusChange(
  List<TaskItem> tasks,
  DateTime now, {
  FocusConfig cfg = const FocusConfig(),
}) {
  final active = tasks.where((t) => t.status == TaskStatus.active);
  if (active.isEmpty) return null;
  final candidates = <DateTime>[endOfDay(now)];
  for (final task in active) {
    final offsetUntil = task.scoreOffsetUntil;
    if (offsetUntil != null && offsetUntil.isAfter(now)) {
      candidates.add(offsetUntil);
    }
    final start = task.scheduledAt;
    if (start == null) continue;
    if (task.allDay) {
      final dayStart = DateTime(start.year, start.month, start.day);
      if (dayStart.isAfter(now)) candidates.add(dayStart);
    } else {
      final windowStart = start.subtract(cfg.eventBoostWindow);
      if (windowStart.isAfter(now)) candidates.add(windowStart);
    }
  }
  candidates.sort();
  return candidates.first;
}

/// Фокус-очередь (FR-6, FR-6.3). Порядок:
/// 1. Ярус наступивших событий — по времени начала (раньше = выше).
/// 2. Обычная очередь — primaryScore DESC, точный deadline ASC (NULL
/// последним), effectiveScore DESC, createdAt ASC (FIFO), id ASC.
List<TaskItem> focusQueue(
  List<TaskItem> tasks,
  DateTime now, {
  FocusConfig cfg = const FocusConfig(),
}) {
  final active = tasks.where((t) => t.status == TaskStatus.active).toList();
  active.sort((a, b) => _compare(a, b, now, cfg));
  return active;
}

int _compare(TaskItem a, TaskItem b, DateTime now, FocusConfig cfg) {
  final ea = inEventWindow(a, now, cfg);
  final eb = inEventWindow(b, now, cfg);
  if (ea != eb) return ea ? -1 : 1;
  if (ea && eb) {
    final c = a.scheduledAt!.compareTo(b.scheduledAt!);
    return c != 0 ? c : _fifo(a, b);
  }

  // FR-5.1: события вне окна — по времени начала (раньше = выше),
  // независимо от возрастного бонуса и ручного смещения.
  if (a.isEvent && b.isEvent) {
    final s = a.scheduledAt!.compareTo(b.scheduledAt!);
    if (s != 0) return s;
  }
  // FR-6: сначала основной скоринг без возраста. Точный дедлайн —
  // следующий критерий, поэтому старая задача с поздним дедлайном не
  // обгоняет более срочную при прочих равных.
  final primary =
      primaryScore(b, now, cfg).compareTo(primaryScore(a, now, cfg));
  if (primary != 0) return primary;

  final ad = a.deadline;
  final bd = b.deadline;
  if (ad != null || bd != null) {
    if (ad == null) return 1;
    if (bd == null) return -1;
    final byDeadline = ad.compareTo(bd);
    if (byDeadline != 0) return byDeadline;
  }

  final total =
      effectiveScore(b, now, cfg).compareTo(effectiveScore(a, now, cfg));
  if (total != 0) return total;
  return _fifo(a, b);
}

/// FIFO-тай-брейкер: раньше созданная — выше; id — финальный детерминизм.
int _fifo(TaskItem a, TaskItem b) {
  final c = a.createdAt.compareTo(b.createdAt);
  return c != 0 ? c : a.id.compareTo(b.id);
}
