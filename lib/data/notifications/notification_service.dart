import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../../domain/focus_score.dart';
import '../../domain/models.dart';
import '../tasks_repository.dart';

final notificationServiceProvider =
    Provider<NotificationService>((_) => NotificationService());

/// Одна запланированная нотификация (для встроенного планировщика).
class _Pending {
  final int id;
  final String title;
  final String body;
  final DateTime at;

  _Pending(this.id, this.title, this.body, this.at);
}

/// Планировщик уведомлений (FR-8).
///
/// Стратегия: при любом изменении задач или настроек — полный пересчёт
/// (cancelAll + планирование заново). Просто и надёжно для объёмов
/// персонального таск-менеджера.
///
/// Два режима доставки:
/// 1. Плагин (`zonedSchedule`) — точные системные alarm'ы, работают и при
///    закрытом приложении (Android). Используется, если платформа реально
///    приняла расписание (проверяем через pendingNotificationRequests).
/// 2. Встроенный таймер (fallback, Windows/Linux) — раз в 15 секунд
///    проверяет наступившие напоминания и показывает их через show().
///    Работает, пока запущено приложение.
class NotificationService {
  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _ready = false;

  /// Оффсеты по умолчанию; переопределяются настройками
  /// (event_reminder_min, deadline_reminder_h, daily_focus_minutes).
  static const _eventReminderDefault = Duration(minutes: 15);
  static const _deadlineReminderDefault = Duration(hours: 24);
  static const _defaultDailyFocusMinutes = 9 * 60; // 09:00

  /// Пока не доказано обратное, считаем, что плагин умеет планировать.
  bool _pluginScheduling = true;

  final List<_Pending> _pending = [];
  Timer? _timer;

  Future<void> init() async {
    tzdata.initializeTimeZones();
    try {
      final name = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(name));
    } catch (_) {
      // Остаёмся на часовом поясе по умолчанию.
    }

    const windows = WindowsInitializationSettings(
      appName: 'TaskFlow',
      appUserModelId: 'com.taskflow.app',
      guid: 'f3c1a4e2-9b6d-4c1a-8f2e-7a5d3b9c0e11',
    );
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const linux = LinuxInitializationSettings(defaultActionName: 'Открыть');

