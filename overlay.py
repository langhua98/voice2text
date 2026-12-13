"""说话时的悬浮条"""
import ctypes
import ctypes.wintypes
import threading
import time
import json
import queue

from phone_bridge import GUITHREADINFO
from winapi import user32, find_my_window, MONITORINFO, msaa_caret

OVERLAY_TITLE = "语音转文字 · 悬浮条"   # 悬浮条窗口的标题，按它找窗口句柄（不会显示出来）

class OverlayApi:
    """悬浮条页面里能调的（只在"拖动设置位置"时用）"""

    def __init__(self, ov):
        self._ov = ov

    def drag_done(self):
        threading.Thread(target=self._ov.end_drag, daemon=True).start()


class Overlay:
    """说话时的悬浮条：字会打到哪儿 + 音量 + 正在说的字 / 说完 / 命令 / 纠错改了什么。
    关键：它绝不能抢键盘焦点，否则字会打进它自己。所以不用 pywebview 的 show()，
    而是拿到窗口句柄后用 ShowWindow(SW_SHOWNOACTIVATE) 和带 SWP_NOACTIVATE 的 SetWindowPos。
    出现/消失用整个窗口的透明度做淡入淡出：页面先画好再显示，不会先闪一个空方块。"""
    W, H = 320, 64            # 量不到大小时用的（逻辑像素，按屏幕缩放换算）
    LINGER = 1.2              # 说完后再停留几秒
    FIX_LINGER = 2.6          # "纠错改了什么"停留几秒
    ALPHA = 242               # 不透明度（255 = 完全不透明），稍微透一点
    EX_BASE = 0x80 | 0x08000000 | 0x8 | 0x80000   # 工具窗口 + 不激活 + 总在最前 + 分层（能调透明度）
    EX_CLICK_THROUGH = 0x20   # 鼠标点穿

    def __init__(self, core):
        self.core = core
        self.window = None
        self.hwnd = None
        self.q = queue.Queue()
        self.visible = False
        self.mode = ""            # live 正在说 / final 说完 / cmd 语音命令 / rec 电脑录音 / fix 纠错 / warn 打不进去 / drag 设置位置
        self.anchor = None        # 这次显示的位置，显示期间不乱跳
        self.size = (self.W, self.H)
        self.level_at = 0.0       # 最近一次收到真实音量的时间
        self.real_level = False
        self.dragging = False
        threading.Thread(target=self._worker, daemon=True).start()

    # ---------- 设置 ----------
    def enabled(self):
        return bool(self.core.phone.cfg.get("overlay", True)) and self.window is not None

    def _cfg(self, k, d):
        return self.core.phone.cfg.get(k) or d

    def post(self, kind, text=""):
        self.q.put((kind, text))

    # ---------- 窗口 ----------
    def _find(self):
        if not self.hwnd:
            self.hwnd = find_my_window(OVERLAY_TITLE) or user32.FindWindowW(None, OVERLAY_TITLE)
            if self.hwnd:
                self._style(click_through=True)
                user32.SetLayeredWindowAttributes(self.hwnd, 0, 0, 2)    # 一开始全透明，显示时再淡入
                try:   # Win11 圆角
                    v = ctypes.c_int(2)
                    ctypes.windll.dwmapi.DwmSetWindowAttribute(self.hwnd, 33, ctypes.byref(v), 4)
                except Exception:
                    pass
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
        user32.SetLayeredWindowAttributes(self.hwnd, 0, max(0, min(255, int(a))), 2)

    def _fade(self, a0, a1, dur=0.12):
        steps = 6
        for i in range(1, steps + 1):
            self._alpha(a0 + (a1 - a0) * i / steps)
            time.sleep(dur / steps)

    def _enter(self, dur=0.2, rise=12):
        """出现：一边淡入，一边从下面往上滑一点，最后带一点点弹（过头一点再回来）"""
        r = ctypes.wintypes.RECT()
        if not user32.GetWindowRect(self.hwnd, ctypes.byref(r)):
            self._fade(0, self.ALPHA)
            return
        x, y = r.left, r.top
        rise = int(rise * self._scale())
        steps = 10
        for i in range(1, steps + 1):
            t = i / steps
            c = 1.70158
            ease = 1 + (c + 1) * (t - 1) ** 3 + c * (t - 1) ** 2      # easeOutBack
            self._alpha(self.ALPHA * min(1, t * 1.6))
            # SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
            user32.SetWindowPos(self.hwnd, None, x, y + round(rise * (1 - ease)), 0, 0, 0x1 | 0x4 | 0x10)
            time.sleep(dur / steps)

    def _scale(self):
        """这块屏幕的缩放比例（100% = 1.0）"""
        try:
            return max(1.0, ctypes.windll.user32.GetDpiForWindow(self.hwnd) / 96)
        except Exception:
            return 1.0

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
        """size：页面量出来的宽高（CSS 像素）。anchor=True 重新找位置（刚出现时）。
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
        w, h = int(max(200, size[0]) * scale), int(max(36, size[1]) * scale)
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
        # HWND_TOPMOST=-1；SWP_NOACTIVATE=0x10
        user32.SetWindowPos(hwnd, ctypes.wintypes.HWND(-1), x, y, w, h, 0x10)
        # 跨到缩放比例不一样的屏幕时，系统可能自己改窗口大小：量一下，不对再设一次
        r = ctypes.wintypes.RECT()
        user32.GetWindowRect(hwnd, ctypes.byref(r))
        if abs((r.right - r.left) - w) > 2 or abs((r.bottom - r.top) - h) > 2:
            user32.SetWindowPos(hwnd, ctypes.wintypes.HWND(-1), x, y, w, h, 0x10)
        return True

    # ---------- 显示 ----------
    def _js(self, code):
        try:
            return self.window.evaluate_js(code)
        except Exception:
            return None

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
            where = "AI 纠错改了"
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
        size = self._js("ov.set(%s, %s, %s, %s, %s)" % (
            json.dumps(mode), json.dumps(where, ensure_ascii=False), json.dumps(tag or "", ensure_ascii=False),
            json.dumps(text if text is not None else "", ensure_ascii=False), "true" if compact else "false"))
        if not isinstance(size, (list, tuple)) or len(size) != 2:
            size = (self.W, self.H)
        self.size = size
        if mode in ("live", "rec") and time.time() - self.level_at > 1.0 and self.real_level:
            self.real_level = False
            self._js("ov.fake()")
        return self._place(size, anchor=False)

    def _show(self, mode, text):
        if not self.enabled() or self.dragging:
            return
        showing = self.visible and self._find() and user32.IsWindowVisible(self.hwnd)
        if not self._render(mode, text, anchor=not showing):
            return
        if not showing:
            self._alpha(0)
            user32.ShowWindow(self.hwnd, 4)     # SW_SHOWNOACTIVATE：显示但不激活
            self._enter()
        self.visible = True

    def hide(self):
        if self.dragging:
            return
        if self._find() and user32.IsWindowVisible(self.hwnd):
            self._fade(self.ALPHA, 0)           # 先淡出再藏
            user32.ShowWindow(self.hwnd, 0)     # SW_HIDE
        self.visible = False
        self.anchor = None

    def _level(self, v):
        self.level_at = time.time()
        if self.visible and self.mode in ("live", "rec"):
            self.real_level = True
            self._js("ov.level(%.3f)" % v)

    # ---------- 拖动设置位置 ----------
    def begin_drag(self):
        """设置页"拖动调整位置"：显示一个能拖的悬浮条"""
        if not self._find():
            return False
        self.dragging = False
        self._render("drag", "说话时悬浮条就出现在这里", anchor=True)
        self.dragging = True
        self._style(click_through=False)
        user32.ShowWindow(self.hwnd, 5)         # SW_SHOW：这时可以激活，要能拖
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
                start = (pt.x - r.left, pt.y - r.top)
            elif down and start:
                x, y = pt.x - start[0], pt.y - start[1]
                if (x, y) != (r.left, r.top):
                    user32.SetWindowPos(self.hwnd, ctypes.wintypes.HWND(-1), x, y, 0, 0, 0x1 | 0x10)  # SWP_NOSIZE|NOACTIVATE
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
    def _diff(old, new):
        """纠错前后只留改了的那一小段（前后各带一个字，看得出是哪儿）"""
        i = 0
        while i < min(len(old), len(new)) and old[i] == new[i]:
            i += 1
        j = 0
        while j < min(len(old), len(new)) - i and old[-1 - j] == new[-1 - j]:
            j += 1
        a, b = max(0, i - 1), j - 1 if j > 1 else 0
        o = old[a:len(old) - b] if b else old[a:]
        n = new[a:len(new) - b] if b else new[a:]
        return (o[:16] + ("…" if len(o) > 16 else ""), n[:16] + ("…" if len(n) > 16 else ""))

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
                    hide_at = time.time() + 0.6     # 字幕清空了；正在显示的句子、命令不受影响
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
                self._show("fix", list(self._diff(old, new)))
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
