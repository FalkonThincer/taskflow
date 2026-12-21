import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/domain/focus_score.dart';
import 'package:taskflow/domain/models.dart';

void main() {
  test('benchmark: фокус-очередь на 10 000 задач', () {
    final now = DateTime(2026, 12, 20, 12);
    final tasks = List<TaskItem>.generate(10000, (index) {
      final created = now.subtract(Duration(days: index % 365));
      return TaskItem(
        id: 'task-$index',
        title: 'Задача $index',
        priority: index % 5 + 1,
        effort: (index * 3) % 5 + 1,
        deadline:
            index % 7 == 0 ? now.add(Duration(days: index % 90 - 20)) : null,
        scheduledAt:
            index % 1000 == 0 ? now.add(Duration(minutes: index % 30)) : null,
        scoreOffset: index % 101 == 0 ? 5 : 0,
        scoreOffsetUntil:
            index % 101 == 0 ? now.add(const Duration(hours: 5)) : null,
        poolBonus: (index % 11).toDouble(),
        createdAt: created,
        updatedAt: created,
      );
    });

    focusQueue(tasks, now); // прогрев JIT/кэшей
    final samples = <int>[];
    List<TaskItem>? queue;
    for (var run = 0; run < 7; run++) {
      final watch = Stopwatch()..start();
      queue = focusQueue(tasks, now);
      watch.stop();
      samples.add(watch.elapsedMicroseconds);
    }
    samples.sort();
    final bestMs = samples.first / 1000;
    final medianMs = samples[samples.length ~/ 2] / 1000;
    // Только тестовый контур: в lib/ и релизное приложение не входит.
    // ignore: avoid_print
    print('BENCHMARK focus_queue tasks=10000 '
        'best=${bestMs.toStringAsFixed(2)}ms '
        'median=${medianMs.toStringAsFixed(2)}ms');

    expect(queue, hasLength(10000));
    expect(bestMs, lessThan(50),
        reason: 'Целевая граница лучшего прогона — 50 мс (ARCHITECTURE.md)');
  }, timeout: const Timeout(Duration(seconds: 60)));
}
