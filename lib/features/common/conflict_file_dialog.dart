import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../data/sync/db_sync.dart';

/// Диалог выбора версии по конфликтной копии синхронизатора
/// (ARCHITECTURE.md, FR-10.2). Появление в общей папке файла
/// taskflow.sync-conflict-* означает: два устройства писали в базу
/// одновременно, и синхронизатор не смог выбрать версию сам.
/// Пользователь видит читаемый diff версий и решает, чья версия
/// побеждает; удаляется только явно обработанная копия, остальные ветки
/// остаются доступными для следующего выбора.
Future<void> showConflictFileDialog(BuildContext context, DbSyncService sync,
    File conflictFile, ConflictDiff diff) async {
  final name = p.basename(conflictFile.path);
  final take = await showDialog<bool>(
    context: context,
    builder: (dctx) => AlertDialog(
      title: const Text('Конфликт синхронизации'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Два устройства изменили базу одновременно ($name).'),
            const SizedBox(height: 12),
            const Text('Если взять конфликтную копию:',
                style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            _DiffSection(title: 'Появятся задачи', items: diff.onlyInConflict),
            _DiffSection(title: 'Изменятся', items: diff.changed),
            _DiffSection(title: 'Пропадут', items: diff.onlyInCurrent),
            _DiffSection(title: 'Другие данные', items: diff.otherChanges),
            const SizedBox(height: 8),
            const Text('Текущие данные при замене сохраняются в '
                'страховочную копию.'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dctx).pop(false),
          child: const Text('Оставить мои'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dctx).pop(true),
          child: const Text('Взять конфликтную'),
        ),
      ],
    ),
  );
  if (take == null) return;
  if (take) {
    // restoreFromBackup сам делает страховочную копию, проверку
    // целостности и поднимает поколение БД (rev), чтобы остальные
    // устройства приняли восстановленную версию.
    await sync.restoreFromBackup(conflictFile);
  } else {
    await sync.resolveConflictKeepCurrent(rejectedFile: conflictFile);
  }
  await sync.markConflictHandled(conflictFile);
  // Удаляем только явно обработанную ветку; остальные будут показаны
  // отдельно и не исчезнут вместе с этим решением.
  await sync.purgeConflictFiles();
}

class _DiffSection extends StatelessWidget {
  final String title;
  final List<String> items;

  const _DiffSection({required this.title, required this.items});

  static const _maxShown = 8;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final shown = items.take(_maxShown).toList();
    final rest = items.length - shown.length;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('$title (${items.length}):',
              style: const TextStyle(fontWeight: FontWeight.w600)),
          for (final it in shown)
            Padding(
              padding: const EdgeInsets.only(left: 12, top: 2),
              child: Text('• $it'),
            ),
          if (rest > 0)
            Padding(
              padding: const EdgeInsets.only(left: 12, top: 2),
              child: Text('…и ещё $rest'),
            ),
        ],
      ),
    );
  }
}
