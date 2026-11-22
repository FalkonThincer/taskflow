import 'dart:io';

import 'package:drift/native.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/db/database.dart';

/// Регрессионный зонд: drift .watch() обязан эмитить после записи
/// в тот же инстанс БД на реальном файле (не только in-memory).
void main() {
  test('watch emits after insert on real file', () async {
    final tmp = await Directory.systemTemp.createTemp('taskflow_probe');
    final file = File('${tmp.path}/probe.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase(file));

    final stream = db.select(db.tasks).watch();
    final seenOne = stream.firstWhere((rows) => rows.isNotEmpty);

    await db.into(db.tasks).insert(TasksCompanion.insert(
          id: 'x1',
          title: 'probe',
          createdAt: 1,
          updatedAt: 1,
        ));

    await seenOne.timeout(const Duration(seconds: 5));
    expect((await db.select(db.tasks).get()).length, 1);

    await db.close();
    await tmp.delete(recursive: true);
  });

  test('watch emits after insert on BACKGROUND executor (как в приложении)',
      () async {
    final tmp = await Directory.systemTemp.createTemp('taskflow_probe_bg');
    final file = File('${tmp.path}/probe.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase.createInBackground(file));

    final stream = db.select(db.tasks).watch();
    final seenOne = stream.firstWhere((rows) => rows.isNotEmpty);

    await db.into(db.tasks).insert(TasksCompanion.insert(
          id: 'x1',
          title: 'probe',
          createdAt: 1,
          updatedAt: 1,
        ));

    await seenOne.timeout(const Duration(seconds: 5));
    expect((await db.select(db.tasks).get()).length, 1);

    await db.close();
    await tmp.delete(recursive: true);
  });

  test('watch emits via driftDatabase (production path)', () async {
    final tmp = await Directory.systemTemp.createTemp('taskflow_probe_df');
    final connection = driftDatabase(
      name: 'probe',
      native: DriftNativeOptions(
        databaseDirectory: () async => tmp,
        tempDirectoryPath: () async => tmp.path,
      ),
    );
    final db = AppDatabase.forTesting(connection);

    final stream = db.select(db.tasks).watch();
    final seenOne = stream.firstWhere((rows) => rows.isNotEmpty);

    await db.into(db.tasks).insert(TasksCompanion.insert(
          id: 'x1',
          title: 'probe',
          createdAt: 1,
          updatedAt: 1,
        ));

    await seenOne.timeout(const Duration(seconds: 5));
    expect((await db.select(db.tasks).get()).length, 1);

    await db.close();
    await tmp.delete(recursive: true);
  });
}
