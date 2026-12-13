"""说话时的悬浮条：半透明毛玻璃背景（自己做的模糊，圆角平滑）。
画法在 overlay_draw.py（Pillow 画成带透明度的图），这里负责窗口：贴图、位置、淡入淡出、拖动。
不用网页了：WebView2 在这里做不出透明背景，pywebview 的透明模式还会抢焦点。"""
import ctypes
import ctypes.wintypes as W
import queue
import threading
import time

from PIL import ImageChops, Image, ImageEnhance, ImageFilter

import overlay_draw
from phone_bridge import GUITHREADINFO
from winapi import user32, MONITORINFO, msaa_caret

gdi32 = ctypes.WinDLL("gdi32")
kernel32 = ctypes.WinDLL("kernel32")
user32.GetDC.restype = W.HDC
user32.GetDC.argtypes = [W.HWND]
user32.ReleaseDC.argtypes = [W.HWND, W.HDC]
gdi32.CreateCompatibleDC.restype = W.HDC
gdi32.CreateCompatibleDC.argtypes = [W.HDC]
gdi32.SelectObject.restype = W.HGDIOBJ
gdi32.SelectObject.argtypes = [W.HDC, W.HGDIOBJ]
gdi32.DeleteObject.argtypes = [W.HGDIOBJ]
gdi32.DeleteDC.argtypes = [W.HDC]
gdi32.CreateDIBSection.restype = W.HBITMAP
gdi32.CreateDIBSection.argtypes = [W.HDC, ctypes.c_void_p, ctypes.c_uint, ctypes.POINTER(ctypes.c_void_p), W.HANDLE, W.DWORD]
gdi32.CreateCompatibleBitmap.restype = W.HBITMAP
gdi32.CreateCompatibleBitmap.argtypes = [W.HDC, ctypes.c_int, ctypes.c_int]
gdi32.BitBlt.argtypes = [W.HDC, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, W.HDC, ctypes.c_int,
                         ctypes.c_int, W.DWORD]
gdi32.GetDIBits.argtypes = [W.HDC, W.HBITMAP, ctypes.c_uint, ctypes.c_uint, ctypes.c_void_p, ctypes.c_void_p,
                            ctypes.c_uint]
user32.UpdateLayeredWindow.argtypes = [W.HWND, W.HDC, ctypes.c_void_p, ctypes.c_void_p, W.HDC, ctypes.c_void_p,
                                       W.DWORD, ctypes.c_void_p, W.DWORD]
user32.CreateWindowExW.restype = W.HWND
user32.CreateWindowExW.argtypes = [W.DWORD, W.LPCWSTR, W.LPCWSTR, W.DWORD, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                                   ctypes.c_int, W.HWND, W.HMENU, W.HINSTANCE, W.LPVOID]
user32.DefWindowProcW.restype = ctypes.c_ssize_t
user32.DefWindowProcW.argtypes = [W.HWND, ctypes.c_uint, W.WPARAM, W.LPARAM]
kernel32.GetModuleHandleW.restype = W.HMODULE
_WNDPROC = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, W.HWND, ctypes.c_uint, W.WPARAM, W.LPARAM)


class _WNDCLASS(ctypes.Structure):
    _fields_ = [("style", ctypes.c_uint), ("proc", _WNDPROC), ("cls", ctypes.c_int), ("wnd", ctypes.c_int),
                ("inst", W.HINSTANCE), ("icon", W.HICON), ("cur", W.HANDLE), ("bg", W.HBRUSH),
                ("menu", W.LPCWSTR), ("name", W.LPCWSTR)]


class _BLEND(ctypes.Structure):
    _fields_ = [("op", ctypes.c_byte), ("flags", ctypes.c_byte), ("alpha", ctypes.c_ubyte), ("fmt", ctypes.c_byte)]


