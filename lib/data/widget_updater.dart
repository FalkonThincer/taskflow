import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:home_widget/home_widget.dart';

/// Обновление Android-виджета рабочего стола (фокус-задача).
/// На прочих платформах — no-op.
class WidgetUpdater {
  static const _androidName = 'TaskflowWidgetProvider';

  /// Передать заголовок фокус-задачи в виджет и попросить перерисоваться.
  static Future<void> updateFocusTitle(String? title) async {
    if (!Platform.isAndroid) return;
    try {
      await HomeWidget.saveWidgetData<String>(
          'focus_title', title ?? 'Нет фокус-задачи');
      await HomeWidget.updateWidget(androidName: _androidName);
    } catch (e) {
      debugPrint('[widget] не удалось обновить виджет: $e');
    }
  }
}
