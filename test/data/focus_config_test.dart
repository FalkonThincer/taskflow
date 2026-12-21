import 'package:flutter_test/flutter_test.dart';
import 'package:taskflow/data/db/database.dart';
import 'package:taskflow/data/tasks_repository.dart';
import 'package:taskflow/domain/models.dart';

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

  test('единый движок учитывает настройки, проект, теги и offset', () {
    final created = DateTime(2026, 1, 1);
    final now = DateTime(2026, 12, 1);
    final strong = TaskItem(
      id: 'strong',
      title: 'Сильная',
      priority: 5,
      createdAt: created,
      updatedAt: created,
    );
    final pooled = TaskItem(
      id: 'pooled',
      title: 'Из пула',
      priority: 1,
      projectId: 'p1',
      createdAt: created,
      updatedAt: created,
    ).applyBoost(5, now.add(const Duration(days: 1)));
    final projects = [
      const Project(
          id: 'p1',
          name: 'Проект',
          archived: false,
          createdAt: 0,
          scoreBonus: 20,
          sortIndex: 0),
    ];
    final tags = [
      const Tag(
          id: 't1', name: 'Тег', createdAt: 0, scoreBonus: 20, sortIndex: 0),
    ];

    final queue = rankFocusTasks(
      tasks: [strong, pooled],
      settings: const {'focus_priority_weight': '10'},
      projects: projects,
      tags: tags,
      links: [const TaskTag(taskId: 'pooled', tagId: 't1')],
      now: now,
    );

    expect(queue.first.id, 'pooled');
    expect(queue.first.poolBonus, 40);
  });
}
