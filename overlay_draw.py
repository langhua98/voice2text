"""悬浮条的画法：用 Pillow 画成一张带透明度的图，交给 overlay.py 贴到屏幕上。
以前是网页（overlay.html），但网页做不了透明 / 毛玻璃背景（WebView2 在这里透不出去），所以改成自己画。

尺寸都按"逻辑像素"写，画的时候乘屏幕缩放比例 s。"""
import functools
import math
import os
import time
import winreg

from PIL import Image, ImageChops, ImageDraw, ImageFont

FONT_DIR = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts")

DARK = {
    "bg": (26, 26, 32, 150), "edge": (255, 255, 255, 34), "fg": (242, 242, 245), "sub": (150, 150, 160),
    "sub2": (205, 205, 214), "chip": (255, 255, 255, 26), "blue": (10, 132, 255), "red": (255, 69, 58),
    "green": (48, 209, 88), "yellow": (255, 214, 10), "orange": (255, 159, 10),
}
LIGHT = {
    "bg": (248, 248, 250, 175), "edge": (0, 0, 0, 30), "fg": (28, 28, 31), "sub": (105, 105, 115),
    "sub2": (58, 58, 66), "chip": (0, 0, 0, 18), "blue": (0, 110, 235), "red": (225, 45, 35),
    "green": (30, 160, 70), "yellow": (170, 125, 0), "orange": (210, 105, 0),
}

_light = [False, 0.0]


def light_theme():
    """Windows 设置里的"应用模式"是不是浅色（5 秒查一次）"""
    if time.time() - _light[1] > 5:
        _light[1] = time.time()
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER,
                                r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize") as k:
                _light[0] = winreg.QueryValueEx(k, "AppsUseLightTheme")[0] == 1
        except OSError:
            _light[0] = False
    return _light[0]


_fonts = {}


def font(size, bold=False):
    key = (round(size * 4), bold)
    if key not in _fonts:
        f = None
        for name, idx in ((("msyhbd.ttc" if bold else "msyh.ttc"), 1), (("segoeuib.ttf" if bold else "segoeui.ttf"), 0)):
            try:
                f = ImageFont.truetype(os.path.join(FONT_DIR, name), max(6, round(size)), index=idx)
                break
            except OSError:
                continue
        _fonts[key] = f or ImageFont.load_default()
    return _fonts[key]


def symbol_font(size):
    """箭头用 Segoe UI Symbol 画（雅黑里的 → 太扁，看着像一横）"""
    key = (round(size * 4), "sym")
    if key not in _fonts:
        try:
            _fonts[key] = ImageFont.truetype(os.path.join(FONT_DIR, "seguisym.ttf"), max(6, round(size)))
        except OSError:
            _fonts[key] = font(size)
    return _fonts[key]


def _width(f, s):
    return f.getlength(s) if s else 0


def _wrap(text, f, maxw):
    """按宽度折行（中文哪儿都能断，英文也一样，和网页的 break-all 一样）"""
    lines, cur, w = [], "", 0.0
    for ch in text:
        if ch == "\n":
            lines.append(cur)
            cur, w = "", 0.0
            continue
        cw = f.getlength(ch)
        if cur and w + cw > maxw:
            lines.append(cur)
            cur, w = ch, cw
        else:
            cur += ch
            w += cw
    lines.append(cur)
    return lines


def fit(text, f, maxw, max_lines):
    """放得下就全显示；放不下只留最后能放下的部分（前面加…），正在说的字总在眼前"""
    lines = _wrap(text, f, maxw)
    if len(lines) <= max_lines:
        return lines
    lo, hi = 0, len(text)
    while lo < hi:
        mid = (lo + hi) // 2
        if len(_wrap("…" + text[mid:], f, maxw)) <= max_lines:
            hi = mid
        else:
            lo = mid + 1
    return _wrap("…" + text[lo:], f, maxw)


def _ellipsis(text, f, maxw):
    """一行放不下就在后面截断加…"""
    if _width(f, text) <= maxw:
        return text
    while text and _width(f, text + "…") > maxw:
        text = text[:-1]
    return text + "…"


