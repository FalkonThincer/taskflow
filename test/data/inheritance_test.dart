import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/tasks_repository.dart';
import 'package:taskflow/domain/models.dart';

/// FR-4.1: наследование дедлайна, проекта и тегов у дочерних задач.
/// Проверки идут через репозиторий напрямую (getAll), без стрим-провайдеров.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docs;
  late ProviderContainer container;
  late TasksRepository repo;

  setUp(() async {
    shared = await Directory.systemTemp.createTemp('taskflow_shared_');
    docs = await Directory.systemTemp.createTemp('taskflow_docs_');
    SharedPreferences.setMockInitialValues({'db_dir': shared.path});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docs),
    ]);
    repo = container.read(tasksRepositoryProvider);
  });

  tearDown(() async {
    container.dispose();
    for (var i = 0; i < 10; i++) {
      try {
        if (shared.existsSync()) await shared.delete(recursive: true);
        if (docs.existsSync()) await docs.delete(recursive: true);
        break;
      } on PathAccessException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  Future<TaskItem> byId(String id) async =>
      (await repo.getAll()).singleWhere((t) => t.id == id);

  /// БД хранит unix ms — микросекунды теряются; тестовые даты сразу
  /// округляем до миллисекунд, чтобы сравнения были точными.
  DateTime at(Duration offset) => DateTime.fromMillisecondsSinceEpoch(
      DateTime.now().add(offset).millisecondsSinceEpoch);

  test('при создании дочерняя наследует проект, теги и дедлайн', () async {
    final deadline = at(Duration(days: 5));
    final parentId = await repo.createTask(
        title: 'Родитель',
        projectName: 'Проект',
        tagNames: ['важное'],
        deadline: deadline);
    final childId = await repo.createTask(title: 'Дочерняя', parentId: parentId);

    final child = await byId(childId);
    final parent = await byId(parentId);
    expect(child.projectId, parent.projectId);
    expect(child.deadline, deadline);
    expect(await repo.getTagNames(childId), contains('важное'));
  });

  test('дедлайн — ограничение: раньше можно, позже поджимается', () async {
    final bound = at(Duration(days: 5));
    final parentId =
        await repo.createTask(title: 'Родитель', deadline: bound);

    final earlier = bound.subtract(const Duration(days: 2));
    final earlyId = await repo.createTask(
        title: 'Раньше', parentId: parentId, deadline: earlier);
    expect((await byId(earlyId)).deadline, earlier);

    final later = bound.add(const Duration(days: 2));
    final lateId = await repo.createTask(
        title: 'Позже', parentId: parentId, deadline: later);
    expect((await byId(lateId)).deadline, bound,
        reason: 'дедлайн позже родительского поджимается до границы');
  });

  test('сдвиг дедлайна родителя: поздние поджимаются, ранние сохраняются',
      () async {
    final bound = at(Duration(days: 5));
    final parentId =
        await repo.createTask(title: 'Родитель', deadline: bound);
    final earlyId = await repo.createTask(
        title: 'Раньше',
        parentId: parentId,
        deadline: bound.subtract(const Duration(days: 2)));
    final lateId = await repo.createTask(title: 'Позже', parentId: parentId);
    expect((await byId(lateId)).deadline, bound);

    // Родитель сдвинулся РАНЬШЕ: обе дочерние должны поджаться? Нет —
    // только те, чей дедлайн позже новой границы.
    final newBound = bound.subtract(const Duration(days: 3));
    final parent = await byId(parentId);
    await repo.updateTask(parent.copyWith(deadline: () => newBound));
    expect((await byId(lateId)).deadline, newBound);
    expect((await byId(earlyId)).deadline, newBound,
        reason: 'ранний дедлайн оказался позже новой границы — поджат');

    // Родитель сдвинулся ПОЗЖЕ: дочерние НЕ растягиваются.
    final evenLater = bound.add(const Duration(days: 10));
    await repo.updateTask(
        (await byId(parentId)).copyWith(deadline: () => evenLater));
    expect((await byId(lateId)).deadline, newBound,
        reason: 'дедлайны дочерних не двигаются вперёд вслед за родителем');
  });

  test('проект — жёсткая привязка: смена у родителя и попытка переопределить',
      () async {
    final parentId =
        await repo.createTask(title: 'Родитель', projectName: 'Первый');
    final childId =
        await repo.createTask(title: 'Дочерняя', parentId: parentId);
    final grandId =
        await repo.createTask(title: 'Внучатая', parentId: childId);

    // Смена проекта родителя распространяется на всё поддерево.
    final newProjectId = await repo.createProject('Второй');
    await repo.updateTask(
        (await byId(parentId)).copyWith(projectId: () => newProjectId));
    expect((await byId(childId)).projectId, newProjectId);
    expect((await byId(grandId)).projectId, newProjectId);

    // Дочерней нельзя назначить другой проект — перезаписывается родительским.
    await repo.updateTask(
        (await byId(childId)).copyWith(projectId: () => null));
    expect((await byId(childId)).projectId, newProjectId);
  });

  test('теги — мягкое наследование: после создания независимы', () async {
    final parentId =
        await repo.createTask(title: 'Родитель', tagNames: ['общее']);
    final childId =
        await repo.createTask(title: 'Дочерняя', parentId: parentId);
    expect(await repo.getTagNames(childId), ['общее']);

    // Дочерняя сняла унаследованный тег — при обновлении он не возвращается.
    await repo.updateTask(await byId(childId), tagNames: ['своё']);
    expect(await repo.getTagNames(childId), ['своё']);
  });

  test('родитель без дедлайна — у дочерней ограничений нет', () async {
    final parentId = await repo.createTask(title: 'Родитель');
    final deadline = at(Duration(days: 30));
    final childId = await repo.createTask(
        title: 'Дочерняя', parentId: parentId, deadline: deadline);
    expect((await byId(childId)).deadline, deadline);
  });

  test('подготовка к событию: дедлайн = начало, сдвиг поджимает только поздние',
      () async {
    final start = at(Duration(days: 7));
    final eventId =
        await repo.createTask(title: 'Событие', scheduledAt: start);
    final prepId =
        await repo.createTask(title: 'Подготовка', parentId: eventId);
    expect((await byId(prepId)).deadline, start);

    // Событие сдвинулось позже — дедлайн подготовки НЕ растягивается.
    final later = start.add(const Duration(days: 2));
    await repo.updateTask(
        (await byId(eventId)).copyWith(scheduledAt: () => later));
    expect((await byId(prepId)).deadline, start);

    // Событие сдвинулось раньше — дедлайн поджимается до нового начала.
    final earlier = start.subtract(const Duration(days: 1));
    await repo.updateTask(
        (await byId(eventId)).copyWith(scheduledAt: () => earlier));
    expect((await byId(prepId)).deadline, earlier);
  });
}
