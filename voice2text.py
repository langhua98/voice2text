"""语音转文字 —— 本地离线识别（SenseVoice + sherpa-onnx），界面见 ui.html，悬浮条见 overlay.py"""
import ctypes
import json
import os
import queue
import sys
import threading
import time

import numpy as np
import sounddevice as sd
import sherpa_onnx
import webview

import smart
from history import History
from phone_bridge import PhoneBridge
from tray import Tray
from winapi import user32, find_my_window, set_clipboard
from autostart import (admin_state, get_autostart, set_autostart, _ADMIN_CFG, _window_flag, _has_task, _has_run_key,
                       _make_task, _schtasks, TASK_RUN, relaunch_as_admin, start_unelevated, wait_pid_exit)
from hotkey import listen_global_hotkey, valid_hotkey, DEFAULT_HOTKEY
from overlay import Overlay

SAMPLE_RATE = 16000
APP_TITLE = "语音转文字"


def base_dir():
    # 打包后资源在 _MEIPASS 里，开发时在脚本旁边
    return getattr(sys, "_MEIPASS", os.path.dirname(os.path.abspath(__file__)))


class Engine:
    def __init__(self):
        d = os.path.join(base_dir(), "models")
        self.recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            model=os.path.join(d, "model.int8.onnx"),
            tokens=os.path.join(d, "tokens.txt"),
            num_threads=max(1, min(4, os.cpu_count() or 2)),
            use_itn=True,  # 自动加标点、数字转阿拉伯数字
            language="auto",
        )
        cfg = sherpa_onnx.VadModelConfig()
        cfg.silero_vad.model = os.path.join(d, "silero_vad.onnx")
        cfg.silero_vad.min_silence_duration = 0.6  # 停顿多久算一句话结束
        cfg.silero_vad.min_speech_duration = 0.25
        cfg.silero_vad.max_speech_duration = 25
        cfg.sample_rate = SAMPLE_RATE
        self.vad_config = cfg
        self.decode_lock = threading.Lock()
        self.window = cfg.silero_vad.window_size

    def new_vad(self):
        return sherpa_onnx.VoiceActivityDetector(self.vad_config, buffer_size_in_seconds=120)

    def recognize(self, samples):
        # 电脑麦克风和手机可能同时在识别，排队用同一个模型
        with self.decode_lock:
            s = self.recognizer.create_stream()
            s.accept_waveform(SAMPLE_RATE, samples)
            self.recognizer.decode_stream(s)
        return s.result.text.strip()


# ---------- Windows 小工具 ----------


