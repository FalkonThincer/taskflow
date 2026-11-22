import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/tasks_repository.dart';
import '../common/task_widgets.dart';
import '../settings/db_dir_dialog.dart';

/// Стартовый экран (FR-1): быстрый захват + фокус-карточка.
class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  @override
  void initState() {
    super.initState();
    // FR-10: при первом запуске спросить рабочую папку данных.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) maybeAskDataDirOnFirstRun(context, ref);
    });
  }

  @override
  Widget build(BuildContext context) {
    final focus = ref.watch(focusTaskProvider);
    // Автофокус поднимает клавиатуру и закрывает фокус-карточку —
    // только на десктопе, где клавиатура экран не съедает (§5.4).
    final isDesktop =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    return Scaffold(
      body: SafeArea(
        // Скролл: на маленьких экранах (телефон, узкое окно) колонка
        // не должна переполняться, а прокручиваться.
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        FocusCard(task: focus),
                        const SizedBox(height: 24),
                        QuickInputField(autofocus: isDesktop),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
