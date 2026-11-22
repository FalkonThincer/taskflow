import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/tasks_repository.dart';
import 'package:taskflow/features/home/home_page.dart';

/// Воспроизведение цепочки UI: запись через репозиторий → стрим drift →
/// activeTasksProvider → focusTaskProvider → FocusCard показывает новый
/// приоритет и новую вершину очереди.
void main() {
  testWidgets('фокус-карточка обновляется после смены приоритета',
      (tester) async {
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({'db_dir_prompted': true});
      final prefs = await SharedPreferences.getInstance();

      final tmp = await Directory.systemTemp.createTemp('tf_widget');
      final db = AppDatabase.forTesting(
          NativeDatabase.createInBackground(File('${tmp.path}/t.sqlite')));
      // Как в приложении (main.dart):
      await db.customStatement('PRAGMA journal_mode=WAL');

      await tester.pumpWidget(ProviderScope(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          dbProvider.overrideWithValue(db),
        ],
        child: const MaterialApp(home: HomePage()),
      ));
      Future<void> settle() async {
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      await settle();

      final container = ProviderScope.containerOf(
          tester.element(find.byType(HomePage)));
      final repo = container.read(tasksRepositoryProvider);

      await repo.createTask(title: 'Задача А', priority: 3);
      final idB = await repo.createTask(title: 'Задача Б', priority: 1);
      await settle();

      // А на вершине (приоритет выше).
      expect(find.text('Задача А', findRichText: true), findsOneWidget);
      expect(find.text('Приоритет 3'), findsOneWidget);

      // Повышаем приоритет Б до 5 — она должна стать фокусной.
      final b = (await repo.getAll()).firstWhere((t) => t.id == idB);
      await repo.updateTask(b.copyWith(priority: 5));

      // Ждём эмиссию стрима (фоновый изолят имеет задержку).
      var updated = false;
      for (var i = 0; i < 100 && !updated; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        final tasks = container.read(activeTasksProvider).value ?? const [];
        updated = tasks.any((t) => t.id == idB && t.priority == 5);
      }
      expect(updated, isTrue);

      // Заголовок — EditableText (InlineTitle), поэтому findRichText.
      expect(find.text('Задача Б', findRichText: true), findsOneWidget);
      expect(find.text('Приоритет 5'), findsOneWidget);
      expect(find.text('Задача А', findRichText: true), findsNothing);

      await db.close();
      await tmp.delete(recursive: true);
    });
  });
}
