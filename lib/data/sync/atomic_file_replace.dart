import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Временный файл в том же каталоге, поэтому rename не пересекает тома.
File uniqueSiblingTemp(File target) => File(
      '${target.path}.${pid}_${DateTime.now().microsecondsSinceEpoch}.tmp',
    );

Future<void> _setFreshMtime(File file) async {
  final now = DateTime.now();
  await file.setLastModified(now);
  final recorded = await file.lastModified();
  // На части Android/FUSE-хранилищ Dart завершает setLastModified без ошибки,
  // но фактическая метка не меняется. В этом случае используем системный touch.
  if (!recorded.isBefore(now.subtract(const Duration(seconds: 2)))) return;
  if (Platform.isAndroid) {
    final result = await Process.run('touch', [file.path]);
    if (result.exitCode == 0) {
      final touched = await file.lastModified();
      if (!touched.isBefore(now.subtract(const Duration(seconds: 2)))) return;
    }
  }
  throw FileSystemException(
    'Не удалось обновить mtime нового поколения файла',
    file.path,
  );
}

/// Атомарно заменяет [target] временным файлом [source].
///
/// POSIX rename заменяет destination. На Windows используется
/// MoveFileExW(REPLACE_EXISTING | WRITE_THROUGH): предварительный delete
/// оставлял бы окно, в котором основной БД вообще не существует.
Future<void> replaceFileAtomically(File source, File target) async {
  // rename/MoveFileEx сохраняют метаданные источника. Для синхронизируемой БД
  // это недопустимо: при совпавшем размере Syncthing считает новое содержимое
  // со старым mtime неизменным и не отправляет его на другие устройства.
  await _setFreshMtime(source);
  if (!Platform.isWindows) {
    await source.rename(target.path);
    await _setFreshMtime(target);
    return;
  }

  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final moveFileEx = kernel32.lookupFunction<
      Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
      int Function(Pointer<Utf16>, Pointer<Utf16>, int)>('MoveFileExW');
  final getLastError = kernel32
      .lookupFunction<Uint32 Function(), int Function()>('GetLastError');
  final sourcePath = source.path.toNativeUtf16(allocator: calloc);
  final targetPath = target.path.toNativeUtf16(allocator: calloc);
  try {
    const replaceExisting = 0x1;
    const writeThrough = 0x8;
    final result = moveFileEx(
      sourcePath,
      targetPath,
      replaceExisting | writeThrough,
    );
    if (result == 0) {
      final error = getLastError();
      throw FileSystemException(
        'Не удалось атомарно заменить файл (Win32 $error)',
        target.path,
        OSError('MoveFileExW failed', error),
      );
    }
  } finally {
    calloc.free(sourcePath);
    calloc.free(targetPath);
  }
  await _setFreshMtime(target);
}

/// Копирует во временный файл и только после полного успеха заменяет target.
Future<void> copyFileAtomically(File source, File target) async {
  final temp = uniqueSiblingTemp(target);
  try {
    await source.copy(temp.path);
    await replaceFileAtomically(temp, target);
  } catch (_) {
    if (temp.existsSync()) {
      try {
        await temp.delete();
      } catch (_) {}
    }
    rethrow;
  }
}
