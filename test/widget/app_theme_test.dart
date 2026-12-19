import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/app/app.dart';

void main() {
  test('единая тема фиксирует AppBar в светлом и тёмном режимах', () {
    for (final brightness in Brightness.values) {
      final theme = buildTaskflowTheme(brightness);

      expect(theme.appBarTheme.backgroundColor, theme.colorScheme.surface);
      expect(theme.appBarTheme.scrolledUnderElevation, 0);
      expect(theme.appBarTheme.surfaceTintColor, Colors.transparent);
    }
  });
}
