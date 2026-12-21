import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../db/database.dart';

/// Служебные поля версии не входят в хеш пользовательских данных.
const syncMetadataKeys = <String>{
  'db_revision',
  'db_writer',
  'db_content_hash',
  'db_base_hash',
  'db_resolution',
  'db_ancestors',
};

/// Снимок версии БД. [actualHash] вычислен по данным, а [contentHash] —
/// значение, сохранённое при последнем импорте/экспорте. Их расхождение
/// означает локальные, ещё не выгруженные изменения.
class DbVersionInfo {
  const DbVersionInfo({
    required this.revision,
    required this.writer,
    required this.contentHash,
    required this.baseHash,
    required this.actualHash,
    required this.resolved,
    required this.ancestors,
  });

  final int revision;
  final String writer;
  final String contentHash;
  final String baseHash;
  final String actualHash;

  /// Версия явно выбрана пользователем при разрешении конфликта.
  final bool resolved;

  /// Контентные хеши предыдущих поколений, через которые прошла эта копия.
  /// Нужны для отличия старого файла от независимо изменённой ветки.
  final Set<String> ancestors;
}

enum DbVersionDecision { same, import, outdated, conflict }

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// Логическое версионирование БД (ARCHITECTURE.md, FR-10.1).
///
/// Хеш строится по строкам всех пользовательских таблиц, а не по байтам
/// SQLite: checkpoint и служебные записи не создают новое поколение.
/// [baseHash] сохраняет непосредственного предка для совместимости, а
/// [DbVersionInfo.ancestors] — ограниченную цепочку предыдущих состояний.
/// Благодаря цепочке файл, устаревший сразу на несколько экспортов, не
/// принимается за параллельную ветку и не вызывает ложный конфликт.
class DbVersioning {
  static const _maxAncestors = 512;

  static const _tableOrder = <String, String>{
    'tasks': 'id',
    'tags': 'id',
    'task_tags': 'task_id, tag_id',
    'projects': 'id',
    'reminders': 'id',
    'change_logs': 'seq',
    'settings': 'key',
  };

  static Set<String> _decodeAncestors(String? source) {
    if (source == null || source.isEmpty) return <String>{};
    try {
      final decoded = jsonDecode(source);
      if (decoded is List) return decoded.whereType<String>().toSet();
    } on FormatException {
      // Повреждённые необязательные метаданные не блокируют открытие БД.
    }
    return <String>{};
  }

  static List<String> _nextAncestors(
    DbVersionInfo previous,
    int nextRevision,
    Iterable<String>? extra,
  ) {
    final values = <String>{
      ...previous.ancestors,
      ...?extra,
      if (nextRevision > previous.revision && previous.contentHash.isNotEmpty)
        previous.contentHash,
    }.toList();
    return values.length <= _maxAncestors
        ? values
        : values.sublist(values.length - _maxAncestors);
  }

  static Future<DbVersionInfo> live(AppDatabase db) async {
    final settings = <String, String>{};
    for (final key in syncMetadataKeys) {
      final rows = await db.customSelect(
        'SELECT value FROM settings WHERE key = ?',
        variables: [Variable.withString(key)],
      ).get();
      if (rows.isNotEmpty) settings[key] = '${rows.first.data['value']}';
    }
    return DbVersionInfo(
      revision: int.tryParse(settings['db_revision'] ?? '') ?? 0,
      writer: settings['db_writer'] ?? '',
      contentHash: settings['db_content_hash'] ?? '',
      baseHash: settings['db_base_hash'] ?? '',
      actualHash: await _hashLive(db),
      resolved: settings['db_resolution'] == '1',
      ancestors: _decodeAncestors(settings['db_ancestors']),
    );
  }

  static Future<DbVersionInfo> file(File source) async {
    final tmp = File(p.join(Directory.systemTemp.path,
        'taskflow_version_${DateTime.now().microsecondsSinceEpoch}.sqlite'));
    try {
      await source.copy(tmp.path);
      final db = sqlite.sqlite3.open(tmp.path);
      try {
        return open(db);
      } finally {
        db.close();
      }
    } finally {
      for (final suffix in ['', '-wal', '-shm']) {
        final tail = File('${tmp.path}$suffix');
        if (tail.existsSync()) tail.deleteSync();
      }
    }
  }

  static DbVersionInfo open(sqlite.Database db) {
    String value(String key) {
      try {
        final rows =
            db.select('SELECT value FROM settings WHERE key = ?', [key]);
        return rows.isEmpty ? '' : '${rows.first['value']}';
      } catch (_) {
        return '';
      }
    }

    return DbVersionInfo(
      revision: int.tryParse(value('db_revision')) ?? 0,
      writer: value('db_writer'),
      contentHash: value('db_content_hash'),
      baseHash: value('db_base_hash'),
      actualHash: _hashSqlite(db),
      resolved: value('db_resolution') == '1',
      ancestors: _decodeAncestors(value('db_ancestors')),
    );
  }

