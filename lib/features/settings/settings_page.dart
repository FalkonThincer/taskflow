import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../app/tray.dart';
import '../../data/battery_optimization.dart';
import '../../data/notifications/notification_service.dart';
import '../../data/storage_access.dart';
import '../../data/sync/db_sync.dart';
import '../../data/tasks_repository.dart';
import '../../ui/format.dart';
import 'api_section.dart';
import 'db_dir_dialog.dart';

final _packageInfoProvider =
    FutureProvider<PackageInfo>((ref) => PackageInfo.fromPlatform());

/// Настройки (FR-6, FR-8, FR-10): уведомления, формула фокуса,
/// файл данных (FR-10), API (FR-11).
class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider).value ?? const {};
    final cfg = ref.watch(focusConfigProvider);
    final repo = ref.read(settingsRepositoryProvider);
    final packageInfo = ref.watch(_packageInfoProvider);

    final notificationsEnabled = settings['notifications_enabled'] != '0';
    final dailyMinutes =
        int.tryParse(settings['daily_focus_minutes'] ?? '') ?? 9 * 60;

    return Scaffold(
      appBar: AppBar(title: const Text('Настройки')),
      body: ListView(
        children: [
          Card(
            margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            elevation: 0,
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('TaskFlow'),
              subtitle: Text(
                packageInfo.when(
                  data: (info) => info.buildNumber.isEmpty
                      ? 'Версия ${info.version}'
                      : 'Версия ${info.version} (сборка ${info.buildNumber})',
                  loading: () => 'Версия загружается…',
                  error: (error, stackTrace) => 'Версия недоступна',
                ),
              ),
            ),
          ),
          const _SectionHeader('Уведомления'),
          SwitchListTile(
            secondary: const Icon(Icons.notifications_outlined),
            title: const Text('Уведомления включены'),
            subtitle: const Text('События (за 15 мин), дедлайны (за сутки)'),
            value: notificationsEnabled,
            onChanged: (v) => repo.set('notifications_enabled', v ? '1' : '0'),
          ),
          ListTile(
            leading: const Icon(Icons.star_outline),
            title: const Text('Ежедневное уведомление о фокус-задаче'),
            subtitle: Text('В ${_fmtTime(dailyMinutes)} — «Ваша задача дня»'),
            onTap: () async {
              final picked = await showTimePicker(
                context: context,
                initialTime: TimeOfDay(
                    hour: dailyMinutes ~/ 60, minute: dailyMinutes % 60),
              );
              if (picked != null) {
                await repo.set('daily_focus_minutes',
                    '${picked.hour * 60 + picked.minute}');
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.bug_report_outlined),
            title: const Text('Проверить уведомления'),
            subtitle:
                const Text('Пробное уведомление + состояние планировщика'),
            onTap: () => _diagnoseNotifications(context, ref),
          ),
          if (Platform.isAndroid) const _AndroidNotificationHealth(),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.event_outlined),
            title: const Text('Напоминание о событии'),
            subtitle: const Text('За сколько минут до начала'),
            trailing: DropdownButton<int>(
              value: int.tryParse(settings['event_reminder_min'] ?? '') ?? 15,
              items: const [
                DropdownMenuItem(value: 5, child: Text('за 5 мин')),
                DropdownMenuItem(value: 10, child: Text('за 10 мин')),
                DropdownMenuItem(value: 15, child: Text('за 15 мин')),
                DropdownMenuItem(value: 30, child: Text('за 30 мин')),
                DropdownMenuItem(value: 60, child: Text('за час')),
              ],
              onChanged: (v) => repo.set('event_reminder_min', '${v ?? 15}'),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.flag_outlined),
            title: const Text('Напоминание о дедлайне'),
            subtitle: const Text('За сколько часов до срока'),
            trailing: DropdownButton<int>(
              value: int.tryParse(settings['deadline_reminder_h'] ?? '') ?? 24,
              items: const [
                DropdownMenuItem(value: 1, child: Text('за 1 ч')),
                DropdownMenuItem(value: 3, child: Text('за 3 ч')),
                DropdownMenuItem(value: 6, child: Text('за 6 ч')),
                DropdownMenuItem(value: 12, child: Text('за 12 ч')),
                DropdownMenuItem(value: 24, child: Text('за сутки')),
                DropdownMenuItem(value: 48, child: Text('за 2 суток')),
              ],
              onChanged: (v) => repo.set('deadline_reminder_h', '${v ?? 24}'),
            ),
          ),
          const Divider(),
          const _SectionHeader('Формула фокуса'),
          _SliderSetting(
            icon: Icons.priority_high,
            label: 'Вес приоритета',
            value: cfg.priorityWeight,
            min: 0,
            max: 30,
            onSaved: (v) =>
                repo.set('focus_priority_weight', v.toStringAsFixed(1)),
          ),
          _SliderSetting(
            icon: Icons.timer_outlined,
            label: 'Коэффициент срочности',
            value: cfg.urgencyFactor,
            min: 0,
            max: 3,
            divisions: 30,
            onSaved: (v) =>
                repo.set('focus_urgency_factor', v.toStringAsFixed(1)),
          ),
          _SliderSetting(
            icon: Icons.fitness_center,
            label: 'Штраф за трудоёмкость',
            value: cfg.effortPenaltyPerPoint,
            min: 0,
            max: 10,
            onSaved: (v) =>
                repo.set('focus_effort_penalty', v.toStringAsFixed(1)),
          ),
          const Divider(),
          if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) ...[
            const _SectionHeader('Интерфейс'),
            SwitchListTile(
              secondary: const Icon(Icons.minimize),
              title: const Text('Сворачивать в трей при закрытии'),
              subtitle: const Text(
                  'Окно прячется в системный трей, приложение продолжает '
                  'работать и показывать напоминания. Выход — через меню трея'),
              value: settings['tray_on_close'] != '0',
              onChanged: (v) async {
                await repo.set('tray_on_close', v ? '1' : '0');
                await TrayController.instance.setEnabled(v);
              },
            ),
          ],
          if (Platform.isAndroid) ...[
            const Divider(),
            const _SectionHeader('Виджет Android'),
            _SliderSetting(
              icon: Icons.widgets_outlined,
              label: 'Непрозрачность фона, %',
              value:
                  (int.tryParse(settings['widget_background_opacity'] ?? '') ??
                          85)
                      .clamp(40, 100)
                      .toDouble(),
              min: 40,
              max: 100,
              divisions: 12,
              onSaved: (v) =>
                  repo.set('widget_background_opacity', '${v.round()}'),
            ),
          ],
          const Divider(),
          const _SectionHeader('Данные'),
          const _DbFileSection(),
          ListTile(
            leading: const Icon(Icons.cleaning_services_outlined),
            title: const Text('Автоочистка архива'),
            subtitle: const Text(
                'Окончательно удалять выполненные задачи старше N дней'),
            trailing: DropdownButton<int>(
              value:
                  int.tryParse(settings['archive_autoclean_days'] ?? '') ?? 0,
              items: const [
                DropdownMenuItem(value: 0, child: Text('Выкл')),
                DropdownMenuItem(value: 7, child: Text('7 дн')),
                DropdownMenuItem(value: 30, child: Text('30 дн')),
                DropdownMenuItem(value: 90, child: Text('90 дн')),
              ],
              onChanged: (v) => repo.set('archive_autoclean_days', '${v ?? 0}'),
            ),
          ),
          const Divider(),
          const _SectionHeader('API (webhook, LLM)'),
          const ApiSection(),
        ],
      ),
    );
  }

  static String _fmtTime(int minutes) {
    final h = (minutes ~/ 60).toString().padLeft(2, '0');
    final m = (minutes % 60).toString().padLeft(2, '0');
    return '$h:$m';
  }
}

