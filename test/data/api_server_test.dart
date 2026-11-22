import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taskflow/data/api/api_server.dart';
import 'package:taskflow/data/tasks_repository.dart';

/// Локальный HTTP API (FR-11): авторизация, REST, MCP.
void main() {
  // flutter_test подменяет HttpOverrides на мок, отвечающий 400.
  // Настоящий клиент создаём ДО инициализации binding'а и переиспользуем.
  final realClient = HttpClient();
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late Directory docs;
  late ProviderContainer container;
  late ApiServer api;
  late String token;

  Future<Map<String, Object?>> call(String method, String path,
      {Object? body, bool auth = true}) async {
    final req = await realClient.openUrl(
        method, Uri.parse('http://127.0.0.1:${api.port}$path'));
    if (auth) req.headers.set('authorization', 'Bearer $token');
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final resp = await req.close();
    final text = await utf8.decoder.bind(resp).join();
    final decoded = jsonDecode(text) as Map<String, Object?>;
    decoded['__status'] = resp.statusCode;
    return decoded;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('taskflow_api_');
    docs = await Directory.systemTemp.createTemp('taskflow_docs_');
    SharedPreferences.setMockInitialValues({
      'db_dir': dir.path,
      'api_enabled': true,
      'api_port': 0, // эфемерный порт для тестов
    });
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      docsDirProvider.overrideWithValue(docs),
    ]);
    api = container.read(apiServerProvider);
    token = await api.ensureToken();
    await api.setPort(0);
  });

  tearDown(() async {
    // Закрываем БД явно: onDispose провайдера закрывает её асинхронно,
    // и на Windows файл остаётся занятым — папку не удалить.
    await container.read(dbProvider).close();
    container.dispose();
    for (var i = 0; i < 10; i++) {
      try {
        if (dir.existsSync()) await dir.delete(recursive: true);
        if (docs.existsSync()) await docs.delete(recursive: true);
        break;
      } on PathAccessException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  test('запросы без токена отклоняются с 401', () async {
    final resp = await call('GET', '/v1/tasks', auth: false);
    expect(resp['__status'], 401);
  });

  test('health не требует токена', () async {
    final resp = await call('GET', '/v1/health', auth: false);
    expect(resp['__status'], 200);
    expect(resp['ok'], true);
  });

  test('REST: создание с быстрым синтаксисом, список, закрытие', () async {
    final created = await call('POST', '/v1/tasks', body: {
      'title': 'Позвонить сантехнику !1 ~2 #дом',
      'priority': 4, // явное поле важнее распознанного !1
    });
    expect(created['__status'], 201);
    final id = created['id'] as String;

    final listed = await call('GET', '/v1/tasks');
    final tasks = listed['tasks'] as List;
    expect(tasks, hasLength(1));
    final task = tasks.single as Map<String, Object?>;
    expect(task['title'], 'Позвонить сантехнику');
    expect(task['priority'], 4);
    expect(task['effort'], 2);
    expect(task['tags'], contains('дом'));

    final done = await call('POST', '/v1/tasks/$id/done');
    expect(done['__status'], 200);

    final listedAfter = await call('GET', '/v1/tasks');
    expect(listedAfter['tasks'], isEmpty);
  });

  test('REST: фокус выбирает задачу с высшим приоритетом', () async {
    await call('POST', '/v1/tasks', body: {'title': 'Обычная !1'});
    await call('POST', '/v1/tasks', body: {'title': 'Срочная !5'});
    final focus = await call('GET', '/v1/focus');
    expect((focus['task'] as Map)['title'], 'Срочная');
  });

  test('REST: закрытие родителя с активным потомком — 409', () async {
    final parent = await call('POST', '/v1/tasks', body: {'title': 'Родитель'});
    await call('POST', '/v1/tasks',
        body: {'title': 'Потомок', 'parentId': parent['id']});
    final done = await call('POST', '/v1/tasks/${parent['id']}/done');
    expect(done['__status'], 409);
    expect('${done['error']}', contains('потомков'));
  });

  test('MCP: initialize, tools/list, tools/call', () async {
    final init = await call('POST', '/mcp', body: {
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {'protocolVersion': '2025-03-26'},
    });
    expect((init['result'] as Map)['serverInfo'],
        {'name': 'taskflow', 'version': '1.0.0'});

    final tools = await call('POST', '/mcp', body: {
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'tools/list',
    });
    final names = ((tools['result'] as Map)['tools'] as List)
        .map((t) => (t as Map)['name'])
        .toList();
    expect(names,
        containsAll(['add_task', 'list_tasks', 'get_focus', 'complete_task']));

    final added = await call('POST', '/mcp', body: {
      'jsonrpc': '2.0',
      'id': 3,
      'method': 'tools/call',
      'params': {
        'name': 'add_task',
        'arguments': {'title': 'Через MCP !2'},
      },
    });
    final addPayload = jsonDecode(
        ((added['result'] as Map)['content'] as List).first['text'] as String);
    expect(addPayload['id'], isNotNull);

    final focus = await call('POST', '/mcp', body: {
      'jsonrpc': '2.0',
      'id': 4,
      'method': 'tools/call',
      'params': {'name': 'get_focus', 'arguments': {}},
    });
    final focusPayload = jsonDecode(
        ((focus['result'] as Map)['content'] as List).first['text'] as String);
    expect((focusPayload['task'] as Map)['title'], 'Через MCP');

    final done = await call('POST', '/mcp', body: {
      'jsonrpc': '2.0',
      'id': 5,
      'method': 'tools/call',
      'params': {
        'name': 'complete_task',
        'arguments': {'id': addPayload['id']},
      },
    });
    expect((done['result'] as Map)['isError'], isNot(true));
  });

  test('MCP: неизвестный метод — JSON-RPC ошибка -32601', () async {
    final resp = await call('POST', '/mcp', body: {
      'jsonrpc': '2.0',
      'id': 9,
      'method': 'no/such',
    });
    expect((resp['error'] as Map)['code'], -32601);
  });
}
