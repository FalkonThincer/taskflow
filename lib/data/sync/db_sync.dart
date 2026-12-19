import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../tasks_repository.dart';
import 'db_version.dart';

final dbSyncServiceProvider = Provider<DbSyncService>((ref) {
  final svc = DbSyncService(ref);
  // Подавление: свои записи не должны выглядеть для watcher'а как
  // внешняя замена файла.
  ref.watch(localWriteBusProvider).listener = svc.markLocalWrite;
  ref.onDispose(svc.dispose);
  return svc;
});

/// Синхронизация файла БД (ARCHITECTURE.md, FR-10).
///
/// Режимы (FR-10.1):
/// - **Без общей папки** — приложение работает с файлом напрямую
///   (documents/taskflow.sqlite), поведение как раньше;
/// - **С общей папкой** — приложение работает с приватной **рабочей
///   копией** (documents/taskflow.work.sqlite), а общий файл открывается
///   только на время чтения/записи копии и потому **не заблокирован**
///   для средств синхронизации (Syncthing и т.п.). Экспорт (рабочая →
///   общая) выполняется через 3 секунды после последней записи и при
///   уходе приложения в фон; импорт (общая → рабочая) — при внешнем
///   изменении общего файла и при старте.
///
/// Прочее:
/// - ротация резервных копий при старте (последние 5 рядом с общим файлом);
/// - файловый watcher общего файла: внешнее изменение → проверка
///   целостности → импорт и обновление UI;
/// - свои записи подавляются через [LocalWriteBus];
/// - checkpoint WAL перед каждым экспортом, чтобы общий файл был единым.
/// Что делать, если в целевой папке при смене папки данных уже есть
/// свой файл taskflow.sqlite.
enum ExistingFileAction {
  /// Переключиться на существующий файл (пришёл по синхронизации).
  useExisting,

  /// Затереть его копией текущих данных.
  overwrite,
}

/// Исход попытки импорта общего файла (FR-10.1).
enum ImportOutcome {
  /// Внешняя версия новее — рабочая копия заменена, БД пересоздана.
  imported,

  /// Отпечаток совпал с последним известным — файл не менялся.
  sameFile,

  /// Ревизия общего файла не выше нашей — файл устарел по поколению
  /// (синхронизатор прислал старую версию с новым mtime). Импортировать
  /// её нельзя: нужно затереть общий файл актуальной рабочей копией.
  outdated,

  /// Ревизии разошлись при разном содержимом. Внешняя ветка сохранена
  /// в конфликтной копии; автоматическая перезапись запрещена.
  conflict,
}

/// Человекочитаемое сравнение конфликтной копии с текущей базой (FR-10.2):
/// пользователь должен видеть, ЧТО он выбирает, а не два безымянных файла.
class ConflictDiff {
  const ConflictDiff({
    required this.onlyInConflict,
    required this.onlyInCurrent,
    required this.changed,
  });

  /// Задачи, которые появятся, если взять конфликтную версию.
  final List<String> onlyInConflict;

  /// Задачи, которые пропадут (есть только в текущей версии).
  final List<String> onlyInCurrent;

  /// Задачи, существующие в обеих версиях, но с разными полями.
  final List<String> changed;

  /// Полностью эквивалентную по diff копию можно удалить без диалога.
  /// Если исчезают даже задачи, отсутствующие в конфликте, это уже выбор
  /// версии, а не «ничего нового» — пользователь должен его увидеть.
  bool get addsNothing =>
      onlyInConflict.isEmpty && onlyInCurrent.isEmpty && changed.isEmpty;
}

/// - восстановление из резервной копии.
class DbSyncService {
  DbSyncService(this._ref);

  static const dbFileName = 'taskflow.sqlite';
  static const backupCount = 5;

  /// Префикс конфликтных копий Syncthing рядом с общим файлом
  /// (taskflow.sync-conflict-YYYYMMDD-HHMMSS-DEVICEID.sqlite).
  static const conflictPrefix = 'taskflow.sync-conflict-';

  final Ref _ref;
  StreamSubscription<FileSystemEvent>? _sub;
  Timer? _changeTimer;
  Timer? _settleTimer;
  Timer? _conflictTimer;
  int _lastFingerprint = 0;
  int _conflictFingerprint = 0;
  DateTime _suppressUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool _reloading = false;

  /// Полная приостановка watcher'а на время changeDir/restore — в этих
  /// операциях мы сами производим события файла (checkpoint, копирование),
  /// и watcher не должен реагировать на них как на внешнюю замену.
  int _suspendDepth = 0;

  /// Момент последнего подхвата внешней версии файла (для UI настроек).
  DateTime? lastExternalReload;

  /// Колбэк на конфликтную копию синхронизатора (taskflow.sync-conflict-*):
  /// UI показывает пользователю выбор «взять конфликтную / оставить свою»
  /// вместе с человекочитаемым [ConflictDiff].
  Future<void> Function(File conflictFile, ConflictDiff diff)? onConflictFile;

  /// Текущая рабочая папка: настроенная пользователем или documents.
  Future<Directory> dbDir() async {
    final custom = _ref.read(dbDirProvider);
    if (custom != null) return Directory(custom);
    return getApplicationDocumentsDirectory();
  }

  Future<File> dbFile() async => File(p.join((await dbDir()).path, dbFileName));

