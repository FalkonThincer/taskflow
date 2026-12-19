import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/api/api_server.dart';

/// Секция «Локальный API» (FR-11): включение сервера, порт,
/// токен авторизации, статус. Сервер слушает только loopback.
class ApiSection extends ConsumerStatefulWidget {
  const ApiSection({super.key});

  @override
  ConsumerState<ApiSection> createState() => _ApiSectionState();
}

class _ApiSectionState extends ConsumerState<ApiSection> {
  late final TextEditingController _portCtrl;

  @override
  void initState() {
    super.initState();
    _portCtrl = TextEditingController();
  }

  @override
  void dispose() {
    _portCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final api = ref.watch(apiServerProvider);
    if (_portCtrl.text.isEmpty) _portCtrl.text = '${api.configuredPort}';

    return Column(
      children: [
        SwitchListTile(
          secondary: const Icon(Icons.api),
          title: const Text('Локальный API'),
          subtitle: Text(api.isRunning
              ? 'Работает: http://127.0.0.1:${api.port}'
              : (api.lastError != null
                  ? 'Ошибка запуска: ${api.lastError}'
                  : 'Выключен. Webhook и LLM-интеграция (MCP), '
                      'только loopback')),
          value: api.enabled,
          onChanged: (v) async {
            await api.setEnabled(v);
            if (mounted) setState(() {});
          },
        ),
        if (api.enabled) ...[
          ListTile(
            leading: const Icon(Icons.lan_outlined),
            title: const Text('Порт'),
            subtitle: const Text('Только 127.0.0.1. Внешний доступ — '
                'через внешний прокси/плагин'),
            trailing: SizedBox(
              width: 110,
              child: TextField(
                controller: _portCtrl,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(border: OutlineInputBorder()),
                onSubmitted: (v) async {
                  final port = int.tryParse(v);
                  if (port != null && port > 0 && port < 65536) {
                    await api.setPort(port);
                    if (mounted) setState(() {});
                  }
                },
              ),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.key_outlined),
            title: const Text('Токен авторизации'),
            subtitle: Text(api.token,
                style: const TextStyle(fontFamily: 'monospace')),
            trailing: Wrap(
              spacing: 4,
              children: [
                IconButton(
                  tooltip: 'Скопировать',
                  icon: const Icon(Icons.copy, size: 20),
                  onPressed: () async {
                    await Clipboard.setData(
                        ClipboardData(text: api.token));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Токен скопирован')),
                      );
                    }
                  },
                ),
                IconButton(
                  tooltip: 'Перегенерировать',
                  icon: const Icon(Icons.refresh, size: 20),
                  onPressed: () async {
                    await api.regenerateToken();
                    if (mounted) setState(() {});
                  },
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              'REST: POST /v1/tasks · GET /v1/tasks · GET /v1/focus · '
              'POST /v1/tasks/{id}/done\n'
              'MCP: POST /mcp (JSON-RPC: add_task, update_task, list_tasks, '
              'get_focus, complete_task)\n'
              'Авторизация: заголовок Authorization: Bearer <токен>',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),
        ],
      ],
    );
  }
}
