"""Создаёт junction-ссылки для Windows-плагинов Flutter.

Обход ограничения: `flutter build windows` создаёт symlink'и в
.windows/flutter/ephemeral/.plugin_symlinks, что без Developer Mode
запрещено. Directory junction прав таких не требует — создаём заранее,
Flutter видит валидную ссылку и пропускает создание.
"""
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))
LINKS = os.path.join(ROOT, 'windows', 'flutter', 'ephemeral', '.plugin_symlinks')
CONF = os.path.join(ROOT, '.flutter-plugins-dependencies')


def main() -> int:
    with open(CONF, encoding='utf-8') as f:
        plugins = json.load(f)['plugins'].get('windows', [])
    os.makedirs(LINKS, exist_ok=True)
    ok = True
    for p in plugins:
        name = p['name']
        target = os.path.normpath(p['path'])
        link = os.path.join(LINKS, name)
        if os.path.isdir(link) and os.path.exists(
                os.path.join(link, 'pubspec.yaml')):
            print(f'[ok] {name} (уже есть)')
            continue
        if os.path.lexists(link):
            subprocess.run(['cmd', '/c', 'rmdir', link],
                           capture_output=True)
        r = subprocess.run(['cmd', '/c', 'mklink', '/J', link, target],
                           capture_output=True, text=True)
        good = os.path.exists(os.path.join(link, 'pubspec.yaml'))
        print(f"[{'ok' if good else 'FAIL'}] {name} -> {target}")
        ok = ok and good
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
