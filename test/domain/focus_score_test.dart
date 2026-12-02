import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/domain/focus_score.dart';
import 'package:taskflow/domain/models.dart';

TaskItem task(
  String id, {
  int priority = 3,
  int effort = 3,
  DateTime? deadline,
  DateTime? scheduledAt,
  DateTime? boostUntil,
  DateTime? boostedAt,
  DateTime? snoozedUntil,
  DateTime? createdAt,
  int snoozed = 0,
}) {
  final created = createdAt ?? DateTime(2026, 1, 1);
  return TaskItem(
    id: id,
    title: 'Task $id',
    priority: priority,
    effort: effort,
    deadline: deadline,
    scheduledAt: scheduledAt,
    boostUntil: boostUntil,
    boostedAt: boostedAt,
    snoozedUntil: snoozedUntil,
    snoozedCount: snoozed,
    createdAt: created,
    updatedAt: created,
  );
}

void main() {
  final now = DateTime(2026, 11, 11, 12, 0);

  group('scoreOf', () {
    test('выше приоритет — выше скоринг', () {
      final low = task('a', priority: 2);
      final high = task('b', priority: 5);
      expect(scoreOf(high, now), greaterThan(scoreOf(low, now)));
    });

    test('ближе дедлайн — выше скоринг', () {
      final far = task('a', deadline: now.add(const Duration(days: 20)));
      final near = task('b', deadline: now.add(const Duration(hours: 5)));
      expect(scoreOf(near, now), greaterThan(scoreOf(far, now)));
    });

    test('просроченный дедлайн даёт максимальную срочность', () {
      expect(urgency(now.subtract(const Duration(days: 1)), now),
          greaterThan(1.0));
      expect(urgency(now.add(const Duration(hours: 10)), now), 0.9);
      expect(urgency(now.add(const Duration(days: 60)), now), 0);
    });
  });

  group('focusQueue', () {
    test('FIFO: равный скоринг — первой созданная раньше', () {
      final older = task('b', createdAt: DateTime(2026, 1, 1));
      final newer = task('a', createdAt: DateTime(2026, 2, 1));
      final queue = focusQueue([newer, older], now);
      expect(queue.first.id, 'b');
    });

    test('финальный тай-брейкер — id', () {
      final t1 = task('a', createdAt: DateTime(2026, 1, 1));
      final t2 = task('b', createdAt: DateTime(2026, 1, 1));
      final queue = focusQueue([t2, t1], now);
      expect(queue.first.id, 'a');
    });

    test('положительный offset выводит задачу выше более приоритетной', () {
      final plain = task('a', priority: 5);
      final raised = task('b', priority: 1)
          .applyBoost(100, now.add(const Duration(hours: 3)));
      final queue = focusQueue([plain, raised], now);
      expect(queue.first.id, 'b');
    });

    test('дебуст −1000 опускает фокусную задачу вниз очереди', () {
      final top = task('a', priority: 5)
          .applyDeboost(1000, now.add(const Duration(hours: 3)));
      final other = task('b', priority: 1);
      final queue = focusQueue([top, other], now);
      expect(queue.first.id, 'b');
    });

    test('истёкший offset не действует', () {
      final was = task('a', priority: 1)
          .applyBoost(100, now.subtract(const Duration(minutes: 1)));
      final plain = task('b', priority: 5);
      final queue = focusQueue([was, plain], now);
      expect(queue.first.id, 'b');
    });

    test('наступившее событие выше задачи с бустом', () {
      final raised = task('a', priority: 5)
          .applyBoost(500, now.add(const Duration(hours: 3)));
      // FR-5.1: окно по умолчанию = окну напоминания (15 минут).
      final event =
          task('e', scheduledAt: now.add(const Duration(minutes: 10)));
      final queue = focusQueue([raised, event], now);
      expect(queue.first.id, 'e');
    });

    test('FR-5.1: у события приоритет и трудоёмкость не влияют на скоринг', () {
      final a =
          task('a', priority: 5, effort: 1, scheduledAt: DateTime(2026, 12, 1));
      final b =
          task('b', priority: 1, effort: 5, scheduledAt: DateTime(2026, 12, 1));
      expect(scoreOf(a, now), scoreOf(b, now));
    });

    test('FR-6: при равном основном скоринге ранний дедлайн выше возраста', () {
      final laterDeadline = task('later-deadline',
          deadline: now.add(const Duration(hours: 10)),
          createdAt: DateTime(2026, 1, 1));
      final earlierDeadline = task('earlier-deadline',
          deadline: now.add(const Duration(hours: 5)),
          createdAt: DateTime(2026, 11, 1));
      expect(
          primaryScore(laterDeadline, now), primaryScore(earlierDeadline, now));
      expect(effectiveScore(laterDeadline, now),
          greaterThan(effectiveScore(earlierDeadline, now)));
      final queue = focusQueue([earlierDeadline, laterDeadline], now);
      expect(queue.first.id, 'earlier-deadline');
    });

    test('FR-6: ручное смещение может переставить задачи с разными дедлайнами',
        () {
      final earlier =
          task('earlier', deadline: now.add(const Duration(hours: 5)));
      final later = task('later', deadline: now.add(const Duration(hours: 10)))
          .applyBoost(1, now.add(const Duration(hours: 1)));
      final queue = focusQueue([earlier, later], now);
      expect(queue.first.id, 'later');
    });

    test('FR-6: одинаковый дедлайн — возрастной бонус и FIFO', () {
      final deadline = now.add(const Duration(hours: 5));
      final older =
          task('older', deadline: deadline, createdAt: DateTime(2026, 1, 1));
      final newer =
          task('newer', deadline: deadline, createdAt: DateTime(2026, 11, 1));
      final queue = focusQueue([newer, older], now);
      expect(queue.first.id, 'older');
    });

    test('FR-5.1: события вне окна ранжируются по времени начала', () {
      final later = task('a',
          scheduledAt: DateTime(2026, 12, 2, 12),
          createdAt: DateTime(2026, 1, 1));
      final earlier = task('b',
          scheduledAt: DateTime(2026, 12, 1, 12),
          createdAt: DateTime(2026, 11, 1));
      final queue = focusQueue([later, earlier], now);
      expect(queue.first.id, 'b');
    });

    test('FR-5.2: событие на весь день — в фокус-окне весь свой день', () {
      final event = TaskItem(
        id: 'e',
        title: 'На весь день',
        scheduledAt: DateTime(2026, 11, 11),
        allDay: true,
        createdAt: DateTime(2026, 1, 1),
        updatedAt: DateTime(2026, 1, 1),
      );
      expect(inEventWindow(event, now, const FocusConfig()), isTrue);
      expect(
        inEventWindow(
            event, now.add(const Duration(days: 1)), const FocusConfig()),
        isFalse,
      );
    });

    test('выполненные задачи исключаются из очереди', () {
      final done = TaskItem(
        id: 'd',
        title: 'done',
        status: TaskStatus.done,
        createdAt: DateTime(2026, 1, 1),
        updatedAt: DateTime(2026, 1, 1),
      );
      final queue = focusQueue([done], now);
      expect(queue, isEmpty);
    });
  });

  group('offsetForPosition', () {
    test('между соседями — середина интервала', () {
      // base 50, соседи 100 и 60 → цель 80 → offset +30.
      expect(offsetForPosition(base: 50, above: 100, below: 60), 30);
    });

    test('на вершину — на 1 выше верхней', () {
      expect(offsetForPosition(base: 50, above: null, below: 100), 51);
    });

    test('в низ — на 1 ниже нижней', () {
      expect(offsetForPosition(base: 50, above: 40, below: null), -11);
    });

    test('единственная задача — без смещения', () {
      expect(offsetForPosition(base: 50, above: null, below: null), 0);
    });
  });
}
