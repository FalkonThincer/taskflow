import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/tasks_repository.dart';
import '../../features/palette/command_palette.dart';

/// Адаптивный каркас (ARCHITECTURE.md, §5.4): на широких экранах — NavigationRail,
/// на телефоне — нижняя NavigationBar. Состав разделов одинаков.
///
/// Поверх каркаса:
/// - Ctrl+K — командная палитра (поиск задач и переходов);
/// - правый клик по окну при включённом режиме отладки (меню трея) —
///   дебаг-меню (эмуляция экрана телефона).
class AppScaffold extends ConsumerWidget {
  final StatefulNavigationShell shell;

  const AppScaffold({super.key, required this.shell});

  static const _destinations = [
    (icon: Icons.bolt_outlined, selected: Icons.bolt, label: 'Фокус'),
    (icon: Icons.folder_outlined, selected: Icons.folder, label: 'Пулы'),
    (icon: Icons.calendar_month_outlined, selected: Icons.calendar_month, label: 'Календарь'),
    (icon: Icons.archive_outlined, selected: Icons.archive, label: 'Архив'),
    (icon: Icons.settings_outlined, selected: Icons.settings, label: 'Настройки'),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings =
        ref.watch(settingsProvider).value ?? const <String, String>{};
    // Дебаг-функции (эмуляция экрана телефона) существуют только на
    // десктопе: настройки синхронизируются между устройствами, поэтому
    // debug_mode=1 может приехать на телефон из общей БД — там кнопку
    // и ПКМ-меню не показываем.
    final isDesktop =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    final debugMode = isDesktop && settings['debug_mode'] == '1';
    final phoneEmulation = settings['phone_emulation'] == '1';

    Widget body = LayoutBuilder(builder: (context, constraints) {
      final wide = constraints.maxWidth >= 720;
      if (wide) {
        return Scaffold(
          body: Row(
            children: [
              NavigationRail(
                selectedIndex: shell.currentIndex,
                onDestinationSelected: _go,
                labelType: NavigationRailLabelType.all,
                destinations: [
                  for (final d in _destinations)
                    NavigationRailDestination(
                      icon: Icon(d.icon),
                      selectedIcon: Icon(d.selected),
                      label: Text(d.label),
                    ),
                ],
              ),
              const VerticalDivider(width: 1),
              Expanded(child: shell),
            ],
          ),
        );
      }
      return Scaffold(
        body: shell,
        bottomNavigationBar: NavigationBar(
          selectedIndex: shell.currentIndex,
          onDestinationSelected: _go,
          destinations: [
            for (final d in _destinations)
              NavigationDestination(
                icon: Icon(d.icon),
                selectedIcon: Icon(d.selected),
                label: d.label,
              ),
          ],
        ),
      );
    });

    // Ctrl+K — палитра. TextField не перехватывает сочетания с Ctrl,
    // поэтому ввод в полях не страдает.
    body = CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            showCommandPalette(context),
      },
      child: Focus(autofocus: true, child: body),
    );

    if (debugMode) {
      body = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapDown: (d) => _showDebugMenu(
            context, ref, d.globalPosition, phoneEmulation),
        child: body,
      );
      // Видимая кнопка дебаг-функции: эмуляция экрана телефона.
      // (ПКМ-меню остаётся, но кнопка не требует его знания.)
      body = Stack(
        children: [
          body,
          Positioned(
            right: 12,
            bottom: 88,
            child: FloatingActionButton.small(
              heroTag: 'debug_phone',
              tooltip: 'Эмуляция экрана телефона',
              backgroundColor: phoneEmulation
                  ? Theme.of(context).colorScheme.primary
                  : null,
              onPressed: () => ref
                  .read(settingsRepositoryProvider)
                  .set('phone_emulation', phoneEmulation ? '0' : '1'),
              child: const Icon(Icons.smartphone),
            ),
          ),
        ],
      );
    }
    return body;
  }

  void _showDebugMenu(BuildContext context, WidgetRef ref,
      Offset position, bool phoneEmulation) async {
    final value = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
          position.dx, position.dy, position.dx, position.dy),
      items: [
        CheckedPopupMenuItem(
          value: 'phone_emulation',
          checked: phoneEmulation,
          child: const Text('Эмуляция экрана телефона'),
        ),
      ],
    );
    if (value == 'phone_emulation') {
      await ref
          .read(settingsRepositoryProvider)
          .set('phone_emulation', phoneEmulation ? '0' : '1');
    }
  }

  void _go(int index) => shell.goBranch(
        index,
        initialLocation: index == shell.currentIndex,
      );
}