/// Диагностика уведомлений (FR-8): пробное немедленное уведомление +
/// состояние планировщика. Помогает отличить «платформа не показывает
/// тосты» от «напоминание не запланировано».
Future<void> _diagnoseNotifications(BuildContext context, WidgetRef ref) async {
  final service = ref.read(notificationServiceProvider);
  final testResult = await service.showTestNotification();
  final report = await service.diagnostics();
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (dctx) => AlertDialog(
      title: const Text('Диагностика уведомлений'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            testResult == 'ok'
                ? 'Пробное уведомление отправлено. Если оно не появилось — '
                    'система блокирует показ (см. README: тосты на Windows '
                    'требуют AppUserModelID, надёжно работают из MSIX).'
                : 'Ошибка показа: $testResult',
          ),
          const SizedBox(height: 12),
          for (final e in report.entries) Text('${e.key}: ${e.value}'),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dctx).pop(),
          child: const Text('Закрыть'),
        ),
      ],
    ),
  );
}

/// Плитки здоровья уведомлений на Android (FR-8): право на точные
/// alarm'ы и исключение из оптимизации батареи. Без них в режиме
/// энергосбережения напоминания приходят с опозданием.
class _AndroidNotificationHealth extends ConsumerStatefulWidget {
  const _AndroidNotificationHealth();

