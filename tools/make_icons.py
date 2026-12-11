"""把一张图标原图做成两份：
  icon.ico                              电脑 exe 用（圆角外透明，16~256 多尺寸）
  ios/.../AppIcon.appiconset/icon.png   iPhone 用（1024 方图、不透明，圆角由系统裁）
用法: python tools/make_icons.py 原图.png
原图是黑底上一个蓝色圆角方块，背景/边缘按蓝色通道判断。"""
import json
import os
import sys

import numpy as np
from PIL import Image

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BLUE = np.array([0, 112, 252])

src = np.array(Image.open(sys.argv[1]).convert("RGB")).astype(float)
ys, xs = np.where(src[:, :, 2] > 200)
cx, cy = (xs.min() + xs.max()) / 2, (ys.min() + ys.max()) / 2
half = max(xs.max() - xs.min(), ys.max() - ys.min()) / 2 + 1
box = tuple(int(round(v)) for v in (cx - half, cy - half, cx + half, cy + half))
crop = np.array(Image.fromarray(src.astype(np.uint8)).crop(box)).astype(float)

# 蓝色通道：蓝底和白色图案都接近 255，黑底是 0，边缘在中间 -> 当作不透明度
alpha = np.clip((crop[:, :, 2] - 10) / (245 - 10), 0, 1)

# Windows：圆角外透明。边缘像素的颜色还原成纯蓝，再用 alpha 做透明
rgb = crop.copy()
edge = alpha < 0.999
rgb[edge] = BLUE
rgba = np.dstack([rgb, alpha * 255]).astype(np.uint8)
win = Image.fromarray(rgba, "RGBA").resize((256, 256), Image.LANCZOS)
ico = os.path.join(ROOT, "icon.ico")
win.save(ico, sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])

# iPhone：不能有透明，圆角外面也铺满蓝色
ios_rgb = (rgb * alpha[..., None] + BLUE * (1 - alpha[..., None])).astype(np.uint8)
# 原图的圆角方块里，图案外都是蓝色；圆角外铺蓝后整张就是满版蓝底
ios = Image.fromarray(ios_rgb, "RGB").resize((1024, 1024), Image.LANCZOS)
d = os.path.join(ROOT, "ios", "VoiceRemote", "Sources", "Assets.xcassets", "AppIcon.appiconset")
os.makedirs(d, exist_ok=True)
ios.save(os.path.join(d, "icon.png"))
with open(os.path.join(d, "Contents.json"), "w") as f:
    json.dump({"images": [{"filename": "icon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}],
               "info": {"author": "xcode", "version": 1}}, f, indent=2)
with open(os.path.join(os.path.dirname(d), "Contents.json"), "w") as f:
    json.dump({"info": {"author": "xcode", "version": 1}}, f, indent=2)
print("ok", ico, d)
