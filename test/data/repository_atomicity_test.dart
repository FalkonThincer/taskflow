import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/tasks_repository.dart';

void main() {
  late AppDatabase db;
  late LocalWriteBus writes;
  late TasksRepository repo;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    writes = LocalWriteBus();
    repo = TasksRepository(db, writes);
  });

  tearDown(() => db.close());

  Future<Task> task(String id) =>
      (db.select(db.tasks)..where((row) => row.id.equals(id))).getSingle();

  test('createTask атомарен: один upsert и одинаковые timestamps', () async {
    final id = await repo.createTask(title: 'Создание');

    final row = await task(id);
    final logs = await (db.select(db.changeLogs)
          ..where((row) => row.taskId.equals(id)))
        .get();
    expect(logs, hasLength(1));
    expect(logs.single.op, 'upsert');
    expect(row.createdAt, row.updatedAt);
  });

  test('очистка проекта родителя распространяется на активное поддерево',
      () async {
    final parent = await repo.createTask(title: 'Родитель', projectName: 'P');
    final child = await repo.createTask(title: 'Ребёнок', parentId: parent);
    final grandchild = await repo.createTask(title: 'Внук', parentId: child);

    final current = await repo.getAll();
    await repo.updateTask(
      current
          .singleWhere((item) => item.id == parent)
          .copyWith(projectId: () => null),
    );

    for (final id in [parent, child, grandchild]) {
      expect((await task(id)).projectId, isNull, reason: id);
    }
  });

  test('closeProject не оставляет активного ребёнка у закрытого родителя',
      () async {
    final parent = await repo.createTask(title: 'Родитель', projectName: 'P');
    final child = await repo.createTask(title: 'Ребёнок', parentId: parent);
    final projectId = (await db.select(db.projects).getSingle()).id;

    await repo.closeProject(
      projectId,
      closeIds: {parent},
      detachIds: {child},
    );

    expect((await task(parent)).status, 'done');
    final childRow = await task(child);
    expect(childRow.status, 'active');
    expect(childRow.projectId, isNull);
    expect(childRow.parentId, isNull);
  });

  test('SettingsRepository.set уведомляет шину после записи', () async {
    var notifications = 0;
    writes.listener = () => notifications++;
    final settings = SettingsRepository(db, writes);

    await settings.set('focus_priority_weight', '12');

    expect(await settings.get('focus_priority_weight'), '12');
    expect(notifications, 1);
  });
}
