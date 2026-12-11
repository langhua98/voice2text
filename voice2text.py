"""语音转文字 —— 本地离线识别（SenseVoice + sherpa-onnx），界面见 ui.html"""
import ctypes
import ctypes.wintypes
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

from phone_bridge import PhoneBridge

SAMPLE_RATE = 16000
VK_DECIMAL = 0x6E  # 小键盘的「.」键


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


# ---------- 全局快捷键 ----------
class KBDLLHOOKSTRUCT(ctypes.Structure):
    _fields_ = [("vkCode", ctypes.wintypes.DWORD), ("scanCode", ctypes.wintypes.DWORD),
                ("flags", ctypes.wintypes.DWORD), ("time", ctypes.wintypes.DWORD),
                ("dwExtraInfo", ctypes.c_size_t)]


HOOKPROC = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, ctypes.c_int, ctypes.wintypes.WPARAM,
                              ctypes.wintypes.LPARAM)


def listen_global_hotkey(events):
    """全局监听小键盘「.」，在任何窗口都能用。
    NumLock 开着时它是 VK_DECIMAL；关着时它是不带「扩展」标记的 Delete，
    这样能和键盘上单独的 Delete 键（带扩展标记）区分开。"""
    user32 = ctypes.windll.user32
    kernel32 = ctypes.windll.kernel32
    user32.CallNextHookEx.argtypes = [ctypes.c_void_p, ctypes.c_int,
                                      ctypes.wintypes.WPARAM, ctypes.wintypes.LPARAM]
    user32.CallNextHookEx.restype = ctypes.c_ssize_t
    user32.SetWindowsHookExW.argtypes = [ctypes.c_int, HOOKPROC, ctypes.c_void_p,
                                         ctypes.wintypes.DWORD]
    user32.SetWindowsHookExW.restype = ctypes.c_void_p
    kernel32.GetModuleHandleW.restype = ctypes.c_void_p

    WH_KEYBOARD_LL, WM_KEYDOWN, WM_SYSKEYDOWN = 13, 0x0100, 0x0104
    VK_DELETE, LLKHF_EXTENDED = 0x2E, 0x01
    held = [False]

    def proc(n_code, w_param, l_param):
        if n_code == 0:
            k = ctypes.cast(l_param, ctypes.POINTER(KBDLLHOOKSTRUCT)).contents
            is_pad_dot = k.vkCode == VK_DECIMAL or (
                k.vkCode == VK_DELETE and not (k.flags & LLKHF_EXTENDED))
            if is_pad_dot:
                if w_param in (WM_KEYDOWN, WM_SYSKEYDOWN):
                    if not held[0]:  # 按住不放时只算一次
                        held[0] = True
                        events.put("toggle")
                else:
                    held[0] = False
                return 1  # 吞掉这个键，避免在别的软件里删字或打出小数点
        return user32.CallNextHookEx(None, n_code, w_param, l_param)

    callback = HOOKPROC(proc)
    hook = user32.SetWindowsHookExW(WH_KEYBOARD_LL, callback,
                                    kernel32.GetModuleHandleW(None), 0)
    if not hook:
        events.put("hotkey_failed")
        return
    msg = ctypes.wintypes.MSG()
    while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) != 0:
        pass
    del callback


