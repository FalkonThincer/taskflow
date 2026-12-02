import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/domain/recurrence.dart';

void main() {
  group('nextRecurrenceDate', () {
    test('день и неделя сохраняют время и используют заданный интервал', () {
      final start = DateTime(2026, 12, 3, 18, 45);
      expect(nextRecurrenceDate(start, RecurrenceUnit.day, 3),
          DateTime(2026, 12, 6, 18, 45));
      expect(nextRecurrenceDate(start, RecurrenceUnit.week, 2),
          DateTime(2026, 12, 17, 18, 45));
    });

    test('месяц календарный, а не фиксированные 30 дней', () {
      final start = DateTime(2026, 1, 15, 9, 20);
      expect(nextRecurrenceDate(start, RecurrenceUnit.month, 2),
          DateTime(2026, 3, 15, 9, 20));
    });

    test('31 число ограничивается последним днём следующего месяца', () {
      expect(
          nextRecurrenceDate(DateTime(2026, 1, 31, 8), RecurrenceUnit.month, 1),
          DateTime(2026, 2, 28, 8));
      expect(
          nextRecurrenceDate(DateTime(2024, 1, 31, 8), RecurrenceUnit.month, 1),
          DateTime(2024, 2, 29, 8));
    });

    test('29 февраля в невисокосном году становится 28 февраля', () {
      expect(
          nextRecurrenceDate(DateTime(2024, 2, 29, 12), RecurrenceUnit.year, 1),
          DateTime(2025, 2, 28, 12));
    });

    test('нулевой и отрицательный интервалы запрещены', () {
      final start = DateTime(2026, 12, 3);
      expect(() => nextRecurrenceDate(start, RecurrenceUnit.day, 0),
          throwsArgumentError);
      expect(() => nextRecurrenceDate(start, RecurrenceUnit.week, -1),
          throwsArgumentError);
    });
  });
}
