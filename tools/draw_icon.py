"""画图标（不用原图）：
  icon.ico                              电脑 exe / 托盘 / 任务栏（圆角外透明；16~32 用简化画法，小也看得清）
  ios/.../AppIcon.appiconset/icon.png   iPhone（1024 方图、不透明，圆角由系统裁）
  tools/icon_preview.png                预览
用法: python tools/draw_icon.py
样子：蓝→靛蓝的渐变底，左上一层玻璃高光，中间白色话筒，两边声波由近到远变淡。"""
import os

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SS = 4   # 先画 4 倍大再缩小，边缘平滑


def background(n, rounded):
    """渐变底 + 左上高光；rounded=True 时圆角外透明（电脑用）"""
    y, x = np.mgrid[0:n, 0:n] / (n - 1)
    t = np.clip(0.62 * y + 0.38 * x, 0, 1)[..., None]
    top = np.array([64, 150, 255.0])      # 亮蓝
    bot = np.array([38, 62, 220.0])       # 靛蓝
    rgb = top * (1 - t) + bot * t
    # 左上一团柔光（玻璃感）
    d = np.sqrt((x - 0.22) ** 2 + (y - 0.12) ** 2)
    glow = np.clip(1 - d / 0.75, 0, 1)[..., None] ** 2 * 0.35
    rgb = rgb * (1 - glow) + 255 * glow
    # 右下一点紫，让颜色有层次
    d2 = np.sqrt((x - 0.95) ** 2 + (y - 1.0) ** 2)
    vio = np.clip(1 - d2 / 0.7, 0, 1)[..., None] ** 2 * 0.35
    rgb = rgb * (1 - vio) + np.array([130, 70, 240.0]) * vio
    img = Image.fromarray(np.clip(rgb, 0, 255).astype(np.uint8), "RGB").convert("RGBA")
    if rounded:
        m = Image.new("L", (n, n), 0)
        ImageDraw.Draw(m).rounded_rectangle((0, 0, n - 1, n - 1), radius=int(n * 0.225), fill=255)
        img.putalpha(m)
    return img


def mic(n, simple):
    """白色话筒 + 声波（透明底图层）"""
    lay = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    g = ImageDraw.Draw(lay)
    u = n / 100
    white = (255, 255, 255, 255)
    if simple:   # 16~32 像素：话筒更粗、更大，不画声波
        g.rounded_rectangle((36 * u, 14 * u, 64 * u, 58 * u), radius=14 * u, fill=white)
        w = 7 * u
        g.arc((24 * u, 32 * u, 76 * u, 72 * u), 0, 180, fill=white, width=int(w))
        g.rectangle((46.5 * u, 70 * u, 53.5 * u, 82 * u), fill=white)
        g.rounded_rectangle((34 * u, 79 * u, 66 * u, 86 * u), radius=3.5 * u, fill=white)
        return lay
    g.rounded_rectangle((39 * u, 18 * u, 61 * u, 58 * u), radius=11 * u, fill=white)
    w = 4.6 * u
    g.arc((30.5 * u, 33 * u, 69.5 * u, 68 * u), 0, 180, fill=white, width=int(w))
    for ex in (30.5 + 2.3, 69.5 - 2.3):   # 支架两头圆头
        g.ellipse(((ex - 2.3) * u, (50.5 - 2.3) * u, (ex + 2.3) * u, (50.5 + 2.3) * u), fill=white)
    g.rounded_rectangle((47.7 * u, 66 * u, 52.3 * u, 77 * u), radius=1 * u, fill=white)
    g.rounded_rectangle((39 * u, 74.5 * u, 61 * u, 79.2 * u), radius=2.4 * u, fill=white)
    # 声波：竖条，离话筒越远越短越淡
    for dx, h, a in ((27, 11, 230), (35, 6.5, 160)):
        for side in (-1, 1):
            cx = 50 + side * dx
            g.rounded_rectangle(((cx - 2.3) * u, (42 - h) * u, (cx + 2.3) * u, (42 + h) * u), radius=2.3 * u,
                                fill=(255, 255, 255, a))
    return lay


def compose(n, rounded, simple=False):
    N = n * (2 if n >= 512 else SS)
    bg = background(N, rounded)
    fg = mic(N, simple)
    # 话筒下面一层淡淡的阴影，看着浮起来一点
    sh = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    a = fg.getchannel("A").point(lambda v: v * 0.28)
    sh.putalpha(a)
    sh = sh.transform((N, N), Image.AFFINE, (1, 0, 0, 0, 1, -N * 0.012)).filter(ImageFilter.GaussianBlur(N * 0.015))
    sh_rgb = Image.new("RGBA", (N, N), (10, 20, 90, 0))
    sh_rgb.putalpha(sh.getchannel("A"))
    out = Image.alpha_composite(bg, sh_rgb) if not rounded else Image.alpha_composite(bg, _clip(sh_rgb, bg))
    out = Image.alpha_composite(out, fg)
    if rounded:
        out.putalpha(bg.getchannel("A"))
    return out.resize((n, n), Image.LANCZOS)


def _clip(layer, bg):
    a = np.minimum(np.array(layer.getchannel("A")), np.array(bg.getchannel("A")))
    layer = layer.copy()
    layer.putalpha(Image.fromarray(a))
    return layer


def main():
    # iPhone
    ios = compose(1024, rounded=False).convert("RGB")
    d = os.path.join(ROOT, "ios", "VoiceRemote", "Sources", "Assets.xcassets", "AppIcon.appiconset")
    ios.save(os.path.join(d, "icon.png"))
    # 电脑：每个尺寸单独画（小尺寸用简化话筒），再合成一个 ico
    sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256]
    frames = [compose(s, rounded=True, simple=s <= 32) for s in sizes]
    ico = os.path.join(ROOT, "icon.ico")
    frames[-1].save(ico, format="ICO", sizes=[(s, s) for s in sizes], append_images=frames[:-1])
    # 预览：大图 + 几个小尺寸放大看
    pv = Image.new("RGBA", (1024 + 40 + 256, 1024), (30, 30, 36, 255))
    pv.paste(ios, (0, 0))
    y = 0
    for f in frames[:-1][::-1][:5] + [frames[-1]]:
        big = f.resize((min(256, f.width * 4),) * 2, Image.NEAREST) if f.width < 64 else f
        pv.alpha_composite(big, (1064, y))
        y += big.height + 12
    pv.save(os.path.join(ROOT, "tools", "icon_preview.png"))
    print("ok")


if __name__ == "__main__":
    main()