  static DbVersionDecision decide(
    DbVersionInfo live,
    DbVersionInfo incoming,
  ) {
    if (live.actualHash == incoming.actualHash) return DbVersionDecision.same;
    if (incoming.resolved && incoming.revision > live.revision) {
      return DbVersionDecision.import;
    }
    if (live.resolved && live.revision > incoming.revision) {
      return DbVersionDecision.outdated;
    }

    // Совместимость с файлами, записанными до контентных хешей. После одного
    // импорта/экспорта все стороны получают полные метаданные. Внешний rev0
    // принимаем по прежнему правилу, даже если локальная база тоже имеет rev0.
    if (incoming.revision == 0) return DbVersionDecision.import;

    // Одинаковый ненулевой номер у разного содержимого — параллельные ветки.
    // Ни одна не является устаревшей только из-за совпадения номера.
    if (live.revision == incoming.revision) {
      return DbVersionDecision.conflict;
    }

    // Полная родословная закрывает случай, который один baseHash не покрывает:
    // входящий файл может отставать сразу на несколько собственных экспортов.
    if (incoming.revision < live.revision &&
        live.ancestors.contains(incoming.actualHash)) {
      return DbVersionDecision.outdated;
    }
    if (incoming.revision > live.revision &&
        incoming.ancestors.contains(live.actualHash)) {
      return DbVersionDecision.import;
    }

    final legacy = live.revision == 0 ||
        live.contentHash.isEmpty ||
        incoming.contentHash.isEmpty ||
        live.baseHash.isEmpty ||
        incoming.baseHash.isEmpty;
    if (legacy) {
      return incoming.revision > live.revision
          ? DbVersionDecision.import
          : DbVersionDecision.outdated;
    }

    // Входящая версия выгружена непосредственно от нашего содержимого.
    if (incoming.baseHash == live.actualHash &&
        incoming.revision > live.revision) {
      return DbVersionDecision.import;
    }

    // Наша ветка уже основана на входящей: общий файл действительно стар.
    if (live.baseHash == incoming.actualHash &&
        live.revision > incoming.revision) {
      return DbVersionDecision.outdated;
    }

    // Мы стоим на общем предке без собственных изменений, а другое
    // устройство успело сделать один или несколько собственных экспортов.
    if (incoming.revision > live.revision &&
        live.actualHash == live.baseHash &&
        incoming.baseHash == live.baseHash) {
      return DbVersionDecision.import;
    }

    return DbVersionDecision.conflict;
  }

  static Future<void> writeLive(
    AppDatabase db, {
    required int revision,
    required String writer,
    required String contentHash,
    required String baseHash,
    bool resolved = false,
    Iterable<String>? extraAncestors,
  }) async {
    final previous = await live(db);
    final values = <String, String>{
      'db_revision': '$revision',
      'db_writer': writer,
      'db_content_hash': contentHash,
      'db_base_hash': baseHash,
      'db_resolution': resolved ? '1' : '0',
      'db_ancestors':
          jsonEncode(_nextAncestors(previous, revision, extraAncestors)),
    };
    for (final entry in values.entries) {
      await db.customStatement(
        'INSERT INTO settings (key, value) VALUES (?, ?) '
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
        [entry.key, entry.value],
      );
    }
  }

  static void writeOpen(
    sqlite.Database db, {
    required int revision,
    required String writer,
    required String contentHash,
    required String baseHash,
    bool resolved = false,
    Iterable<String>? extraAncestors,
  }) {
    final previous = open(db);
    final values = <String, String>{
      'db_revision': '$revision',
      'db_writer': writer,
      'db_content_hash': contentHash,
      'db_base_hash': baseHash,
      'db_resolution': resolved ? '1' : '0',
      'db_ancestors':
          jsonEncode(_nextAncestors(previous, revision, extraAncestors)),
    };
    for (final entry in values.entries) {
      db.execute(
        'INSERT INTO settings (key, value) VALUES (?, ?) '
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
        [entry.key, entry.value],
      );
    }
  }

  static Future<String> _hashLive(AppDatabase db) async {
    final output = _DigestSink();
    final input = sha256.startChunkedConversion(output);
    for (final table in _tableOrder.entries) {
      input.add(utf8.encode('|${table.key}|'));
      final rows = await db
          .customSelect('SELECT * FROM ${table.key} ORDER BY ${table.value}')
          .get();
      for (final row in rows) {
        final data = Map<String, Object?>.from(row.data);
        if (table.key == 'settings') {
          if (syncMetadataKeys.contains('${data['key']}')) continue;
        }
        input.add(utf8.encode(jsonEncode(_canonicalRow(data))));
      }
    }
    input.close();
    return output.value!.toString();
  }

  static String _hashSqlite(sqlite.Database db) {
    final output = _DigestSink();
    final input = sha256.startChunkedConversion(output);
    for (final table in _tableOrder.entries) {
      input.add(utf8.encode('|${table.key}|'));
      final rows =
          db.select('SELECT * FROM ${table.key} ORDER BY ${table.value}');
      for (final row in rows) {
        final data = <String, Object?>{};
        for (final key in row.keys) {
          data[key] = row[key];
        }
        if (table.key == 'settings') {
          if (syncMetadataKeys.contains('${data['key']}')) continue;
        }
        input.add(utf8.encode(jsonEncode(_canonicalRow(data))));
      }
    }
    input.close();
    return output.value!.toString();
  }

  static Map<String, Object?> _canonicalRow(Map<String, Object?> row) {
    final keys = row.keys.toList()..sort();
    return {for (final key in keys) key: row[key]};
  }
}
