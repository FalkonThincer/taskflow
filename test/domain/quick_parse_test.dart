import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/domain/quick_parse.dart';

void main() {
  final now = DateTime(2026, 11, 11, 12, 0); // среда

  test('парсит тег, проект, приоритет и дату словами', () {
    final p = parseQuickInput('Купить молоко #дом @личное !4 завтра', now);
    expect(p.title, 'Купить молоко');
    expect(p.tags, ['дом']);
    expect(p.project, 'личное');
    expect(p.priority, 4);
    // FR-5.2: дата без времени — дедлайн до конца дня.
    expect(p.deadline, DateTime(2026, 11, 12, 23, 59));
    expect(p.allDay, isTrue);
    expect(p.isEvent, isFalse);
  });

  test('событие с датой и временем', () {
    final p = parseQuickInput('событие Дентист в пт 14:00', now);
    expect(p.isEvent, isTrue);
    expect(p.title, 'Дентист');
    expect(p.scheduledAt, DateTime(2026, 11, 13, 14, 0));
    expect(p.deadline, isNull);
    expect(p.allDay, isFalse);
  });

  test('событие без времени — на весь день (FR-5.2)', () {
    final p = parseQuickInput('событие Конференция завтра', now);
    expect(p.isEvent, isTrue);
    expect(p.allDay, isTrue);
    expect(p.scheduledAt, DateTime(2026, 11, 12));
  });

  test('дата дд.мм без года — ближайшая в будущем', () {
    final p = parseQuickInput('Отчёт 25.11 !5', now);
    expect(p.deadline, DateTime(2026, 11, 25, 23, 59));
    final past = parseQuickInput('Что-то 01.01', now);
    expect(past.deadline, DateTime(2027, 1, 1, 23, 59));
  });

  test('только время: прошедшее сегодня переносится на завтра', () {
    final p = parseQuickInput('Позвонить 09:00', now);
    expect(p.deadline, DateTime(2026, 11, 12, 9, 0));
    final future = parseQuickInput('Позвонить 18:30', now);
    expect(future.deadline, DateTime(2026, 11, 11, 18, 30));
  });

  test('через N дней', () {
    final p = parseQuickInput('Проверить почту через 3 дня', now);
    expect(p.deadline, DateTime(2026, 11, 14, 23, 59));
  });

  test('нераспознанные токены остаются в названии', () {
    final p = parseQuickInput('Прочитать главу про черные дыры', now);
    expect(p.title, 'Прочитать главу про черные дыры');
    expect(p.tags, isEmpty);
    expect(p.deadline, isNull);
  });
}