class _BIH(ctypes.Structure):
    _fields_ = [("size", W.DWORD), ("w", ctypes.c_long), ("h", ctypes.c_long), ("planes", W.WORD),
                ("bits", W.WORD), ("comp", W.DWORD), ("isize", W.DWORD), ("xp", ctypes.c_long),
                ("yp", ctypes.c_long), ("cu", W.DWORD), ("ci", W.DWORD)]


def grab_screen(x, y, w, h):
    """截屏幕上一块（RGB）。悬浮条显示着时会把它自己也截进去，所以只在它出现之前截"""
    sdc = user32.GetDC(None)
    mdc = gdi32.CreateCompatibleDC(sdc)
    bmp = gdi32.CreateCompatibleBitmap(sdc, w, h)
    old = gdi32.SelectObject(mdc, bmp)
    try:
        gdi32.BitBlt(mdc, 0, 0, w, h, sdc, x, y, 0x00CC0020)          # SRCCOPY
        bih = _BIH(ctypes.sizeof(_BIH), w, -h, 1, 32, 0, 0, 0, 0, 0, 0)
        buf = ctypes.create_string_buffer(w * h * 4)
        if not gdi32.GetDIBits(mdc, bmp, 0, h, buf, ctypes.byref(bih), 0):
            return None
        return Image.frombuffer("RGBA", (w, h), buf, "raw", "BGRA", 0, 1).convert("RGB")
    finally:
        gdi32.SelectObject(mdc, old)
        gdi32.DeleteObject(bmp)
        gdi32.DeleteDC(mdc)
        user32.ReleaseDC(None, sdc)