class Core:
    """录音 + 识别，结果通过 js() 推给界面。"""

    def __init__(self):
        self.window = None
        self.engine = None
        self.state = "loading"
        self.recording = False
        self.stream = None
        self.audio_q = queue.Queue()
        self.events = queue.Queue()
        self.level = 0.0
        self.count = 0
        self.hotkey_failed = False
        self.hotkey_paused = False           # 界面上正在录新快捷键时，先不响应旧的
        self.ui_loaded = False
        self.quitting = False
        self.lock = threading.Lock()
        self.tray = None
        self.history = History()
        self.phone = PhoneBridge(self.on_phone, lambda: self.engine)
        self.phone.stats_getter = self.history.stats
        self.phone.admin_state = admin_state
        self.phone.on_admin = lambda on: self.switch_admin(on)["msg"]
        self.overlay = Overlay(self)

    # ----- 推给界面 -----
    def js(self, code):
        if self.window and self.ui_loaded:
            try:
                self.window.evaluate_js(code)
            except Exception:
                pass

    def call(self, fn, *args):
        self.js("app.%s(%s)" % (fn, ", ".join(json.dumps(a, ensure_ascii=False) for a in args)))

    def on_phone(self, kind, data):
        # 手机那边的状态和文字：说完的句子先存进历史，再推给界面（记录页）
        if kind == "final":
            text = (data or {}).get("text")
            if text:
                rec = self.history.add(text, "phone", key=data.get("id"))
                self.call("line", rec)
                self.overlay.post("final", text)
            self.call("phone", "partial", "")
            return
        if kind == "corrected":
            rec = self.history.correct(data.get("id"), data.get("text", ""))
            if rec:
                prev = rec.pop("prev", None)
                self.call("line", rec)
                if prev and prev != rec["text"]:
                    self.overlay.post("fix", (prev, rec["text"]))
            return
        if kind == "version":                    # 手机报了版本：两边对不上就在界面上提示
            self.call("version", data)
            return
        if kind == "level":                      # 手机传来的声音有多大（悬浮条的音量条）
            self.overlay.post("level", data)
            return
        if kind == "partial":
            self.overlay.post("partial", data)
        elif kind == "command":
            self.overlay.post("command", data)
        elif kind in ("connected", "disconnected", "paused"):
            self.update_tray()
            if kind == "disconnected":
                self.call("version", self.phone.version_info())
            if kind != "paused":
                self.call("phones", self.phone.phones())
        self.call("phone", kind, data)

    def update_tray(self):
        if not self.tray:
            return
        linked = bool(self.phone.client)
        tip = APP_TITLE + (" · 手机已连接：" + self.phone.client_name if linked else " · 手机没连")
        if self.phone.paused:
            tip += "（暂停接收）"
        self.tray.set_status(linked, tip)

    def set_state(self, s):
        old, self.state = self.state, s
        if s == "recording":
            self.overlay.post("rec", "on")
        elif s == "finishing":
            self.overlay.post("rec", "finishing")
        elif old in ("recording", "finishing"):
            self.overlay.post("rec", "off")
        self.call("setState", s)

    # ----- 窗口 -----
    def main_hwnd(self):
        return find_my_window(APP_TITLE)

    def show_window(self):
        try:
            self.window.show()
        except Exception:
            pass
        hwnd = self.main_hwnd()
        if hwnd:
            if user32.IsIconic(hwnd):
                user32.ShowWindow(hwnd, 9)    # SW_RESTORE
            user32.SetForegroundWindow(hwnd)

    def hide_window(self):
        try:
            self.window.hide()
        except Exception:
            pass

    def quit(self):
        self.quitting = True
        try:
            if self.tray:
                self.tray.remove()
            self.phone.shutdown()   # 关掉自己开的 Ollama，释放纠错模型占的内存
        finally:
            os._exit(0)

    def switch_admin(self, on, from_phone=True):
        """切管理员 / 普通身份（电脑界面和手机都走这里）。返回 {"ok", "msg"}"""
        p = self.phone
        p.update({"admin": on})
        _ADMIN_CFG[0] = on
        if get_autostart():
            set_autostart(True, admin=on)    # 开机自启方式跟着换
        win_shown = not from_phone and self.window is not None

        def restart_later():
            _window_flag("show" if win_shown else "hide")
            threading.Timer(0.6, self.quit).start()

        if on:
            if smart.is_admin():
                return {"ok": True, "msg": "电脑已经是管理员身份了"}
            if _has_task(TASK_RUN) and _schtasks("/Run", "/TN", TASK_RUN):
                restart_later()
                return {"ok": True, "msg": "电脑正在切到管理员身份，几秒后自动连回来"}
            # 第一次：只能在电脑上点 Windows 的确认框
            if relaunch_as_admin(["--no-elevate", "--wait-pid", str(os.getpid())]):
                restart_later()
                return {"ok": True, "msg": "电脑正在切到管理员身份（以后从手机切不会再弹框）"}
            p.update({"admin": False})
            _ADMIN_CFG[0] = False
            return {"ok": False, "msg": "电脑上 Windows 弹了确认框，要在电脑上点「是」（只要这一次，以后手机直接切）"
                    if from_phone else "没有同意 Windows 的弹窗，还是普通身份"}
        if not smart.is_admin():
            return {"ok": True, "msg": "电脑已经是普通身份了"}
        if start_unelevated():
            restart_later()
            return {"ok": True, "msg": "电脑正在切回普通身份，几秒后自动连回来"}
        return {"ok": True, "msg": "下次打开电脑端就是普通身份了"}

    def start_tray(self):
        icon = os.path.join(base_dir(), "icon.ico")

        def menu():
            return [("显示窗口", lambda: threading.Thread(target=self.show_window, daemon=True).start(), False),
                    ("暂停接收手机", lambda: self.phone.set_paused(not self.phone.paused), self.phone.paused),
                    ("开机自启", self.toggle_autostart, get_autostart()),
                    None,
                    ("退出", self.quit, False)]

        self.tray = Tray(icon, APP_TITLE + " · 手机没连",
                         lambda: threading.Thread(target=self.show_window, daemon=True).start(), menu)
        self.update_tray()

    def toggle_autostart(self):
        set_autostart(not get_autostart())
        self.call("autostart", get_autostart())

    # ----- 后台 -----
    def run_background(self):
        threading.Thread(target=listen_global_hotkey, args=(self.events, self.get_hotkey), daemon=True).start()
        threading.Thread(target=self.event_loop, daemon=True).start()
        threading.Thread(target=self.load_model, daemon=True).start()
        self.start_tray()
        self.phone.start()
        threading.Thread(target=self.paint_titlebar, daemon=True).start()

    def paint_titlebar(self):
        """标题栏染成和界面一样的颜色（深色/浅色跟着 Windows 走），看着像一整块"""
        from overlay_draw import light_theme
        dwm = ctypes.windll.dwmapi
        last = None
        while not self.quitting:
            hwnd = self.main_hwnd()
            light = light_theme()
            if hwnd and (hwnd, light) != last:
                last = (hwnd, light)
                dark = ctypes.c_int(0 if light else 1)
                color = ctypes.c_uint(0x00F6F0EE if light else 0x00100B0B)   # 0x00BBGGRR，和 ui.html 的 --bg 一样
                dwm.DwmSetWindowAttribute(hwnd, 20, ctypes.byref(dark), 4)    # 深色标题栏
                dwm.DwmSetWindowAttribute(hwnd, 35, ctypes.byref(color), 4)   # 标题栏底色（Win11）
                dwm.DwmSetWindowAttribute(hwnd, 34, ctypes.byref(color), 4)   # 窗口边框
            time.sleep(2 if not last else 5)

    def get_hotkey(self):
        if self.hotkey_paused:
            return None
        return self.phone.cfg.get("hotkey") or DEFAULT_HOTKEY

    def event_loop(self):
        while True:
            ev = self.events.get()
            if ev == "toggle":
                self.toggle()
            elif ev == "hotkey_failed":
                self.hotkey_failed = True
                self.call("hotkeyFailed")

    def load_model(self):
        try:
            self.engine = Engine()
            self.set_state("ready")
        except Exception as e:
            self.call("toast", "模型加载失败：" + str(e))

    def toggle(self):
        with self.lock:
            if self.state == "ready":
                self.start()
            elif self.state == "recording":
                self.stop()

    def start(self):
        try:
            # 重新检测设备，这样程序开着时再连上耳机也能认出来
            sd._terminate()
            sd._initialize()
        except Exception:
            pass
        try:
            self.stream = sd.InputStream(samplerate=SAMPLE_RATE, channels=1, dtype="float32",
                                         blocksize=1600, callback=self.on_audio)
            self.stream.start()
        except Exception as e:
            self.stream = None
            if "device -1" in str(e) or "No Default Input" in str(e):
                msg = "没有找到麦克风，请先连接耳机或麦克风"
            else:
                msg = "无法打开麦克风：" + str(e)
            self.call("toast", msg, 4000)
            return
        self.recording = True
        self.count = 0
        self.audio_q = queue.Queue()
        self.set_state("recording")
        threading.Thread(target=self.worker, args=(self.audio_q,), daemon=True).start()
        threading.Thread(target=self.level_loop, daemon=True).start()

    def stop(self):
        self.recording = False
        if self.stream:
            self.stream.stop()
            self.stream.close()
            self.stream = None
        self.set_state("finishing")
        self.audio_q.put(None)  # 通知后台线程收尾

    def on_audio(self, indata, frames, t, status):
        x = indata[:, 0].copy()
        self.level = float(np.sqrt(np.mean(x * x)))
        self.audio_q.put(x)

    def level_loop(self):
        # 把音量推给界面，让录音按钮跟着声音动
        shown = 0.0
        while self.recording:
            target = min(1.0, self.level * 14)
            shown = target if target > shown else shown * 0.75 + target * 0.25
            self.js(f"app.level({shown:.3f})")
            self.overlay.post("level", shown)
            time.sleep(0.08)

    def worker(self, q):
        vad = self.engine.new_vad()
        win = self.engine.window
        buf = np.zeros(0, dtype=np.float32)
        # 保留最近的原始音频，用来给每句话前后补一点余量，避免开头的字被切掉
        self.hist = np.zeros(0, dtype=np.float32)
        self.hist_offset = 0
        while True:
            chunk = q.get()
            if chunk is None:
                if len(buf):
                    vad.accept_waveform(buf)
                vad.flush()
                self.drain(vad)
                self.set_state("ready")
                if self.count == 0:
                    self.call("toast", "没有听到说话，检查一下麦克风？")
                return
            self.hist = np.concatenate([self.hist, chunk])
            buf = np.concatenate([buf, chunk])
            while len(buf) >= win:
                vad.accept_waveform(buf[:win])
                buf = buf[win:]
            self.drain(vad)
            # 只保留最近 60 秒
            extra = len(self.hist) - SAMPLE_RATE * 60
            if extra > 0:
                self.hist = self.hist[extra:]
                self.hist_offset += extra

    def drain(self, vad):
        while not vad.empty():
            seg = vad.front
            samples = np.array(seg.samples, dtype=np.float32)
            a = seg.start - int(0.3 * SAMPLE_RATE) - self.hist_offset
            b = seg.start + len(samples) + int(0.2 * SAMPLE_RATE) - self.hist_offset
            if a >= 0 and b > a:
                samples = self.hist[a:min(b, len(self.hist))]
            vad.pop()
            text = self.engine.recognize(samples)
            if text:
                self.count += 1
                rec = self.history.add(text, "pc")     # 电脑麦克风说的话也进历史
                self.call("line", rec)
                self.overlay.post("final", text)


