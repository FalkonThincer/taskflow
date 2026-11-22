import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/db/database.dart';

/// Проверка: close() не зависает при активных watch-подписках.
void main() {
  test('close() completes with active watch subscriptions', () async {
    final tmp = await Directory.systemTemp.createTemp('taskflow_close');
    final db = AppDatabase.forTesting(
        NativeDatabase.createInBackground(File('${tmp.path}/t.sqlite')));

    // Активные подписки, как в приложении.
    final sub1 = db.select(db.tasks).watch().listen((_) {});
    final sub2 = db.select(db.settings).watch().listen((_) {});
    await db.into(db.tasks).insert(
        TasksCompanion.insert(id: 'x', title: 't', createdAt: 1, updatedAt: 1));
    await Future<void>.delayed(const Duration(milliseconds: 300));

    await db.close().timeout(const Duration(seconds: 5));
    await sub1.cancel();
    await sub2.cancel();
    await tmp.delete(recursive: true);
  });
}
