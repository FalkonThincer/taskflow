import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../tasks_repository.dart';
import 'atomic_file_replace.dart';
import 'db_version.dart';

final dbSyncServiceProvider = Provider<DbSyncService>((ref) {
  final svc = DbSyncService(ref);
  // Подавление: свои записи не должны выглядеть для watcher'а как
  // внешняя замена файла.
  final bus = ref.watch(localWriteBusProvider);
  bus.listener = svc.markLocalWrite;
  ref.onDispose(() {
    if (bus.listener == svc.markLocalWrite) bus.listener = null;
    svc.dispose();
  });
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
/// - ротация пяти приватных резервных копий при старте;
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
    this.otherChanges = const [],
  });

  /// Задачи, которые появятся, если взять конфликтную версию.
  final List<String> onlyInConflict;

  /// Задачи, которые пропадут (есть только в текущей версии).
  final List<String> onlyInCurrent;

  /// Задачи, существующие в обеих версиях, но с разными полями.
  final List<String> changed;

  /// Проекты, теги, связи, напоминания, настройки и журнал.
  final List<String> otherChanges;

  /// Полностью эквивалентную по diff копию можно удалить без диалога.
  /// Если исчезают даже задачи, отсутствующие в конфликте, это уже выбор
  /// версии, а не «ничего нового» — пользователь должен его увидеть.
  bool get addsNothing =>
      onlyInConflict.isEmpty &&
      onlyInCurrent.isEmpty &&
      changed.isEmpty &&
      otherChanges.isEmpty;
}

/// - восстановление из резервной копии.
class DbSyncService {
  DbSyncService(this._ref);

  static const dbFileName = 'taskflow.sqlite';
  static const backupCount = 5;
  static const _operationZoneKey = #taskflowSyncOperation;

  Future<void> _operationTail = Future<void>.value();

  /// Все операции переноса файлов идут последовательно. Вложенные вызовы
  /// (например, backup → flush → export) наследуют zone и не встают в
  /// собственную очередь повторно.
  Future<T> _exclusive<T>(Future<T> Function() action) {
    if (Zone.current[_operationZoneKey] == this) return action();
    final result = Completer<T>();
    _operationTail = _operationTail.then(
      (_) => runZoned(
        () async {
          try {
            result.complete(await action());
          } catch (error, stackTrace) {
            result.completeError(error, stackTrace);
          }
        },
        zoneValues: {_operationZoneKey: this},
      ),
    );
    return result.future;
  }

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
  bool _disposed = false;

  /// Полная приостановка watcher'а на время changeDir/restore — в этих
  /// операциях мы сами производим события файла (checkpoint, копирование),
  /// и watcher не должен реагировать на них как на внешнюю замену.
  int _suspendDepth = 0;

  /// Момент последнего подхвата внешней версии файла (для UI настроек).
  DateTime? lastExternalReload;

  /// Последняя ошибка фонового экспорта; успешная запись её очищает.
  Object? lastSyncError;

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