class Api:
    """界面（ui.html）能调用的方法。pywebview 每次调用都在单独的线程里跑，慢一点也不会卡界面。"""

    def __init__(self, core):
        self._core = core

    # ----- 启动 -----
    def ui_ready(self):
        c = self._core
        c.ui_loaded = True
        return self.boot()

    def boot(self):
        """界面一打开要的全部东西"""
        c, p = self._core, self._core.phone
        cfg = {k: p.cfg.get(k) for k in ("correct", "model", "words", "auto_style", "para_gap", "learned",
                                          "replace", "commands_off", "phrases", "app_styles",
                                          "close_to_tray", "overlay", "on_top", "hotkey", "overlay_pos", "overlay_style", "overlay_xy")}
        apps, seen = [], set()
        for exe, (name, style) in smart.APPS.items():
            if exe != "语音转文字":
                apps.append({"exe": exe, "app": name, "style": style})
                seen.add(exe)
        return {
            "state": c.state, "hotkey_failed": c.hotkey_failed, "cfg": cfg,
            "info": p.info(), "target": p.target(), "phones": p.phones(), "paused": p.paused,
            "llm": p.corrector.status if p.cfg["correct"] else "已关闭",
            "commands": [{"say": k, "kind": v[0], "name": v[1],
                          "label": smart.LABELS.get("newline" if v[0] == "newline" else (v[1] or v[0]), v[1])}
                         for k, v in smart.COMMANDS.items()],
            "apps": apps, "styles": smart.STYLE_NAMES, "autostart": get_autostart(),
            "admin": bool(p.cfg.get("admin")), "is_admin": smart.is_admin(),
            "version": p.version_info(),
            "frozen": bool(getattr(sys, "frozen", False)),
        }

    # ----- 记录 -----
    def history(self, q="", day=None):
        h = self._core.history
        return {"items": h.query(q, day or None), "stats": h.stats(), "days": h.days()}

    def history_edit(self, rid, text):
        return self._core.history.edit(int(rid), str(text))

    def history_delete(self, rid):
        self._core.history.delete(int(rid))
        return True

    def history_clear(self, day=None):
        self._core.history.clear(day or None)
        return True

    def copy_all(self, q="", day=None):
        items = self._core.history.query(q, day or None, limit=20000)
        set_clipboard("\n".join(x["text"] for x in items))
        return len(items)

    def export(self, q="", day=None):
        """存成 .txt，返回保存的路径（取消了返回空）"""
        name = "语音记录-%s.txt" % (day or time.strftime("%Y-%m-%d"))
        try:
            got = self._core.window.create_file_dialog(webview.FileDialog.SAVE, save_filename=name,
                                                       file_types=("文本文件 (*.txt)", "所有文件 (*.*)"))
        except Exception:
            got = None
        if not got:
            return ""
        path = got if isinstance(got, str) else got[0]
        with open(path, "w", encoding="utf-8-sig") as f:   # 带 BOM，记事本打开不乱码
            f.write(self._core.history.export_text(q, day or None))
        return path

    # ----- 连接 -----
    def phone_info(self):
        return self._core.phone.info()

    def phones(self):
        return self._core.phone.phones()

    def new_code(self):
        self._core.phone.new_code()

    def set_paused(self, on):
        self._core.phone.set_paused(bool(on))

    # ----- 纠错 -----
    def fix_settings(self):
        return self._core.phone.settings()

    def set_fix_settings(self, s):
        self._core.phone.set_settings(s)

    def models(self):
        return self._core.phone.corrector.models()

    def test_correct(self, text):
        return self._core.phone.corrector.test(text)

    # ----- 设置 -----
    def set_cfg(self, d):
        """界面改了设置（词库、命令、软件、通用……）"""
        c = self._core
        d = dict(d or {})
        if "hotkey" in d:
            hk = valid_hotkey(d["hotkey"])
            if not hk:
                return {"ok": False, "msg": "这个键不能单独当快捷键（会影响打字），加上 Ctrl 或 Alt 试试"}
            d["hotkey"] = hk
        c.phone.update(d)
        if "on_top" in d and c.window:
            c.window.on_top = bool(d["on_top"])
        if d.get("overlay") is False:
            c.overlay.post("hide")
        return {"ok": True}

    def add_current_app(self, style):
        """给"字会打到"的那个软件定风格"""
        p = self._core.phone
        exe = p.fg.get("exe", "")
        if not exe or style not in smart.STYLE_NAMES:
            return None
        st = dict(p.cfg.get("app_styles") or {})
        st[exe] = style
        p.update({"app_styles": st})
        return {"exe": exe, "app": p.fg.get("app", exe)}

    def target(self):
        return self._core.phone.target()

    def get_autostart(self):
        return get_autostart()

    def set_admin(self, on):
        """通用页「用管理员身份运行」"""
        return self._core.switch_admin(bool(on), from_phone=False)

    def capture_hotkey(self, on):
        self._core.hotkey_paused = bool(on)

    def preview_overlay(self):
        """通用页"试一下悬浮条"：显示一句示例，1 秒多后自己消失"""
        o = self._core.overlay
        o.post("partial", "这是悬浮条，说话时会在这里实时显示")
        for i, v in enumerate((0.2, 0.6, 0.9, 0.5, 0.8, 0.3, 0.7, 0.4)):
            threading.Timer(0.15 * i, lambda v=v: o.post("level", v)).start()
        threading.Timer(1.5, lambda: o.post("final", "这是悬浮条，说话时会在这里实时显示。")).start()
        threading.Timer(3.0, lambda: o.post("fix", ("在运上", "在云上"))).start()

    def overlay_drag(self):
        """通用页「拖动设置位置」"""
        return self._core.overlay.begin_drag()

    # ----- 其他 -----
    def toggle(self):
        self._core.toggle()

    def open_url(self, url):
        """用默认浏览器打开链接（只开 GitHub 上本项目的下载页）"""
        if isinstance(url, str) and url.startswith("https://github.com/langhua98/voice2text/"):
            os.startfile(url)
            return True
        return False

    def copy(self, text):
        return set_clipboard(text or "")

    def pin(self, on):
        self.set_cfg({"on_top": bool(on)})


