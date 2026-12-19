import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:home_widget/home_widget.dart';

import '../domain/models.dart';
import '../ui/format.dart';

const defaultWidgetBackgroundOpacity = 85;

int widgetBackgroundOpacityFromSettings(Map<String, String> settings) {
  final configured = int.tryParse(settings['widget_background_opacity'] ?? '');
  return (configured ?? defaultWidgetBackgroundOpacity).clamp(40, 100);
}

/// Платформенно-независимый снимок фокусной задачи для Android-виджета.
class WidgetFocusData {
  final bool hasTask;
  final String title;
  final String project;
  final String time;
  final String priority;
  final String effort;
  final bool isEvent;

  const WidgetFocusData({
    required this.hasTask,
    required this.title,
    required this.project,
    required this.time,
    required this.priority,
    required this.effort,
    required this.isEvent,
  });

  factory WidgetFocusData.fromTask(TaskItem? task, {String? projectName}) {
    if (task == null) {
      return const WidgetFocusData(
        hasTask: false,
        title: 'Нет фокус-задачи',
        project: '',
        time: '',
        priority: '',
        effort: '',
        isEvent: false,
      );
    }
    final date = task.scheduledAt ?? task.deadline;
    final formattedDate = task.allDay ? fmtDate(date) : fmtDt(date);
    final time = formattedDate.isEmpty
        ? ''
        : task.isEvent
            ? 'Событие · $formattedDate'
            : 'До $formattedDate';
    return WidgetFocusData(
      hasTask: true,
      title: task.title,
      project: projectName?.trim() ?? '',
      time: time,
      priority: 'Приоритет ${task.priority}/5',
      effort: 'Трудоёмкость ${task.effort}/5',
      isEvent: task.isEvent,
    );
  }
}

/// Обновление Android-виджета рабочего стола (фокус-задача).
/// На прочих платформах — no-op.
class WidgetUpdater {
  static const _androidName = 'TaskflowWidgetProvider';

  /// Передать снимок фокус-задачи и настройки фона, затем перерисовать виджет.
  static Future<void> updateFocus(
    TaskItem? task, {
    String? projectName,
    int backgroundOpacity = defaultWidgetBackgroundOpacity,
  }) async {
    if (!Platform.isAndroid) return;
    final data = WidgetFocusData.fromTask(task, projectName: projectName);
    try {
      await Future.wait([
        HomeWidget.saveWidgetData<bool>('focus_has_task', data.hasTask),
        HomeWidget.saveWidgetData<String>('focus_title', data.title),
        HomeWidget.saveWidgetData<String>('focus_project', data.project),
        HomeWidget.saveWidgetData<String>('focus_time', data.time),
        HomeWidget.saveWidgetData<String>('focus_priority', data.priority),
        HomeWidget.saveWidgetData<String>('focus_effort', data.effort),
        HomeWidget.saveWidgetData<bool>('focus_is_event', data.isEvent),
        HomeWidget.saveWidgetData<int>(
          'widget_background_opacity',
          backgroundOpacity.clamp(40, 100),
        ),
      ]);
      await HomeWidget.updateWidget(androidName: _androidName);
    } catch (e) {
      debugPrint('[widget] не удалось обновить виджет: $e');
    }
  }
}
