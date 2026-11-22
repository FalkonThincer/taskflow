import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/sync/db_sync.dart';
import 'package:taskflow/data/tasks_repository.dart';

import 'db_test_utils.dart';

/// FR-10.1/FR-10.2: сквозной прогон «два устройства, одна общая папка».
/// Каждое «устройство» — отдельный ProviderContainer со своей приватной
/// рабочей копией; общая папка одна, роль Syncthing играют файловый
/// watcher и явные вызовы импорта/экспорта.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory shared;
  late Directory docsA;
  late Directory docsB;
  late ProviderContainer devA;
  late ProviderContainer devB;

  File sharedFile() => File(p.join(shared.path, 'taskflow.sqlite'));

  setUp(() async {
    shared = await Directory.systemTemp.createTemp('taskflow_shared_');
    docsA = await Directory.systemTemp.createTemp('taskflow_docsA_');
    docsB = await Directory.systemTemp.createTemp('taskflow_docsB_');
    SharedPreferences.setMockInitialValues({
      'db_dir': shared.path,
      'device_id': 'test-device',
    });
    final prefs = await SharedPreferences.getInstance();
    devA = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docsA),
    ]);
    devB = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docsB),
    ]);
  });

  tearDown(() async {
    devA.dispose();
    devB.dispose();
    for (var i = 0; i < 10; i++) {
      try {
        if (shared.existsSync()) await shared.delete(recursive: true);
        if (docsA.existsSync()) await docsA.delete(recursive: true);
        if (docsB.existsSync()) await docsB.delete(recursive: true);
        break;
      } on PathAccessException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  Future<List<String>> titles(ProviderContainer dev) async =>
      (await dev.read(tasksRepositoryProvider).watchActive().first)
          .map((t) => t.title)
          .toList();

  /// Ждём, пока устройство не увидит [expected] (watcher + debounce).
  /// StateError («No element») — переходное окно импорта: старый
  /// репозиторий закрыт, новый ещё не отдан; следующая итерация получит
  /// актуальный (UI перестраивается тем же путём).
  Future<List<String>> waitForTitles(
      ProviderContainer dev, List<String> expected,
      {int seconds = 25}) async {
    var t = <String>[];
    final e = [...expected]..sort();
    for (var i = 0; i < seconds; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      try {
        t = await titles(dev);
        t.sort();
      } on StateError {
        continue;
      }
      if (t.join(',') == e.join(',')) break;
    }
    return t;
  }

  test('A пишет → B подхватывает на лету через watcher (без перезапуска)',
      () async {
    final syncA = devA.read(dbSyncServiceProvider);
    final syncB = devB.read(dbSyncServiceProvider);
    final repoA = devA.read(tasksRepositoryProvider);

    await syncB.start(); // watcher устройства B

    await repoA.createTask(title: 'A1');
    await syncA.exportShared();
    expect(revisionOf(sharedFile()), 1);

    // Стартовый импорт B (устройство «включилось»).
    expect(await syncB.importShared(), ImportOutcome.imported);
    expect(await titles(devB), ['A1']);

    // A дописала вторую задачу — B узнаёт сам, по событию файла.
    await repoA.createTask(title: 'A2');
    await syncA.exportShared();
    expect(revisionOf(sharedFile()), 2);

    final seen = await waitForTitles(devB, ['A1', 'A2']);
    expect(seen, ['A1', 'A2'],
        reason: 'B подхватил новое поколение на лету, без перезапуска');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('одновременная запись: чужая версия отклонена по ревизии, '
      'конфликт решает пользователь, устройства сходятся', () async {
    final syncA = devA.read(dbSyncServiceProvider);
    final syncB = devB.read(dbSyncServiceProvider);
    // Репозиторий перечитываем свежим после каждого импорта/восстановления:
    // они пересоздают БД, и старый инстанс указывает на закрытое соединение.
    TasksRepository repo(ProviderContainer dev) =>
        dev.read(tasksRepositoryProvider);

    // Общая история: A1 синхронизирована на обоих устройствах (rev 1).
    await repo(devA).createTask(title: 'A1');
    await syncA.exportShared();
    expect(await syncB.importShared(), ImportOutcome.imported);
    expect(await titles(devB), ['A1']);

    // «Офлайн-гонка»: B пишет и выгружает (rev 2)...
    await repo(devB).createTask(title: 'B1');
    await syncB.exportShared();
    // ...а синхронизатор фиксирует конфликт и бережёт версию B в копию.
    final conflict = File(p.join(
        shared.path, 'taskflow.sync-conflict-20261122-120000-DEVB.sqlite'));
    await sharedFile().copy(conflict.path);

    // ...A в это же время пишет свою задачу и выгружает ПОВЕРХ.
    // Ревизии равны (2 ≤ 2) → чужая версия отклонена как устаревшая,
    // общий файл получает поколение A (A1+A2, rev 2).
    await repo(devA).createTask(title: 'A2');
    await syncA.exportShared();
    expect(await titles(devA), containsAll(['A1', 'A2']));
    expect(revisionOf(sharedFile()), 2);

    // B видит чужую запись поверх своей, но по ревизии (2 ≤ 2) НЕ
    // импортирует её — свои данные не теряет.
    expect(await syncB.importShared(), ImportOutcome.outdated);
    final titlesBBefore = await titles(devB);
    expect(titlesBBefore, containsAll(['A1', 'B1']));
    expect(titlesBBefore, isNot(contains('A2')));

    // Конфликтная копия подхватывается на устройстве A: там она
    // отличается от текущей версии (у B она совпадает с его данными —
    // там диалог молча не нужен). Пользователь A видит diff и выбирает
    // «взять конфликтную» (версию B до перезаписи).
    File? gotConflict;
    ConflictDiff? gotDiff;
    syncA.onConflictFile = (f, d) async {
      gotConflict = f;
      gotDiff = d;
    };
    await syncA.scanConflictFiles();
    expect(gotConflict?.path, conflict.path);
    expect(gotDiff!.onlyInConflict.join(), contains('B1'));
    expect(gotDiff!.onlyInCurrent.join(), contains('A2'));

    await syncA.restoreFromBackup(gotConflict!);
    await syncA.markConflictHandled(gotConflict!);
    await syncA.purgeConflictFiles();
    expect(conflict.existsSync(), isFalse,
        reason: 'после разрешения конфликта копии вычищаются');

    // A сходился на выбранной версии и выгрузил её новым поколением
    // (rev 3) — иначе другие устройства отвергли бы её как устаревшую.
    final titlesA = await titles(devA);
    expect(titlesA, containsAll(['A1', 'B1']));
    expect(revisionOf(sharedFile()), 3);

    // B подхватывает новое поколение (3 > 2): устройства сошлись на
    // версии, выбранной пользователем.
    expect(await syncB.importShared(), ImportOutcome.imported);
    final titlesB = await titles(devB);
    expect(titlesB, containsAll(['A1', 'B1']));
    expect(titlesB, isNot(contains('A2')),
        reason: 'выбор пользователя: версия B, задача A2 отброшена');
  }, timeout: const Timeout(Duration(seconds: 60)));
}