  /// Раздельный режим (FR-10.1): задана общая папка — приложение
  /// работает с приватной рабочей копией.
  bool get _separate => _ref.read(dbDirProvider) != null;

  /// Файл рабочей копии (только раздельный режим).
  Future<File> workingFile() async => File(_ref.read(workingDbPathProvider));

  String _backupPath(String dir, int n) =>
      p.join(dir, 'taskflow.backup-$n.sqlite');

  /// Лёгкий FNV-1a над содержимым: mtime Syncthing сохраняет, поэтому
  /// детектить замену надо по содержимому, а не по дате.
  Future<int> _fingerprint(File f) async {
    final bytes = await f.readAsBytes();
    var h = 0xcbf29ce484222325;
    for (final b in bytes) {
      h ^= b;
      h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return h ^ bytes.length;
  }

  // -------------------------------------------------------------- версии

  String get _deviceId =>
      _ref.read(sharedPrefsProvider).getString('device_id') ?? '';

  /// Сохранить чужую ветку рядом с общим файлом. До выбора пользователя
  /// ни локальная, ни внешняя версия не перезаписывается.
  Future<File> _preserveConflict(File source) async {
    final now = DateTime.now();
    final stamp = '${now.year}${_two(now.month)}${_two(now.day)}-'
        '${_two(now.hour)}${_two(now.minute)}${_two(now.second)}';
    final suffix = _deviceId.isEmpty
        ? 'APP'
        : _deviceId.replaceAll(RegExp('[^A-Za-z0-9_-]'), '').toUpperCase();
    final target = File(p.join(source.parent.path,
        '$conflictPrefix$stamp-$suffix-${now.microsecondsSinceEpoch}.sqlite'));
    await source.copy(target.path);
    _conflictFingerprint = await _fingerprint(source);
    _lastFingerprint = _conflictFingerprint;
    return target;
  }

  /// Перенести локальные tombstone в принятую внешнюю версию. Старая ветка
  /// не воскрешает задачу, если её updated_at не новее удаления. Более
  /// позднее осознанное восстановление задачи (updated_at > at) сохраняется.
  Future<bool> _applyLocalTombstones(File incoming) async {
    final rows = await _ref
        .read(dbProvider)
        .customSelect("SELECT task_id, at FROM change_logs WHERE op = 'delete'")
        .get();
    if (rows.isEmpty) return false;
    var changed = false;
    final db = sqlite.sqlite3.open(incoming.path);
    try {
      db.execute('BEGIN IMMEDIATE');
      for (final row in rows) {
        final id = '${row.data['task_id']}';
        final at = row.data['at'] as int? ?? 0;
        if (id.startsWith('project:')) {
          final projectId = id.substring(8);
          db.execute('DELETE FROM projects WHERE id = ?', [projectId]);
        } else if (id.startsWith('tag:')) {
          final tagId = id.substring(4);
          db.execute('DELETE FROM task_tags WHERE tag_id = ?', [tagId]);
          db.execute('DELETE FROM tags WHERE id = ?', [tagId]);
        } else {
          final existing =
              db.select('SELECT updated_at FROM tasks WHERE id = ?', [id]);
          if (existing.isNotEmpty &&
              (existing.first['updated_at'] as int) <= at) {
            db.execute('DELETE FROM task_tags WHERE task_id = ?', [id]);
            db.execute('DELETE FROM reminders WHERE task_id = ?', [id]);
            db.execute('DELETE FROM tasks WHERE id = ?', [id]);
            changed = true;
          }
        }
        final logged = db.select(
            "SELECT 1 FROM change_logs WHERE task_id = ? AND op = 'delete' "
            'AND at = ? LIMIT 1',
            [id, at]);
        if (logged.isEmpty) {
          db.execute(
              'INSERT INTO change_logs (task_id, op, payload, at) '
              "VALUES (?, 'delete', NULL, ?)",
              [id, at]);
          changed = true;
        }
      }
      db.execute('COMMIT');
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    } finally {
      db.close();
    }
    return changed;
  }

  /// Пользователь оставил свою ветку: конфликтная внешняя версия уже
  /// сохранена в копии, поэтому теперь разрешено заменить её новым поколением.
  Future<void> resolveConflictKeepCurrent({File? rejectedFile}) async {
    final shared = await dbFile();
    if (!shared.existsSync()) return;
    final rejected = await DbVersioning.file(rejectedFile ?? shared);
    _conflictFingerprint = 0;
    _lastFingerprint = await _fingerprint(shared);
    await exportShared(
        forceNewRevision: true, resolutionBaseHash: rejected.actualHash);
  }

  // ---------------------------------------------------------------- backups

  /// Ротация при старте: backup-4 → 5, ..., текущий файл → backup-1.
  Future<void> rotateBackups() async {
    final f = await dbFile();
    if (!f.existsSync() || await f.length() == 0) return;
    final dir = f.parent.path;
    for (var i = backupCount; i > 1; i--) {
      final src = File(_backupPath(dir, i - 1));
      if (src.existsSync()) {
        await src.rename(_backupPath(dir, i));
      }
    }
    await f.copy(_backupPath(dir, 1));
  }

  // ------------------------------------------------------- рабочая копия

  /// Стартовое рукопожатие (FR-10.1), вызывается из main() до открытия БД.
  /// Направление переноса определяется ревизией, контентным хешем и общим
  /// предком. Равные номера у разного содержимого сохраняются как конфликт.
  Future<void> startupHandshake() async {
    if (!_separate) return;
    final shared = await dbFile();
    final work = await workingFile();
    if (shared.existsSync() && await shared.length() > 0) {
      if (!await _integrityOk(shared)) {
        final backup = await _newestValidBackup(shared.parent.path);
        if (backup == null) {
          debugPrint('[sync] общий файл повреждён и валидных бэкапов нет — '
              'работаем с локальной копией');
          return;
        }
        await backup.copy(shared.path);
      }
      if (work.existsSync() && await work.length() > 0) {
        final sharedFp = await _fingerprint(shared);
        if (await _fingerprint(work) != sharedFp) {
          final live = await DbVersioning.file(work);
          final incoming = await DbVersioning.file(shared);
          switch (DbVersioning.decide(live, incoming)) {
            case DbVersionDecision.same:
              break;
            case DbVersionDecision.import:
              await shared.copy(work.path);
            case DbVersionDecision.outdated:
              await work.copy(shared.path);
            case DbVersionDecision.conflict:
              await _preserveConflict(shared);
              return;
          }
          for (final suffix in ['-wal', '-shm']) {
            final tail = File('${work.path}$suffix');
            if (tail.existsSync()) await tail.delete();
          }
        }
      } else {
        await shared.copy(work.path);
      }
      _lastFingerprint = await _fingerprint(shared);
    } else if (work.existsSync() && await work.length() > 0) {
      await work.copy(shared.path);
      _lastFingerprint = await _fingerprint(shared);
    }
  }

  /// Экспорт: рабочая копия → общий файл (FR-10.1). Ревизия растёт только
  /// при изменении логического содержимого либо при явном разрешении
  /// конфликта. Checkpoint и повторное копирование новых поколений не создают.
  Future<void> exportShared(
      {bool forceNewRevision = false, String? resolutionBaseHash}) async {
    if (!_separate) return;
    _suspendDepth++;
    _suppressUntil = DateTime.now().add(const Duration(seconds: 3));
    try {
      final db = _ref.read(dbProvider);
      var live = await DbVersioning.live(db);
      final work = await workingFile();
      final shared = await dbFile();

      Future<bool> changedExternally() async {
        if (!shared.existsSync() || await shared.length() == 0) return false;
        return await _fingerprint(shared) != _lastFingerprint;
      }

      if (await changedExternally()) {
        final outcome = await _importSharedLocked();
        if (outcome != ImportOutcome.outdated) return;
        live = await DbVersioning.live(_ref.read(dbProvider));
      }

      final sharedExists = shared.existsSync() && await shared.length() > 0;
      final sharedVersion =
          sharedExists ? await DbVersioning.file(shared) : null;
      final unchangedLegacy = live.contentHash.isEmpty &&
          sharedVersion != null &&
          sharedVersion.actualHash == live.actualHash;
      final needsRevision = forceNewRevision ||
          live.contentHash != live.actualHash ||
          (live.contentHash.isEmpty && !unchangedLegacy);
      final revision = needsRevision ? live.revision + 1 : live.revision;
      final baseHash = resolutionBaseHash ??
          (unchangedLegacy
              ? live.actualHash
              : live.baseHash.isNotEmpty
                  ? live.baseHash
                  : sharedVersion?.actualHash ?? live.actualHash);
      if (needsRevision ||
          live.contentHash.isEmpty ||
          resolutionBaseHash != null) {
        await DbVersioning.writeLive(
          db,
          revision: revision,
          writer: _deviceId,
          contentHash: live.actualHash,
          baseHash: baseHash,
          resolved: forceNewRevision,
          extraAncestors: sharedVersion?.ancestors,
        );
      }
      try {
        await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
      } catch (e) {
        debugPrint('[sync] checkpoint перед экспортом не удался: $e');
      }
      final tmp = File('${shared.path}.tmp');
      await work.copy(tmp.path);
      if (await changedExternally()) {
        final outcome = await _importSharedLocked();
        if (outcome != ImportOutcome.outdated) {
          try {
            await tmp.delete();
          } catch (_) {}
          return;
        }
      }
      // Windows не умеет rename поверх существующего файла.
      if (shared.existsSync()) await shared.delete();
      await tmp.rename(shared.path);
      _lastFingerprint = await _fingerprint(shared);
      _conflictFingerprint = 0;
    } catch (e) {
      debugPrint('[sync] экспорт в общую папку не удался: $e');
    } finally {
      _suspendDepth--;
    }
  }

  /// Импорт: общий файл → рабочая копия (FR-10.1) с проверкой целостности
  /// и пересозданием соединения. [force] применяется только после явного
  /// выбора резервной/конфликтной версии пользователем.
  Future<ImportOutcome> importShared({bool force = false}) async {
    if (!_separate || _reloading) return ImportOutcome.sameFile;
    _reloading = true;
    _suspendDepth++;
    try {
      return await _importSharedLocked(force: force);
    } finally {
      _suspendDepth--;
      _reloading = false;
    }
  }

  Future<ImportOutcome> _importSharedLocked({bool force = false}) async {
    final shared = await dbFile();
    if (!shared.existsSync() || await shared.length() == 0) {
      return ImportOutcome.sameFile;
    }
    if (!await _integrityOk(shared)) {
      final backup = await _newestValidBackup(shared.parent.path);
      if (backup == null) return ImportOutcome.sameFile;
      await backup.copy(shared.path);
    }
    final fp = await _fingerprint(shared);
    if (!force && fp == _conflictFingerprint) return ImportOutcome.conflict;
    if (!force && fp == _lastFingerprint) return ImportOutcome.sameFile;

    final live = await DbVersioning.live(_ref.read(dbProvider));
    final incomingVersion = await DbVersioning.file(shared);
    final decision = force
        ? DbVersionDecision.import
        : DbVersioning.decide(live, incomingVersion);
    if (decision == DbVersionDecision.same) {
      if (incomingVersion.revision >= live.revision) {
        await DbVersioning.writeLive(
          _ref.read(dbProvider),
          revision: incomingVersion.revision,
          writer: incomingVersion.writer,
          contentHash: live.actualHash,
          baseHash: incomingVersion.baseHash.isEmpty
              ? live.actualHash
              : incomingVersion.baseHash,
          resolved: incomingVersion.resolved,
          extraAncestors: incomingVersion.ancestors,
        );
      }
      _lastFingerprint = fp;
      _conflictFingerprint = 0;
      return ImportOutcome.sameFile;
    }
    if (decision == DbVersionDecision.outdated) {
      debugPrint('[sync] общий файл является предком рабочей версии '
          '(rev ${incomingVersion.revision} < ${live.revision}) — не импортирую');
      return ImportOutcome.outdated;
    }
    if (decision == DbVersionDecision.conflict) {
      final copy = await _preserveConflict(shared);
      debugPrint('[sync] обнаружены разные ветки БД — сохранён конфликт: '
          '${copy.path}');
      return ImportOutcome.conflict;
    }

    final work = await workingFile();
    final incoming = File('${work.path}.incoming');
    await shared.copy(incoming.path);
    final merged = force ? false : await _applyLocalTombstones(incoming);
    final incomingDb = sqlite.sqlite3.open(incoming.path);
    try {
      if (merged) {
        final mergedVersion = DbVersioning.open(incomingDb);
        DbVersioning.writeOpen(
          incomingDb,
          revision: (live.revision > incomingVersion.revision
                  ? live.revision
                  : incomingVersion.revision) +
              1,
          writer: _deviceId,
          contentHash: mergedVersion.actualHash,
          baseHash: incomingVersion.actualHash,
          resolved: incomingVersion.resolved,
        );
      } else {
        DbVersioning.writeOpen(
          incomingDb,
          revision: incomingVersion.revision,
          writer: incomingVersion.writer,
          contentHash: incomingVersion.actualHash,
          baseHash: incomingVersion.actualHash,
          resolved: incomingVersion.resolved,
        );
      }
    } finally {
      incomingDb.close();
    }

    final db = _ref.read(dbProvider);
    try {
      await db.close();
    } catch (_) {}
    if (work.existsSync()) await work.delete();
    await incoming.rename(work.path);
    for (final suffix in ['-wal', '-shm']) {
      final tail = File('${work.path}$suffix');
      if (tail.existsSync()) await tail.delete();
    }
    _lastFingerprint = fp;
    _conflictFingerprint = 0;
    lastExternalReload = DateTime.now();
    debugPrint('[sync] Внешнее изменение БД подхвачено: ${shared.path}');
    _ref.invalidate(dbProvider);
    if (merged) markLocalWrite();
    return ImportOutcome.imported;
  }

  /// Слить все несохранённые изменения в общий файл (уход в фон/трей).
  Future<void> flush() async {
    await checkpoint();
    await exportShared();
  }

  /// Ручная копия с меткой времени (не участвует в ротации).
  Future<File> backupNow() async {
    final f = await dbFile();
    await flush(); // общий файл должен содержать свежие данные
    final now = DateTime.now();
    final stamp = '${now.year}${_two(now.month)}${_two(now.day)}-'
        '${_two(now.hour)}${_two(now.minute)}${_two(now.second)}';
    final target = File(p.join(f.parent.path, 'taskflow.manual-$stamp.sqlite'));
    return f.copy(target.path);
  }

  /// Все резервные копии в рабочей папке, новые сверху.
  Future<List<File>> listBackups() async {
    final dir = await dbDir();
    if (!dir.existsSync()) return const [];
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) =>
            p.basename(f.path).startsWith('taskflow.backup-') ||
            p.basename(f.path).startsWith('taskflow.manual-'))
        .toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    return files;
  }

  /// Восстановление из резервной копии (FR-10): подменить общий файл →
  /// импортировать в рабочую копию. Действие необратимо (текущее состояние
  /// перед этим сохраняется в ручную копию).
  Future<void> restoreFromBackup(File backup) async {
    if (!await _integrityOk(backup)) {
      throw StateError('Резервная копия повреждена, восстановление отменено');
    }
    final rejected = await DbVersioning.live(_ref.read(dbProvider));
    if (_separate) {
      _suspendDepth++;
      try {
        final f = await dbFile();
        if (f.existsSync() && await f.length() > 0) {
          await backupNow();
        }
        await backup.copy(f.path);
        _lastFingerprint = 0;
        _conflictFingerprint = 0;
      } finally {
        _suspendDepth--;
      }
      // Явный выбор пользователя становится новым поколением. Отклонённая
      // текущая ветка указывается предком, чтобы остальные устройства
      // приняли результат разрешения конфликта как fast-forward.
      if (await importShared(force: true) == ImportOutcome.imported) {
        await exportShared(
          forceNewRevision: true,
          resolutionBaseHash: rejected.actualHash,
        );
      }
      return;
    }
    _suspendDepth++;
    try {
      final f = await dbFile();
      if (f.existsSync() && await f.length() > 0) {
        await backupNow();
      }
      final db = _ref.read(dbProvider);
      await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
      await db.close();
      await backup.copy(f.path);
      for (final suffix in ['-wal', '-shm']) {
        final tail = File('${f.path}$suffix');
        if (tail.existsSync()) await tail.delete();
      }
      _lastFingerprint = await _fingerprint(f);
      _ref.invalidate(dbProvider);
      lastExternalReload = DateTime.now();
      final restoredDb = _ref.read(dbProvider);
      final restored = await DbVersioning.live(restoredDb);
      await DbVersioning.writeLive(
        restoredDb,
        revision: rejected.revision + 1,
        writer: _deviceId,
        contentHash: restored.actualHash,
        baseHash: rejected.actualHash,
        resolved: true,
      );
    } finally {
      _suspendDepth--;
    }
  }

  /// Есть ли готовая БД в папке [dir] (сценарий синхронизации).
  Future<bool> dirHasDb(String dir) => File(p.join(dir, dbFileName)).exists();

  /// Диагностика рабочей папки и файла БД (Настройки → Данные).
  Future<Map<String, String>> diagnose() async {
    final dir = await dbDir();
    final f = await dbFile();
    final result = <String, String>{
      'Папка': dir.path,
      'Папка существует': dir.existsSync() ? 'да' : 'НЕТ',
    };
    try {
      final probe = File(p.join(dir.path, '.taskflow_write_test'));
      await probe.writeAsString('ok');
      await probe.delete();
      result['Запись в папку'] = 'да';
    } catch (e) {
      result['Запись в папку'] = 'НЕТ — $e';
    }
    result['Файл БД'] =
        f.existsSync() ? '${await f.length()} байт' : 'ОТСУТСТВУЕТ';
    if (_separate) {
      final work = await workingFile();
      result['Рабочая копия'] = work.existsSync()
          ? '${work.path} (${await work.length()} байт)'
          : '${work.path} — ОТСУТСТВУЕТ';
    }
    try {
      await _ref.read(dbProvider).customSelect('SELECT 1').get();
      result['Соединение с БД'] = 'работает';
    } catch (e) {
      result['Соединение с БД'] = 'ОШИБКА — $e';
    }
    return result;
  }

  /// Смена общей папки (FR-10/FR-10.1): checkpoint → закрыть БД →
  /// перенос данных → пересоздать соединение и watcher.
  ///
  /// Если в целевой папке уже есть своя БД, поведение задаёт [ifExists]:
  /// [ExistingFileAction.useExisting] — переключиться на неё (файл пришёл
  /// по синхронизации) или [ExistingFileAction.overwrite] — затереть её
  /// текущими данными. Выбор показывает UI, молчаливых решений нет.
  /// Резервные копии (backup-*/manual-*) переносятся в новую папку,
  /// существующие там не затираются.
  /// Watcher на время операции приостанавливается: checkpoint и копирование
  /// сами производят файловые события.
  Future<void> changeDir(String? newDir,
      {ExistingFileAction ifExists = ExistingFileAction.useExisting}) async {
    _suspendDepth++;
    try {
      final wasSeparate = _separate;
      final currentShared = await dbFile();
      // Файл с актуальными данными: рабочая копия (раздельный режим)
      // или сам общий файл.
      final currentData = wasSeparate ? await workingFile() : currentShared;

      if (newDir == null) {
        // Сброс на папку по умолчанию: рабочая копия становится основным
        // файлом documents/taskflow.sqlite.
        await _checkpointAndClose();
        if (wasSeparate) {
          final def = File(p.join(_ref.read(docsDirProvider).path, dbFileName));
          final work = await workingFile();
          if (work.existsSync()) await work.copy(def.path);
          for (final suffix in ['-wal', '-shm']) {
            final tail = File('${def.path}$suffix');
            if (tail.existsSync()) await tail.delete();
          }
        }
        await _ref.read(sharedPrefsProvider).remove('db_dir');
        _ref.invalidate(dbDirProvider);
        _ref.invalidate(dbProvider);
        final f = await dbFile();
        if (f.existsSync()) _lastFingerprint = await _fingerprint(f);
        debugPrint('[sync] Папка данных изменена: (по умолчанию)');
        // start() — в finally-хвосте метода.
      } else {
        // Проверяем запись в целевую папку ДО закрытия своей БД:
        // на Android (scoped storage) произвольные папки недоступны,
        // иначе получаем мёртвую БД и «приложение не сохраняет задачи».
        final dir = Directory(newDir);
        if (!dir.existsSync()) await dir.create(recursive: true);
        final probe = File(p.join(dir.path, '.taskflow_write_test'));
        try {
          await probe.writeAsString('ok');
          await probe.delete();
        } catch (_) {
          throw StateError(
              'Папка недоступна для записи. На Android действует scoped '
              'storage: откройте «Доступ ко всем файлам» (кнопка в диалоге '
              'выбора папки / Настройки → Данные) либо выберите папку '
              'внутри Android/data/com.taskflow.app или оставьте папку '
              'по умолчанию.');
        }
        // Если переключаемся на существующий файл — проверяем его ДО
        // закрытия своей БД: битый/чужой файл не должен ронять приложение.
        final target = File(p.join(newDir, dbFileName));
        final useExisting =
            target.existsSync() && ifExists == ExistingFileAction.useExisting;
        if (useExisting && !await _integrityOk(target)) {
          throw StateError(
              'Существующий taskflow.sqlite в целевой папке повреждён или '
              'не является базой данных. Выберите «Заменить моими данными».');
        }

        await _checkpointAndClose();

        // Свои данные → новый общий файл (при useExisting он источник правды).
        if (!useExisting && currentData.existsSync()) {
          await currentData.copy(target.path);
          for (final suffix in ['-wal', '-shm']) {
            final stale = File('${target.path}$suffix');
            if (stale.existsSync()) await stale.delete();
          }
        }
        await _migrateBackups(currentShared.parent.path, dir.path);
        await _ref.read(sharedPrefsProvider).setString('db_dir', newDir);
        _ref.invalidate(dbDirProvider);

        // Рабочая копия: при useExisting подменяем содержимым общего файла;
        // при переходе null→custom переносим туда текущие данные.
        final work = await workingFile();
        if (useExisting) {
          await target.copy(work.path);
        } else if (!wasSeparate) {
          await currentData.copy(work.path);
        }
        for (final suffix in ['-wal', '-shm']) {
          final tail = File('${work.path}$suffix');
          if (tail.existsSync()) await tail.delete();
        }
        _ref.invalidate(dbProvider);

        // После успешного переноса чистим старую общую папку (только когда
        // она была отдельной папкой и данные скопированы; при useExisting
        // старый файл — единственная копия его данных, его не трогаем;
        // файл по умолчанию в documents не удаляем никогда).
        if (!useExisting && wasSeparate && currentShared.path != target.path) {
          for (final stale in [
            currentShared,
            File('${currentShared.path}-wal'),
            File('${currentShared.path}-shm'),
          ]) {
            if (stale.existsSync()) {
              try {
                await stale.delete();
              } catch (_) {}
            }
          }
        }
        _lastFingerprint =
            await _fingerprint(target.existsSync() ? target : work);
        debugPrint('[sync] Папка данных изменена: $newDir');
      }
    } finally {
      _suspendDepth--;
    }
    await start();
  }

  Future<void> _checkpointAndClose() async {
    final db = _ref.read(dbProvider);
    try {
      await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (e) {
      debugPrint('[sync] checkpoint перед сменой папки не удался: $e');
    }
    try {
      await db.close();
    } catch (e) {
      debugPrint('[sync] close при смене папки: $e');
    }
  }

  /// Перенос резервных копий в новую папку (без затирания существующих).
  /// Успешно скопированные файлы из исходной папки удаляются (move).
  Future<void> _migrateBackups(String fromDir, String toDir) async {
    if (fromDir == toDir) return;
    final from = Directory(fromDir);
    if (!from.existsSync()) return;
    for (final f in from.listSync().whereType<File>()) {
      final name = p.basename(f.path);
      if (!name.startsWith('taskflow.backup-') &&
          !name.startsWith('taskflow.manual-')) {
        continue;
      }
      final target = File(p.join(toDir, name));
      try {
        if (!target.existsSync()) {
          await f.copy(target.path);
        }
        await f.delete();
      } catch (_) {
        // Копия не критична — пропускаем.
      }
    }
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  // ---------------------------------------------------------------- watcher

  /// Запуск/перезапуск watcher'а (вызывать заново при смене папки данных).
  Future<void> start() async {
    await _sub?.cancel();
    final f = await dbFile();
    if (f.existsSync()) _lastFingerprint = await _fingerprint(f);
    _sub = f.parent.watch(recursive: false).listen((event) {
      // Синхронизаторы (и File.copy на Windows) заменяют файл через
      // временный + rename: у move-события path — временный файл,
      // а целевое имя только в destination. Учитываем оба.
      final dest = event is FileSystemMoveEvent ? event.destination : null;
      final name = p.basename(event.path);
      final destName = dest != null ? p.basename(dest) : null;
      // Конфликтная копия синхронизатора — отдельный сценарий (FR-10.2):
      // её не импортируем молча, а предлагаем пользователю выбор.
      if (name.startsWith(conflictPrefix) ||
          (destName != null && destName.startsWith(conflictPrefix))) {
        _conflictTimer?.cancel();
        _conflictTimer = Timer(const Duration(seconds: 2), _scanConflictFiles);
        return;
      }
      if (name != dbFileName && (destName == null || destName != dbFileName)) {
        return;
      }
      _changeTimer?.cancel();
      _changeTimer = Timer(const Duration(seconds: 2), _handleExternalChange);
    });
    // Конфликт мог появиться, пока приложение было закрыто.
    _conflictTimer = Timer(const Duration(seconds: 2), _scanConflictFiles);
  }

  /// Публичная обёртка сканирования: UI вызывает после первого кадра,
  /// когда контекст навигатора уже существует (стартовый скан из
  /// [start] мог пройти до появления окна).
  Future<void> scanConflictFiles() => _scanConflictFiles();

  /// Поиск конфликтных копий в общей папке (FR-10.2). Политика:
  /// - уже обработанные копии (см. [markConflictHandled]) — мусор,
  ///   удаляем молча;
  /// - из нескольких необработанных значима только НОВЕЙШАЯ (остальные —
  ///   устаревшие состояния той же гонки), старшие удаляем;
  /// - битая/пустая копия или копия, которая не добавляет ничего нового
  ///   ([ConflictDiff.addsNothing]) — удаляем без диалога: иначе на
  ///   каждом устройстве при каждом запуске всплывало бы окно;
  /// - по оставшейся одной вызывается [onConflictFile] с diff'ом.
  Future<void> _scanConflictFiles() async {
    final cb = onConflictFile;
    if (_suspendDepth > 0) return;
    final dir = await dbDir();
    if (!dir.existsSync()) return;
    final handled =
        _ref.read(sharedPrefsProvider).getStringList('handled_conflicts') ??
            const <String>[];
    final pending = <File>[];
    for (final f in dir.listSync().whereType<File>()) {
      final name = p.basename(f.path);
      if (!name.startsWith(conflictPrefix) || !name.endsWith('.sqlite')) {
        continue;
      }
      if (handled.contains(name)) {
        await _deleteQuietly(f); // судьба решена раньше — чистим
      } else {
        pending.add(f);
      }
    }
    if (cb == null || pending.isEmpty) return;
    pending
        .sort((a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()));
    // Из серии конфликтов значим только новейший.
    for (final f in pending.sublist(0, pending.length - 1)) {
      await markConflictHandled(f);
      await _deleteQuietly(f);
    }
    final newest = pending.last;
    if (await newest.length() == 0 || !await _integrityOk(newest)) {
      await markConflictHandled(newest);
      await _deleteQuietly(newest);
      return;
    }
    final diff = await diffConflictFile(newest);
    if (diff.addsNothing) {
      debugPrint('[sync] конфликтная копия ничего не добавляет — '
          'удаляю без диалога: ${p.basename(newest.path)}');
      await markConflictHandled(newest);
      await _deleteQuietly(newest);
      return;
    }
    try {
      await cb(newest, diff);
    } catch (e) {
      debugPrint('[sync] обработчик конфликтного файла упал: $e');
    }
  }

  /// Удалить все конфликтные копии в общей папке (вызывается после того,
  /// как пользователь разрешил конфликт — любой кнопкой): старые копии
  /// после разрешения бесполезны и не должны копиться.
  Future<void> purgeConflictFiles() async {
    final dir = await dbDir();
    if (!dir.existsSync()) return;
    for (final f in dir.listSync().whereType<File>()) {
      final name = p.basename(f.path);
      if (name.startsWith(conflictPrefix) && name.endsWith('.sqlite')) {
        await markConflictHandled(f);
        await _deleteQuietly(f);
      }
    }
  }

  Future<void> _deleteQuietly(File f) async {
    try {
      await f.delete();
    } catch (e) {
      debugPrint('[sync] не удалось удалить ${p.basename(f.path)}: $e');
    }
  }

  /// Человекочитаемое сравнение конфликтной копии с живой базой
  /// (FR-10.2): задачи сравниваются по id, полям title/status/notes.
  Future<ConflictDiff> diffConflictFile(File f) async {
    Map<String, List<Object?>> other;
    final tmp = File(p.join(Directory.systemTemp.path,
        'taskflow_diff_${DateTime.now().microsecondsSinceEpoch}.sqlite'));
    try {
      await f.copy(tmp.path);
      final db = sqlite.sqlite3.open(tmp.path);
      try {
        other = {
          for (final r
              in db.select('SELECT id, title, status, notes FROM tasks'))
            '${r['id']}': [r['title'], r['status'], r['notes']],
        };
      } finally {
        db.close();
      }
    } finally {
      for (final suffix in ['', '-wal', '-shm']) {
        final tail = File('${tmp.path}$suffix');
        if (tail.existsSync()) tail.deleteSync();
      }
    }
    final rows = await _ref
        .read(dbProvider)
        .customSelect('SELECT id, title, status, notes FROM tasks')
        .get();
    final mine = {
      for (final r in rows)
        '${r.data['id']}': [r.data['title'], r.data['status'], r.data['notes']],
    };
    String statusRu(Object? s) => switch ('$s') {
          'done' => 'выполнена',
          'archived' => 'в архиве',
          _ => 'активна',
        };
    final onlyInConflict = <String>[];
    final changed = <String>[];
    for (final e in other.entries) {
      final mineRow = mine[e.key];
      if (mineRow == null) {
        onlyInConflict.add('${e.value[0]} (${statusRu(e.value[1])})');
      } else if ('${mineRow[0]}' != '${e.value[0]}' ||
          '${mineRow[1]}' != '${e.value[1]}' ||
          '${mineRow[2]}' != '${e.value[2]}') {
        final parts = <String>[];
        if ('${mineRow[0]}' != '${e.value[0]}') {
          parts.add('название: «${mineRow[0]}» → «${e.value[0]}»');
        }
        if ('${mineRow[1]}' != '${e.value[1]}') {
          parts
              .add('статус: ${statusRu(mineRow[1])} → ${statusRu(e.value[1])}');
        }
        if ('${mineRow[2]}' != '${e.value[2]}') parts.add('текст заметок');
        changed.add('«${e.value[0]}»: ${parts.join(', ')}');
      }
    }
    final onlyInCurrent = <String>[
      for (final e in mine.entries)
        if (!other.containsKey(e.key))
          '${e.value[0]} (${statusRu(e.value[1])})',
    ];
    return ConflictDiff(
      onlyInConflict: onlyInConflict,
      onlyInCurrent: onlyInCurrent,
      changed: changed,
    );
  }

  /// Отметить конфликтную копию как обработанную (выбор пользователя
  /// неважен — повторно не спрашиваем). Сам файл не удаляем: это копия
  /// чужих данных, решение о её судьбе за пользователем/синхронизатором.
  Future<void> markConflictHandled(File f) async {
    final prefs = _ref.read(sharedPrefsProvider);
    final handled =
        prefs.getStringList('handled_conflicts') ?? const <String>[];
    final name = p.basename(f.path);
    if (handled.contains(name)) return;
    // Храним ограниченный хвост — список не должен расти бесконечно.
    final updated = [...handled, name];
    await prefs.setStringList('handled_conflicts',
        updated.length > 50 ? updated.sublist(updated.length - 50) : updated);
  }

  /// Вызывается репозиторием после каждой локальной записи.
  void markLocalWrite() {
    _suppressUntil = DateTime.now().add(const Duration(seconds: 3));
    _settleTimer?.cancel();
    // Когда записи стихли: в раздельном режиме выгружаем рабочую копию
    // в общий файл (checkpoint + копия, FR-10.1); в обычном — просто
    // обновляем отпечаток.
    _settleTimer = Timer(const Duration(seconds: 3),
        _separate ? exportShared : _refreshFingerprint);
  }

  Future<void> _refreshFingerprint() async {
    final f = await dbFile();
    if (f.existsSync() && await f.length() > 0) {
      _lastFingerprint = await _fingerprint(f);
    }
  }

  Future<void> _handleExternalChange() async {
    if (_reloading || _suspendDepth > 0) return;
    if (DateTime.now().isBefore(_suppressUntil)) {
      // Событие в окне подавления: скорее всего это эхо собственной
      // записи/экспорта. Но внешняя замена тоже могла прийти в это окно
      // (Syncthing отвечает быстро) — не теряем её, а перепроверяем
      // файл по окончании окна: совпадение отпечатков стоит копейки.
      final wait = _suppressUntil.difference(DateTime.now()) +
          const Duration(milliseconds: 300);
      _changeTimer = Timer(wait, _handleExternalChange);
      return;
    }
    if (_separate) {
      // Раздельный режим: общий файл → рабочая копия, пересоздание БД.
      await importShared();
      return;
    }
    _reloading = true;
    try {
      final f = await dbFile();
      // Файл мог быть удалён в середине замены — ждём следующего события.
      if (!f.existsSync() || await f.length() == 0) return;
      var fp = await _fingerprint(f);
      if (fp == _lastFingerprint) return;

      if (!await _integrityOk(f)) {
        // Полу-записанный файл — откат на последний валидный бэкап.
        final backup = await _newestValidBackup(f.parent.path);
        if (backup == null) return;
        await backup.copy(f.path);
        fp = await _fingerprint(f);
      }
      _lastFingerprint = fp;
      lastExternalReload = DateTime.now();
      debugPrint('[sync] Внешнее изменение БД подхвачено: ${f.path}');
      // Закрывает старое соединение (onDispose) и пересоздаёт БД;
      // все зависимые провайдеры перестраиваются сами.
      _ref.invalidate(dbProvider);
    } finally {
      _reloading = false;
    }
  }

  Future<File?> _newestValidBackup(String dir) async {
    for (var i = 1; i <= backupCount; i++) {
      final b = File(_backupPath(dir, i));
      if (b.existsSync() && await _integrityOk(b)) return b;
    }
    return null;
  }

  /// Проверка целостности на временной копии (исходный файл не блокируем).
  Future<bool> _integrityOk(File f) async {
    final tmp = File(p.join(Directory.systemTemp.path,
        'taskflow_check_${DateTime.now().microsecondsSinceEpoch}.sqlite'));
    try {
      await f.copy(tmp.path);
      final db = sqlite.sqlite3.open(tmp.path);
      try {
        final rows = db.select('PRAGMA integrity_check');
        return rows.isNotEmpty && rows.first.values.first == 'ok';
      } finally {
        db.close();
      }
    } catch (_) {
      return false;
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  }

  // ---------------------------------------------------------------- WAL

  /// Слить WAL в основной файл (единый файл для синхронизации).
  /// Checkpoint меняет основной файл — это СВОЯ операция, watcher
  /// не должен реагировать на неё как на внешнюю замену.
  Future<void> checkpoint() async {
    markLocalWrite();
    try {
      await _ref
          .read(dbProvider)
          .customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {
      // Соединение могло быть в пересоздании — checkpoint некритичен.
    }
  }

  void dispose() {
    _changeTimer?.cancel();
    _settleTimer?.cancel();
    _conflictTimer?.cancel();
    _sub?.cancel();
  }
}
