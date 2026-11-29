import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/tasks_repository.dart';
import 'package:taskflow/domain/models.dart';

/// FR-3.3 (бонус пула к фокус-скору) и FR-3.4 (создание, переименование
/// и ручной порядок пулов).
///
/// NB: у StreamProvider нельзя читать `.future` — он завершается только
/// закрытием стрима, а drift-стримы не закрываются. А мгновенное значение
/// `listen(fireImmediately: true)` может быть устаревшим. Поэтому везде
/// ждём значение, удовлетворяющее предикату ([waitFor] / [poll]).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docs;
  late ProviderContainer container;
  late TasksRepository repo;
  late List<ProviderSubscription<Object?>> keepAlive;

  /// Подписка на стрим-провайдер: завершается первым значением,
  /// удовлетворяющим [ok] (промежуточные/устаревшие эмиссии пропускаются).
  Future<List<T>> waitFor<T>(
      StreamProvider<List<T>> provider, bool Function(List<T>) ok) {
    final completer = Completer<List<T>>();
    final sub = container.listen(provider, fireImmediately: true, (_, next) {
      final value = next.value;
      if (value != null && ok(value) && !completer.isCompleted) {
        completer.complete(value);
      }
    });
    return completer.future
        .timeout(const Duration(seconds: 5))
        .whenComplete(sub.close);
  }

  /// Опрос sync-провайдера, пока условие не выполнится (стримы-источники
  /// обновляются асинхронно).
  Future<T?> poll<T>(T Function() read, bool Function(T?) ok) async {
    for (var i = 0; i < 100; i++) {
      final value = read();
      if (ok(value)) return value;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return read();
  }

  setUp(() async {
    shared = await Directory.systemTemp.createTemp('taskflow_shared_');
    docs = await Directory.systemTemp.createTemp('taskflow_docs_');
    // Заданная общая папка переводит dbProvider на рабочую копию через
    // NativeDatabase — без path_provider, недоступного в тестах.
    SharedPreferences.setMockInitialValues({'db_dir': shared.path});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docs),
    ]);
    repo = container.read(tasksRepositoryProvider);
    // Без слушателей Riverpod приостанавливает стримы провайдеров —
    // значения никогда не придут. Держим подписки до конца теста.
    keepAlive = [
      container.listen(activeTasksProvider, (_, __) {}),
      container.listen(tagsProvider, (_, __) {}),
      container.listen(projectsProvider, (_, __) {}),
      container.listen(taskTagLinksProvider, (_, __) {}),
    ];
  });

  tearDown(() async {
    for (final sub in keepAlive) {
      sub.close();
    }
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

  test('FR-3.3: бонус тега поднимает задачу наверх фокус-очереди', () async {
    // Обе задачи равны по приоритету и без дедлайна; B старше и по
    // FIFO-тай-брейку выиграла бы без бонуса.
    await repo.createTask(title: 'B');
    final aId = await repo.createTask(title: 'A', tagNames: ['важное']);

    TaskItem? focus() => container.read(focusTaskProvider);
    expect((await poll(focus, (f) => f?.title == 'B'))?.title, 'B',
        reason: 'без бонуса выигрывает более старая задача');

    final tag = (await waitFor(
            tagsProvider, (ts) => ts.any((t) => t.name == 'важное')))
        .singleWhere((t) => t.name == 'важное');
    await repo.setTagBonus(tag.id, 100);

    final focused = await poll(focus, (f) => f?.id == aId);
    expect(focused?.id, aId,
        reason: 'бонус +100 выводит задачу с тегом наверх');
    expect(focused?.poolBonus, 100);
  });

  test('FR-3.3: бонусы проекта и тегов суммируются', () async {
    final taskId = await repo.createTask(
        title: 'T', projectName: 'Здоровье', tagNames: ['спорт']);
    final project = (await waitFor(
            projectsProvider, (ps) => ps.any((p) => p.name == 'Здоровье')))
        .singleWhere((p) => p.name == 'Здоровье');
    final tag =
        (await waitFor(tagsProvider, (ts) => ts.any((t) => t.name == 'спорт')))
            .singleWhere((t) => t.name == 'спорт');
    await repo.setProjectBonus(project.id, 50);
    await repo.setTagBonus(tag.id, 30);

    final bonus = await poll(
        () => container.read(poolBonusesProvider)[taskId], (b) => b == 80);
    expect(bonus, 80, reason: 'бонусы нескольких пулов складываются');
  });

  test('FR-3.3: архивный проект бонуса не даёт', () async {
    final taskId = await repo.createTask(title: 'T', projectName: 'Проект');
    final project = (await waitFor(
            projectsProvider, (ps) => ps.any((p) => p.name == 'Проект')))
        .singleWhere((p) => p.name == 'Проект');
    await repo.setProjectBonus(project.id, 100);
    expect(
        await poll(
            () => container.read(poolBonusesProvider)[taskId], (b) => b == 100),
        100);

    await repo.archiveProject(project.id);
    expect(
        await poll(
            () => container.read(poolBonusesProvider)[taskId], (b) => b == 0),
        0,
        reason: 'бонус архивного проекта не учитывается');
  });

  test('FR-3.4: ручной порядок пулов сохраняется и читается', () async {
    final a = await repo.createProject('А');
    final b = await repo.createProject('Б');
    final c = await repo.createProject('В');
    await repo.reorderProjects([c, a, b]);
    final projects = await waitFor(projectsProvider,
        (ps) => ps.length == 3 && ps.map((p) => p.id).join() == [c, a, b].join());
    expect(projects.map((p) => p.id), [c, a, b]);

    final t1 = await repo.createTag('раз');
    final t2 = await repo.createTag('два');
    await repo.reorderTags([t2, t1]);
    final tags = await waitFor(tagsProvider,
        (ts) => ts.length == 2 && ts.map((t) => t.id).join() == [t2, t1].join());
    expect(tags.map((t) => t.id), [t2, t1]);
  });

  test('FR-3.4: создание и переименование — trim и защита от пустого имени',
      () async {
    final id = await repo.createProject('  Дом  ');
    final created = await waitFor(
        projectsProvider, (ps) => ps.any((p) => p.id == id));
    expect(created.single.name, 'Дом',
        reason: 'пробелы по краям обрезаются');

    expect(() => repo.createTag('   '), throwsStateError);
    expect(() => repo.renameProject(id, '  '), throwsStateError);

    await repo.renameProject(id, 'Дача');
    final renamed = await waitFor(
        projectsProvider, (ps) => ps.any((p) => p.name == 'Дача'));
    expect(renamed.single.name, 'Дача');
  });
}
