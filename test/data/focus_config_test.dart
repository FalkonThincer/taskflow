import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/tasks_repository.dart';

void main() {
  group('focusConfigFromSettings', () {
    test('по умолчанию использует коэффициент срочности 1', () {
      final cfg = focusConfigFromSettings(const {});
      expect(cfg.urgencyFactor, 1);
      expect(cfg.priorityWeight, 10);
      expect(cfg.effortPenaltyPerPoint, 1);
    });

    test('старый вес срочности преобразуется делением на 25', () {
      expect(
        focusConfigFromSettings(const {'focus_urgency_weight': '25'})
            .urgencyFactor,
        1,
      );
      expect(
        focusConfigFromSettings(const {'focus_urgency_weight': '50'})
            .urgencyFactor,
        2,
      );
    });

    test('новый коэффициент имеет приоритет над старым весом', () {
      final cfg = focusConfigFromSettings(const {
        'focus_urgency_factor': '0.6',
        'focus_urgency_weight': '50',
      });
      expect(cfg.urgencyFactor, closeTo(0.6, 1e-12));
    });
  });
}
