import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../domain/models.dart';
import '../../domain/quick_parse.dart';
import '../../domain/recurrence.dart';
import '../tasks_repository.dart';

/// Локальный HTTP API для внешних интеграций (ARCHITECTURE.md, FR-11).
///
/// - слушает ТОЛЬКО loopback (127.0.0.1), внешний доступ — задача внешнего
///   прокси/плагина (ARCHITECTURE.md, FR-11);
/// - авторизация: заголовок `Authorization: Bearer <token>`;
/// - REST: `POST /v1/tasks`, `GET /v1/tasks`, `GET /v1/focus`,
///   `POST /v1/tasks/{id}/done`;
/// - MCP: `POST /mcp` — JSON-RPC 2.0 (initialize, tools/list, tools/call)
///   с инструментами add_task, update_task, list_tasks, get_focus,
///   complete_task. Stdio-транспорт при необходимости реализуется внешним
///   адаптером.
final apiServerProvider = Provider<ApiServer>((ref) {
  final svc = ApiServer(ref);
  ref.onDispose(svc.dispose);
  return svc;
});

class ApiServer {
  ApiServer(this._ref);

  static const defaultPort = 17853;
  static const kEnabled = 'api_enabled';
  static const kPort = 'api_port';
  static const kToken = 'api_token';

  final Ref _ref;
  HttpServer? _server;

  /// Последняя ошибка запуска (для отображения в настройках).
  String? lastError;

  bool get isRunning => _server != null;

  int get port => _server?.port ?? configuredPort;

  // ---------------------------------------------------------------- config

  bool get enabled => _ref.read(sharedPrefsProvider).getBool(kEnabled) ?? false;

  int get configuredPort =>
      _ref.read(sharedPrefsProvider).getInt(kPort) ?? defaultPort;

  String get token => _ref.read(sharedPrefsProvider).getString(kToken) ?? '';

  /// Токен создаётся один раз при первом включении; можно перегенерировать.
  Future<String> ensureToken() async {
    final prefs = _ref.read(sharedPrefsProvider);
    var t = prefs.getString(kToken);
    if (t == null || t.isEmpty) {
      t = const Uuid().v4();
      await prefs.setString(kToken, t);
    }
    return t;
  }

  Future<String> regenerateToken() async {
    final t = const Uuid().v4();
    await _ref.read(sharedPrefsProvider).setString(kToken, t);
    return t;
  }

  Future<void> setEnabled(bool value) async {
    await _ref.read(sharedPrefsProvider).setBool(kEnabled, value);
    if (value) await ensureToken();
    await applyConfig();
  }

  Future<void> setPort(int value) async {
    await _ref.read(sharedPrefsProvider).setInt(kPort, value);
    await applyConfig();
  }

  /// Применить конфигурацию: запустить/перезапустить/остановить сервер.
  Future<void> applyConfig() async {
    await stop();
    lastError = null;
    if (!enabled) return;
    try {
      final server =
          await HttpServer.bind(InternetAddress.loopbackIPv4, configuredPort);
      _server = server;
      lastError = null;
      debugPrint('[api] слушаю http://127.0.0.1:${server.port}');
      unawaited(_serve(server));
    } catch (e) {
      lastError = '$e';
      debugPrint('[api] не удалось запуститься: $e');
    }
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    if (s != null) await s.close(force: true);
  }

  void dispose() => unawaited(stop());

  // ---------------------------------------------------------------- serving

  Future<void> _serve(HttpServer server) async {
    await for (final req in server) {
      try {
        await _handle(req);
      } catch (e) {
        _json(req, 500, {'error': '$e'});
      }
    }
  }

  bool _authorized(HttpRequest req) {
    final header = req.headers.value('authorization') ?? '';
    return token.isNotEmpty && header == 'Bearer $token';
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method.toUpperCase();

    // Единственный эндпоинт без авторизации — проверка живости.
    if (method == 'GET' && path == '/v1/health') {
      return _json(req, 200, {'ok': true, 'app': 'taskflow'});
    }
    if (!_authorized(req)) {
      return _json(
          req, 401, {'error': 'Требуется Authorization: Bearer <token>'});
    }

    if (method == 'POST' && path == '/mcp') return _handleMcp(req);
    if (method == 'POST' && path == '/v1/tasks') return _createTask(req);
    if (method == 'GET' && path == '/v1/tasks') return _listTasks(req);
    if (method == 'GET' && path == '/v1/focus') return _getFocus(req);
    final doneMatch = RegExp(r'^/v1/tasks/([^/]+)/done$').firstMatch(path);
    if (method == 'POST' && doneMatch != null) {
      return _completeTask(req, doneMatch.group(1)!);
    }
    return _json(req, 404, {'error': 'Неизвестный эндпоинт: $method $path'});
  }

