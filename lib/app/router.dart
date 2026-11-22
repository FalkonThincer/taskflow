import 'package:go_router/go_router.dart';

import '../features/archive/archive_page.dart';
import '../features/calendar/calendar_page.dart';
import '../features/home/home_page.dart';
import '../features/pools/pool_view.dart';
import '../features/pools/pools_page.dart';
import '../features/settings/settings_page.dart';
import '../features/task_edit/task_edit_page.dart';
import '../ui/adaptive/app_scaffold.dart';

final appRouter = GoRouter(
  initialLocation: '/',
  routes: [
    StatefulShellRoute.indexedStack(
      builder: (context, state, shell) => AppScaffold(shell: shell),
      branches: [
        StatefulShellBranch(routes: [
          GoRoute(path: '/', builder: (_, __) => const HomePage()),
        ]),
        StatefulShellBranch(routes: [
          GoRoute(
            path: '/pools',
            builder: (_, __) => const PoolsPage(),
            routes: [
              GoRoute(
                path: 'inbox',
                builder: (_, __) => const PoolView(config: PoolConfig.inbox()),
              ),
              GoRoute(
                path: 'tag/:id',
                builder: (_, state) =>
                    PoolView(config: PoolConfig.tag(state.pathParameters['id']!)),
              ),
              GoRoute(
                path: 'project/:id',
                builder: (_, state) => PoolView(
                    config: PoolConfig.project(state.pathParameters['id']!)),
              ),
            ],
          ),
        ]),
        StatefulShellBranch(routes: [
          GoRoute(path: '/calendar', builder: (_, __) => const CalendarPage()),
        ]),
        StatefulShellBranch(routes: [
          GoRoute(path: '/archive', builder: (_, __) => const ArchivePage()),
        ]),
        StatefulShellBranch(routes: [
          GoRoute(path: '/settings', builder: (_, __) => const SettingsPage()),
        ]),
      ],
    ),
    // Полный редактор — отдельный маршрут; окно задачи открывается
    // диалогом (showTaskDialog) поверх текущего экрана.
    GoRoute(
      path: '/task/:id/edit',
      builder: (_, state) => TaskEditPage(id: state.pathParameters['id']!),
    ),
  ],
);
