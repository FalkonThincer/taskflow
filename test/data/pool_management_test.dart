import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/tasks_repository.dart';
import 'package:taskflow/domain/models.dart';

/// FR-3.1, FR-9: удаление пулов и задач с сохранением архивной истории.
void main() {
  late AppDatabase db;
  late TasksRepository repo;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = TasksRepository(db, LocalWriteBus());
  });
  tearDown(() => db.close());

  Future<Task> taskById(String id) =>
      (db.select(db.tasks)..where((t) => t.id.equals(id))).getSingle();

  test(
      'closeProject: выбранные закрываются, остальные отвязываются, '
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

  test(
      'closeProject: необработанная активная задача → StateError, '
      'ничего не меняется', () async {
    final a = await repo.createTask(title: 'A', projectName: 'P');
    await repo.createTask(title: 'B', projectName: 'P');
    final pid = (await db.select(db.projects).get()).single.id;

    expect(
      () => repo.closeProject(pid, closeIds: {a}, detachIds: {}),
      throwsStateError,
    );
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

  test('deleteProject(detach): отвязывает активные и сохраняет имя у истории',
      () async {
    final a = await repo.createTask(title: 'A', projectName: 'P');
    final b = await repo.createTask(title: 'B', projectName: 'P');
    await repo.completeTask(b);
    final pid = (await db.select(db.projects).get()).single.id;

    await repo.deleteProject(pid, activeAction: PoolActiveAction.detach);

    expect(await db.select(db.projects).get(), isEmpty);
    final rows = await db.select(db.tasks).get();
    expect(rows.length, 2);
    expect(rows.every((t) => t.projectId == null), isTrue);
    expect((await taskById(a)).status, 'active');
    expect((await taskById(a)).historyLabels, '[]');
    expect((await taskById(b)).status, 'done');
    expect((await taskById(b)).historyLabels, '["P"]');
  });

  test('deleteTag(detach): снимает тег, выполненная помнит его название',
      () async {
    final a = await repo.createTask(title: 'A', tagNames: ['x']);
    final b = await repo.createTask(title: 'B', tagNames: ['x']);
    await repo.completeTask(b);
    final tid = (await db.select(db.tags).get()).single.id;

    await repo.deleteTag(tid, activeAction: PoolActiveAction.detach);

    expect(await db.select(db.tags).get(), isEmpty);
    expect(await db.select(db.taskTags).get(), isEmpty);
    expect((await taskById(a)).status, 'active');
    expect((await taskById(a)).historyLabels, '[]');
    expect((await taskById(b)).status, 'done');
    expect((await taskById(b)).historyLabels, '["#x"]');
  });

  test('deleteProject(delete): удаляет активные ветки, выполненные сохраняет',
      () async {
    final parent = await repo.createTask(title: 'Родитель', projectName: 'P');
    final activeChild =
        await repo.createTask(title: 'Активная', parentId: parent);
    final doneChild =
        await repo.createTask(title: 'Выполненная', parentId: parent);
    await repo.completeTask(doneChild);
    final unrelated = await repo.createTask(title: 'Независимая');
    final pid = (await db.select(db.projects).get()).single.id;

    await repo.deleteProject(pid, activeAction: PoolActiveAction.delete);

    final ids = (await db.select(db.tasks).get()).map((t) => t.id).toSet();
    expect(ids, isNot(contains(parent)));
    expect(ids, isNot(contains(activeChild)));
    expect(ids, containsAll([doneChild, unrelated]));
    final retained = await taskById(doneChild);
    expect(retained.status, 'done');
    expect(retained.parentId, isNull);
    expect(retained.projectId, isNull);
    expect(retained.historyLabels, '["P"]');
  });

  test('deleteTag(delete): активные удаляются, выполненная сохраняет #тег',
      () async {
    final parent = await repo.createTask(title: 'Родитель', tagNames: ['x']);
    final activeChild =
        await repo.createTask(title: 'Активная', parentId: parent);
    final doneChild =
        await repo.createTask(title: 'Выполненная', parentId: parent);
    await repo.completeTask(doneChild);
    final tid = (await db.select(db.tags).get()).single.id;

    await repo.deleteTag(tid, activeAction: PoolActiveAction.delete);

    final ids = (await db.select(db.tasks).get()).map((t) => t.id).toSet();
    expect(ids, isNot(contains(parent)));
    expect(ids, isNot(contains(activeChild)));
    expect(ids, contains(doneChild));
    final retained = await taskById(doneChild);
    expect(retained.parentId, isNull);
    expect(retained.historyLabels, '["#x"]');
    expect(await repo.getTagNames(doneChild), isEmpty);
  });

  test('deleteTask: активные потомки удаляются, выполненные отвязываются',
      () async {
    final parent = await repo.createTask(title: 'Родитель');
    final activeChild =
        await repo.createTask(title: 'Активная', parentId: parent);
    final doneChild =
        await repo.createTask(title: 'Выполненная', parentId: parent);
    await repo.completeTask(doneChild);

    await repo.deleteTask(parent);

    final ids = (await db.select(db.tasks).get()).map((t) => t.id).toSet();
    expect(ids, isNot(contains(parent)));
    expect(ids, isNot(contains(activeChild)));
    expect(ids, contains(doneChild));
    expect((await taskById(doneChild)).parentId, isNull);
  });

  test('purgeArchived не удаляет активного потомка старой выполненной задачи',
      () async {
    final parent = await repo.createTask(title: 'Старый родитель');
    final child = await repo.createTask(title: 'Активная', parentId: parent);
    final old = DateTime.now()
        .subtract(const Duration(days: 60))
        .millisecondsSinceEpoch;
    await (db.update(db.tasks)..where((t) => t.id.equals(parent))).write(
      TasksCompanion(
        status: const Value('done'),
        completedAt: Value(old),
        updatedAt: Value(old),
      ),
    );

    await repo.purgeArchived(30);

    expect((await db.select(db.tasks).get()).map((t) => t.id), [child]);
    expect((await taskById(child)).parentId, isNull);
    expect((await taskById(child)).status, 'active');
  });

  test('restoreTask сохраняет историческое имя, но не воскрешает проект',
      () async {
    final id = await repo.createTask(title: 'История', projectName: 'P');
    await repo.completeTask(id);
    final pid = (await db.select(db.projects).get()).single.id;
    await repo.deleteProject(pid, activeAction: PoolActiveAction.detach);

    await repo.restoreTask(id);

    final restored = (await repo.getAll()).single;
    expect(restored.status, TaskStatus.active);
    expect(restored.projectId, isNull);
    expect(restored.historyLabels, ['P']);
    expect(await db.select(db.projects).get(), isEmpty);
  });

  test('setScoreOffset ставит буст/дебуст со сроком и снимает его', () async {
    final a = await repo.createTask(title: 'A');
    final until = DateTime(2030, 1, 1);

    await repo.setScoreOffset(a, -1000, until);
    var task = await taskById(a);
    expect(task.scoreOffset, -1000);
    expect(task.scoreOffsetUntil, until.millisecondsSinceEpoch);

    await repo.setScoreOffset(a, 0, null);
    task = await taskById(a);
    expect(task.scoreOffset, 0);
    expect(task.scoreOffsetUntil, isNull);
  });
}
