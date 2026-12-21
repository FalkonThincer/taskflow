import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:table_calendar/table_calendar.dart';
import 'package:taskflow/app/app.dart';
import 'package:taskflow/data/tasks_repository.dart';
import 'package:taskflow/domain/models.dart';
import 'package:taskflow/features/calendar/calendar_page.dart';
import 'package:taskflow/features/common/task_widgets.dart';
import 'package:taskflow/features/pools/pool_view.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docs;
  late SharedPreferences prefs;
  late ProviderContainer container;
  late TasksRepository repo;

  setUp(() async {
    shared = await Directory.systemTemp.createTemp('taskflow_widget_shared_');
    docs = await Directory.systemTemp.createTemp('taskflow_widget_docs_');
    SharedPreferences.setMockInitialValues({'db_dir': shared.path});
    prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docs),
    ]);
    repo = container.read(tasksRepositoryProvider);
  });

  tearDown(() async {
    container.dispose();
    for (var i = 0; i < 10; i++) {
      try {
        if (shared.existsSync()) await shared.delete(recursive: true);
        if (docs.existsSync()) await docs.delete(recursive: true);
        break;
      } on PathAccessException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  Future<void> settle(WidgetTester tester) async {
    // Drift работает в фоновом изоляте: нужен и реальный event loop,
    // и перерисовка кадров. pumpAndSettle здесь может ждать бесконечно.
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump();
    }
  }

  Future<void> pumpPage(WidgetTester tester, Widget page) async {
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildTaskflowTheme(Brightness.light),
        home: page,
      ),
    ));
    await settle(tester);
  }

  List<TaskListTile> listedTasks(WidgetTester tester) => tester
      .widgetList<TaskListTile>(find.descendant(
          of: find.byType(ReorderableListView),
          matching: find.byType(TaskListTile)))
      .toList();

  testWidgets('фильтр общего пула исключает проект и тег из списка и фокуса',
      (tester) async {
    await tester.runAsync(() async {
      final projectId = await repo.createProject('Проект А');
      final tagId = await repo.createTag('Скрыть');
      await repo.createTask(title: 'Обычная', priority: 1);
      await repo.createTask(
          title: 'Проектная', priority: 5, projectId: projectId);
      await repo
          .createTask(title: 'С тегом', priority: 4, tagNames: ['Скрыть']);

      await pumpPage(tester, const PoolView(config: PoolConfig.inbox()));
      expect(listedTasks(tester), hasLength(3));
      expect(tester.widget<FocusCard>(find.byType(FocusCard)).task?.title,
          'Проектная');

      await tester.tap(find.byTooltip('Исключить проекты и теги'));
      await settle(tester);
      await tester.tap(find.text('Проект А'));
      await tester.tap(find.text('Применить'));
      await settle(tester);

      expect(listedTasks(tester).map((tile) => tile.task.title),
          containsAll(<String>['Обычная', 'С тегом']));
      expect(listedTasks(tester).map((tile) => tile.task.title),
          isNot(contains('Проектная')));
      expect(tester.widget<FocusCard>(find.byType(FocusCard)).task?.title,
          'С тегом');

      await tester.tap(find.byTooltip('Исключить проекты и теги'));
      await settle(tester);
      await tester.tap(find.text('#Скрыть'));
      await tester.tap(find.text('Применить'));
      await settle(tester);

      expect(listedTasks(tester).map((tile) => tile.task.title), ['Обычная']);
      expect(tester.widget<FocusCard>(find.byType(FocusCard)).task?.title,
          'Обычная');
      expect(prefs.getStringList('inbox_excluded_projects'), [projectId]);
      expect(prefs.getStringList('inbox_excluded_tags'), [tagId]);
    });
  });

  testWidgets('AppBar из общей темы сохраняет цвет при прокрутке',
      (tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 30; i++) {
        await repo.createTask(title: 'Задача $i');
      }
      await pumpPage(tester, const PoolView(config: PoolConfig.inbox()));

      final context = tester.element(find.byType(AppBar));
      final theme = Theme.of(context);
      final surface = theme.colorScheme.surface;
      expect(theme.appBarTheme.backgroundColor, surface);
      expect(theme.appBarTheme.scrolledUnderElevation, 0);

      Material appBarMaterial() => tester.widget<Material>(find
          .descendant(
            of: find.byType(AppBar),
            matching: find.byType(Material),
          )
          .first);
      expect(appBarMaterial().color, surface);

      await tester.drag(
          find.byType(ReorderableListView), const Offset(0, -300));
      await tester.pump();
      expect(appBarMaterial().color, surface);
    });
  });

  testWidgets('календарная неделя начинается с понедельника', (tester) async {
    await tester.runAsync(() async {
      await initializeDateFormatting('ru_RU');
      await pumpPage(tester, const CalendarPage());

      final calendar = tester.widget<TableCalendar<TaskItem>>(
          find.byType(TableCalendar<TaskItem>));
      expect(calendar.startingDayOfWeek, StartingDayOfWeek.monday);
    });
  });

  testWidgets('правая кнопка по дню календаря создаёт событие', (tester) async {
    await tester.runAsync(() async {
      await initializeDateFormatting('ru_RU');
      await pumpPage(tester, const CalendarPage());

      final now = DateTime.now();
      final day = DateTime(now.year, now.month, 15);
      await tester.tap(find.text('15').first, buttons: kSecondaryMouseButton);
      await settle(tester);
      expect(find.textContaining('Событие на'), findsOneWidget);

      await tester.enterText(find.byType(TextField).last, 'Событие мышью');
      await tester.tap(find.text('Далее'));
      await settle(tester);
      await tester.tap(find.text('OK'));
      await settle(tester);

      final tasks = await repo.getAll();
      expect(tasks, hasLength(1));
      expect(tasks.single.title, 'Событие мышью');
      expect(tasks.single.scheduledAt,
          DateTime(day.year, day.month, day.day, 12, 0));
    });
  });

  testWidgets(
      'на Windows край календаря не дёргается, а стрелка месяца работает',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await tester.runAsync(() async {
        await initializeDateFormatting('ru_RU');
        await pumpPage(tester, const CalendarPage());
        final calendar = tester.widget<TableCalendar<TaskItem>>(
            find.byType(TableCalendar<TaskItem>));
        expect(calendar.availableGestures, AvailableGestures.none);
        expect(calendar.sixWeekMonthsEnforced, isTrue);

        final pageFinder = find.descendant(
            of: find.byType(TableCalendar<TaskItem>),
            matching: find.byType(PageView));
        final pageView = tester.widget<PageView>(pageFinder);
        final controller = pageView.controller!;
        final initialPage = controller.page!.round();
        final initialHeight = tester.getSize(pageFinder).height;
        expect(pageView.physics, isA<NeverScrollableScrollPhysics>());

        await tester.timedDrag(find.text('6').first, const Offset(-150, 0),
            const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 500));
        expect(controller.page!.round(), initialPage);

        await tester.tap(find.byIcon(Icons.chevron_right).last);
        await tester.pump();
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(controller.page!.round(), initialPage + 1);
        expect(tester.getSize(pageFinder).height, initialHeight);
      });
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('на Android свайпы и высота календаря не меняются',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      await tester.runAsync(() async {
        await initializeDateFormatting('ru_RU');
        await pumpPage(tester, const CalendarPage());
        final calendar = tester.widget<TableCalendar<TaskItem>>(
            find.byType(TableCalendar<TaskItem>));
        expect(calendar.availableGestures, AvailableGestures.all);
        expect(calendar.sixWeekMonthsEnforced, isFalse);
      });
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
