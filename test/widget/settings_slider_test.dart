import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/app/app.dart';
import 'package:taskflow/data/tasks_repository.dart';
import 'package:taskflow/features/settings/settings_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docs;
  late ProviderContainer container;

  setUp(() async {
    shared = await Directory.systemTemp.createTemp('taskflow_settings_shared_');
    docs = await Directory.systemTemp.createTemp('taskflow_settings_docs_');
    SharedPreferences.setMockInitialValues({'db_dir': shared.path});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        docsDirProvider.overrideWithValue(docs),
      ],
    );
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

  testWidgets('ползунок принимает касание и не мешает вертикальной прокрутке', (
    tester,
  ) async {
    await tester.runAsync(() async {
      tester.view.physicalSize = const Size(1080, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildTaskflowTheme(Brightness.light),
            home: const SettingsPage(),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }

      const key = ValueKey('setting-slider-Вес приоритета');
      final setting = find.byKey(key);
      final scrollable = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(setting, 250, scrollable: scrollable);
      await tester.pump();

      Slider slider() => tester.widget<Slider>(
            find.descendant(of: setting, matching: find.byType(Slider)),
          );

      final rect = tester.getRect(setting);
      await tester.tapAt(Offset(rect.left + rect.width * 0.75, rect.center.dy));
      await tester.pump();
      expect(slider().value, closeTo(22.5, 0.001));

      final position = tester.state<ScrollableState>(scrollable).position;
      final scrollBeforeHorizontal = position.pixels;
      final horizontal = await tester.startGesture(
        Offset(rect.left + rect.width * 0.75, rect.center.dy),
      );
      // После начала горизонтального движения вертикальное дрожание пальца
      // не должно отменять изменение: движение влево уменьшает значение.
      await horizontal.moveBy(const Offset(-20, 4));
      await tester.pump(const Duration(milliseconds: 50));
      await horizontal.moveBy(Offset(-rect.width * 0.1 + 20, 40));
      await tester.pump(const Duration(milliseconds: 250));
      await horizontal.up();
      await tester.pump();
      expect(slider().value, closeTo(19.5, 0.001));
      expect(position.pixels, scrollBeforeHorizontal);

      final valueBeforeScroll = slider().value;
      final scrollBefore = position.pixels;
      final scrollDown = position.maxScrollExtent - scrollBefore > 100;
      // Сначала палец немного уходит вбок, затем начинается медленная
      // вертикальная прокрутка. Раньше Slider успевал захватить такой жест.
      final gesture = await tester.startGesture(tester.getCenter(setting));
      await gesture.moveBy(const Offset(20, 0));
      await tester.pump(const Duration(milliseconds: 80));
      await gesture.moveBy(Offset(0, scrollDown ? -40 : 40));
      await tester.pump(const Duration(milliseconds: 160));
      await gesture.moveBy(Offset(0, scrollDown ? -200 : 200));
      await tester.pump(const Duration(milliseconds: 560));
      await gesture.up();
      await tester.pump();

      final scrollAfter =
          tester.state<ScrollableState>(scrollable).position.pixels;
      if (scrollDown) {
        expect(scrollAfter, greaterThan(scrollBefore));
      } else {
        expect(scrollAfter, lessThan(scrollBefore));
      }
      expect(slider().value, valueBeforeScroll);

      // Обратная прокрутка к верху: палец стоит не на бегунке и в начале
      // заметно уходит вбок, но затем движение становится вертикальным.
      // Ползунок не должен перехватывать такой жест у ListView.
      final reverseRect = tester.getRect(setting);
      final beforeReverse = position.pixels;
      final reverse = await tester.startGesture(
        Offset(reverseRect.center.dx, reverseRect.center.dy),
      );
      await reverse.moveBy(const Offset(40, 10));
      await tester.pump(const Duration(milliseconds: 80));
      await reverse.moveBy(const Offset(0, 180));
      await tester.pump(const Duration(milliseconds: 240));
      await reverse.up();
      await tester.pump();

      expect(position.pixels, lessThan(beforeReverse));
      expect(slider().value, valueBeforeScroll);
      expect(find.byTooltip('Уменьшить: Вес приоритета'), findsNothing);
      expect(find.byTooltip('Увеличить: Вес приоритета'), findsNothing);
    });
  });

  testWidgets('статусы Android не меняют высоту списка после загрузки', (
    tester,
  ) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildTaskflowTheme(Brightness.light),
          home: const Scaffold(
            body: Center(
              child: SizedBox(width: 400, child: AndroidNotificationHealth()),
            ),
          ),
        ),
      ),
    );

    final tiles = find.descendant(
      of: find.byType(AndroidNotificationHealth),
      matching: find.byType(ListTile),
    );
    expect(tiles, findsNWidgets(2));
    final heightsBefore = tester
        .widgetList<ListTile>(tiles)
        .map((tile) => tester.getSize(find.byWidget(tile)).height)
        .toList();

    await tester.pump();
    await tester.pump();

    final heightsAfter = tester
        .widgetList<ListTile>(tiles)
        .map((tile) => tester.getSize(find.byWidget(tile)).height)
        .toList();
    expect(heightsAfter, heightsBefore);
  });
}
