import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/notifications/notification_service.dart';
import '../data/sync/db_sync.dart';
import '../data/tasks_repository.dart';
import '../data/widget_updater.dart';
import 'router.dart';

class TaskflowApp extends ConsumerStatefulWidget {
  const TaskflowApp({super.key});

  @override
  ConsumerState<TaskflowApp> createState() => _TaskflowAppState();
}

class _TaskflowAppState extends ConsumerState<TaskflowApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // FR-10.2: стартовый скан конфликтных копий в db_sync мог пройти
      // до появления контекста навигатора — повторяем после первого
      // кадра, чтобы диалог выбора версии точно был показан.
      ref.read(dbSyncServiceProvider).scanConflictFiles();
    });
  }

  @override
  void dispose() {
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
      ref.read(dbSyncServiceProvider).flush();
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider).value ?? const <String, String>{};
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
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: Colors.indigo,
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: Colors.indigo,
        brightness: Brightness.dark,
      ),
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
            textScaler:
                mq.textScaler.clamp(minScaleFactor: 0.85, maxScaleFactor: 1.15),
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
            child: SizedBox(
              width: 390,
              height: 844,
              child: child,
            ),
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
    // Виджет рабочего стола (Android): следим за фокус-задачей.
    ref.listen(focusTaskProvider, (_, next) =>
        WidgetUpdater.updateFocusTitle(next?.title));
    return child;
  }

  void _reschedule(WidgetRef ref) {
    final tasks = ref.read(activeTasksProvider).value ?? const [];
    final settings = ref.read(settingsProvider).value ?? const <String, String>{};
    ref.read(notificationServiceProvider).reschedule(tasks, settings);
    // Заодно обновляем виджет рабочего стола (Android) — те же триггеры.
    WidgetUpdater.updateFocusTitle(ref.read(focusTaskProvider)?.title);
  }
}