def main():
    hidden = "--hidden" in sys.argv     # 开机自启时直接缩在托盘里
    wait_pid_exit(sys.argv)
    # 设置了"用管理员身份运行"：先用管理员身份重开自己（Windows 会弹确认框；不同意就普通身份接着开）
    from phone_bridge import load_config
    want_admin = bool(load_config().get("admin"))
    _ADMIN_CFG[0] = want_admin
    if want_admin and not smart.is_admin() and "--no-elevate" not in sys.argv:
        # 建过"管理员启动"任务就用它（不弹确认框），没有才弹
        if _has_task(TASK_RUN) and _schtasks("/Run", "/TN", TASK_RUN):
            _window_flag("hide" if hidden else "show")
            os._exit(0)
        if relaunch_as_admin(["--no-elevate"]):
            os._exit(0)
    flag = _window_flag()
    if flag:
        hidden = flag == "hide"
    core = Core()
    cfg = core.phone.cfg
    if want_admin and smart.is_admin():
        if _has_run_key():
            set_autostart(True)     # 以前是普通自启，换成管理员自启
        if not _has_task(TASK_RUN):
            threading.Thread(target=_make_task, args=(TASK_RUN, False), daemon=True).start()   # 以后切管理员不用再点"是"
    sh = user32.GetSystemMetrics(1)
    w, h = 860, max(520, min(640, sh - 90))
    core.window = webview.create_window(
        APP_TITLE, os.path.join(base_dir(), "ui.html"), js_api=Api(core),
        width=w, height=h, min_size=(420, 520), background_color="#0b0b10", text_select=True,
        hidden=hidden, on_top=bool(cfg.get("on_top")))
    # 悬浮条不是网页窗口了：overlay.py 第一次要显示时自己建一个毛玻璃窗口

    def on_closing():
        # 点 × ：设置里开了"缩到托盘"就只是藏起来
        if not core.quitting and core.tray and core.phone.cfg.get("close_to_tray", True):
            threading.Thread(target=core.hide_window, daemon=True).start()
            return False
        return True

    def on_closed():
        core.quit()

    core.window.events.closing += on_closing
    core.window.events.closed += on_closed
    icon = os.path.join(base_dir(), "icon.ico")  # 窗口标题栏和任务栏的图标
    try:
        webview.start(core.run_background, icon=icon if os.path.isfile(icon) else None)
    except TypeError:  # 老版本 pywebview 没有 icon 参数，就用 exe 自带的图标
        webview.start(core.run_background)


if __name__ == "__main__":
    main()
