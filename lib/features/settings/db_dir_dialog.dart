import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/storage_access.dart';
import '../../data/sync/db_sync.dart';
import '../../data/tasks_repository.dart';

/// Диалог выбора рабочей папки данных (FR-10). Используется при первом
/// запуске и из настроек (миграция в другую папку). Если в выбранной
/// папке уже есть taskflow.sqlite — приложение переключится на неё,
/// иначе текущая БД будет скопирована туда.
///
/// Возвращает null (отмена), '' (оставить по умолчанию) или путь.
Future<String?> showDbDirDialog(BuildContext context, WidgetRef ref,
    {bool firstRun = false}) async {
  final sync = ref.read(dbSyncServiceProvider);
  final current = (await sync.dbDir()).path;
  if (!context.mounted) return null;
  final controller = TextEditingController(text: current);

  return showDialog<String>(
    context: context,
    builder: (dctx) => AlertDialog(
      title: Text(firstRun ? 'Где хранить данные?' : 'Папка данных'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (firstRun)
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Text(
                'TaskFlow хранит все задачи в одном файле taskflow.sqlite. '
                'Укажите папку для него — например, синхронизируемую '
                '(Syncthing, облачный диск), чтобы работать на нескольких '
                'устройствах. Можно оставить папку по умолчанию и изменить '
                'позже в настройках.',
              ),
            ),
          if (Platform.isAndroid)
            StatefulBuilder(
              builder: (ctx, setSt) => FutureBuilder<bool>(
                future: StorageAccess.isGranted(),
                builder: (ctx, snap) {
                  final granted = snap.data ?? false;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          granted
                              ? 'Доступ к общему хранилищу предоставлен — '
                                  'можно указывать любую папку (например, '
                                  'синхронизируемую Syncthing).'
                              : 'На Android действует scoped storage: без '
                                  'доступа ко всем файлам доступна только '
                                  'папка приложения. Для произвольной папки '
                                  '(например, синхронизируемой) откройте '
                                  'доступ кнопкой ниже — Android покажет '
                                  'системный экран, включите тумблер для '
                                  'TaskFlow и вернитесь.',
                          style: TextStyle(
                            fontSize: 12,
                            color:
                                granted ? Colors.green : Colors.orange,
                          ),
                        ),
                        if (!granted)
                          TextButton.icon(
                            onPressed: () async {
                              await StorageAccess.request();
                              setSt(() {}); // переспросить статус
                            },
                            icon: const Icon(Icons.lock_open, size: 18),
                            label: const Text('Открыть доступ ко всем файлам'),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
          TextField(
            controller: controller,
            autofocus: !firstRun,
            decoration: const InputDecoration(
              labelText: 'Путь к папке',
              helperText: 'Папка будет создана, если её нет.',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (_) => Navigator.of(dctx).pop(controller.text.trim()),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dctx).pop(''),
          child: Text(firstRun ? 'По умолчанию' : 'Сбросить на умолчание'),
        ),
        TextButton(
          onPressed: () => Navigator.of(dctx).pop(),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dctx).pop(controller.text.trim()),
          child: Text(firstRun ? 'Выбрать' : 'Применить'),
        ),
      ],
    ),
  );
}

/// Применить результат диалога: сменить/сбросить папку данных.
/// Если в целевой папке уже есть taskflow.sqlite — спрашивает, что с ним
/// делать (использовать его / заменить текущими данными / отмена).
/// Возвращает описание результата для отображения пользователю.
Future<String?> applyDbDirChoice(BuildContext context, WidgetRef ref,
    String? result,
    {required String currentPath}) async {
  if (result == null || result == currentPath) return null;
  final sync = ref.read(dbSyncServiceProvider);
  try {
    var action = ExistingFileAction.useExisting;
    if (result.isNotEmpty && await sync.dirHasDb(result)) {
      if (!context.mounted) return null;
      final choice = await showDialog<ExistingFileAction>(
        context: context,
        builder: (dctx) => AlertDialog(
          title: const Text('В папке уже есть taskflow.sqlite'),
          content: const Text(
            'Этот файл мог прийти по синхронизации с другого устройства. '
            'Можно переключиться на него, заменить его текущими данными '
            'или отменить смену папки.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dctx).pop(),
              child: const Text('Отмена'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.of(dctx).pop(ExistingFileAction.overwrite),
              child: const Text('Заменить моими данными'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(dctx).pop(ExistingFileAction.useExisting),
              child: const Text('Использовать его'),
            ),
          ],
        ),
      );
      if (choice == null) return 'Смена папки отменена';
      action = choice;
    }
    await sync.changeDir(result.isEmpty ? null : result, ifExists: action);
    if (result.isEmpty) return 'Используется папка по умолчанию';
    return action == ExistingFileAction.overwrite
        ? 'Папка изменена, данные перенесены (бэкапы тоже)'
        : 'Переключено на существующий файл (бэкапы перенесены)';
  } catch (e) {
    return 'Ошибка смены папки: $e';
  }
}

/// Первый запуск: спросить рабочую папку один раз, если она не задана.
Future<void> maybeAskDataDirOnFirstRun(BuildContext context, WidgetRef ref) async {
  final prefs = ref.read(sharedPrefsProvider);
  if (prefs.getString('db_dir') != null) return;
  if (prefs.getBool('db_dir_prompted') == true) return;
  await prefs.setBool('db_dir_prompted', true);
  if (!context.mounted) return;
  final result = await showDbDirDialog(context, ref, firstRun: true);
  if (!context.mounted || result == null) return;
  if (result.isNotEmpty) {
    try {
      await ref.read(dbSyncServiceProvider).changeDir(result);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Не удалось применить папку: $e')),
        );
      }
    }
  }
}