  @override
  ConsumerState<_AndroidNotificationHealth> createState() =>
      _AndroidNotificationHealthState();
}

class _AndroidNotificationHealthState
    extends ConsumerState<_AndroidNotificationHealth> {
  int _tick = 0; // инкремент → переспросить статусы после возврата из системы

  @override
  Widget build(BuildContext context) {
    final notifications = ref.read(notificationServiceProvider);
    return Column(
      key: ValueKey(_tick),
      children: [
        FutureBuilder<bool>(
          future: () async {
            await notifications.refreshExactAlarmsPermission();
            return notifications.canExactAlarms;
          }(),
          builder: (context, snap) => ListTile(
            leading: const Icon(Icons.alarm),
            title: const Text('Точные напоминания'),
            subtitle: Text(snap.data == true
                ? 'Разрешены — система доставит вовремя'
                : 'Не разрешены: в энергосбережении напоминания '
                    'опаздывают. Нажмите, чтобы открыть системный экран'),
            onTap: () async {
              await notifications.requestExactAlarms();
              if (mounted) setState(() => _tick++);
            },
          ),
        ),
        FutureBuilder<bool>(
          future: BatteryOptimization.isIgnoring(),
          builder: (context, snap) => ListTile(
            leading: const Icon(Icons.battery_saver_outlined),
            title: const Text('Оптимизация батареи'),
            subtitle: Text(snap.data == true
                ? 'TaskFlow исключён из оптимизации'
                : 'TaskFlow под оптимизацией: Doze может откладывать '
                    'напоминания. Нажмите, чтобы открыть системный диалог'),
            onTap: () async {
              await BatteryOptimization.requestExemption();
              if (mounted) setState(() => _tick++);
            },
          ),
        ),
      ],
    );
  }
}

/// Секция «Файл данных» (FR-10): рабочая папка, ручная резервная копия,
/// восстановление из копии, статус подхвата внешних изменений (Syncthing).
class _DbFileSection extends ConsumerStatefulWidget {
  const _DbFileSection();

  @override
  ConsumerState<_DbFileSection> createState() => _DbFileSectionState();
}

class _DbFileSectionState extends ConsumerState<_DbFileSection> {
  String? _status;