class GlassWindow:
    """一个不抢焦点、总在最前、背景是毛玻璃的分层窗口。
    毛玻璃是自己做的：出现前截下背后那一块屏幕，模糊后垫在图下面，再用平滑的圆角蒙版裁。
    （系统的亚克力毛玻璃只能是方的或 8 像素硬边圆角，放大看有锯齿）
    自己开一个线程跑消息循环；别的线程调 show_image / move / set_alpha 都行"""
    CLASS = "v2tOverlayGlass"

    def __init__(self):
        self.hwnd = None
        self.lock = threading.Lock()
        self.size = (0, 0)
        self.pos = (0, 0)
        self.alpha = 0
        self._bits = None              # 当前这张图（预乘过透明度的 BGRA）
        self.content = None            # 画好的悬浮条（RGBA，没预乘）
        self.radius = 0
        self.backdrop = None           # 出现前截的背后屏幕 (图, 左上角 x, y)
        self._blur = (None, None)      # (位置+大小, 模糊好的那一块)
        self._ver = 0                  # 图或背后截图换了就 +1（决定要不要重新合成）
        self._ready = threading.Event()
        threading.Thread(target=self._loop, daemon=True).start()
        self._ready.wait(5)

    def _loop(self):
        self._proc = _WNDPROC(lambda h, m, wp, lp: user32.DefWindowProcW(h, m, wp, lp))
        wc = _WNDCLASS(0, self._proc, 0, 0, kernel32.GetModuleHandleW(None), None, None, None, None, self.CLASS)
        user32.RegisterClassW(ctypes.byref(wc))
        # 分层 + 工具窗口（不进任务栏）+ 总在最前 + 不激活 + 鼠标点穿；WS_POPUP
        self.hwnd = user32.CreateWindowExW(0x80000 | 0x80 | 0x8 | 0x08000000 | 0x20, self.CLASS, "语音转文字 · 悬浮条",
                                           0x80000000, 0, 0, 1, 1, None, None, wc.inst, None)
        self._no_round()
        self._ready.set()
        msg = W.MSG()
        while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
            user32.TranslateMessage(ctypes.byref(msg))
            user32.DispatchMessageW(ctypes.byref(msg))

    def _no_round(self):
        """别让 Win11 给窗口加系统圆角和描边：圆角我们自己画（更大、更平滑）"""
        try:
            dwm = ctypes.windll.dwmapi
            v = ctypes.c_int(1)                                          # DWMWCP_DONOTROUND
            dwm.DwmSetWindowAttribute(W.HWND(self.hwnd), 33, ctypes.byref(v), 4)
            none = ctypes.c_uint(0xFFFFFFFE)                             # DWMWA_COLOR_NONE
            dwm.DwmSetWindowAttribute(W.HWND(self.hwnd), 34, ctypes.byref(none), 4)
        except Exception:
            pass

    def capture(self, rect):
        """悬浮条出现前（还没显示）截下这一块屏幕，显示期间都拿它做毛玻璃底"""
        L, T, R, B = (int(v) for v in rect)
        try:
            im = grab_screen(L, T, max(1, R - L), max(1, B - T))
        except Exception:
            im = None
        with self.lock:
            self.backdrop = (im, L, T) if im else None
            self._blur = (None, None)
            self._ver += 1

    def _frosted(self, w, h):
        """背后那一块：模糊 + 颜色稍微鲜一点（像系统的亚克力）"""
        if not self.backdrop:
            return None
        key = (self.pos, w, h)
        if self._blur[0] == key:
            return self._blur[1]
        im, bx, by = self.backdrop
        x, y = self.pos[0] - bx, self.pos[1] - by
        m = 48                                                           # 多截一圈，边上的模糊才自然
        box = (max(0, x - m), max(0, y - m), min(im.width, x + w + m), min(im.height, y + h + m))
        if box[2] - box[0] < 8 or box[3] - box[1] < 8 or box[0] > x or box[1] > y or box[2] < x + w or box[3] < y + h:
            return None                                                  # 跑到截过的范围外面了
        part = im.crop(box)
        k = 4                                                            # 缩小了再模糊：快，也更柔
        small = part.resize((max(1, part.width // k), max(1, part.height // k)), Image.BILINEAR)
        small = small.filter(ImageFilter.GaussianBlur(6))
        part = small.resize(part.size, Image.BILINEAR)
        part = ImageEnhance.Color(part).enhance(1.35)
        out = part.crop((x - box[0], y - box[1], x - box[0] + w, y - box[1] + h)).convert("RGBA")
        self._blur = (key, out)
        return out

    def _compose(self):
        """毛玻璃底 + 画好的图，四个角用平滑蒙版裁掉"""
        im = self.content
        w, h = im.size
        base = self._frosted(w, h)
        if base is None:
            return im
        base = base.copy()
        base.putalpha(overlay_draw.round_mask(w, h, self.radius))
        return Image.alpha_composite(base, im)

    @staticmethod
    def _premul(im):
        r, g, b, a = im.split()
        return Image.merge("RGBA", (ImageChops.multiply(b, a), ImageChops.multiply(g, a),
                                    ImageChops.multiply(r, a), a)).tobytes()

    def _update(self):
        """把当前的图按当前位置、透明度贴上去（调用方持锁）"""
        if not self.hwnd or self.content is None:
            return
        key = (self.pos, self._ver)
        if self._bits is None or self._bits[0] != key:
            self._bits = (key, self._premul(self._compose()))
        data = self._bits[1]
        w, h = self.size
        sdc = user32.GetDC(None)
        mdc = gdi32.CreateCompatibleDC(sdc)
        bih = _BIH(ctypes.sizeof(_BIH), w, -h, 1, 32, 0, 0, 0, 0, 0, 0)
        bits = ctypes.c_void_p()
        bmp = gdi32.CreateDIBSection(mdc, ctypes.byref(bih), 0, ctypes.byref(bits), None, 0)
        if bmp and bits.value:
            ctypes.memmove(bits, data, len(data))
            old = gdi32.SelectObject(mdc, bmp)
            pt, sz, src = W.POINT(*self.pos), W.SIZE(w, h), W.POINT(0, 0)
            bl = _BLEND(0, 0, max(0, min(255, int(self.alpha))), 1)       # AC_SRC_ALPHA
            user32.UpdateLayeredWindow(self.hwnd, sdc, ctypes.byref(pt), ctypes.byref(sz), mdc, ctypes.byref(src),
                                       0, ctypes.byref(bl), 2)            # ULW_ALPHA
            gdi32.SelectObject(mdc, old)
            gdi32.DeleteObject(bmp)
        gdi32.DeleteDC(mdc)
        user32.ReleaseDC(None, sdc)

    def show_image(self, im, radius):
        with self.lock:
            self.content = im
            self._ver += 1
            self.radius = radius
            self.size = im.size
            self._update()

    def move(self, x, y):
        with self.lock:
            self.pos = (int(x), int(y))
            self._update()

    def set_alpha(self, a):
        with self.lock:
            self.alpha = a
            self._update()

    def visible(self):
        return bool(self.hwnd) and bool(user32.IsWindowVisible(self.hwnd))

    def show(self, activate=False):
        user32.ShowWindow(self.hwnd, 5 if activate else 4)    # SW_SHOW / SW_SHOWNOACTIVATE
        user32.SetWindowPos(self.hwnd, W.HWND(-1), 0, 0, 0, 0, 0x1 | 0x2 | 0x10)   # 保持在最前

    def hide(self):
        user32.ShowWindow(self.hwnd, 0)


class Overlay:
    """说话时的悬浮条：字会打到哪儿 + 音量 + 正在说的字 / 说完 / 命令 / 纠错改了什么。
    关键：它绝不能抢键盘焦点，否则字会打进它自己。窗口带 WS_EX_NOACTIVATE，显示用 SW_SHOWNOACTIVATE。
    出现/消失用整个窗口的透明度做淡入淡出：图先画好再显示，不会先闪一个空方块。"""
    W, H = 320, 64            # 还没画过时估的大小（逻辑像素）
    RADIUS = overlay_draw.RADIUS
    LINGER = 0.6              # 说完后再停留几秒（以前 1.2 秒，说完了条还挂着，显得拖）
    FIX_LINGER = 1.2          # "纠错改了什么"停留几秒（纠错现在十几毫秒就回来，不用等那么久）
    ALPHA = 255               # 整体不透明度；背景的半透明已经画在图里了
    EX_BASE = 0x80 | 0x08000000 | 0x8 | 0x80000   # 工具窗口 + 不激活 + 总在最前 + 分层（能调透明度）
    EX_CLICK_THROUGH = 0x20   # 鼠标点穿

    def __init__(self, core):
        self.core = core
        self.win = None           # GlassWindow，第一次用时才建
        self.hwnd = None
        self.last = None          # 上次画的内容（音量、光标闪烁时拿它重画）
        self.btn = None           # 拖动模式里「完成」按钮在屏幕上的位置
        self.q = queue.Queue()
        self.visible = False
        self.mode = ""            # live 正在说 / final 说完 / cmd 语音命令 / rec 电脑录音 / fix 纠错 / warn 打不进去 / drag 设置位置
        self.anchor = None        # 这次显示的位置，显示期间不乱跳
        self.size = (self.W, self.H)
        self.level_at = 0.0       # 最近一次收到真实音量的时间
        self.real_level = False
        self.level = 0.0
        self.dragging = False
        threading.Thread(target=self._worker, daemon=True).start()

    # ---------- 设置 ----------
    def enabled(self):
        return bool(self.core.phone.cfg.get("overlay", True))

    def _cfg(self, k, d):
        return self.core.phone.cfg.get(k) or d

    def post(self, kind, text=""):
        self.q.put((kind, text))

    # ---------- 窗口 ----------
    def _find(self):
        if not self.hwnd:
            self.win = GlassWindow()
            self.hwnd = self.win.hwnd
        return self.hwnd

    def _style(self, click_through):
        ex = user32.GetWindowLongW(self.hwnd, -20) & ~0x40000            # 去掉 WS_EX_APPWINDOW（不进任务栏）
        ex |= self.EX_BASE
        if click_through:
            ex |= self.EX_CLICK_THROUGH
        else:
            ex &= ~(self.EX_CLICK_THROUGH | 0x08000000)                   # 拖动设置位置时要能点、能拖
        user32.SetWindowLongW(self.hwnd, -20, ex)

    def _alpha(self, a):
        self.win.set_alpha(a)

    def _fade(self, a0, a1, dur=0.12):
        steps = 6
        for i in range(1, steps + 1):
            self._alpha(a0 + (a1 - a0) * i / steps)
            time.sleep(dur / steps)

    def _enter(self, dur=0.2, rise=12):
        """出现：一边淡入，一边从下面往上滑一点，最后带一点点弹（过头一点再回来）"""
        x, y = self.win.pos
        rise = int(rise * self._scale())
        steps = 10
        for i in range(1, steps + 1):
            t = i / steps
            c = 1.70158
            ease = 1 + (c + 1) * (t - 1) ** 3 + c * (t - 1) ** 2      # easeOutBack
            with self.win.lock:
                self.win.alpha = self.ALPHA * min(1, t * 1.6)
                self.win.pos = (x, y + round(rise * (1 - ease)))
                self.win._update()
            time.sleep(dur / steps)
        self.win.move(x, y)

    def _scale(self):
        """这块屏幕的缩放比例（100% = 1.0）"""
        return (self.anchor or {}).get("scale") or 1.0

    # ---------- 位置 ----------
    @staticmethod
    def _caret():
        """输入光标在屏幕上的位置 (左, 上, 下)；拿不到返回 None"""
        fg = user32.GetForegroundWindow()
        info = GUITHREADINFO(cbSize=ctypes.sizeof(GUITHREADINFO))
        tid = user32.GetWindowThreadProcessId(fg, None)
        if not tid or not user32.GetGUIThreadInfo(tid, ctypes.byref(info)):
            return None
        r = info.rcCaret
        if info.hwndCaret and r.bottom > r.top:          # 老式软件：系统直接知道
            pt = ctypes.wintypes.POINT(r.left, r.top)
            user32.ClientToScreen(info.hwndCaret, ctypes.byref(pt))
            return pt.x, pt.y, pt.y + (r.bottom - r.top)
        for h in (info.hwndFocus, fg):                   # 新式软件、浏览器：问读屏接口
            if h:
                try:
                    c = msaa_caret(h)
                except OSError:
                    c = None
                if c:
                    return c
        return None

    @staticmethod
    def _monitor(hwnd):
        """(工作区, 整个屏幕, 缩放比例)：工作区不含任务栏"""
        mon = user32.MonitorFromWindow(hwnd, 2)   # MONITOR_DEFAULTTONEAREST
        mi = MONITORINFO(cbSize=ctypes.sizeof(MONITORINFO))
        if not user32.GetMonitorInfoW(mon, ctypes.byref(mi)):
            return None
        scale = 1.0
        try:
            dx, dy = ctypes.c_uint(), ctypes.c_uint()
            ctypes.windll.shcore.GetDpiForMonitor(mon, 0, ctypes.byref(dx), ctypes.byref(dy))
            scale = (dx.value or 96) / 96
        except Exception:
            pass
        w, m = mi.rcWork, mi.rcMonitor
        return (w.left, w.top, w.right, w.bottom), (m.left, m.top, m.right, m.bottom), scale

    @staticmethod
    def _fullscreen(fg, mon_rect):
        """前台是全屏的软件（看视频、玩游戏、演示）"""
        if not fg:
            return False
        b = ctypes.create_unicode_buffer(64)
        user32.GetClassNameW(fg, b, 64)
        if b.value in ("Progman", "WorkerW", "Shell_TrayWnd"):
            return False
        r = ctypes.wintypes.RECT()
        user32.GetWindowRect(fg, ctypes.byref(r))
        L, T, R, B = mon_rect
        return r.left <= L and r.top <= T and r.right >= R and r.bottom >= B

    def _new_anchor(self):
        fg = user32.GetForegroundWindow()
        m = self._monitor(fg)
        if not m:
            return None
        work, mon, scale = m
        pos = self._cfg("overlay_pos", "caret")
        if self._fullscreen(fg, mon):
            return {"kind": "top", "work": mon, "scale": scale, "full": True}
        a = {"kind": "bottom", "work": work, "scale": scale, "full": False}
        if pos == "custom":
            xy = self.core.phone.cfg.get("overlay_xy")
            if isinstance(xy, (list, tuple)) and len(xy) == 2:
                a.update(kind="custom", xy=(float(xy[0]), float(xy[1])))
        elif pos == "caret":
            c = self._caret()
            L, T, R, B = work
            if c and L <= c[0] < R and T <= c[1] < B:
                a.update(kind="caret", caret=c, x=None)
        return a

    def _place(self, size, anchor):
        """size：画出来的宽高（逻辑像素）。anchor=True 重新找位置（刚出现时）。
        跟着光标时：放在光标这一行的上面（往下换行的字不会被挡）；光标换了行就跟着上下挪，左右不动"""
        hwnd = self._find()
        if not hwnd:
            return False
        if anchor or not self.anchor:
            self.anchor = self._new_anchor()
            if not self.anchor:
                return False
        a = self.anchor
        L, T, R, B = a["work"]
        scale = a["scale"]
        w, h = int(size[0] * scale), int(size[1] * scale)
        gap = int(10 * scale)
        if a["kind"] == "caret":
            c = self._caret() or a["caret"]
            a["caret"] = c
            if a["x"] is None:
                a["x"] = c[0] - int(20 * scale)           # 和光标左边对齐一点；之后不再左右挪
            x = a["x"]
            y = c[1] - gap - h                            # 光标这一行的上面
            if y < T + gap:
                y = c[2] + gap                            # 上面放不下（光标在最上面）就放下面
        elif a["kind"] == "custom":
            x = L + int((R - L) * a["xy"][0]) - w // 2
            y = T + int((B - T) * a["xy"][1]) - h // 2
        elif a["kind"] == "top":
            x = L + (R - L - w) // 2
            y = T + int(24 * scale)
        else:
            x = L + (R - L - w) // 2
            y = B - h - int(18 * scale)
        x = max(L + gap, min(x, R - w - gap))
        y = max(T + gap, min(y, B - h - gap))
        self.win.pos = (x, y)
        return True

    # ---------- 显示 ----------
    def _render(self, mode, text, anchor):
        """把内容画好、量好大小、摆好位置（窗口还没显示的话不显示）"""
        t = self.core.phone.target()
        if t.get("admin") and mode in ("live", "final"):
            mode, text = "warn", "管理员窗口，字打不进去 · 在手机设置或电脑「通用」页切到管理员身份"
        self.mode = mode
        where = t.get("app") or ""
        if t.get("title"):
            where += " · " + t["title"]
        if mode == "fix":
            where = "AI 纠错"
        elif mode == "drag":
            where = "按住拖到想放的位置，再点「完成」"
        tag = t.get("style_name") if mode not in ("fix", "drag") and t.get("style") not in (None, "", "normal") else ""
        full = (self.anchor or {}).get("full") if not anchor else False
        if anchor:
            self.anchor = None
            if not self._place(self.size, anchor=True):
                return False
            full = self.anchor.get("full")
        compact = (self._cfg("overlay_style", "compact") == "compact" or full) and mode not in ("warn", "drag")
        if mode in ("live", "rec") and time.time() - self.level_at > 1.0 and self.real_level:
            self.real_level = False          # 一秒多没收到真实音量：回到起伏动画
        self.last = {"mode": mode, "where": where, "tag": tag or "", "text": text if text is not None else "",
                     "compact": compact}
        if not self._draw():
            return False
        return self._place(self.size, anchor=False)

    def _draw(self):
        """按 self.last 画一张图贴上去（位置不变）。音量、光标闪烁时也调它"""
        if not self.last or not self.win:
            return False
        st = dict(self.last)
        st["level"] = self.level if self.real_level else None
        st["phase"] = time.time()
        st["cursor"] = int(time.time() * 2) % 2 == 0
        scale = self._scale()
        try:
            im, btn = overlay_draw.draw(st, scale)
        except Exception as e:
            print("悬浮条画不出来:", e)
            return False
        self.size = (im.width / scale, im.height / scale)
        self.btn = btn
        self.win.show_image(im, self.RADIUS * scale)
        return True

    def _show(self, mode, text):
        if not self.enabled() or self.dragging:
            return
        showing = self.visible and self._find() and user32.IsWindowVisible(self.hwnd)
        if not self._render(mode, text, anchor=not showing):
            return
        if not showing:
            self._capture()
            self.win.set_alpha(0)
            self.win.show()                     # SW_SHOWNOACTIVATE：显示但不激活
            self._enter()
        else:
            self.win.move(*self.win.pos)
        self.visible = True

    def _capture(self):
        """出现之前截下背后：这一屏左右全宽，上下多截一些（光标换行时悬浮条会跟着上下挪）"""
        L, T, R, B = self.anchor["work"]
        x, y = self.win.pos
        h = self.win.size[1]
        extra = int(260 * self._scale())
        self.win.capture((L, max(T, y - extra), R, min(B, y + h + extra)))

    def hide(self):
        if self.dragging:
            return
        if self._find() and self.win.visible():
            self._fade(self.ALPHA, 0)           # 先淡出再藏
            self.win.hide()
        self.visible = False
        self.anchor = None

    def _level(self, v):
        self.level_at = time.time()
        self.level = v
        if self.visible and self.mode in ("live", "rec"):
            self.real_level = True
            self._draw()

    # ---------- 拖动设置位置 ----------
    def begin_drag(self):
        """设置页"拖动调整位置"：显示一个能拖的悬浮条"""
        if not self._find():
            return False
        self.dragging = False
        self._render("drag", "说话时悬浮条就出现在这里", anchor=True)
        if not self.win.visible():
            self.win.capture(self.anchor["work"])      # 拖动时会到处挪：整块屏幕都截下来
        self.dragging = True
        self._style(click_through=False)
        self.win.move(*self.win.pos)
        self.win.show(activate=True)            # 这时可以激活，要能拖
        self._alpha(self.ALPHA)
        self.visible = True
        threading.Thread(target=self._drag_loop, daemon=True).start()
        return True

    def _drag_loop(self):
        """拖动：盯着鼠标左键，在悬浮条上按下就跟着鼠标挪（网页里的拖动拿不到整个窗口，只能这样）"""
        start = None
        while self.dragging:
            down = user32.GetAsyncKeyState(0x01) & 0x8000
            pt = ctypes.wintypes.POINT()
            user32.GetCursorPos(ctypes.byref(pt))
            r = ctypes.wintypes.RECT()
            user32.GetWindowRect(self.hwnd, ctypes.byref(r))
            if down and start is None and r.left <= pt.x < r.right and r.top <= pt.y < r.bottom:
                b = self.btn
                if b and b[0] <= pt.x - r.left < b[2] and b[1] <= pt.y - r.top < b[3]:
                    while user32.GetAsyncKeyState(0x01) & 0x8000:     # 点了「完成」：等松开
                        time.sleep(0.01)
                    threading.Thread(target=self.end_drag, daemon=True).start()
                    return
                start = (pt.x - r.left, pt.y - r.top)
            elif down and start:
                x, y = pt.x - start[0], pt.y - start[1]
                if (x, y) != (r.left, r.top):
                    self.win.move(x, y)
            elif not down:
                start = None
            time.sleep(0.012)

    def end_drag(self):
        """点了"完成"：按悬浮条中心在屏幕工作区里的比例记下位置（换屏幕、换分辨率也大致在同一处）"""
        if not self.dragging:
            return
        r = ctypes.wintypes.RECT()
        user32.GetWindowRect(self.hwnd, ctypes.byref(r))
        m = self._monitor(self.hwnd)
        if m:
            L, T, R, B = m[0]
            fx = ((r.left + r.right) / 2 - L) / max(1, R - L)
            fy = ((r.top + r.bottom) / 2 - T) / max(1, B - T)
            self.core.phone.update({"overlay_pos": "custom",
                                    "overlay_xy": [round(min(1, max(0, fx)), 4), round(min(1, max(0, fy)), 4)]})
        self.dragging = False
        self._style(click_through=True)
        self.hide()
        self.core.call("overlay_pos", "custom")

    # ---------- 事件 ----------
    @staticmethod
    def _span(old, new):
        """改好的句子里，改了的是第几个字到第几个字（标绿用）"""
        i = 0
        while i < min(len(old), len(new)) and old[i] == new[i]:
            i += 1
        j = 0
        while j < min(len(old), len(new)) - i and old[-1 - j] == new[-1 - j]:
            j += 1
        return i, len(new) - j

    def _worker(self):
        ctypes.windll.ole32.CoInitialize(None)   # 问光标位置要用 COM
        recording = False
        hide_at = None
        back_to_rec = None                       # 电脑录音时：显示完一句后回到"正在听"
        while True:
            timeout = None
            now = time.time()
            for t in (hide_at, back_to_rec):
                if t:
                    timeout = max(0.01, min(timeout or 99, t - now))
            animating = self.visible and self.mode in ("live", "rec") and not self.dragging
            if animating:
                timeout = min(timeout or 99, 0.1)   # 没有真实音量时竖条慢慢起伏；光标一闪一闪
            try:
                kind, text = self.q.get(timeout=timeout)
                # 积压了好几条字幕 / 音量的话只要最后一条
                while kind in ("partial", "level") and not self.q.empty():
                    k2, t2 = self.q.get()
                    if k2 != kind:
                        self.q.put((k2, t2))
                        break
                    text = t2
            except queue.Empty:
                now = time.time()
                if animating and self.visible and self.mode in ("live", "rec"):
                    if not self.real_level or now - self.level_at > 0.4:
                        self._draw()
                if back_to_rec and now >= back_to_rec:
                    back_to_rec = None
                    if recording:
                        self._show("rec", "正在听…")
                if hide_at and now >= hide_at:
                    hide_at = None
                    if not recording:
                        self.hide()
                continue
            if kind == "level":
                self._level(float(text or 0))
            elif kind == "partial":
                if text:
                    hide_at = None
                    self._show("live", text)
                elif self.visible and not recording and self.mode == "live":
                    hide_at = time.time() + 0.3     # 字幕清空了（按了停止等）；正在显示的句子、命令不受影响
            elif kind in ("final", "command"):
                self._show("final" if kind == "final" else "cmd",
                           text if kind == "final" else "语音命令：" + text)
                if recording:
                    back_to_rec = time.time() + self.LINGER
                else:
                    hide_at = time.time() + self.LINGER
            elif kind == "fix":
                old, new = text
                if self.mode == "live" and self.visible:
                    continue                         # 已经在说下一句了，不打断
                self._show("fix", [new, *self._span(old, new)])
                if recording:
                    back_to_rec = time.time() + self.FIX_LINGER
                else:
                    hide_at = time.time() + self.FIX_LINGER
            elif kind == "rec":
                recording = text == "on"
                if text == "on":
                    hide_at = None
                    self._show("rec", "正在听…")
                elif text == "finishing":
                    recording = True
                    self._show("rec", "正在识别最后一句…")
                else:
                    hide_at = time.time() + self.LINGER
            elif kind == "hide":
                hide_at = None
                self.hide()