# ---------- 小图标（按 20×20 的格子画） ----------
def _pts(pts, ox, oy, k):
    return [(ox + x * k, oy + y * k) for x, y in pts]


PLANE = [(2.5, 9.3), (17.5, 3), (13.3, 17), (9.7, 11.4)]
BOLT = [(11.5, 1.5), (4, 11.5), (9, 11.5), (7.5, 18.5), (15, 8.5), (10, 8.5)]
STAR = [(10, 1.5), (12, 7.1), (17.9, 7.4), (13.3, 11.1), (14.9, 16.8), (10, 13.5), (5.1, 16.8), (6.7, 11.1),
        (2.1, 7.4), (8, 7.1)]
MOVE = [(10, 1), (13, 4), (11, 4), (11, 9), (16, 9), (16, 7), (19, 10), (16, 13), (16, 11), (11, 11), (11, 16),
        (13, 16), (10, 19), (7, 16), (9, 16), (9, 11), (4, 11), (4, 13), (1, 10), (4, 7), (4, 9), (9, 9), (9, 4),
        (7, 4)]


def _icon(d, kind, ox, oy, s, c, st):
    """ox, oy：22×22 图标格子的左上角（已经乘过缩放）"""
    k = s
    gx, gy = ox + s, oy + s           # 20×20 放在 22×22 中间
    if kind == "bars":
        lv = st.get("level")
        ks = (0.65, 1, 0.8)
        for i in range(3):
            if lv is None:            # 没有真实音量：慢慢起伏
                ph = st.get("phase", 0) * 5.2 + i * 2.1
                h = 6 + 6 * (0.5 + 0.5 * math.sin(ph))
            else:
                h = 5 + 15 * max(0.0, min(1.0, lv)) * ks[i]
            x = ox + (22 - (3 * 3.5 + 2 * 2.5)) / 2 * s + i * 6 * s
            cy = oy + 11 * s
            d.rounded_rectangle((x, cy - h * s / 2, x + 3.5 * s, cy + h * s / 2), radius=1.75 * s, fill=c)
    elif kind == "plane":
        d.polygon(_pts(PLANE, gx, gy, k), fill=c)
        d.line(_pts([(9.7, 11.4), (17.5, 3)], gx, gy, k), fill=st["bgline"], width=max(1, round(1.4 * s)))
    elif kind == "bolt":
        d.polygon(_pts(BOLT, gx, gy, k), fill=c)
    elif kind == "star":
        d.polygon(_pts(STAR, gx, gy, k), fill=c)
    elif kind == "lock":
        d.rounded_rectangle((gx + 4 * k, gy + 9 * k, gx + 16 * k, gy + 18 * k), radius=2 * k, fill=c)
        w = max(1, round(2 * s))
        d.arc((gx + 6.5 * k, gy + 3 * k, gx + 13.5 * k, gy + 10 * k), 180, 360, fill=c, width=w)
        d.line((gx + 6.5 * k + w / 2, gy + 6.5 * k, gx + 6.5 * k + w / 2, gy + 9 * k), fill=c, width=w)
        d.line((gx + 13.5 * k - w / 2, gy + 6.5 * k, gx + 13.5 * k - w / 2, gy + 9 * k), fill=c, width=w)
    elif kind == "move":
        d.polygon(_pts(MOVE, gx, gy, k), fill=c)


ICON = {"live": "bars", "rec": "bars", "final": "plane", "cmd": "bolt", "fix": "star", "warn": "lock", "drag": "move"}


