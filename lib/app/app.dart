import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/notifications/notification_service.dart';
import '../data/sync/db_sync.dart';
import '../data/tasks_repository.dart';
import '../data/widget_updater.dart';
import '../features/common/close_parent_dialog.dart';
import '../features/task_edit/task_edit_page.dart';
import 'router.dart';

/// Единая тема приложения. Явный фон AppBar нужен глобально: в Material 3
/// при scrolledUnder Flutter иначе подставляет surfaceContainer даже с
/// нулевым elevation и прозрачным tint.
ThemeData buildTaskflowTheme(Brightness brightness) {
  final colorScheme = ColorScheme.fromSeed(
    seedColor: Colors.indigo,
    brightness: brightness,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: colorScheme,
    appBarTheme: AppBarTheme(
      backgroundColor: colorScheme.surface,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
    ),
  );
}

class TaskflowApp extends ConsumerStatefulWidget {
  const TaskflowApp({super.key});

  @override
  ConsumerState<TaskflowApp> createState() => _TaskflowAppState();
}

class _TaskflowAppState extends ConsumerState<TaskflowApp>
    with WidgetsBindingObserver {
  static const _widgetActions = MethodChannel('taskflow/widget_actions');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid) {
      _widgetActions.setMethodCallHandler(_onWidgetActionSignal);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // FR-10.2: стартовый скан конфликтных копий в db_sync мог пройти
      // до появления контекста навигатора — повторяем после первого
      // кадра, чтобы диалог выбора версии точно был показан.
      ref.read(dbSyncServiceProvider).scanConflictFiles();
      if (Platform.isAndroid) _consumeWidgetAction();
    });
  }

  @override
  void dispose() {
    if (Platform.isAndroid) _widgetActions.setMethodCallHandler(null);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // FR-10/FR-10.1: сливаем WAL и выгружаем рабочую копию в общий файл
    // при уходе в фон/закрытии, чтобы синхронизируемый файл был единым
    // и актуальным.
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(ref.read(dbSyncServiceProvider).flush().catchError((Object e) {
        debugPrint('[sync] сохранение при уходе в фон не удалось: $e');
      }));
    }
  }

  Future<void> _onWidgetActionSignal(MethodCall call) async {
    if (call.method == 'widgetAction') await _consumeWidgetAction();
  }

  Future<void> _consumeWidgetAction() async {
    if (!mounted) return;
    final String? action;
    try {
      action = await _widgetActions.invokeMethod<String>(
        'consumePendingWidgetAction',
      );
    } on PlatformException catch (e) {
      debugPrint('[widget] не удалось получить действие: $e');
      return;
    }
    if (action == null || !mounted) return;
    final ctx = appRouter.routerDelegate.navigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    switch (action) {
      case 'create':
        await showTaskEditDialog(ctx);
      case 'complete':
        await _completeFocus(ctx);
      case 'settings':
        appRouter.go('/settings');
      default:
        debugPrint('[widget] неизвестное действие: $action');
    }
  }

  Future<void> _completeFocus(BuildContext ctx) async {
    final task = ref.read(focusTaskProvider);
    if (task == null) {
      ScaffoldMessenger.of(ctx).showSnackBar(
        const SnackBar(content: Text('Сейчас нет фокусной задачи')),
      );
      return;
    }
    try {
      await ref.read(tasksRepositoryProvider).completeTask(task.id);
      if (ctx.mounted) {
        ScaffoldMessenger.of(ctx)
            .showSnackBar(SnackBar(content: Text('Выполнено: ${task.title}')));
      }
    } on StateError {
      // У родителя с активными дочерними задачами сохраняется обычный
      // диалог выбора: завершить ветку или оставить детей активными.
      if (ctx.mounted) await showCloseParentDialog(ctx, ref, task);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings =
        ref.watch(settingsProvider).value ?? const <String, String>{};
    final isDesktop =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    // Тестовый режим (§5.4): телефонная рамка на десктопе, чтобы ловить
    // мобильную вёрстку без пересборки под Android. Дебаг-функция:
    // доступна только при включённом режиме отладки (меню трея), сам
    // переключатель — по правому клику на окне приложения.
    final phoneEmulation = isDesktop &&
        settings['debug_mode'] == '1' &&
        settings['phone_emulation'] == '1';

    return MaterialApp.router(
      title: 'TaskFlow',
      debugShowCheckedModeBanner: false,
      theme: buildTaskflowTheme(Brightness.light),
      darkTheme: buildTaskflowTheme(Brightness.dark),
      routerConfig: appRouter,
      builder: (context, child) {
        // Пересчёт расписания уведомлений при любых изменениях (FR-8).
        Widget result = NotificationSync(
          child: child ?? const SizedBox.shrink(),
        );
        // На телефонах с крупным системным шрифтом надписи перестают
        // помещаться — зажимаем масштаб в разумные рамки (§5.4).
        final mq = MediaQuery.of(context);
        result = MediaQuery(
          data: mq.copyWith(
            textScaler: mq.textScaler.clamp(
              minScaleFactor: 0.85,
              maxScaleFactor: 1.15,
            ),
          ),
          child: result,
        );
        if (phoneEmulation) result = _PhoneFrame(child: result);
        return result;
      },
    );
  }
}

/// Рамка «как на телефоне» (390×844 логических точки) для проверки
/// мобильной вёрстки на десктопе. Включается в Настройках.
class _PhoneFrame extends StatelessWidget {
  final Widget child;

  const _PhoneFrame({required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFF101010),
      child: Center(
        child: FittedBox(
          fit: BoxFit.contain,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(28),
            child: SizedBox(width: 390, height: 844, child: child),
          ),
        ),
      ),
    );
  }
}

/// Пересчёт расписания уведомлений при любых изменениях задач/настроек
/// (FR-8). Оборачивает весь навигатор приложения.
class NotificationSync extends ConsumerWidget {
  final Widget child;

  const NotificationSync({super.key, required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen(activeTasksProvider, (_, __) => _reschedule(ref));
    ref.listen(settingsProvider, (_, __) => _reschedule(ref));
    // Виджет зависит ещё и от названия проекта, которое может измениться
    // без изменения самой задачи.
    ref.listen(focusQueueProvider, (_, __) => _reschedule(ref));
    ref.listen(projectsProvider, (_, __) => _updateWidget(ref));
    return child;
  }

  void _reschedule(WidgetRef ref) {
    final tasks = ref.read(activeTasksProvider).value ?? const [];
    final settings =
        ref.read(settingsProvider).value ?? const <String, String>{};
    unawaited(ref
        .read(notificationServiceProvider)
        .reschedule(tasksWithPoolBonuses(tasks, ref.read(poolBonusesProvider)),
            settings)
        .catchError((Object e) {
      debugPrint('[notify] не удалось обновить расписание: $e');
    }));
    _updateWidget(ref);
  }

  void _updateWidget(WidgetRef ref) {
    final task = ref.read(focusTaskProvider);
    final projects = ref.read(projectsProvider).value ?? const [];
    String? projectName;
    if (task != null) {
      for (final project in projects) {
        if (project.id == task.projectId) {
          projectName = project.name;
          break;
        }
      }
    }
    final settings =
        ref.read(settingsProvider).value ?? const <String, String>{};
    WidgetUpdater.updateFocus(
      task,
      projectName: projectName,
      backgroundOpacity: widgetBackgroundOpacityFromSettings(settings),
    );
  }
}
