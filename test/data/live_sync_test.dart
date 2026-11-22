import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/sync/db_sync.dart';
import 'package:taskflow/data/tasks_repository.dart';

/// FR-10/FR-10.1: внешняя замена общего файла (Syncthing) должна
/// перечитывать задачи НА ЛЕТУ, без перезапуска приложения.
///
/// Два регрессионных сценария:
/// A. Замена вне окна подавления — watcher обязан подхватить её за
///    несколько секунд.
/// B. Замена в окне подавления собственных записей — отложенный экспорт
///    не имеет права молча затереть чужие изменения: он обязан
///    обнаружить внешний отпечаток и импортировать его (LWW).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docs;
  late ProviderContainer container;

  File sharedFile() => File('${shared.path}/taskflow.sqlite');

  setUp(() async {
    shared = await Directory.systemTemp.createTemp('taskflow_shared_');
    docs = await Directory.systemTemp.createTemp('taskflow_docs_');
    SharedPreferences.setMockInitialValues({'db_dir': shared.path});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docs),
    ]);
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

  /// Файл «другой машины» с одной задачей [title] (БД напрямую по пути —
  /// без контейнера, path_provider в тестах недоступен).
  Future<File> makeForeignDb(String title) async {
    final f = File(
        '${docs.parent.path}/foreign_${DateTime.now().microsecondsSinceEpoch}.sqlite');
    final db = AppDatabase(f.path);
    final repo = TasksRepository(db, LocalWriteBus());
    await repo.createTask(title: title);
    await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    await db.close();
    return f;
  }

  /// Ждём, пока активные задачи не станут [expected] (или до таймаута).
  /// Запас большой: в полном прогоне параллельные suite'ы грузят машину
  /// и таймеры watcher'а/подавления сдвигаются на секунды.
  /// StateError («No element») — переходное окно импорта: старый
  /// репозиторий уже закрыт, новый ещё не отдан провайдером; следующая
  /// итерация получит актуальный (UI перестраивается тем же путём).
  Future<List<String>> waitForTitles(List<String> expected,
      {int seconds = 40}) async {
    var titles = <String>[];
    for (var i = 0; i < seconds; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      try {
        final tasks =
            await container.read(tasksRepositoryProvider).watchActive().first;
        titles = tasks.map((t) => t.title).toList();
      } on StateError {
        continue;
      }
      if (titles.join(',') == expected.join(',')) break;
    }
    return titles;
  }

  /// Ждём завершения отложенного экспорта и истечения окна подавления:
  /// общий файл существует и не менялся дольше 3.5 с (экспорт ставит
  /// подавление на 3 с от своего завершения).
  Future<void> waitForExportAndSuppression() async {
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final f = sharedFile();
      if (f.existsSync() &&
          DateTime.now().difference(f.lastModifiedSync()).inMilliseconds >
              3500) {
        return;
      }
    }
    fail('экспорт в общий файл не завершился за 20 с');
  }

  test('A: внешняя замена после окна подавления подхватывается на лету',
      () async {
    final sync = container.read(dbSyncServiceProvider);
    await sync.start();
    await container.read(tasksRepositoryProvider).createTask(title: 'Локальная');

    await waitForExportAndSuppression();

    final foreign = await makeForeignDb('Внешняя');
    await sharedFile().delete();
    await foreign.copy(sharedFile().path);
    await foreign.delete();

    final titles = await waitForTitles(['Внешняя']);
    expect(titles, ['Внешняя'],
        reason: 'внешняя версия файла подхвачена watcherом на лету');
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('B: экспорт не затирает внешнюю замену в окне подавления (LWW)',
      () async {
    final sync = container.read(dbSyncServiceProvider);
    await sync.start();
    await container.read(tasksRepositoryProvider).createTask(title: 'Локальная');

    // Заменяем общий файл СРАЗУ после записи: отложенный экспорт (3 с)
    // ещё не сработал и обязан увидеть чужой отпечаток.
    final foreign = await makeForeignDb('Внешняя');
    await sharedFile().delete().catchError((_) => sharedFile());
    await foreign.copy(sharedFile().path);
    await foreign.delete();

    final titles = await waitForTitles(['Внешняя']);
    expect(titles, ['Внешняя'],
        reason: 'экспорт обнаружил внешнее изменение и импортировал его, '
            'а не затёр локальной версией');
  }, timeout: const Timeout(Duration(seconds: 90)));
}
