import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// FR-8: оптимизация батареи на Android. В режиме Doze система откладывает
/// alarm'ы, и напоминания приходят с опозданием. Исключение приложения из
/// оптимизации решает это; диалог открывается нативно (MainActivity.kt).
class BatteryOptimization {
  static const _channel = MethodChannel('taskflow/battery');

  /// true, если приложение уже исключено из оптимизации батареи.
  /// На десктопе — всегда true (понятие неприменимо).
  static Future<bool> isIgnoring() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>(
              'isIgnoringBatteryOptimizations') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Открывает системный диалог исключения из оптимизации.
  static Future<void> requestExemption() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('requestIgnoreBatteryOptimizations');
    } catch (_) {}
  }
}