  // ---------------------------------------------------------------- REST

  TasksRepository get _repo => _ref.read(tasksRepositoryProvider);

  Future<void> _createTask(HttpRequest req) async {
    final body = await _readJson(req);
    if (body == null) {
      return _json(req, 400, {'error': 'Тело запроса — JSON-объект'});
    }
    final rawTitle = body['title'];
    if (rawTitle is! String || rawTitle.trim().isEmpty) {
      return _json(req, 400, {'error': 'Поле title обязательно'});
    }
    // Строка title пропускается через парсер быстрого ввода (FR-1.1),
    // явные поля JSON имеют приоритет над распознанными.
    final parsed = parseQuickInput(rawTitle, DateTime.now());
    final id = await _repo.createTask(
      title: parsed.title.isEmpty ? rawTitle.trim() : parsed.title,
      notes: body['notes'] as String? ?? '',
      priority: _intOr(body['priority']) ?? parsed.priority ?? 3,
      effort: _intOr(body['effort']) ?? parsed.effort ?? 3,
      deadline: _dateOr(body['deadline']) ?? parsed.deadline,
      scheduledAt: _dateOr(body['scheduledAt']) ?? parsed.scheduledAt,
      projectName: body['project'] as String? ?? parsed.project,
      parentId: body['parentId'] as String?,
      tagNames: [
        ...parsed.tags,
        if (body['tags'] is List) ...(body['tags'] as List).whereType<String>(),
      ],
    );
    // durationMin в createTask не входит — применяем отдельным обновлением.
    final durationMin = _intOr(body['durationMin']);
    if (durationMin != null) {
      final all = await _repo.getAll();
      final matches = all.where((t) => t.id == id);
      if (matches.isNotEmpty) {
        await _repo.updateTask(matches.first.copyWith(durationMin: durationMin),
            tagNames: null);
      }
    }
    return _json(req, 201, {'id': id});
  }

  Future<void> _listTasks(HttpRequest req) async {
    final all = await _repo.getAll();
    final active = all.where((t) => t.status == TaskStatus.active).toList();
    final result = <Map<String, Object?>>[];
    for (final t in active) {
      result.add(await _taskJson(t));
    }
    return _json(req, 200, {'tasks': result});
  }

  Future<void> _getFocus(HttpRequest req) async {
    final task = await _focusTask();
    if (task == null) return _json(req, 200, {'task': null});
    return _json(req, 200, {'task': await _taskJson(task)});
  }

  Future<TaskItem?> _focusTask() async {
    final all = await _repo.getAll();
    final active = all.where((t) => t.status == TaskStatus.active).toList();
    final db = _repo.db;
    final settingsRows = await db.select(db.settings).get();
    final queue = rankFocusTasks(
      tasks: active,
      settings: {for (final r in settingsRows) r.key: r.value},
      projects: await db.select(db.projects).get(),
      tags: await db.select(db.tags).get(),
      links: await db.select(db.taskTags).get(),
      now: DateTime.now(),
    );
    return queue.isEmpty ? null : queue.first;
  }

  Future<void> _completeTask(HttpRequest req, String id) async {
    final all = await _repo.getAll();
    final matches = all.where((t) => t.id == id);
    if (matches.isEmpty) {
      return _json(req, 404, {'error': 'Задача не найдена'});
    }
    try {
      await _repo.completeTask(id);
    } on StateError catch (e) {
      // Активные потомки (FR-4): через API закрыть можно только каскадно
      // осознанно — поэтому просто сообщаем о блокировке.
      return _json(req, 409, {'error': e.message});
    }
    return _json(req, 200, {'ok': true});
  }

  // ---------------------------------------------------------------- MCP

