import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/sync/atomic_file_replace.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('taskflow_atomic_');
  });

  tearDown(() async {
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  test('атомарная замена перезаписывает существующий файл без delete',
      () async {
    final target = File('${dir.path}/taskflow.sqlite');
    final source = File('${dir.path}/incoming.sqlite');
    await target.writeAsString('старая версия');
    await source.writeAsString('новая версия');

    await replaceFileAtomically(source, target);

    expect(await target.readAsString(), 'новая версия');
    expect(source.existsSync(), isFalse);
  });

  test('замена нового поколения обновляет mtime при том же размере', () async {
    final target = File('${dir.path}/taskflow.sqlite');
    final source = File('${dir.path}/incoming.sqlite');
    final oldTime = DateTime.utc(2000);
    await target.writeAsString('old-content');
    await source.writeAsString('new-content');
    expect(await source.length(), await target.length());
    await target.setLastModified(oldTime);
    await source.setLastModified(oldTime);

    await replaceFileAtomically(source, target);

    expect(await target.readAsString(), 'new-content');
    expect(await target.lastModified(), isNot(oldTime));
    expect((await target.lastModified()).isAfter(oldTime), isTrue);
  });

  test('копия сбойного источника не меняет существующий target', () async {
    final target = File('${dir.path}/taskflow.sqlite');
    final missing = File('${dir.path}/missing.sqlite');
    await target.writeAsString('сохранить');

    await expectLater(
      copyFileAtomically(missing, target),
      throwsA(isA<FileSystemException>()),
    );

    expect(await target.readAsString(), 'сохранить');
    expect(
        dir.listSync().whereType<File>().where((f) => f.path.endsWith('.tmp')),
        isEmpty);
  });
}