    await _plugin.initialize(const InitializationSettings(
      android: android,
      windows: windows,
      linux: linux,
    ));
    await _plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.requestNotificationsPermission();
    await refreshExactAlarmsPermission();
    _ready = true;
  }

  int _scheduleGeneration = 0;
  Future<void> _scheduleTail = Future<void>.value();

  /// Полный пересчёт расписания уведомлений. Запросы ставятся в очередь;
  /// устаревшие до начала выполнения схлопываются, поэтому медленный
  /// cancelAll старого вызова не может стереть более новое расписание.
  Future<void> reschedule(List<TaskItem> tasks, Map<String, String> settings) {
    final generation = ++_scheduleGeneration;
    final operation = _scheduleTail.then((_) async {
      if (generation != _scheduleGeneration) return;
      await _rescheduleNow(tasks, settings);
    });
    _scheduleTail = operation.catchError((Object error) {
      debugPrint('[notify] пересчёт расписания не удался: $error');
    });
    return operation;
  }

  Future<void> _rescheduleNow(
      List<TaskItem> tasks, Map<String, String> settings) async {
    if (!_ready) return;
    await _plugin.cancelAll();
    _pending.clear();

    if (settings['notifications_enabled'] == '0') return;

    final now = DateTime.now();
    final tzNow = tz.TZDateTime.now(tz.local);

    final eventOffset = Duration(
        minutes: int.tryParse(settings['event_reminder_min'] ?? '') ??
            _eventReminderDefault.inMinutes);
    final deadlineOffset = Duration(
        hours: int.tryParse(settings['deadline_reminder_h'] ?? '') ??
            _deadlineReminderDefault.inHours);

    // Желаемое расписание (независимо от способа доставки).
    final desired = <_Pending>[];
    for (final t in tasks) {
      final start = t.scheduledAt;
      if (start != null) {
        if (t.allDay) {
          // FR-5.2: событие на весь день — напоминание утром этого дня
          // (время = настройке ежедневного «задача дня»).
          final dayMinutes =
              int.tryParse(settings['daily_focus_minutes'] ?? '') ??
                  _defaultDailyFocusMinutes;
          final at = DateTime(start.year, start.month, start.day,
              dayMinutes ~/ 60, dayMinutes % 60);
          if (at.isAfter(now)) {
            desired.add(_Pending(
                _id(t.id, 'event'), 'Событие на весь день', t.title, at));
          }
        } else {
          final at = start.subtract(eventOffset);
          if (at.isAfter(now)) {
            desired.add(_Pending(_id(t.id, 'event'),
                'Событие через ${eventOffset.inMinutes} мин', t.title, at));
          }
        }
      }
      final deadline = t.deadline;
      if (deadline != null) {
        final before = deadline.subtract(deadlineOffset);
        if (before.isAfter(now)) {
          desired.add(_Pending(_id(t.id, 'deadline24'),
              'Дедлайн через ${deadlineOffset.inHours} ч', t.title, before));
        }
        if (deadline.isAfter(now)) {
          desired.add(_Pending(
              _id(t.id, 'deadline'), 'Дедлайн наступил', t.title, deadline));
        }
      }
    }

    // Ежедневный фокус рассчитывается для момента каждого показа: событие
    // может войти в окно, а offset — истечь между записями в БД. Системные
    // repeat-уведомления хранят один статический title, поэтому планируем
    // скользящий месяц однократных показов и обновляем его при каждом запуске
    // приложения или изменении данных. Бонусы уже применены вызывающим кодом.
    final minutes = int.tryParse(settings['daily_focus_minutes'] ?? '') ??
        _defaultDailyFocusMinutes;
    final cfg = focusConfigFromSettings(settings);
    for (var day = 0; day < 30; day++) {
      final date = DateTime(now.year, now.month, now.day + day);
      final at = DateTime(
          date.year, date.month, date.day, minutes ~/ 60, minutes % 60);
      if (!at.isAfter(now)) continue;
      final queue = focusQueue(tasks, at, cfg: cfg);
      if (queue.isNotEmpty) {
        desired.add(
            _Pending(_dailyFocusId + day, 'Задача дня', queue.first.title, at));
      }
    }

    if (desired.isEmpty) return;

    // Режим 1: плагин. Если платформа молча не принимает расписание
    // (pendingNotificationRequests пуст) — переключаемся на таймер.
    if (_pluginScheduling) {
      for (final n in desired) {
        await _scheduleAt(n, tzNow);
      }
      final accepted = await _plugin.pendingNotificationRequests();
      if (accepted.isEmpty) {
        _pluginScheduling = false;
        debugPrint('[notify] системное планирование недоступно, '
            'включаю встроенный таймер');
      }
    }

    // Режим 2: встроенный таймер (fallback).
    if (!_pluginScheduling) {
      _pending.addAll(desired);
      _ensureTimer();
    }
  }

  Future<void> _scheduleAt(_Pending n, tz.TZDateTime now) async {
    try {
      await _plugin.zonedSchedule(
        n.id,
        n.title,
        n.body,
        tz.TZDateTime.from(n.at, tz.local),
        _details(),
        // Точные alarm'ы, если система дала право (иначе в режиме
        // энергосбережения уведомления приходят с большим опозданием).
        // Права нет — планируем inexact, это лучше, чем ничего.
        androidScheduleMode: _canExactAlarms
            ? AndroidScheduleMode.exactAllowWhileIdle
            : AndroidScheduleMode.inexactAllowWhileIdle,
        matchDateTimeComponents: null,
      );
    } catch (_) {
      // Платформа не поддержала — заберёт fallback-таймер.
    }
  }

  bool _canExactAlarms = false;

  /// Обновить знание о праве на точные alarm'ы (Android 12+).
  Future<void> refreshExactAlarmsPermission() async {
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) return;
    try {
      _canExactAlarms = await android.canScheduleExactNotifications() ?? false;
    } catch (_) {
      _canExactAlarms = false;
    }
  }

  bool get canExactAlarms => _canExactAlarms;

  /// Открывает системный экран выдачи права на точные alarm'ы (Android 12+).
  Future<void> requestExactAlarms() async {
    final android = _plugin.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    try {
      await android?.requestExactAlarmsPermission();
    } catch (_) {}
    await refreshExactAlarmsPermission();
  }

  void _ensureTimer() {
    _timer ??= Timer.periodic(const Duration(seconds: 15), (_) => _fireDue());
  }

  Future<void> _fireDue() async {
    final now = DateTime.now();
    final due = _pending.where((n) => !n.at.isAfter(now)).toList();
    for (final n in due) {
      try {
        await _plugin.show(n.id, n.title, n.body, _details());
      } catch (e) {
        debugPrint('[notify] не удалось показать уведомление: $e');
      }
      _pending.remove(n);
    }
    if (_pending.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }

  // ------------------------------------------------------------ diagnostics

  /// Пробное немедленное уведомление. Возвращает 'ok' или текст ошибки.
  /// Если даже это не показывается — проблема в показе тостов
  /// (на распакованной Windows-сборке тостам нужен AppUserModelID, см. README).
  Future<String> showTestNotification() async {
    if (!_ready) return 'Сервис не инициализирован';
    try {
      await _plugin.show(0x7FFFFFFF, 'TaskFlow: тест',
          'Если вы это видите — показ уведомлений работает', _details());
      return 'ok';
    } catch (e) {
      return '$e';
    }
  }

  /// Состояние планировщика для диалога диагностики в настройках.
  Future<Map<String, String>> diagnostics() async {
    String pluginPending = '-';
    if (_ready) {
      try {
        final list = await _plugin.pendingNotificationRequests();
        pluginPending = '${list.length}';
      } catch (e) {
        pluginPending = 'ошибка: $e';
      }
    }
    final next = _pending.isEmpty
        ? null
        : _pending.map((n) => n.at).reduce((a, b) => a.isBefore(b) ? a : b);
    return {
      'Сервис инициализирован': _ready ? 'да' : 'нет',
      'Режим планирования':
          _pluginScheduling ? 'системный (плагин)' : 'встроенный таймер',
      'Точные alarm\'ы (Android)': _canExactAlarms
          ? 'разрешены'
          : 'НЕ разрешены — напоминания могут опаздывать',
      'Запланировано системой': pluginPending,
      'В очереди таймера': '${_pending.length}',
      'Ближайшее (таймер)': next?.toString() ?? '-',
    };
  }

  NotificationDetails _details() => const NotificationDetails(
        android: AndroidNotificationDetails(
          'tasks',
          'Задачи',
          importance: Importance.max,
          priority: Priority.high,
        ),
        windows: WindowsNotificationDetails(),
        linux: LinuxNotificationDetails(),
      );

  static const _dailyFocusId = 1;

  int _id(String taskId, String kind) =>
      (taskId.hashCode ^ kind.hashCode) & 0x7fffffff;
}