# ---------- 剪贴板 ----------
def set_clipboard(text):
    user32, kernel32 = ctypes.windll.user32, ctypes.windll.kernel32
    kernel32.GlobalAlloc.restype = ctypes.c_void_p
    kernel32.GlobalAlloc.argtypes = [ctypes.c_uint, ctypes.c_size_t]
    kernel32.GlobalLock.restype = ctypes.c_void_p
    kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
    kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
    user32.SetClipboardData.argtypes = [ctypes.c_uint, ctypes.c_void_p]
    user32.OpenClipboard.argtypes = [ctypes.c_void_p]
    data = text.encode("utf-16-le") + b"\x00\x00"
    for _ in range(10):  # 剪贴板可能被别的程序短暂占用
        if user32.OpenClipboard(None):
            break
        time.sleep(0.03)
    else:
        return False
    try:
        user32.EmptyClipboard()
        h = kernel32.GlobalAlloc(0x0002, len(data))  # GMEM_MOVEABLE
        p = kernel32.GlobalLock(h)
        ctypes.memmove(p, data, len(data))
        kernel32.GlobalUnlock(h)
        user32.SetClipboardData(13, h)  # CF_UNICODETEXT
    finally:
        user32.CloseClipboard()
    return True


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
        self.ui_loaded = False
        self.lock = threading.Lock()
        self.phone = PhoneBridge(self.on_phone, lambda: self.engine)

    def on_phone(self, kind, data):
        # 手机那边的状态和文字推给界面
        self.js(f"app.phone({json.dumps(kind)}, {json.dumps(data, ensure_ascii=False)})")

    def js(self, code):
        if self.window and self.ui_loaded:
            try:
                self.window.evaluate_js(code)
            except Exception:
                pass

    def set_state(self, s):
        self.state = s
        self.js(f"app.setState({json.dumps(s)})")

    def run_background(self):
        threading.Thread(target=listen_global_hotkey, args=(self.events,), daemon=True).start()
        threading.Thread(target=self.event_loop, daemon=True).start()
        threading.Thread(target=self.load_model, daemon=True).start()
        self.phone.start()

    def event_loop(self):
        while True:
            ev = self.events.get()
            if ev == "toggle":
                self.toggle()
            elif ev == "hotkey_failed":
                self.hotkey_failed = True
                self.js("app.hotkeyFailed()")

    def load_model(self):
        try:
            self.engine = Engine()
            self.set_state("ready")
        except Exception as e:
            self.js(f"app.toast({json.dumps('模型加载失败：' + str(e))})")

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
            self.js(f"app.toast({json.dumps(msg)}, 4000)")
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
        # 把音量推给界面，让麦克风光环跟着声音动
        shown = 0.0
        while self.recording:
            target = min(1.0, self.level * 14)
            shown = target if target > shown else shown * 0.75 + target * 0.25
            self.js(f"app.level({shown:.3f})")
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
                    self.js("app.toast('没有听到说话，检查一下麦克风？')")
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
                self.js(f"app.addLine({json.dumps(text)})")


class Api:
    """界面（ui.html）能调用的方法。"""

    def __init__(self, core):
        self._core = core

    def ui_ready(self):
        c = self._core
        c.ui_loaded = True
        c.set_state(c.state)
        if c.hotkey_failed:
            c.js("app.hotkeyFailed()")
        c.on_phone("info", c.phone.info())

    def phone_info(self):
        return self._core.phone.info()

    def fix_settings(self):
        return self._core.phone.settings()

    def set_fix_settings(self, s):
        self._core.phone.set_settings(s)

    def new_code(self):
        self._core.phone.new_code()

    def toggle(self):
        self._core.toggle()

    def copy(self, text):
        return set_clipboard(text or "")

    def pin(self, on):
        self._core.window.on_top = bool(on)


def main():
    core = Core()
    # 竖屏窗口，默认放在屏幕右侧
    user32 = ctypes.windll.user32
    sw, sh = user32.GetSystemMetrics(0), user32.GetSystemMetrics(1)
    w, h = 400, min(740, sh - 90)
    core.window = webview.create_window(
        "语音转文字", os.path.join(base_dir(), "ui.html"), js_api=Api(core),
        width=w, height=h, x=sw - w - 28, y=max(0, (sh - h) // 2 - 20),
        min_size=(340, 520), background_color="#f4f5f7", text_select=True)
    def on_closed():
        try:
            core.phone.shutdown()   # 关掉自己开的 Ollama，释放纠错模型占的内存
        finally:
            os._exit(0)
    core.window.events.closed += on_closed
    icon = os.path.join(base_dir(), "icon.ico")  # 窗口标题栏和任务栏的图标
    try:
        webview.start(core.run_background, icon=icon if os.path.isfile(icon) else None)
    except TypeError:  # 老版本 pywebview 没有 icon 参数，就用 exe 自带的图标
        webview.start(core.run_background)


if __name__ == "__main__":
    main()
