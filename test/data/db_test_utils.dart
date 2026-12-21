import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

/// Старое Drift-соединение может завершить первый снимок одной из этих
/// ошибок, пока sync заменяет provider и рабочий файл. Следующий запрос уже
/// использует новое соединение; остальные ошибки не маскируются.
bool isDatabaseReplacementError(Object error) =>
    error is StateError ||
    '$error'.contains('Channel was closed before receiving a response');

/// Чтение монотонной ревизии файла БД (settings.db_revision).
/// Работаем на временной копии — исходный файл не блокируем.
int revisionOf(File f) {
  final tmp = File('${f.path}.revtmp');
  try {
    f.copySync(tmp.path);
    final db = sqlite3.open(tmp.path);
    try {
      final rows =
          db.select("SELECT value FROM settings WHERE key = 'db_revision'");
      if (rows.isEmpty) return 0;
      return int.tryParse('${rows.first['value']}') ?? 0;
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

/// Чтение метки писателя (settings.db_writer).
String writerOf(File f) {
  final tmp = File('${f.path}.wrtmp');
  try {
    f.copySync(tmp.path);
    final db = sqlite3.open(tmp.path);
    try {
      final rows =
          db.select("SELECT value FROM settings WHERE key = 'db_writer'");
      return rows.isEmpty ? '' : '${rows.first['value']}';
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

/// Установка ревизии прямо в файле (имитация «другого устройства»).
/// Checkpoint нужен, чтобы запись не осталась в WAL-хвосте.
void setRevision(File f, int rev) {
  final db = sqlite3.open(f.path);
  try {
    db.execute(
        "INSERT INTO settings (key, value) VALUES ('db_revision', '$rev') "
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value');
    db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
  } finally {
    db.close();
  }
  for (final suffix in ['-wal', '-shm']) {
    final tail = File('${f.path}$suffix');
    if (tail.existsSync()) tail.deleteSync();
  }
}
