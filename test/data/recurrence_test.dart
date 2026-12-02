import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/tasks_repository.dart';
import 'package:taskflow/domain/models.dart';
import 'package:taskflow/domain/recurrence.dart';
import 'package:taskflow/domain/tree_rules.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late TasksRepository repo;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = TasksRepository(db, LocalWriteBus());
  });

  tearDown(() => db.close());

  Future<TaskItem> byId(String id) async =>
      (await repo.getAll()).singleWhere((t) => t.id == id);

  Future<List<TaskItem>> active() async => (await repo.getAll())
      .where((t) => t.status == TaskStatus.active)
      .toList();

  test('еженедельное событие создаёт следующий экземпляр с подготовкой',
      () async {
    final start = DateTime(2026, 12, 10, 18, 30);
    final prepDeadline = start.subtract(const Duration(days: 2, hours: 3));
    final eventId = await repo.createTask(
      title: 'Поездка',
      notes: 'Не забыть билеты',
      scheduledAt: start,
      projectName: 'Личное',
      tagNames: ['события'],
      recurrenceUnit: RecurrenceUnit.week,
      recurrenceInterval: 2,
    );
    await repo.updateTask((await byId(eventId)).copyWith(durationMin: 90));
    final prepId = await repo.createTask(
      title: 'Собрать вещи',
      parentId: eventId,
      deadline: prepDeadline,
      priority: 5,
      effort: 2,
      tagNames: ['подготовка'],
    );
    await repo.setScoreOffset(
        eventId, 500, DateTime.now().add(const Duration(days: 1)));

    await repo.completeTask(prepId);
    await repo.completeTask(eventId);

    final oldEvent = await byId(eventId);
    final oldPrep = await byId(prepId);
    expect(oldEvent.status, TaskStatus.done);
    expect(oldEvent.completedAt, isNotNull);
    expect(oldPrep.status, TaskStatus.done);

    final current = await active();
    expect(current, hasLength(2));
    final nextEvent = current.singleWhere((t) => t.title == 'Поездка');
    final nextPrep = current.singleWhere((t) => t.title == 'Собрать вещи');
    expect(nextEvent.id, isNot(eventId));
    expect(nextEvent.scheduledAt, start.add(const Duration(days: 14)));
    expect(nextEvent.recurrenceUnit, RecurrenceUnit.week);
    expect(nextEvent.recurrenceInterval, 2);
    expect(nextEvent.durationMin, 90);
    expect(nextEvent.notes, 'Не забыть билеты');
    expect(nextEvent.projectId, oldEvent.projectId);
    expect(nextEvent.scoreOffset, 0);
    expect(nextEvent.scoreOffsetUntil, isNull);
    expect(nextPrep.parentId, nextEvent.id);
    expect(nextPrep.deadline, prepDeadline.add(const Duration(days: 14)));
    expect(nextPrep.priority, 5);
    expect(nextPrep.effort, 2);
    expect(await repo.getTagNames(nextEvent.id), contains('события'));
    expect(await repo.getTagNames(nextPrep.id),
        containsAll(<String>['события', 'подготовка']));

    // Повторное нажатие на архивный экземпляр не создаёт ещё одну серию.
    await repo.completeTask(eventId);
    expect(await repo.getAll(), hasLength(4));
    expect(await active(), hasLength(2));
  });

  test('повторение требует дату и положительный интервал', () async {
    await expectLater(
      repo.createTask(title: 'Без даты', recurrenceUnit: RecurrenceUnit.day),
      throwsStateError,
    );
    await expectLater(
      repo.createTask(
        title: 'Неверный интервал',
        deadline: DateTime(2026, 12, 10),
        recurrenceUnit: RecurrenceUnit.day,
        recurrenceInterval: 0,
      ),
      throwsStateError,
    );
    expect(await repo.getAll(), isEmpty,
        reason: 'отклонённое создание не должно оставлять черновик в БД');

    final id = await repo.createTask(
      title: 'Ежедневная',
      deadline: DateTime(2026, 12, 10),
      recurrenceUnit: RecurrenceUnit.day,
    );
    await expectLater(
      repo.updateTask((await byId(id)).copyWith(deadline: () => null)),
      throwsStateError,
    );
    expect((await byId(id)).deadline, DateTime(2026, 12, 10));
  });

  test('дочерняя серия наследует дату родителя при создании', () async {
    final start = DateTime(2026, 12, 20, 10);
    final parentId =
        await repo.createTask(title: 'Событие', scheduledAt: start);
    final childId = await repo.createTask(
      title: 'Ежедневная подготовка',
      parentId: parentId,
      recurrenceUnit: RecurrenceUnit.day,
    );
    expect((await byId(childId)).deadline, start);
  });

  test('каскад не дублирует вложенные повторяющиеся задачи', () async {
    final deadline = DateTime(2026, 12, 15, 18);
    final parentId = await repo.createTask(
      title: 'Родитель',
      deadline: deadline,
      recurrenceUnit: RecurrenceUnit.week,
    );
    final childId = await repo.createTask(
      title: 'Потомок',
      parentId: parentId,
      recurrenceUnit: RecurrenceUnit.day,
    );

    await repo.completeWithPlan(
      parentId,
      CloseParentPlan(cascadeCloseIds: {childId}),
    );

    final current = await active();
    expect(current, hasLength(2));
    final nextParent = current.singleWhere((t) => t.title == 'Родитель');
    final nextChild = current.singleWhere((t) => t.title == 'Потомок');
    expect(nextParent.deadline, deadline.add(const Duration(days: 7)));
    expect(nextChild.deadline, deadline.add(const Duration(days: 7)));
    expect(nextChild.parentId, nextParent.id);
    expect(nextChild.recurrenceUnit, RecurrenceUnit.day);
    expect(await repo.getAll(), hasLength(4));
  });

  test('отвязанная подготовка не копируется в следующую серию', () async {
    final start = DateTime(2026, 12, 15, 18);
    final eventId = await repo.createTask(
      title: 'Событие',
      scheduledAt: start,
      recurrenceUnit: RecurrenceUnit.week,
    );
    final prepId =
        await repo.createTask(title: 'Оставить разовой', parentId: eventId);

    await repo.completeWithPlan(
      eventId,
      CloseParentPlan(detachIds: {prepId}),
    );

    final current = await active();
    expect(current, hasLength(2));
    final detached = await byId(prepId);
    expect(detached.status, TaskStatus.active);
    expect(detached.parentId, isNull);
    final nextEvent = current.singleWhere((t) => t.id != prepId);
    expect(nextEvent.title, 'Событие');
    expect(nextEvent.parentId, isNull);
    expect((await repo.getAll()).where((t) => t.parentId == nextEvent.id),
        isEmpty);
  });

  test('закрытие проекта не запускает повторения его задач', () async {
    final projectId = await repo.createProject('Архивируемый');
    final id = await repo.createTask(
      title: 'Не возрождать',
      projectId: projectId,
      deadline: DateTime(2026, 12, 10),
      recurrenceUnit: RecurrenceUnit.day,
    );
    await repo.closeProject(projectId, closeIds: {id}, detachIds: const {});
    expect((await byId(id)).status, TaskStatus.done);
    expect(await active(), isEmpty);
    expect(await repo.getAll(), hasLength(1));
  });
}