  /// Backup и найденные приложением конфликты не попадают в Syncthing.
  Future<Directory> backupDirectory() async {
    final dir =
        Directory(p.join(_ref.read(docsDirProvider).path, 'taskflow_backups'));
    if (!dir.existsSync()) await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> _conflictDirectory() async {
    final dir = Directory(
        p.join(_ref.read(docsDirProvider).path, 'taskflow_conflicts'));
    if (!dir.existsSync()) await dir.create(recursive: true);
    return dir;
  }

  String _backupPath(String dir, int n) =>
      p.join(dir, 'taskflow.backup-$n.sqlite');

  /// Содержимый отпечаток вместо mtime (Syncthing сохраняет исходную дату).
  /// Усечённый SHA-256 сравнивается внутри процесса; 64 бит достаточно для
  /// обнаружения замены, а криптографическое направление хранится в версии БД.
  Future<int> _fingerprint(File f) async {
    final bytes = await f.readAsBytes();
    final digest = sha256.convert(bytes).bytes;
    var hash = bytes.length;
    for (final b in digest.take(8)) {
      hash = ((hash << 8) ^ b) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash;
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
    final conflictDir = await _conflictDirectory();
    final target = File(p.join(conflictDir.path,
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
  Future<void> resolveConflictKeepCurrent({File? rejectedFile}) =>
      _exclusive(() async {
        final shared = await dbFile();
        if (!shared.existsSync()) return;
        final rejected = await DbVersioning.file(rejectedFile ?? shared);
        _conflictFingerprint = 0;
        _lastFingerprint = await _fingerprint(shared);
        await exportShared(
            forceNewRevision: true, resolutionBaseHash: rejected.actualHash);
      });

  // ---------------------------------------------------------------- backups

  /// Ротация при старте: backup-4 → 5, ..., актуальные данные → backup-1.
  /// Файлы остаются в приватном каталоге и не создают конфликты Syncthing.
  Future<void> rotateBackups() => _exclusive(() async {
        final shared = await dbFile();
        final work = _separate ? await workingFile() : shared;
        final source = work.existsSync() ? work : shared;
        if (!source.existsSync() || await source.length() == 0) return;
        final dir = (await backupDirectory()).path;
        for (var i = backupCount; i > 1; i--) {
          final src = File(_backupPath(dir, i - 1));
          if (src.existsSync()) {
            await replaceFileAtomically(src, File(_backupPath(dir, i)));
          }
        }
        await copyFileAtomically(source, File(_backupPath(dir, 1)));
      });

  // ------------------------------------------------------- рабочая копия

  /// Стартовое рукопожатие (FR-10.1), вызывается из main() до открытия БД.
  /// Направление переноса определяется ревизией, контентным хешем и общим
  /// предком. Равные номера у разного содержимого сохраняются как конфликт.
  Future<void> startupHandshake() => _exclusive(() async {
        if (!_separate) return;
        final shared = await dbFile();
        final work = await workingFile();
        if (shared.existsSync() && await shared.length() > 0) {
          if (!await _integrityOk(shared)) {
            final backup =
                await _newestValidBackup((await backupDirectory()).path);
            if (backup == null) {
              debugPrint('[sync] общий файл повреждён и валидных бэкапов нет — '
                  'работаем с локальной копией');
              return;
            }
            await copyFileAtomically(backup, shared);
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
                  await copyFileAtomically(shared, work);
                case DbVersionDecision.outdated:
                  await copyFileAtomically(work, shared);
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
            await copyFileAtomically(shared, work);
          }
          _lastFingerprint = await _fingerprint(shared);
        } else if (work.existsSync() && await work.length() > 0) {
          await copyFileAtomically(work, shared);
          _lastFingerprint = await _fingerprint(shared);
        }
      });

  /// Экспорт: рабочая копия → общий файл (FR-10.1). Ревизия растёт только
  /// при изменении логического содержимого либо при явном разрешении
  /// конфликта. Checkpoint и повторное копирование новых поколений не создают.
  Future<void> exportShared(
          {bool forceNewRevision = false, String? resolutionBaseHash}) =>
      _exclusive(() async {
        if (!_separate) return;
        _suspendDepth++;
        _suppressUntil = DateTime.now().add(const Duration(seconds: 3));
        try {
          final db = _ref.read(dbProvider);
          var live = await DbVersioning.live(db);
          final work = await workingFile();
          final shared = await dbFile();

          Future<bool> changedExternally() async {
            if (!shared.existsSync() || await shared.length() == 0) {
              return false;
            }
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
          if (!forceNewRevision &&
              resolutionBaseHash == null &&
              live.contentHash.isNotEmpty &&
              sharedVersion != null &&
              sharedVersion.actualHash == live.actualHash &&
              sharedVersion.contentHash == live.contentHash &&
              sharedVersion.revision == live.revision) {
            // Полностью совпавшее поколение не перезаписываем: лишний mtime
            // создаёт работу и конфликты для Syncthing без новых данных.
            _lastFingerprint = await _fingerprint(shared);
            lastSyncError = null;
            return;
          }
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
          await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
          final tmp = uniqueSiblingTemp(shared);
          try {
            await work.copy(tmp.path);
            if (await changedExternally()) {
              final outcome = await _importSharedLocked();
              if (outcome != ImportOutcome.outdated) return;
            }
            await replaceFileAtomically(tmp, shared);
          } finally {
            if (tmp.existsSync()) {
              try {
                await tmp.delete();
              } catch (_) {}
            }
          }
          _lastFingerprint = await _fingerprint(shared);
          _conflictFingerprint = 0;
          lastSyncError = null;
        } catch (error) {
          lastSyncError = error;
          debugPrint('[sync] экспорт в общую папку не удался: $error');
          rethrow;
        } finally {
          _suspendDepth--;
        }
      });

  /// Импорт: общий файл → рабочая копия (FR-10.1) с проверкой целостности
  /// и пересозданием соединения. [force] применяется только после явного
  /// выбора резервной/конфликтной версии пользователем.
  Future<ImportOutcome> importShared({bool force = false}) =>
      _exclusive(() async {
        if (!_separate || _reloading) return ImportOutcome.sameFile;
        _reloading = true;
        _suspendDepth++;
        try {
          return await _importSharedLocked(force: force);
        } finally {
          _suspendDepth--;
          _reloading = false;
        }
      });

  Future<ImportOutcome> _importSharedLocked({bool force = false}) async {
    final shared = await dbFile();
    if (!shared.existsSync() || await shared.length() == 0) {
      return ImportOutcome.sameFile;
    }
    if (!await _integrityOk(shared)) {
      final backup = await _newestValidBackup((await backupDirectory()).path);
      if (backup == null) return ImportOutcome.sameFile;
      await copyFileAtomically(backup, shared);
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
    await replaceFileAtomically(incoming, work);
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
  Future<void> flush() => _exclusive(() async {
        await checkpoint();
        await exportShared();
      });

  /// Ручная копия актуальной рабочей БД в приватном каталоге.
  /// Сбой flush пробрасывается: устаревший shared-файл не выдаётся за backup.
  Future<File> backupNow() => _exclusive(() async {
        await flush();
        final shared = await dbFile();
        final source = _separate ? await workingFile() : shared;
        final now = DateTime.now();
        final stamp = '${now.year}${_two(now.month)}${_two(now.day)}-'
            '${_two(now.hour)}${_two(now.minute)}${_two(now.second)}-'
            '${now.microsecondsSinceEpoch}';
        final target = File(p.join(
            (await backupDirectory()).path, 'taskflow.manual-$stamp.sqlite'));
        await copyFileAtomically(source, target);
        return target;
      });

  /// Приватные копии и legacy-копии из общей папки, новые сверху.
  /// Conflict-файлы backup'ов в список восстановления не попадают.
  Future<List<File>> listBackups() => _exclusive(() async {
        final directories = <Directory>{
          await backupDirectory(),
          (await dbFile()).parent,
        };
        final pattern = RegExp(
            r'^taskflow\.(backup-[0-9]+|manual-[0-9]{8}-[0-9]{6}[^/]*)\.sqlite$');
        final files = <String, File>{};
        for (final dir in directories) {
          if (!dir.existsSync()) continue;
          for (final file in dir.listSync().whereType<File>()) {
            if (pattern.hasMatch(p.basename(file.path))) {
              files[file.path] = file;
            }
          }
        }
        return files.values.toList()
          ..sort(
              (a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
      });

  /// Восстановление из резервной копии (FR-10): подменить общий файл →
  /// импортировать в рабочую копию. Перед этим создаётся страховочная копия.
  Future<void> restoreFromBackup(File backup) => _exclusive(() async {
        if (!await _integrityOk(backup)) {
          throw StateError(
              'Резервная копия повреждена, восстановление отменено');
        }
        final current = await dbFile();
        if (current.existsSync() && await current.length() > 0) {
          await backupNow();
        }
        final rejected = await DbVersioning.live(_ref.read(dbProvider));
        if (_separate) {
          _suspendDepth++;
          try {
            await copyFileAtomically(backup, current);
            _lastFingerprint = 0;
            _conflictFingerprint = 0;
          } finally {
            _suspendDepth--;
          }
          // Явный выбор пользователя становится новым поколением.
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
          final db = _ref.read(dbProvider);
          await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
          await db.close();
          await copyFileAtomically(backup, current);
          for (final suffix in ['-wal', '-shm']) {
            final tail = File('${current.path}$suffix');
            if (tail.existsSync()) await tail.delete();
          }
          _lastFingerprint = await _fingerprint(current);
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
      });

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
  /// Новые резервные копии остаются в приватном каталоге приложения;
  /// legacy-копии в общей папке не переносятся и не затираются.
  /// Watcher на время операции приостанавливается: checkpoint и копирование
  /// сами производят файловые события.
  Future<void> changeDir(String? newDir,
          {ExistingFileAction ifExists = ExistingFileAction.useExisting}) =>
      _exclusive(() async {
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
              final def =
                  File(p.join(_ref.read(docsDirProvider).path, dbFileName));
              final work = await workingFile();
              if (work.existsSync()) await copyFileAtomically(work, def);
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
            final useExisting = target.existsSync() &&
                ifExists == ExistingFileAction.useExisting;
            if (useExisting && !await _integrityOk(target)) {
              throw StateError(
                  'Существующий taskflow.sqlite в целевой папке повреждён или '
                  'не является базой данных. Выберите «Заменить моими данными».');
            }

            await _checkpointAndClose();

            // Свои данные → новый общий файл (при useExisting он источник правды).
            if (!useExisting && currentData.existsSync()) {
              await copyFileAtomically(currentData, target);
              for (final suffix in ['-wal', '-shm']) {
                final stale = File('${target.path}$suffix');
                if (stale.existsSync()) await stale.delete();
              }
            }
            await _ref.read(sharedPrefsProvider).setString('db_dir', newDir);
            _ref.invalidate(dbDirProvider);

            // Рабочая копия: при useExisting подменяем содержимым общего файла;
            // при переходе null→custom переносим туда текущие данные.
            final work = await workingFile();
            if (useExisting) {
              await copyFileAtomically(target, work);
            } else if (!wasSeparate) {
              await copyFileAtomically(currentData, work);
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
            if (!useExisting &&
                wasSeparate &&
                currentShared.path != target.path) {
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
      });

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

  static String _two(int v) => v.toString().padLeft(2, '0');

  // ---------------------------------------------------------------- watcher

  /// Запуск/перезапуск watcher'а (вызывать заново при смене папки данных).
  Future<void> start() => _exclusive(() async {
        await _sub?.cancel();
        final f = await dbFile();
        if (_separate) await _ensureSyncthingIgnore(f.parent);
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
            _conflictTimer =
                Timer(const Duration(seconds: 2), scanConflictFiles);
            return;
          }
          if (name != dbFileName &&
              (destName == null || destName != dbFileName)) {
            return;
          }
          _changeTimer?.cancel();
          _changeTimer =
              Timer(const Duration(seconds: 2), _handleExternalChangeSafely);
        });
        // Конфликт мог появиться, пока приложение было закрыто.
        _conflictTimer = Timer(const Duration(seconds: 2), scanConflictFiles);
      });

  /// Дополняет только управляемый блок .stignore; чужие правила сохраняются.
  Future<void> _ensureSyncthingIgnore(Directory dir) async {
    const begin = '// TASKFLOW BEGIN';
    const end = '// TASKFLOW END';
    const block = '''
$begin
taskflow.backup-*
taskflow.manual-*
*.sqlite-wal
*.sqlite-shm
taskflow.sqlite.*.tmp
$end''';
    final file = File(p.join(dir.path, '.stignore'));
    var content = file.existsSync() ? await file.readAsString() : '';
    final managed = RegExp(
      '// TASKFLOW BEGIN[\\s\\S]*?// TASKFLOW END',
    );
    if (managed.hasMatch(content)) {
      content = content.replaceFirst(managed, block);
    } else {
      if (content.isNotEmpty && !content.endsWith('\n')) content += '\n';
      content += '$block\n';
    }
    final temp = uniqueSiblingTemp(file);
    try {
      await temp.writeAsString(content);
      await replaceFileAtomically(temp, file);
    } finally {
      if (temp.existsSync()) await temp.delete();
    }
  }

  /// Публичная обёртка сканирования: UI вызывает после первого кадра,
  /// когда контекст навигатора уже существует (стартовый скан из
  /// [start] мог пройти до появления окна).
  Future<void> scanConflictFiles() => _exclusive(_scanConflictFiles);

  /// Поиск конфликтных копий в общей папке (FR-10.2). Политика:
  /// - явно обработанные и логически идентичные копии удаляются молча;
  /// - все разные ветки сохраняются и показываются по очереди, независимо
  ///   от mtime: удаление непросмотренной ветки может потерять данные;
  /// - битая/пустая копия остаётся на месте для ручной диагностики;
  /// - для первой разной ветки вызывается [onConflictFile] с полным diff'ом.
  Future<void> _scanConflictFiles() async {
    final cb = onConflictFile;
    if (_suspendDepth > 0) return;
    final dirs = <Directory>{await dbDir(), await _conflictDirectory()};
    final handled =
        _ref.read(sharedPrefsProvider).getStringList('handled_conflicts') ??
            const <String>[];
    final pending = <File>[];
    for (final dir in dirs) {
      if (!dir.existsSync()) continue;
      for (final file in dir.listSync().whereType<File>()) {
        final name = p.basename(file.path);
        if (!name.startsWith(conflictPrefix) || !name.endsWith('.sqlite')) {
          continue;
        }
        if (handled.contains(name)) {
          await _deleteQuietly(file);
        } else {
          pending.add(file);
        }
      }
    }
    if (pending.isEmpty) return;
    pending.sort((a, b) => a.path.compareTo(b.path));

    // Полный логический hash, а не mtime и не три поля задачи, решает,
    // действительно ли копия идентична. Разные ветки показываем по очереди
    // и никогда не удаляем одну ради «новейшей».
    final liveHash =
        (await DbVersioning.live(_ref.read(dbProvider))).actualHash;
    for (final file in pending) {
      if (await file.length() == 0 || !await _integrityOk(file)) continue;
      final incomingHash = (await DbVersioning.file(file)).actualHash;
      if (incomingHash == liveHash) {
        await markConflictHandled(file);
        await _deleteQuietly(file);
        continue;
      }
      if (cb == null) return;
      final diff = await diffConflictFile(file);
      try {
        await cb(file, diff);
      } catch (e) {
        debugPrint('[sync] обработчик конфликтного файла упал: $e');
      }
      return;
    }
  }

  /// Удалить только явно обработанные конфликтные копии. Непросмотренные
  /// ветки остаются на месте и будут предложены пользователю следующими.
  Future<void> purgeConflictFiles() => _exclusive(() async {
        final dirs = <Directory>{await dbDir(), await _conflictDirectory()};
        final handled =
            _ref.read(sharedPrefsProvider).getStringList('handled_conflicts') ??
                const <String>[];
        for (final dir in dirs) {
          if (!dir.existsSync()) continue;
          for (final file in dir.listSync().whereType<File>()) {
            final name = p.basename(file.path);
            if (name.startsWith(conflictPrefix) &&
                name.endsWith('.sqlite') &&
                handled.contains(name)) {
              await _deleteQuietly(file);
            }
          }
        }
      });

  Future<void> _deleteQuietly(File f) async {
    try {
      await f.delete();
    } catch (e) {
      debugPrint('[sync] не удалось удалить ${p.basename(f.path)}: $e');
    }
  }

  /// Полное сравнение пользовательских таблиц (FR-10.2). Даже изменение
  /// только дедлайна, проекта, тега, повторения или настройки даёт diff.
  Future<ConflictDiff> diffConflictFile(File f) async {
    const tables = <String, String>{
      'tasks': 'id',
      'tags': 'id',
      'task_tags': 'task_id, tag_id',
      'projects': 'id',
      'reminders': 'id',
      'change_logs': 'seq',
      'settings': 'key',
    };
    const tableLabels = <String, String>{
      'tags': 'Тег',
      'task_tags': 'Связь задача–тег',
      'projects': 'Проект',
      'reminders': 'Напоминание',
      'change_logs': 'Запись журнала',
      'settings': 'Настройка',
    };
    const fieldLabels = <String, String>{
      'title': 'название',
      'status': 'статус',
      'notes': 'заметки',
      'priority': 'приоритет',
      'effort': 'трудоёмкость',
      'deadline': 'дедлайн',
      'scheduled_at': 'начало события',
      'all_day': 'одна дата без времени',
      'duration_min': 'длительность, мин',
      'parent_id': 'родитель',
      'project_id': 'проект',
      'created_at': 'создано',
      'updated_at': 'обновлено',
      'completed_at': 'завершено',
      'score_offset': 'смещение скоринга',
      'score_offset_until': 'смещение действует до',
      'recurrence_unit': 'единица повторения',
      'recurrence_interval': 'интервал повторения',
      'history_labels': 'исторические метки',
      'archived': 'в архиве',
      'name': 'название',
      'value': 'значение',
      'payload': 'снимок операции',
      'op': 'операция',
      'at': 'время операции',
      'offset_min': 'смещение, мин',
      'kind': 'тип',
    };

    String rowKey(String table, Map<String, Object?> row) =>
        tables[table]!.split(', ').map((key) => '${row[key]}').join('\u0000');

    Future<Map<String, Map<String, Map<String, Object?>>>> readOther() async {
      final result = <String, Map<String, Map<String, Object?>>>{};
      final tmp = File(p.join(Directory.systemTemp.path,
          'taskflow_diff_${DateTime.now().microsecondsSinceEpoch}.sqlite'));
      try {
        await f.copy(tmp.path);
        final db = sqlite.sqlite3.open(tmp.path);
        try {
          for (final table in tables.keys) {
            final rows = <String, Map<String, Object?>>{};
            for (final row in db.select('SELECT * FROM $table')) {
              final data = <String, Object?>{
                for (final key in row.keys) key: row[key],
              };
              if (table == 'settings' &&
                  syncMetadataKeys.contains('${data['key']}')) {
                continue;
              }
              rows[rowKey(table, data)] = data;
            }
            result[table] = rows;
          }
        } finally {
          db.close();
        }
      } finally {
        for (final suffix in ['', '-wal', '-shm']) {
          final tail = File('${tmp.path}$suffix');
          if (tail.existsSync()) tail.deleteSync();
        }
      }
      return result;
    }

    Future<Map<String, Map<String, Map<String, Object?>>>> readLive() async {
      final result = <String, Map<String, Map<String, Object?>>>{};
      final db = _ref.read(dbProvider);
      for (final table in tables.keys) {
        final rows = <String, Map<String, Object?>>{};
        for (final row in await db.customSelect('SELECT * FROM $table').get()) {
          final data = Map<String, Object?>.from(row.data);
          if (table == 'settings' &&
              syncMetadataKeys.contains('${data['key']}')) {
            continue;
          }
          rows[rowKey(table, data)] = data;
        }
        result[table] = rows;
      }
      return result;
    }

    bool equal(Object? a, Object? b) {
      if (a is bool && b is num) return a == (b != 0);
      if (b is bool && a is num) return b == (a != 0);
      return a == b;
    }

    String value(String field, Object? raw) {
      if (raw == null) return '—';
      if (raw is bool) return raw ? 'да' : 'нет';
      if (raw is num &&
          (field.endsWith('_at') ||
              field == 'score_offset_until' ||
              field == 'at') &&
          raw > 0) {
        final date = DateTime.fromMillisecondsSinceEpoch(raw.toInt());
        return '${_two(date.day)}.${_two(date.month)}.${date.year} '
            '${_two(date.hour)}:${_two(date.minute)}';
      }
      if ((field == 'all_day' || field == 'archived') && raw is num) {
        return raw != 0 ? 'да' : 'нет';
      }
      final text = '$raw';
      return text.length <= 120 ? text : '${text.substring(0, 117)}…';
    }

    String statusRu(Object? status) => switch ('$status') {
          'done' => 'выполнена',
          'cancelled' => 'отменена',
          _ => 'активна',
        };

    final other = await readOther();
    final mine = await readLive();
    final onlyInConflict = <String>[];
    final onlyInCurrent = <String>[];
    final changed = <String>[];
    final otherChanges = <String>[];
    final mineTasks = mine['tasks']!;
    final otherTasks = other['tasks']!;

    for (final entry in otherTasks.entries) {
      final otherRow = entry.value;
      final mineRow = mineTasks[entry.key];
      if (mineRow == null) {
        onlyInConflict
            .add('${otherRow['title']} (${statusRu(otherRow['status'])})');
        continue;
      }
      final fields = <String>{...mineRow.keys, ...otherRow.keys}.toList()
        ..sort();
      final parts = <String>[
        for (final field in fields)
          if (!equal(mineRow[field], otherRow[field]))
            '${fieldLabels[field] ?? field}: '
                '${value(field, mineRow[field])} → '
                '${value(field, otherRow[field])}',
      ];
      if (parts.isNotEmpty) {
        changed.add('«${otherRow['title']}»: ${parts.join(', ')}');
      }
    }
    for (final entry in mineTasks.entries) {
      if (!otherTasks.containsKey(entry.key)) {
        onlyInCurrent.add(
            '${entry.value['title']} (${statusRu(entry.value['status'])})');
      }
    }

    for (final table in tables.keys.where((table) => table != 'tasks')) {
      final mineRows = mine[table]!;
      final otherRows = other[table]!;
      final keys = <String>{...mineRows.keys, ...otherRows.keys}.toList()
        ..sort();
      for (final key in keys) {
        final mineRow = mineRows[key];
        final otherRow = otherRows[key];
        final label = tableLabels[table] ?? table;
        final displayKey = key.length <= 48 ? key : '${key.substring(0, 45)}…';
        if (mineRow == null) {
          otherChanges.add('$label $displayKey: появится');
          continue;
        }
        if (otherRow == null) {
          otherChanges.add('$label $displayKey: пропадёт');
          continue;
        }
        final fields = <String>{...mineRow.keys, ...otherRow.keys}.toList()
          ..sort();
        final parts = <String>[
          for (final field in fields)
            if (!equal(mineRow[field], otherRow[field]))
              '${fieldLabels[field] ?? field}: '
                  '${value(field, mineRow[field])} → '
                  '${value(field, otherRow[field])}',
        ];
        if (parts.isNotEmpty) {
          otherChanges.add('$label $displayKey: ${parts.join(', ')}');
        }
      }
    }
    return ConflictDiff(
      onlyInConflict: onlyInConflict,
      onlyInCurrent: onlyInCurrent,
      changed: changed,
      otherChanges: otherChanges,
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
    if (_disposed) return;
    _suppressUntil = DateTime.now().add(const Duration(seconds: 3));
    _settleTimer?.cancel();
    // Когда записи стихли: в раздельном режиме выгружаем рабочую копию
    // в общий файл (checkpoint + копия, FR-10.1); в обычном — просто
    // обновляем отпечаток.
    _settleTimer = Timer(
      const Duration(seconds: 3),
      _separate ? _scheduledExport : _scheduledFingerprintRefresh,
    );
  }

  /// Timer не даёт await: ошибка обрабатывается здесь, а не превращается
  /// в unhandled asynchronous error. Сам export сохраняет её в lastSyncError.
  void _scheduledExport() {
    unawaited(exportShared().catchError((Object error) {
      debugPrint('[sync] отложенный экспорт не удался: $error');
    }));
  }

  void _scheduledFingerprintRefresh() {
    unawaited(_refreshFingerprint().catchError((Object error) {
      lastSyncError = error;
      debugPrint('[sync] не удалось обновить отпечаток БД: $error');
    }));
  }

  Future<void> _refreshFingerprint() async {
    final f = await dbFile();
    if (f.existsSync() && await f.length() > 0) {
      _lastFingerprint = await _fingerprint(f);
    }
  }

  void _handleExternalChangeSafely() {
    unawaited(_handleExternalChange().catchError((Object error) {
      lastSyncError = error;
      debugPrint('[sync] обработка внешнего изменения не удалась: $error');
    }));
  }

  Future<void> _handleExternalChange() => _exclusive(() async {
        if (_reloading || _suspendDepth > 0) return;
        if (DateTime.now().isBefore(_suppressUntil)) {
          // Внешняя замена могла прийти в окне подавления собственного
          // экспорта: не теряем её, а перепроверяем содержимое позже.
          final wait = _suppressUntil.difference(DateTime.now()) +
              const Duration(milliseconds: 300);
          _changeTimer = Timer(wait, _handleExternalChangeSafely);
          return;
        }
        if (_separate) {
          await importShared();
          return;
        }
        _reloading = true;
        try {
          final f = await dbFile();
          if (!f.existsSync() || await f.length() == 0) return;
          var fp = await _fingerprint(f);
          if (fp == _lastFingerprint) return;

          if (!await _integrityOk(f)) {
            final backup =
                await _newestValidBackup((await backupDirectory()).path) ??
                    await _newestValidBackup(f.parent.path);
            if (backup == null) return;
            await copyFileAtomically(backup, f);
            fp = await _fingerprint(f);
          }
          _lastFingerprint = fp;
          lastExternalReload = DateTime.now();
          debugPrint('[sync] Внешнее изменение БД подхвачено: ${f.path}');
          _ref.invalidate(dbProvider);
        } finally {
          _reloading = false;
        }
      });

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
      for (final suffix in ['', '-wal', '-shm']) {
        final tail = File('${tmp.path}$suffix');
        if (tail.existsSync()) tail.deleteSync();
      }
    }
  }

  // ---------------------------------------------------------------- WAL

  /// Слить WAL в основной файл (единый файл для синхронизации).
  /// Ошибка не подавляется: backup/flush не должны сообщать об успехе,
  /// если актуальные данные не удалось зафиксировать.
  Future<void> checkpoint() async {
    markLocalWrite();
    await _ref
        .read(dbProvider)
        .customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
  }

  void dispose() {
    _disposed = true;
    _changeTimer?.cancel();
    _settleTimer?.cancel();
    _conflictTimer?.cancel();
    _sub?.cancel();
  }
}
