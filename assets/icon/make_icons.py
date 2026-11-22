"""Генерация иконок приложения из мастер-изображения 1024x1024.

- Белые углы (за пределами скруглённой плитки) -> прозрачность
  (flood fill от границ, чтобы не задеть белую галочку внутри).
- Windows: windows/runner/resources/app_icon.ico (16..256).
- Android: android/app/src/main/res/mipmap-*/ic_launcher.png.
"""
import os
from collections import deque

from PIL import Image

ROOT = os.path.dirname(os.path.abspath(__file__))
MASTER = os.path.join(ROOT, "taskflow_icon.png")

img = Image.open(MASTER).convert("RGBA")
w, h = img.size
px = img.load()

TOL = 32  # допуск по «белизне» углового фона


def is_bg(p):
    r, g, b, a = p
    return a > 0 and r >= 255 - TOL and g >= 255 - TOL and b >= 255 - TOL


# Flood fill прозрачности от всех пограничных белых пикселей.
visited = [[False] * w for _ in range(h)]
q = deque()
for x in range(w):
    for y in (0, h - 1):
        if is_bg(px[x, y]) and not visited[y][x]:
            visited[y][x] = True
            q.append((x, y))
for y in range(h):
    for x in (0, w - 1):
        if is_bg(px[x, y]) and not visited[y][x]:
            visited[y][x] = True
            q.append((x, y))
while q:
    x, y = q.popleft()
    r, g, b, a = px[x, y]
    px[x, y] = (r, g, b, 0)
    for nx, ny in ((x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)):
        if 0 <= nx < w and 0 <= ny < h and not visited[ny][nx] and is_bg(px[nx, ny]):
            visited[ny][nx] = True
            q.append((nx, ny))

master_t = os.path.join(ROOT, "taskflow_icon_transparent.png")
img.save(master_t)
print("transparent master:", master_t)

# Windows .ico (несколько размеров в одном файле).
ico_path = os.path.abspath(
    os.path.join(ROOT, "..", "..", "windows", "runner", "resources", "app_icon.ico"))
img.save(ico_path, sizes=[(16, 16), (24, 24), (32, 32), (48, 48),
                          (64, 64), (128, 128), (256, 256)])
print("windows ico:", ico_path)

# Android mipmaps.
densities = {"mdpi": 48, "hdpi": 72, "xhdpi": 96, "xxhdpi": 144, "xxxhdpi": 192}
for name, size in densities.items():
    out = os.path.abspath(os.path.join(
        ROOT, "..", "..", "android", "app", "src", "main", "res",
        f"mipmap-{name}", "ic_launcher.png"))
    resized = img.resize((size, size), Image.LANCZOS)
    resized.save(out)
    print("android", name, size, "->", out)
