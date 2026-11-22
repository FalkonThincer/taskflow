// Мост 0.5.x API (legacy): новые major-версии плагинов переведены на
// nativeapi, классический API сохранён в legacy.dart как переходный слой.
// ignore_for_file: deprecated_member_use
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:tray_manager/legacy.dart';
import 'package:window_manager/legacy.dart';

/// FR-8.4: закрытие окна сворачивает приложение в трей (Windows/Linux),
/// чтобы встроенный планировщик продолжал показывать напоминания.
///
/// Меню трея (правая кнопка): «Открыть», «Новая задача», «Режим отладки»
/// (чекбокс), «Выход». Клик левой кнопкой по значку показывает окно.
///
/// Контроллер UI-free: колбэки [onQuickAdd], [isDebugMode], [setDebugMode]
/// подключает слой приложения (app.dart).
class TrayController with WindowListener, TrayListener {
  TrayController._();

  static final TrayController instance = TrayController._();

  bool _initialized = false;
  bool _enabled = false;

  /// «Новая задача» из трея: показать окно и открыть редактор создания.
  Future<void> Function()? onQuickAdd;

  /// Состояние режима отладки (чекбокс в меню) и его переключение.
  Future<bool> Function()? isDebugMode;
  Future<void> Function(bool enabled)? setDebugMode;

  bool get enabled => _enabled;

  bool get _isDesktop =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// Инициализация из main(): перехват закрытия + значок в трее.
  Future<void> init({required bool enabled}) async {
    if (_initialized || !_isDesktop) return;
    _initialized = true;
    try {
      await windowManager.ensureInitialized();
      windowManager.addListener(this);
      trayManager.addListener(this);
      await _setupTrayIcon();
      await _rebuildMenu();
      await setEnabled(enabled);
    } catch (e) {
      // Без системного трея (часть Linux-окружений) перехват закрытия
      // опасен: скрытое окно будет недоступно — не включаем.
      debugPrint('[tray] недоступен, перехват закрытия отключён: $e');
      _enabled = false;
    }
  }

  /// Включить/выключить поведение «закрытие → трей» на лету (настройки).
  Future<void> setEnabled(bool enabled) async {
    if (!_initialized || !_isDesktop) return;
    _enabled = enabled;
    await windowManager.setPreventClose(enabled);
  }

  Future<void> _rebuildMenu() async {
    // Состояние чекбокса не должно ронять меню: при ошибке чтения
    // показываем меню с выключенным чекбоксом.
    var debugOn = false;
    try {
      debugOn = isDebugMode != null ? await isDebugMode!() : false;
    } catch (e) {
      debugPrint('[tray] не удалось прочитать режим отладки: $e');
    }
    await trayManager.setContextMenu(Menu(items: [
      MenuItem(key: 'show', label: 'Открыть TaskFlow'),
      MenuItem(key: 'quick_add', label: 'Новая задача'),
      MenuItem.separator(),
      MenuItem.checkbox(
        key: 'debug_mode',
        label: 'Режим отладки',
        checked: debugOn,
      ),
      MenuItem.separator(),
      MenuItem(key: 'quit', label: 'Выход'),
    ]));
  }

  Future<void> _setupTrayIcon() async {
    String? iconPath;
    if (Platform.isWindows) {
      // Релизная сборка: ассет лежит рядом с exe в data/flutter_assets.
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final bundled = p.join(exeDir, 'data', 'flutter_assets', 'assets',
          'icon', 'tray_icon.ico');
      if (File(bundled).existsSync()) {
        iconPath = bundled;
      } else {
        // Режим отладки (flutter run): берём иконку из исходников.
        final debugPath = p.join(
            Directory.current.path, 'assets', 'icon', 'tray_icon.ico');
        if (File(debugPath).existsSync()) iconPath = debugPath;
      }
    } else {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final bundled = p.join(exeDir, 'data', 'flutter_assets', 'assets',
          'icon', 'taskflow_icon.png');
      if (File(bundled).existsSync()) iconPath = bundled;
    }
    if (iconPath != null) {
      await trayManager.setIcon(iconPath);
    }
    await trayManager.setToolTip('TaskFlow');
  }

  // ------------------------------------------------------- WindowListener

  @override
  void onWindowClose() async {
    if (!_enabled) return;
    // Закрытие окна = свернуть в трей, процесс продолжает работать
    // (встроенный таймер уведомлений жив).
    await windowManager.hide();
  }

  // -------------------------------------------------------- TrayListener

  @override
  void onTrayIconMouseDown() {
    _show();
  }

  @override
  void onTrayIconRightMouseDown() {
    // Явно показываем контекстное меню по правой кнопке. Меню должно
    // открыться даже при ошибке пересборки (whenComplete), иначе из трея
    // нельзя будет выйти.
    _rebuildMenu().whenComplete(() async {
      try {
        await trayManager.popUpContextMenu();
      } catch (e) {
        debugPrint('[tray] popUpContextMenu: $e');
      }
    });
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        _show();
      case 'quick_add':
        _quickAdd();
      case 'debug_mode':
        _toggleDebug();
      case 'quit':
        _quit();
    }
  }

  Future<void> _show() async {
    await windowManager.show();
    await windowManager.focus();
  }

  /// Показать окно по внешнему сигналу (второй экземпляр приложения,
  /// FR-8.4): если окно спрятано в трей — разворачиваем, иначе фокус.
  Future<void> showWindow() async {
    try {
      await _show();
    } catch (e) {
      debugPrint('[tray] showWindow: $e');
    }
  }

  Future<void> _quickAdd() async {
    await _show();
    if (onQuickAdd != null) await onQuickAdd!();
  }

  Future<void> _toggleDebug() async {
    if (setDebugMode == null || isDebugMode == null) return;
    final current = await isDebugMode!();
    await setDebugMode!(!current);
    await _rebuildMenu();
  }

  Future<void> _quit() async {
    _enabled = false;
    await windowManager.setPreventClose(false);
    await windowManager.destroy();
  }
}
