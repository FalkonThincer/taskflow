import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/widget_updater.dart';
import 'package:taskflow/domain/models.dart';

TaskItem task({
  DateTime? deadline,
  DateTime? scheduledAt,
  bool allDay = false,
}) {
  final now = DateTime(2026, 12, 20, 12);
  return TaskItem(
    id: 'task-1',
    title: 'Очень длинное название фокусной задачи',
    createdAt: now,
    updatedAt: now,
    priority: 4,
    effort: 2,
    deadline: deadline,
    scheduledAt: scheduledAt,
    allDay: allDay,
  );
}

void main() {
  group('WidgetFocusData', () {
    test('обычная задача передаёт атрибуты, проект и дедлайн', () {
      final data = WidgetFocusData.fromTask(
        task(deadline: DateTime(2026, 12, 21, 18, 30)),
        projectName: ' TaskFlow ',
      );

      expect(data.hasTask, isTrue);
      expect(data.title, 'Очень длинное название фокусной задачи');
      expect(data.project, 'TaskFlow');
      expect(data.time, 'До 21.12.2026 18:30');
      expect(data.priority, 'Приоритет 4/5');
      expect(data.effort, 'Трудоёмкость 2/5');
      expect(data.isEvent, isFalse);
    });

    test('событие использует scheduledAt и помечается событием', () {
      final data = WidgetFocusData.fromTask(task(
        deadline: DateTime(2026, 12, 22),
        scheduledAt: DateTime(2026, 12, 21, 9, 15),
      ));

      expect(data.time, 'Событие · 21.12.2026 09:15');
      expect(data.isEvent, isTrue);
    });

    test('дата без времени использует календарный формат', () {
      final data = WidgetFocusData.fromTask(task(
        deadline: DateTime(2026, 12, 21, 23, 59),
        allDay: true,
      ));

      expect(data.time, 'До 21.12.2026');
    });

    test('пустое состояние не переносит атрибуты прежней задачи', () {
      final data = WidgetFocusData.fromTask(null);

      expect(data.hasTask, isFalse);
      expect(data.title, 'Нет фокус-задачи');
      expect(data.project, isEmpty);
      expect(data.time, isEmpty);
      expect(data.priority, isEmpty);
      expect(data.effort, isEmpty);
    });
  });

  group('widgetBackgroundOpacityFromSettings', () {
    test('по умолчанию использует 85 процентов', () {
      expect(widgetBackgroundOpacityFromSettings(const {}), 85);
    });

    test('читает настройку и ограничивает безопасный диапазон', () {
      expect(
        widgetBackgroundOpacityFromSettings(
            const {'widget_background_opacity': '55'}),
        55,
      );
      expect(
        widgetBackgroundOpacityFromSettings(
            const {'widget_background_opacity': '0'}),
        40,
      );
      expect(
        widgetBackgroundOpacityFromSettings(
            const {'widget_background_opacity': '150'}),
        100,
      );
    });
  });
}