def draw(st, s):
    """st：mode / where / tag / text（fix 时是 [改好的整句, 改了的那段从第几个字, 到第几个字]）/ compact / level（None = 没有真实音量）/ phase / cursor。
    s：屏幕缩放比例。返回 (图, 「完成」按钮在图里的位置 或 None)"""
    P = LIGHT if light_theme() else DARK
    mode, compact = st["mode"], st.get("compact")
    pad = (8, 14, 9, 12) if compact else (10, 16, 11, 14)         # 上 右 下 左
    gap = 10 if compact else 11
    minw, maxw = (200, 420) if compact else (240, 680)
    text_max = 370 if compact else 620
    tsize = 14 if compact else 16
    if mode == "warn":
        tsize = 14
    lh = tsize * 1.45
    f_where, f_where_b, f_tag = symbol_font(11.5 * s), font(11.5 * s, True), font(10.5 * s)
    f_text = font(tsize * s, mode in ("cmd",))

    # ---- 上面一行：字会打到哪儿 ----
    where = st.get("where") or ""
    where_parts = []
    if where:
        lead = "" if mode in ("fix", "drag") else "→ "
        tag = st.get("tag") or ""
        tag_w = (_width(f_tag, tag) / s + 12 + 6) if tag else 0
        name = _ellipsis(where, f_where_b, (text_max - tag_w) * s - _width(f_where, lead))
        where_parts = [(lead, f_where, P["sub"]), (name, f_where_b, P["sub2"])]
        where_w = (_width(f_where, lead) + _width(f_where_b, name)) / s + tag_w
    else:
        tag, where_w = "", 0

    # ---- 下面：这句话 ----
    text = st.get("text")
    hl = None                     # 纠错：改了的那几个字标绿（原文 [起, 止)）
    if mode == "fix" and isinstance(text, (list, tuple)):
        text, hl = text[0], (text[1], text[2])
    text = text or ""
    cursor = mode in ("live", "rec")
    room = text_max * s - (4 * s if cursor else 0)
    lines = fit(text, f_text, room, 1 if compact else 2)
    text_w = max(_width(f_text, l) for l in lines) / s + (4 if cursor else 0)
    nlines = len(lines)

    btn = None
    btn_w = 0
    if mode == "drag":
        f_btn = font(13 * s)
        btn_w = _width(f_btn, "完成") / s + 24
    col_w = max(where_w, text_w)
    w = pad[3] + 22 + gap + col_w + pad[1] + (10 + btn_w if btn_w else 0)
    w = max(minw, min(maxw, w))
    where_h = 15 if where else 0
    text_h = lh * nlines
    h = pad[0] + where_h + (2 if where else 0) + text_h + pad[2]
    if not where and compact:
        h = max(h, pad[0] + 22 + pad[2])

    W, H = max(1, round(w * s)), max(1, round(h * s))
    r = RADIUS * s
    im = _frame(W, H, r, max(1, round(s)), P["bg"], P["edge"])
    d = ImageDraw.Draw(im)
    if mode == "drag":
        _dashed_round(d, W, H, r, P["blue"], s)

    # 图标
    color = {"live": P["blue"], "rec": P["red"], "final": P["green"], "cmd": P["yellow"], "fix": P["yellow"],
             "warn": P["orange"], "drag": P["blue"]}[mode]
    icon_y = pad[0] + (1 if compact else 9) if where else (h - 22) / 2
    st2 = dict(st, bgline=P["bg"][:3] + (255,))
    _icon(d, ICON[mode], pad[3] * s, icon_y * s, s, color, st2)

    x0 = (pad[3] + 22 + gap) * s
    y = pad[0] * s
    if where:
        x = x0
        for t, f, c in where_parts:
            d.text((x, y), t, font=f, fill=c)
            x += _width(f, t)
        if tag:
            tw = _width(f_tag, tag)
            x += 6 * s
            d.rounded_rectangle((x, y, x + tw + 12 * s, y + 16 * s), radius=6 * s, fill=P["chip"])
            a, b = f_tag.getmetrics()
            d.text((x + 6 * s, y + (16 * s - (a + b)) / 2), tag, font=f_tag, fill=P["sub2"])
        y += (where_h + 2) * s
    if not where:
        y = (h - text_h) / 2 * s

    def baseline_y(line_top, f):
        # 行高里垂直居中
        a, b = f.getmetrics()
        return line_top + (lh * s - (a + b)) / 2

    if hl:
        # 放不下时前面被截成"…"了：算出显示的第一个字是原文第几个
        shown = "".join(lines)
        off = len(text) - (len(shown) - 1) if shown.startswith("…") and not text.startswith("…") else 0
        k = 0
        for i, line in enumerate(lines):
            ly = baseline_y(y + i * lh * s, f_text)
            x = x0
            for ch in line:
                src = None if (k == 0 and off) else k + off - (1 if off else 0)
                c = P["green"] if src is not None and hl[0] <= src < hl[1] else P["fg"]
                d.text((x, ly), ch, font=f_text, fill=c)
                x += f_text.getlength(ch)
                k += 1
    else:
        tc = {"cmd": P["yellow"], "warn": P["orange"]}.get(mode, P["fg"])
        for i, line in enumerate(lines):
            ly = y + i * lh * s
            d.text((x0, baseline_y(ly, f_text)), line, font=f_text, fill=tc)
        if mode in ("live", "rec") and st.get("cursor", True):
            last = lines[-1]
            cx = x0 + _width(f_text, last) + 2 * s
            ly = y + (len(lines) - 1) * lh * s
            ch = tsize * 1.05 * s
            cy = ly + (lh * s - ch) / 2
            d.rectangle((cx, cy, cx + 2 * s, cy + ch), fill=color)

    if btn_w:
        bw, bh = btn_w * s, 26 * s
        bx = W - pad[1] * s - bw
        by = (H - bh) / 2
        d.rounded_rectangle((bx, by, bx + bw, by + bh), radius=7 * s, fill=P["blue"])
        fb = font(13 * s)
        tw = _width(fb, "完成")
        a, b = fb.getmetrics()
        d.text((bx + (bw - tw) / 2, by + (bh - (a + b)) / 2), "完成", font=fb, fill=(255, 255, 255))
        btn = (int(bx), int(by), int(bx + bw), int(by + bh))
    return im, btn