  @override
  Widget build(BuildContext context) {
    final sync = ref.watch(dbSyncServiceProvider);
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.folder_outlined),
          title: const Text('Папка данных'),
          subtitle: FutureBuilder<Directory>(
            future: sync.dbDir(),
            builder: (context, snap) => Text(
              snap.hasData
                  ? '${snap.data!.path}\n'
                      'В ней лежат taskflow.sqlite и резервные копии. '
                      'Укажите синхронизируемую папку (Syncthing и т.п.) — '
                      'изменения подхватываются сами.'
                  : '…',
            ),
          ),
          isThreeLine: true,
          onTap: () => _changeDir(sync),
        ),
        if (Platform.isAndroid)
          ListTile(
            leading: const Icon(Icons.lock_open),
            title: const Text('Доступ ко всем файлам'),
            subtitle: FutureBuilder<bool>(
              future: StorageAccess.isGranted(),
              builder: (context, snap) => Text(
                snap.data == true
                    ? 'Предоставлен: можно использовать любую папку '
                        'общего хранилища (например, синхронизируемую)'
                    : 'Не предоставлен: без него доступна только папка '
                        'приложения. Нажмите, чтобы открыть системный '
                        'экран доступа (включите тумблер для TaskFlow)',
              ),
            ),
            onTap: () async {
              await StorageAccess.request();
              if (mounted) setState(() {}); // обновить статус
            },
          ),
        ListTile(
          leading: const Icon(Icons.backup_outlined),
          title: const Text('Создать резервную копию'),
          subtitle: Text(_status ??
              (sync.lastExternalReload != null
                  ? 'Внешняя версия подхвачена: '
                      '${fmtDt(sync.lastExternalReload)}'
                  : 'Автокопии: 5 последних, ротация при запуске')),
          onTap: () async {
            final backup = await sync.backupNow();
            if (mounted) {
              setState(() => _status = 'Копия создана: ${backup.path}');
            }
          },
        ),
        ListTile(
          leading: const Icon(Icons.restore),
          title: const Text('Восстановить из резервной копии'),
          subtitle:
              const Text('Текущие данные будут заменены выбранной копией'),
          onTap: () => _restore(sync),
        ),
        ListTile(
          leading: const Icon(Icons.health_and_safety_outlined),
          title: const Text('Проверить доступность БД'),
          subtitle: const Text(
              'Папка, права записи, файл базы, соединение — если задачи не сохраняются, начните отсюда'),
          onTap: () => _diagnose(sync),
        ),
      ],
    );
  }

  Future<void> _diagnose(DbSyncService sync) async {
    final report = await sync.diagnose();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('Диагностика базы данных'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final e in report.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('${e.key}: ${e.value}'),
                ),
            ],
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(dctx).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _changeDir(DbSyncService sync) async {
    final current = (await sync.dbDir()).path;
    if (!mounted) return;
    final result = await showDbDirDialog(context, ref);
    if (!mounted || result == null) return;
    final status =
        await applyDbDirChoice(context, ref, result, currentPath: current);
    if (!mounted || status == null) return;
    setState(() => _status = status);
    // Дублируем заметным SnackBar: раньше ошибка уходила только в подпись
    // плитки резервного копирования, и пользователь её не видел.
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(status), duration: const Duration(seconds: 6)),
    );
  }

  Future<void> _restore(DbSyncService sync) async {
    final backups = await sync.listBackups();
    if (!mounted) return;
    if (backups.isEmpty) {
      setState(() => _status = 'Резервных копий нет');
      return;
    }
    String fmtName(File f) {
      final dt = f.lastModifiedSync();
      return '${f.uri.pathSegments.last} — ${fmtDt(dt)}';
    }

    final chosen = await showDialog<File>(
      context: context,
      builder: (dctx) => SimpleDialog(
        title: const Text('Выберите копию'),
        children: [
          for (final b in backups)
            SimpleDialogOption(
              onPressed: () => Navigator.of(dctx).pop(b),
              child: Text(fmtName(b)),
            ),
        ],
      ),
    );
    if (chosen == null || !mounted) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('Восстановление'),
        content: Text('Текущие данные будут заменены копией '
            '${chosen.uri.pathSegments.last}. Перед этим будет создана '
            'страховочная копия текущего состояния.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dctx).pop(true),
            child: const Text('Восстановить'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await sync.restoreFromBackup(chosen);
      if (mounted) {
        setState(
            () => _status = 'Восстановлено из ${chosen.uri.pathSegments.last}');
      }
    } catch (e) {
      if (mounted) setState(() => _status = 'Ошибка восстановления: $e');
    }
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader(this.title);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(title,
          style: Theme.of(context)
              .textTheme
              .labelLarge
              ?.copyWith(color: Theme.of(context).colorScheme.primary)),
    );
  }
}

class _SliderSetting extends StatefulWidget {
  final IconData icon;
  final String label;
  final double value;
  final double min;
  final double max;
  final int? divisions;
  final ValueChanged<double> onSaved;

  const _SliderSetting({
    required this.icon,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    this.divisions,
    required this.onSaved,
  });

  @override
  State<_SliderSetting> createState() => _SliderSettingState();
}

class _SliderSettingState extends State<_SliderSetting> {
  late double _value = widget.value;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(widget.icon),
      title: Text(widget.label),
      subtitle: Slider(
        value: _value,
        min: widget.min,
        max: widget.max,
        divisions: widget.divisions,
        onChanged: (v) => setState(() => _value = v),
        onChangeEnd: widget.onSaved,
      ),
      trailing: Text(_value.toStringAsFixed(1)),
    );
  }
}