  static const _mcpTools = [
    {
      'name': 'add_task',
      'description': 'Создать задачу. title обязателен и поддерживает '
          'быстрый синтаксис (!1-5 приоритет, ~1-5 трудоёмкость, #тег, '
          '@проект, даты вида "завтра 18:00").',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'title': {'type': 'string'},
          'notes': {'type': 'string'},
          'priority': {'type': 'integer', 'minimum': 1, 'maximum': 5},
          'effort': {'type': 'integer', 'minimum': 1, 'maximum': 5},
          'deadline': {'type': 'string', 'format': 'date-time'},
          'scheduledAt': {'type': 'string', 'format': 'date-time'},
          'project': {'type': 'string'},
          'parentId': {'type': 'string'},
          'tags': {
            'type': 'array',
            'items': {'type': 'string'},
          },
        },
        'required': ['title'],
      },
    },
    {
      'name': 'update_task',
      'description': 'Частично обновить задачу по id. Незаданные поля '
          'сохраняются. null очищает deadline, scheduledAt, project, '
          'parentId и recurrenceUnit; tags заменяет список тегов целиком.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'id': {'type': 'string'},
          'title': {'type': 'string'},
          'notes': {'type': 'string'},
          'priority': {'type': 'integer', 'minimum': 1, 'maximum': 5},
          'effort': {'type': 'integer', 'minimum': 1, 'maximum': 5},
          'deadline': {
            'type': ['string', 'null'],
            'format': 'date-time',
          },
          'scheduledAt': {
            'type': ['string', 'null'],
            'format': 'date-time',
          },
          'allDay': {'type': 'boolean'},
          'project': {
            'type': ['string', 'null']
          },
          'parentId': {
            'type': ['string', 'null']
          },
          'tags': {
            'type': 'array',
            'items': {'type': 'string'},
          },
          'recurrenceUnit': {
            'type': ['string', 'null'],
            'enum': ['day', 'week', 'month', 'year', null],
          },
          'recurrenceInterval': {'type': 'integer', 'minimum': 1},
        },
        'required': ['id'],
      },
    },
    {
      'name': 'list_tasks',
      'description': 'Список активных задач общего пула.',
      'inputSchema': {'type': 'object', 'properties': {}},
    },
    {
      'name': 'get_focus',
      'description': 'Текущая фокус-задача — вершина фокус-очереди (FR-6).',
      'inputSchema': {'type': 'object', 'properties': {}},
    },
    {
      'name': 'complete_task',
      'description': 'Закрыть задачу по id. Если есть активные потомки — '
          'вернёт ошибку (закрывайте потомков первыми).',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'id': {'type': 'string'},
        },
        'required': ['id'],
      },
    },
  ];

  Future<void> _handleMcp(HttpRequest req) async {
    final body = await _readJson(req);
    if (body == null) {
      return _json(req, 400, _rpcError(null, -32700, 'Parse error'));
    }
    final id = body['id'];
    final method = body['method'] as String? ?? '';
    final isNotification = !body.containsKey('id');

    Object? result;
    Map<String, Object?>? error;
    switch (method) {
      case 'initialize':
        result = {
          'protocolVersion':
              '${(body['params'] as Map?)?['protocolVersion'] ?? '2025-03-26'}',
          'capabilities': {
            'tools': {'listChanged': false},
          },
          'serverInfo': {'name': 'taskflow', 'version': '1.0.0'},
        };
      case 'notifications/initialized':
      case 'initialized':
        break; // подтверждение не требуется
      case 'ping':
        result = <String, Object?>{};
      case 'tools/list':
        result = {'tools': _mcpTools};
      case 'tools/call':
        final params = body['params'] as Map<String, Object?>? ?? {};
        result = await _callTool(
          params['name'] as String? ?? '',
          (params['arguments'] as Map?)?.cast<String, Object?>() ?? {},
        );
      default:
        error = _rpcErrorBody(-32601, 'Method not found: $method');
    }

    if (isNotification) {
      req.response.statusCode = 202;
      return req.response.close();
    }
    if (error != null) {
      return _json(req, 200, {'jsonrpc': '2.0', 'id': id, 'error': error});
    }
    return _json(req, 200, {'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  Map<String, Object?> _rpcErrorBody(int code, String message) =>
      {'code': code, 'message': message};

  Map<String, Object?> _rpcError(Object? id, int code, String message) =>
      {'jsonrpc': '2.0', 'id': id, 'error': _rpcErrorBody(code, message)};

  Future<Map<String, Object?>> _callTool(
      String name, Map<String, Object?> args) async {
    try {
      switch (name) {
        case 'add_task':
          final parsed =
              parseQuickInput('${args['title'] ?? ''}', DateTime.now());
          if (parsed.title.trim().isEmpty &&
              '${args['title'] ?? ''}'.trim().isEmpty) {
            throw ArgumentError('Поле title обязательно');
          }
          final id = await _repo.createTask(
            title:
                parsed.title.isEmpty ? '${args['title']}'.trim() : parsed.title,
            notes: args['notes'] as String? ?? '',
            priority: _intOr(args['priority']) ?? parsed.priority ?? 3,
            effort: _intOr(args['effort']) ?? parsed.effort ?? 3,
            deadline: _dateOr(args['deadline']) ?? parsed.deadline,
            scheduledAt: _dateOr(args['scheduledAt']) ?? parsed.scheduledAt,
            projectName: args['project'] as String? ?? parsed.project,
            parentId: args['parentId'] as String?,
            tagNames: [
              ...parsed.tags,
              if (args['tags'] is List)
                ...(args['tags'] as List).whereType<String>(),
            ],
          );
          return _toolResult({'id': id});
        case 'update_task':
          final task = await _updateTask(args);
          return _toolResult({'task': await _taskJson(task)});
        case 'list_tasks':
          final all = await _repo.getAll();
          final active =
              all.where((t) => t.status == TaskStatus.active).toList();
          final tasks = <Map<String, Object?>>[];
          for (final t in active) {
            tasks.add(await _taskJson(t));
          }
          return _toolResult({'tasks': tasks});
        case 'get_focus':
          final task = await _focusTask();
          return _toolResult(
              {'task': task == null ? null : await _taskJson(task)});
        case 'complete_task':
          final id = args['id'] as String? ?? '';
          final all = await _repo.getAll();
          if (!all.any((t) => t.id == id)) {
            throw ArgumentError('Задача не найдена: $id');
          }
          await _repo.completeTask(id);
          return _toolResult({'ok': true});
        default:
          return {
            'isError': true,
            'content': [
              {'type': 'text', 'text': 'Неизвестный инструмент: $name'},
            ],
          };
      }
    } catch (e) {
      return {
        'isError': true,
        'content': [
          {'type': 'text', 'text': '$e'},
        ],
      };
    }
  }

  Map<String, Object?> _toolResult(Map<String, Object?> payload) => {
        'content': [
          {
            'type': 'text',
            'text': const JsonEncoder.withIndent('  ').convert(payload)
          },
        ],
      };

  // ---------------------------------------------------------------- helpers

  /// Частичное обновление MCP: отсутствующие ключи сохраняют старые значения,
  /// явный null/пустая строка очищает nullable-поля. Все доменные правила
  /// (циклы, наследование, дедлайн/событие, повторения) выполняет репозиторий.
  Future<TaskItem> _updateTask(Map<String, Object?> args) async {
    final id = args['id'];
    if (id is! String || id.trim().isEmpty) {
      throw ArgumentError('Поле id обязательно');
    }
    const editableKeys = {
      'title',
      'notes',
      'priority',
      'effort',
      'deadline',
      'scheduledAt',
      'allDay',
      'project',
      'parentId',
      'tags',
      'recurrenceUnit',
      'recurrenceInterval',
    };
    if (!args.keys.any(editableKeys.contains)) {
      throw ArgumentError('Не переданы поля для обновления');
    }

    final all = await _repo.getAll();
    final matches = all.where((task) => task.id == id);
    if (matches.isEmpty) throw ArgumentError('Задача не найдена: $id');
    final current = matches.first;

    int? intField(String key, int min, int max) {
      if (!args.containsKey(key)) return null;
      final value = _intOr(args[key]);
      if (value == null || value < min || value > max) {
        throw ArgumentError('Поле $key должно быть целым числом $min–$max');
      }
      return value;
    }

    DateTime? dateField(String key) {
      final value = args[key];
      if (value == null || (value is String && value.trim().isEmpty)) {
        return null;
      }
      final parsed = _dateOr(value);
      if (parsed == null) {
        throw ArgumentError('Поле $key должно быть датой ISO 8601 или null');
      }
      return parsed;
    }

    var title = current.title;
    if (args.containsKey('title')) {
      final value = args['title'];
      if (value is! String || value.trim().isEmpty) {
        throw ArgumentError('Название задачи не может быть пустым');
      }
      title = value.trim();
    }
    var notes = current.notes;
    if (args.containsKey('notes')) {
      final value = args['notes'];
      if (value is! String) {
        throw ArgumentError('Поле notes должно быть строкой');
      }
      notes = value;
    }

    var deadline = current.deadline;
    var scheduledAt = current.scheduledAt;
    if (args.containsKey('deadline')) {
      deadline = dateField('deadline');
      // Указание обычного дедлайна превращает событие в обычную задачу.
      if (deadline != null && !args.containsKey('scheduledAt')) {
        scheduledAt = null;
      }
    }
    if (args.containsKey('scheduledAt')) {
      scheduledAt = dateField('scheduledAt');
      if (scheduledAt != null) deadline = null;
    }
    if (deadline != null && scheduledAt != null) {
      throw ArgumentError('Дедлайн и начало события взаимоисключающи');
    }

    var allDay = current.allDay;
    if (args.containsKey('allDay')) {
      final value = args['allDay'];
      if (value is! bool) {
        throw ArgumentError('Поле allDay должно быть boolean');
      }
      allDay = value;
    }

    var parentId = current.parentId;
    if (args.containsKey('parentId')) {
      final value = args['parentId'];
      if (value == null || (value is String && value.trim().isEmpty)) {
        parentId = null;
      } else if (value is String) {
        parentId = value.trim();
        if (parentId == id) {
          throw ArgumentError('Задача не может быть родителем самой себя');
        }
        if (!all.any((task) => task.id == parentId)) {
          throw ArgumentError('Родительская задача не найдена: $parentId');
        }
      } else {
        throw ArgumentError('Поле parentId должно быть строкой или null');
      }
    }

    var projectId = current.projectId;
    if (args.containsKey('project')) {
      final value = args['project'];
      if (value == null || (value is String && value.trim().isEmpty)) {
        projectId = null;
      } else if (value is String) {
        final name = value.trim();
        final projects = await _repo.db.select(_repo.db.projects).get();
        String? existingId;
        for (final project in projects) {
          if (project.name.toLowerCase() == name.toLowerCase()) {
            existingId = project.id;
            break;
          }
        }
        projectId = existingId ?? await _repo.createProject(name);
      } else {
        throw ArgumentError('Поле project должно быть строкой или null');
      }
    }

    List<String>? tagNames;
    if (args.containsKey('tags')) {
      final value = args['tags'];
      if (value is! List || value.any((tag) => tag is! String)) {
        throw ArgumentError('Поле tags должно быть массивом строк');
      }
      tagNames = value
          .cast<String>()
          .map((tag) => tag.trim())
          .where((tag) => tag.isNotEmpty)
          .toSet()
          .toList();
    }

    var recurrenceUnit = current.recurrenceUnit;
    if (args.containsKey('recurrenceUnit')) {
      final value = args['recurrenceUnit'];
      if (value == null || (value is String && value.isEmpty)) {
        recurrenceUnit = null;
      } else if (value is String) {
        try {
          recurrenceUnit = RecurrenceUnit.values.byName(value);
        } on ArgumentError {
          throw ArgumentError('Неизвестный recurrenceUnit: $value');
        }
      } else {
        throw ArgumentError('Поле recurrenceUnit должно быть строкой или null');
      }
    }

    await _repo.updateTask(
      current.copyWith(
        title: title,
        notes: notes,
        priority: intField('priority', 1, 5) ?? current.priority,
        effort: intField('effort', 1, 5) ?? current.effort,
        deadline: () => deadline,
        scheduledAt: () => scheduledAt,
        allDay: allDay,
        projectId: () => projectId,
        parentId: () => parentId,
        recurrenceUnit: () => recurrenceUnit,
        recurrenceInterval: intField('recurrenceInterval', 1, 1000) ??
            current.recurrenceInterval,
      ),
      tagNames: tagNames,
    );
    return (await _repo.getAll()).firstWhere((task) => task.id == id);
  }

  Future<Map<String, Object?>> _taskJson(TaskItem t) async {
    return {
      'id': t.id,
      'title': t.title,
      'notes': t.notes,
      'status': t.status.name,
      'priority': t.priority,
      'effort': t.effort,
      'deadline': t.deadline?.toIso8601String(),
      'scheduledAt': t.scheduledAt?.toIso8601String(),
      'durationMin': t.durationMin,
      'parentId': t.parentId,
      'projectId': t.projectId,
      'tags': await _repo.getTagNames(t.id),
      'createdAt': t.createdAt.toIso8601String(),
      'updatedAt': t.updatedAt.toIso8601String(),
    };
  }

  static int? _intOr(Object? v) =>
      v is int ? v : (v is String ? int.tryParse(v) : null);

  static DateTime? _dateOr(Object? v) {
    if (v is int) return DateTime.fromMillisecondsSinceEpoch(v);
    if (v is String) return DateTime.tryParse(v);
    return null;
  }

  Future<Map<String, Object?>?> _readJson(HttpRequest req) async {
    try {
      final text = await utf8.decoder.bind(req).join();
      final decoded = jsonDecode(text);
      return decoded is Map<String, Object?>
          ? decoded
          : (decoded is Map ? decoded.cast<String, Object?>() : null);
    } catch (_) {
      return null;
    }
  }

  void _json(HttpRequest req, int status, Map<String, Object?> body) {
    final resp = req.response;
    resp.statusCode = status;
    resp.headers.contentType = ContentType.json;
    resp.write(jsonEncode(body));
    resp.close();
  }
}