RADIUS = 14   # 圆角（逻辑像素）。overlay.py 用同一个蒙版裁毛玻璃，两边贴得严


@functools.lru_cache(maxsize=16)
def round_mask(W, H, r, inset=0):
    """平滑的圆角蒙版：先画 4 倍大再缩小，边缘有过渡、放大看也没有锯齿"""
    k = 4
    m = Image.new("L", (W * k, H * k), 0)
    ImageDraw.Draw(m).rounded_rectangle((inset * k, inset * k, (W - inset) * k - 1, (H - inset) * k - 1),
                                        radius=max(0.0, r - inset) * k, fill=255)
    return m.resize((W, H), Image.LANCZOS)


def _frame(W, H, r, lw, bg, edge):
    """底色 + 一圈细描边，都是平滑边"""
    outer = round_mask(W, H, r)
    inner = round_mask(W, H, r, lw)
    fill = Image.new("RGBA", (W, H), bg[:3] + (0,))
    fill.putalpha(outer.point(lambda v: v * bg[3] // 255))
    ring = Image.new("RGBA", (W, H), edge[:3] + (0,))
    ring.putalpha(ImageChops.subtract(outer, inner).point(lambda v: v * edge[3] // 255))
    return Image.alpha_composite(fill, ring)


def _dashed_round(d, W, H, r, c, s):
    """拖动模式的虚线框"""
    w = max(1, round(2 * s))
    inset = w
    dash, gapl = 6 * s, 4 * s
    L, T, R, B = inset, inset, W - 1 - inset, H - 1 - inset
    for (x1, y1, x2, y2) in ((L + r, T, R - r, T), (L + r, B, R - r, B), (L, T + r, L, B - r), (R, T + r, R, B - r)):
        length = max(abs(x2 - x1), abs(y2 - y1))
        n = 0.0
        while n < length:
            e = min(length, n + dash)
            if y1 == y2:
                d.line((x1 + n, y1, x1 + e, y1), fill=c, width=w)
            else:
                d.line((x1, y1 + n, x1, y1 + e), fill=c, width=w)
            n += dash + gapl
    for box, a0 in (((L, T, L + 2 * r, T + 2 * r), 180), ((R - 2 * r, T, R, T + 2 * r), 270),
                    ((R - 2 * r, B - 2 * r, R, B), 0), ((L, B - 2 * r, L + 2 * r, B), 90)):
        d.arc(box, a0, a0 + 90, fill=c, width=w)
