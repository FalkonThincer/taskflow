import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/domain/models.dart';
import 'package:taskflow/domain/tree_rules.dart';

TaskItem t(String id, {String? parentId, TaskStatus status = TaskStatus.active}) {
  final now = DateTime(2026, 1, 1);
  return TaskItem(
    id: id,
    title: id,
    parentId: parentId,
    status: status,
    createdAt: now,
    updatedAt: now,
  );
}

void main() {
  // дерево: p -> a -> b, p -> c
  final all = [
    t('p'),
    t('a', parentId: 'p'),
    t('b', parentId: 'a'),
    t('c', parentId: 'p'),
  ];

  test('descendantsOf возвращает потомков любой глубины', () {
    expect(descendantsOf('p', all).map((e) => e.id).toSet(), {'a', 'b', 'c'});
    expect(descendantsOf('a', all).map((e) => e.id), ['b']);
  });

  test('родителя нельзя закрыть при живых потомках', () {
    expect(canClose('p', all), isFalse);
    expect(canClose('b', all), isTrue);
  });

  test('родителя можно закрыть, когда потомки завершены', () {
    final closed = [
      for (final x in all)
        x.id == 'p' ? x : t(x.id, parentId: x.parentId, status: TaskStatus.done),
    ];
    expect(canClose('p', closed), isTrue);
  });

  test('цикл запрещён: потомок не может стать родителем предка', () {
    expect(wouldCreateCycle('p', 'b', all), isTrue); // b — потомок p
    expect(wouldCreateCycle('p', 'p', all), isTrue); // сам себе
    expect(wouldCreateCycle('c', 'a', all), isFalse); // допустимо
  });

  group('CloseParentPlan', () {
    test('неполный план отклоняется', () {
      const plan = CloseParentPlan(cascadeCloseIds: {'a'});
      // 'c' остался активным и привязанным
      expect(plan.validate('p', all), isNotNull);
    });

    test('каскад части + отвязка остальных валиден', () {
      const plan = CloseParentPlan(cascadeCloseIds: {'a'}, detachIds: {'c'});
      expect(plan.validate('p', all), isNull);
      // каскад закрывает и поддерево 'b'
      expect(plan.allCloseTargets(all), {'a', 'b'});
    });

    test('полная отвязка всех потомков валидна', () {
      const plan = CloseParentPlan(detachIds: {'a', 'c'});
      expect(plan.validate('p', all), isNull);
    });
  });
}
