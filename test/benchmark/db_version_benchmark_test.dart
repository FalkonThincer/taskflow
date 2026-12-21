import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/sync/db_version.dart';

void main() {
  test('benchmark: SHA-256 поколения на 10 000 задач и записей журнала',
      () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await db.customSelect('SELECT 1').get();
    await db.transaction(() async {
      await db.customStatement('''
        WITH RECURSIVE seq(n) AS (
          VALUES(1) UNION ALL SELECT n + 1 FROM seq WHERE n < 10000
        )
        INSERT INTO tasks (id, title, priority, effort, deadline,
                           created_at, updated_at)
        SELECT 'task-' || n, 'Задача ' || n, n % 5 + 1,
               (n * 3) % 5 + 1,
               CASE WHEN n % 7 = 0 THEN 1800000000000 + n * 1000 END,
               n * 1000, n * 1000
        FROM seq
      ''');
      await db.customStatement('''
        WITH RECURSIVE seq(n) AS (
          VALUES(1) UNION ALL SELECT n + 1 FROM seq WHERE n < 10000
        )
        INSERT INTO change_logs (task_id, op, at)
        SELECT 'task-' || n, 'upsert', n * 1000 FROM seq
      ''');
    });

    final initial = await DbVersioning.live(db); // прогрев и эталон хеша
    final watch = Stopwatch()..start();
    final measured = await DbVersioning.live(db);
    watch.stop();
    // Только тестовый контур: в lib/ и релизное приложение не входит.
    // ignore: avoid_print
    print('BENCHMARK db_version tasks=10000 logs=10000 '
        'elapsed=${watch.elapsedMicroseconds / 1000}ms '
        'sha256=${measured.actualHash}');

    expect(measured.actualHash, initial.actualHash);
    expect(measured.actualHash, hasLength(64));
  }, timeout: const Timeout(Duration(seconds: 60)));
}
