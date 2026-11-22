import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/tasks_repository.dart';

/// FR-3.1: управление пулами — архив/удаление проектов, удаление тегов.
void main() {
  late AppDatabase db;
  late TasksRepository repo;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = TasksRepository(db, LocalWriteBus());
  });
  tearDown(() => db.close());

  test('closeProject: выбранные закрываются, остальные отвязываются, '
      'проект уходит в архив', () async {
    final a = await repo.createTask(title: 'A', projectName: 'P');
    final b = await repo.createTask(title: 'B', projectName: 'P');
    final pid = (await db.select(db.projects).get()).single.id;

    await repo.closeProject(pid, closeIds: {a}, detachIds: {b});

    final rows = await db.select(db.tasks).get();
    final ta = rows.firstWhere((t) => t.id == a);
    final tb = rows.firstWhere((t) => t.id == b);
    expect(ta.status, 'done');
    expect(ta.completedAt, isNotNull);
    expect(tb.status, 'active');
    expect(tb.projectId, isNull);
    expect((await db.select(db.projects).getSingle()).archived, isTrue);
  });

  test('closeProject: необработанная активная задача → StateError, '
      'ничего не меняется', () async {
    final a = await repo.createTask(title: 'A', projectName: 'P');
    await repo.createTask(title: 'B', projectName: 'P');
    final pid = (await db.select(db.projects).get()).single.id;

    expect(
      () => repo.closeProject(pid, closeIds: {a}, detachIds: {}),
      throwsStateError,
    );
    // Транзакция откатилась: задачи активны, проект не архивен.
    final rows = await db.select(db.tasks).get();
    expect(rows.every((t) => t.status == 'active'), isTrue);
    expect((await db.select(db.projects).getSingle()).archived, isFalse);
  });

  test('unarchiveProject возвращает проект из архива', () async {
    await repo.createTask(title: 'A', projectName: 'P');
    final pid = (await db.select(db.projects).get()).single.id;
    await repo.archiveProject(pid);
    expect((await db.select(db.projects).getSingle()).archived, isTrue);
    await repo.unarchiveProject(pid);
    expect((await db.select(db.projects).getSingle()).archived, isFalse);
  });

  test('deleteProject отвязывает задачи (включая выполненные) '
      'и удаляет проект', () async {
    final a = await repo.createTask(title: 'A', projectName: 'P');
    final b = await repo.createTask(title: 'B', projectName: 'P');
    await repo.completeTask(b);
    final pid = (await db.select(db.projects).get()).single.id;

    await repo.deleteProject(pid);

    expect(await db.select(db.projects).get(), isEmpty);
    final rows = await db.select(db.tasks).get();
    expect(rows.length, 2);
    expect(rows.every((t) => t.projectId == null), isTrue);
    // Статусы задач сохранились.
    expect(rows.firstWhere((t) => t.id == a).status, 'active');
    expect(rows.firstWhere((t) => t.id == b).status, 'done');
  });

  test('deleteTag снимает тег со всех задач, задачи остаются', () async {
    final a = await repo.createTask(title: 'A', tagNames: ['x']);
    final tid = (await db.select(db.tags).get()).single.id;

    await repo.deleteTag(tid);

    expect(await db.select(db.tags).get(), isEmpty);
    expect(await db.select(db.taskTags).get(), isEmpty);
    final task =
        await (db.select(db.tasks)..where((t) => t.id.equals(a))).getSingle();
    expect(task.status, 'active');
  });

  test('setScoreOffset ставит буст/дебуст со сроком и снимает его', () async {
    final a = await repo.createTask(title: 'A');
    final until = DateTime(2030, 1, 1);

    await repo.setScoreOffset(a, -1000, until);
    var task = await (db.select(db.tasks)..where((t) => t.id.equals(a)))
        .getSingle();
    expect(task.scoreOffset, -1000);
    expect(task.scoreOffsetUntil, until.millisecondsSinceEpoch);

    // until == null снимает смещение полностью.
    await repo.setScoreOffset(a, 0, null);
    task = await (db.select(db.tasks)..where((t) => t.id.equals(a)))
        .getSingle();
    expect(task.scoreOffset, 0);
    expect(task.scoreOffsetUntil, isNull);
  });
}
