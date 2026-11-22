import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// FR-10: доступ к общему хранилищу для кастомной папки данных на Android.
///
/// Scoped storage (Android 11+, API 30+) ограничивает запись в произвольные
/// папки; для неё нужен специальный доступ «Все файлы»
/// (`MANAGE_EXTERNAL_STORAGE`), который пользователь вручную включает в
/// системных настройках — [request] открывает нужный экран (реализация —
/// MethodChannel `taskflow/storage` в MainActivity.kt, без внешних
/// плагинов). На Android 8–10 достаточно обычного runtime-разрешения
/// `WRITE_EXTERNAL_STORAGE`. На десктопе доступ считается предоставленным.
class StorageAccess {
  static const _channel = MethodChannel('taskflow/storage');

  /// Предоставлен ли доступ к общему хранилищу.
  static Future<bool> isGranted() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('isStorageAccessGranted') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Запросить доступ. На Android 11+ открывает системный экран «Доступ ко
  /// всем файлам» для TaskFlow (пользователь включает тумблер и
  /// возвращается), на Android 8–10 показывает стандартный диалог.
  /// Возвращает итоговый статус после возврата пользователя.
  static Future<bool> request() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('requestStorageAccess') ??
          false;
    } catch (_) {
      return false;
    }
  }
}
