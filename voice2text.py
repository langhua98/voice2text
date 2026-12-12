"""语音转文字 —— 本地离线识别（SenseVoice + sherpa-onnx），界面见 ui.html，悬浮条见 overlay.html"""
import ctypes
import ctypes.wintypes
import json
import os
import queue
import subprocess
import tempfile
import sys
import threading
import time
import winreg

import numpy as np
import sounddevice as sd
import sherpa_onnx
import webview

import smart
from history import History
from phone_bridge import PhoneBridge, GUITHREADINFO
from tray import Tray

SAMPLE_RATE = 16000
VK_DECIMAL = 0x6E  # 小键盘的「.」键
APP_TITLE = "语音转文字"
OVERLAY_TITLE = "语音转文字 · 悬浮条"   # 悬浮条窗口的标题，按它找窗口句柄（不会显示出来）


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
user32 = ctypes.WinDLL("user32", use_last_error=True)
user32.FindWindowW.restype = ctypes.wintypes.HWND
user32.FindWindowW.argtypes = [ctypes.wintypes.LPCWSTR, ctypes.wintypes.LPCWSTR]
user32.ShowWindow.argtypes = [ctypes.wintypes.HWND, ctypes.c_int]
user32.SetWindowPos.argtypes = [ctypes.wintypes.HWND, ctypes.wintypes.HWND, ctypes.c_int, ctypes.c_int,
                                ctypes.c_int, ctypes.c_int, ctypes.c_uint]
user32.GetWindowLongW.argtypes = [ctypes.wintypes.HWND, ctypes.c_int]
user32.SetWindowLongW.argtypes = [ctypes.wintypes.HWND, ctypes.c_int, ctypes.c_long]
user32.GetForegroundWindow.restype = ctypes.wintypes.HWND
user32.MonitorFromWindow.restype = ctypes.wintypes.HANDLE
user32.MonitorFromWindow.argtypes = [ctypes.wintypes.HWND, ctypes.wintypes.DWORD]
user32.IsWindowVisible.argtypes = [ctypes.wintypes.HWND]
user32.IsIconic.argtypes = [ctypes.wintypes.HWND]
user32.SetForegroundWindow.argtypes = [ctypes.wintypes.HWND]
user32.GetWindowThreadProcessId.argtypes = [ctypes.wintypes.HWND, ctypes.POINTER(ctypes.wintypes.DWORD)]
user32.GetAsyncKeyState.restype = ctypes.c_short
EnumWindowsProc = ctypes.WINFUNCTYPE(ctypes.wintypes.BOOL, ctypes.wintypes.HWND, ctypes.wintypes.LPARAM)


user32.SetLayeredWindowAttributes.argtypes = [ctypes.wintypes.HWND, ctypes.wintypes.DWORD, ctypes.c_ubyte, ctypes.wintypes.DWORD]
user32.ClientToScreen.argtypes = [ctypes.wintypes.HWND, ctypes.POINTER(ctypes.wintypes.POINT)]
user32.GetGUIThreadInfo.argtypes = [ctypes.wintypes.DWORD, ctypes.c_void_p]
user32.MonitorFromWindow.restype = ctypes.wintypes.HANDLE
user32.MonitorFromWindow.argtypes = [ctypes.wintypes.HWND, ctypes.wintypes.DWORD]
user32.GetMonitorInfoW.argtypes = [ctypes.wintypes.HANDLE, ctypes.c_void_p]


class MONITORINFO(ctypes.Structure):
    _fields_ = [("cbSize", ctypes.wintypes.DWORD), ("rcMonitor", ctypes.wintypes.RECT),
                ("rcWork", ctypes.wintypes.RECT), ("dwFlags", ctypes.wintypes.DWORD)]


def find_my_window(title):
    """按标题找本进程自己的窗口（别的程序、同名文件夹窗口不算）"""
    found = []
    me = os.getpid()

    def cb(hwnd, _):
        n = user32.GetWindowTextLengthW(hwnd)
        if n == len(title):
            buf = ctypes.create_unicode_buffer(n + 1)
            user32.GetWindowTextW(hwnd, buf, n + 1)
            pid = ctypes.wintypes.DWORD()
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
            if buf.value == title and pid.value == me:
                found.append(hwnd)
                return False
        return True

    user32.EnumWindows(EnumWindowsProc(cb), 0)
    return found[0] if found else None


# ---------- 开机自启 ----------
RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"
RUN_NAME = "语音转文字"


def autostart_command():
    """开机时运行的命令：打包后就是 exe 本身；开发时用 pythonw（不弹黑窗口）跑这个脚本"""
    if getattr(sys, "frozen", False):
        return '"%s" --hidden' % sys.executable
    pyw = os.path.join(os.path.dirname(sys.executable), "pythonw.exe")
    if not os.path.isfile(pyw):
        pyw = sys.executable
    return '"%s" "%s" --hidden' % (pyw, os.path.abspath(__file__))


TASK_NAME = "语音转文字（管理员）"
_NOWIN = 0x08000000   # CREATE_NO_WINDOW：跑 schtasks 不闪黑窗口


def _schtasks(*args):
    try:
        r = subprocess.run(["schtasks", *args], capture_output=True, creationflags=_NOWIN, timeout=15)
        return r.returncode == 0
    except Exception:
        return False


def _run_key(on):
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY, 0, winreg.KEY_SET_VALUE) as k:
            if on:
                winreg.SetValueEx(k, RUN_NAME, 0, winreg.REG_SZ, autostart_command())
            else:
                try:
                    winreg.DeleteValue(k, RUN_NAME)
                except FileNotFoundError:
                    pass
        return True
    except OSError:
        return False


def _has_run_key():
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as k:
            v, _ = winreg.QueryValueEx(k, RUN_NAME)
            return bool(v)
    except OSError:
        return False


def _has_task(name=None):
    return _schtasks("/Query", "/TN", name or TASK_NAME)


TASK_RUN = "语音转文字（管理员启动）"


def admin_state():
    """on：现在是管理员；off：普通身份，但能免确认框切过去；setup：普通身份，要先在电脑上点一次「是」"""
    if smart.is_admin():
        return "on"
    return "off" if _has_task(TASK_RUN) else "setup"


def _window_flag(set_=None):
    """切身份重开后窗口显示还是藏在托盘（重开的命令带不了参数，用个小文件传话）。
    set_="show"/"hide" 写；不传就读一次并删掉，返回 "show"/"hide"/None"""
    f = os.path.join(os.environ.get("APPDATA", os.path.expanduser("~")), "voice2text", "next_window")
    try:
        if set_:
            with open(f, "w") as fh:
                fh.write(set_)
            return set_
        with open(f) as fh:
            v = fh.read().strip()
        os.remove(f)
        return v or None
    except OSError:
        return None


def start_unelevated():
    """管理员 -> 普通身份：让资源管理器去开（它是普通身份，开出来的程序也是普通身份）"""
    exe = sys.executable if getattr(sys, "frozen", False) else None
    if not exe:
        return False
    try:
        subprocess.Popen(["explorer.exe", exe], creationflags=_NOWIN)
        return True
    except OSError:
        return False


def _make_task(name=TASK_NAME, logon=True):
    """管理员身份的计划任务。logon=True：开机自启（注册表 Run 带不了管理员权限，会被系统跳过）；
    logon=False：不自动跑，留着让手机/电脑随时"免确认框"切到管理员身份（建的时候要管理员，只需一次）。
    用 XML 建，好关掉"用电池时不启动""跑 3 天自动停"这些默认设置"""
    cmd = autostart_command()
    exe, _, args = cmd[1:].partition('" ')
    if not logon:
        args = args.replace("--hidden", "").strip() + " --no-elevate --from-task"
    user = os.environ.get("USERDOMAIN", "") + "\\" + os.environ.get("USERNAME", "")
    esc = lambda x: x.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")
    trigger = (f"<LogonTrigger><Enabled>true</Enabled><UserId>{esc(user)}</UserId><Delay>PT5S</Delay></LogonTrigger>"
               if logon else "")
    xml = f"""<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Triggers>{trigger}</Triggers>
  <Principals><Principal id="Author"><UserId>{esc(user)}</UserId><LogonType>InteractiveToken</LogonType><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>5</Priority>
  </Settings>
  <Actions Context="Author"><Exec><Command>{esc(exe)}</Command><Arguments>{esc(args)}</Arguments></Exec></Actions>
</Task>"""
    f = os.path.join(tempfile.gettempdir(), "v2t_task.xml")
    with open(f, "w", encoding="utf-16") as fh:
        fh.write(xml)
    try:
        return _schtasks("/Create", "/TN", name, "/XML", f, "/F")
    finally:
        try:
            os.remove(f)
        except OSError:
            pass


def get_autostart():
    return _has_run_key() or _has_task()


_ADMIN_CFG = [False]   # 设置里"用管理员身份运行"（启动时填）


def set_autostart(on, admin=None):
    """admin：要不要用管理员身份自启（None = 按设置）。管理员自启要这个程序本身是管理员才能建"""
    if admin is None:
        admin = bool(_ADMIN_CFG[0])
    if on and admin and smart.is_admin() and _make_task():
        _run_key(False)
        return True
    if on:
        _run_key(True)
    else:
        _run_key(False)
    if _has_task() and not (on and admin):
        _schtasks("/Delete", "/TN", TASK_NAME, "/F")   # 不是管理员删不掉也没关系
    return True


# ---------- 管理员身份 ----------
def relaunch_as_admin(extra=()):
    """用管理员身份再开一个自己（会弹 Windows 的确认框）。成功返回 True"""
    if getattr(sys, "frozen", False):
        exe, args = sys.executable, list(sys.argv[1:])
    else:
        exe, args = sys.executable, [os.path.abspath(__file__)] + list(sys.argv[1:])
    if "--wait-pid" in args:
        i = args.index("--wait-pid")
        del args[i:i + 2]
    args = [a for a in args if a != "--no-elevate"] + list(extra)
    params = " ".join('"%s"' % a if " " in a else a for a in args)
    r = ctypes.windll.shell32.ShellExecuteW(None, "runas", exe, params, None, 1)
    return r > 32


def wait_pid_exit(argv):
    """新开的管理员进程：等老进程退干净（端口、托盘图标放出来）再启动"""
    if "--wait-pid" not in argv:
        return
    try:
        pid = int(argv[argv.index("--wait-pid") + 1])
    except (ValueError, IndexError):
        return
    h = ctypes.windll.kernel32.OpenProcess(0x00100000, False, pid)   # SYNCHRONIZE
    if h:
        ctypes.windll.kernel32.WaitForSingleObject(h, 10000)
        ctypes.windll.kernel32.CloseHandle(h)


# ---------- 全局快捷键 ----------
class KBDLLHOOKSTRUCT(ctypes.Structure):
    _fields_ = [("vkCode", ctypes.wintypes.DWORD), ("scanCode", ctypes.wintypes.DWORD),
                ("flags", ctypes.wintypes.DWORD), ("time", ctypes.wintypes.DWORD),
                ("dwExtraInfo", ctypes.c_size_t)]


HOOKPROC = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, ctypes.c_int, ctypes.wintypes.WPARAM,
                              ctypes.wintypes.LPARAM)
MOD_VK = {"ctrl": 0x11, "alt": 0x12, "shift": 0x10}
DEFAULT_HOTKEY = {"vk": VK_DECIMAL, "mods": [], "label": "小键盘 ."}


def listen_global_hotkey(events, get_hotkey):
    """全局监听开始/停止的快捷键，在任何窗口都能用。get_hotkey() 返回 {"vk", "mods"}，随时能改。
    默认的小键盘「.」：NumLock 开着时它是 VK_DECIMAL；关着时它是不带「扩展」标记的 Delete，
    这样能和键盘上单独的 Delete 键（带扩展标记）区分开。
    别的键：主键的虚拟键码对上，而且 Ctrl/Alt/Shift 按住的情况和设置的完全一样才算。"""
    kernel32 = ctypes.windll.kernel32
    u32 = ctypes.windll.user32
    u32.CallNextHookEx.argtypes = [ctypes.c_void_p, ctypes.c_int,
                                   ctypes.wintypes.WPARAM, ctypes.wintypes.LPARAM]
    u32.CallNextHookEx.restype = ctypes.c_ssize_t
    u32.SetWindowsHookExW.argtypes = [ctypes.c_int, HOOKPROC, ctypes.c_void_p,
                                      ctypes.wintypes.DWORD]
    u32.SetWindowsHookExW.restype = ctypes.c_void_p
    kernel32.GetModuleHandleW.restype = ctypes.c_void_p

    WH_KEYBOARD_LL, WM_KEYDOWN, WM_SYSKEYDOWN = 13, 0x0100, 0x0104
    VK_DELETE, LLKHF_EXTENDED = 0x2E, 0x01
    held = [False]   # 按下时吞掉了：松开也要吞掉；按住不放时只算一次

    def pressed(vk):
        return bool(user32.GetAsyncKeyState(vk) & 0x8000)

    def proc(n_code, w_param, l_param):
        if n_code == 0:
            k = ctypes.cast(l_param, ctypes.POINTER(KBDLLHOOKSTRUCT)).contents
            hk = get_hotkey()
            if hk:
                vk = int(hk.get("vk") or VK_DECIMAL)
                mods = set(hk.get("mods") or [])
                down = w_param in (WM_KEYDOWN, WM_SYSKEYDOWN)
                if vk == VK_DECIMAL and not mods:
                    hit = k.vkCode == VK_DECIMAL or (k.vkCode == VK_DELETE and not (k.flags & LLKHF_EXTENDED))
                    mods_ok = True
                else:
                    hit = k.vkCode == vk
                    mods_ok = all(pressed(v) == (m in mods) for m, v in MOD_VK.items())
                if hit:
                    if down:
                        if held[0]:
                            return 1
                        if mods_ok:
                            held[0] = True
                            events.put("toggle")
                            if "alt" in mods:
                                # 只按了 Alt 又松开，软件会以为你要点菜单栏：补一个没用的键打断它
                                u32.keybd_event(0xE8, 0, 0, 0)
                                u32.keybd_event(0xE8, 0, 2, 0)
                            return 1  # 吞掉这个键，避免在别的软件里删字或打出小数点
                    elif held[0]:
                        held[0] = False
                        return 1
        return u32.CallNextHookEx(None, n_code, w_param, l_param)

    callback = HOOKPROC(proc)
    hook = u32.SetWindowsHookExW(WH_KEYBOARD_LL, callback, kernel32.GetModuleHandleW(None), 0)
    if not hook:
        events.put("hotkey_failed")
        return
    msg = ctypes.wintypes.MSG()
    while u32.GetMessageW(ctypes.byref(msg), None, 0, 0) != 0:
        pass
    del callback


def valid_hotkey(hk):
    """检查界面传来的快捷键。单独一个字母、数字、空格、回车这类打字常用的键不行（会把打字吞掉）"""
    try:
        vk = int(hk.get("vk"))
        mods = [m for m in hk.get("mods") or [] if m in MOD_VK]
    except (TypeError, ValueError, AttributeError):
        return None
    if not (0 < vk < 255) or vk in (0x10, 0x11, 0x12, 0x5B, 0x5C):
        return None
    typing = (0x30 <= vk <= 0x5A) or vk in (0x08, 0x09, 0x0D, 0x20, 0x1B) or 0xBA <= vk <= 0xDF
    if typing and not (set(mods) & {"ctrl", "alt"}):
        return None
    return {"vk": vk, "mods": mods, "label": str(hk.get("label") or "")[:40]}


# ---------- 剪贴板 ----------
def set_clipboard(text):
    kernel32 = ctypes.windll.kernel32
    u32 = ctypes.windll.user32
    kernel32.GlobalAlloc.restype = ctypes.c_void_p
    kernel32.GlobalAlloc.argtypes = [ctypes.c_uint, ctypes.c_size_t]
    kernel32.GlobalLock.restype = ctypes.c_void_p
    kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
    kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
    u32.SetClipboardData.argtypes = [ctypes.c_uint, ctypes.c_void_p]
    u32.OpenClipboard.argtypes = [ctypes.c_void_p]
    data = text.encode("utf-16-le") + b"\x00\x00"
    for _ in range(10):  # 剪贴板可能被别的程序短暂占用
        if u32.OpenClipboard(None):
            break
        time.sleep(0.03)
    else:
        return False
    try:
        u32.EmptyClipboard()
        h = kernel32.GlobalAlloc(0x0002, len(data))  # GMEM_MOVEABLE
        p = kernel32.GlobalLock(h)
        ctypes.memmove(p, data, len(data))
        kernel32.GlobalUnlock(h)
        u32.SetClipboardData(13, h)  # CF_UNICODETEXT
    finally:
        u32.CloseClipboard()
    return True


# ---------- 悬浮条 ----------
# ---------- 输入光标位置（悬浮条跟着它）----------
class _GUID(ctypes.Structure):
    _fields_ = [("a", ctypes.c_uint32), ("b", ctypes.c_uint16), ("c", ctypes.c_uint16), ("d", ctypes.c_ubyte * 8)]

_IID_IAccessible = _GUID(0x618736E0, 0x3C3D, 0x11CF, (ctypes.c_ubyte * 8)(0x81, 0x0C, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71))


class _VARIANT(ctypes.Structure):
    _fields_ = [("vt", ctypes.c_ushort), ("r1", ctypes.c_ushort), ("r2", ctypes.c_ushort), ("r3", ctypes.c_ushort),
                ("data", ctypes.c_ulonglong * 2)]   # 64 位下 VARIANT 是 24 字节；CHILDID_SELF = 0


_oleacc = ctypes.WinDLL("oleacc")
_oleacc.AccessibleObjectFromWindow.argtypes = [ctypes.wintypes.HWND, ctypes.wintypes.DWORD, ctypes.POINTER(_GUID), ctypes.POINTER(ctypes.c_void_p)]
_LOC = ctypes.WINFUNCTYPE(ctypes.c_long, ctypes.c_void_p, ctypes.POINTER(ctypes.c_long), ctypes.POINTER(ctypes.c_long),
                          ctypes.POINTER(ctypes.c_long), ctypes.POINTER(ctypes.c_long), _VARIANT)
_REL = ctypes.WINFUNCTYPE(ctypes.c_ulong, ctypes.c_void_p)


def msaa_caret(hwnd):
    """用读屏软件那套接口（MSAA）问输入光标在哪：浏览器、新版记事本这类软件只有这样才问得到。返回 (左, 上, 下) 屏幕坐标"""
    p = ctypes.c_void_p()
    if _oleacc.AccessibleObjectFromWindow(hwnd, 0xFFFFFFF8, ctypes.byref(_IID_IAccessible), ctypes.byref(p)) != 0 or not p.value:
        return None
    try:
        vt = ctypes.cast(ctypes.cast(p, ctypes.POINTER(ctypes.c_void_p))[0], ctypes.POINTER(ctypes.c_void_p))
        l, t, w, h = ctypes.c_long(), ctypes.c_long(), ctypes.c_long(), ctypes.c_long()
        v = _VARIANT(); v.vt = 3
        hr = _LOC(vt[22])(p, ctypes.byref(l), ctypes.byref(t), ctypes.byref(w), ctypes.byref(h), v)
        if hr != 0 or h.value <= 0 or (l.value == 0 and t.value == 0):
            return None
        return l.value, t.value, t.value + h.value
    finally:
        _REL(vt[2])(p)


class Overlay:
    """说话时屏幕下方的一条：字会打到哪儿 + 正在说的字。
    关键：它绝不能抢键盘焦点，否则字会打进它自己。所以不用 pywebview 的 show()，
    而是拿到窗口句柄后用 ShowWindow(SW_SHOWNOACTIVATE) 和带 SWP_NOACTIVATE 的 SetWindowPos。"""
    W, H = 320, 64            # 量不到大小时用的（逻辑像素，按屏幕缩放换算）
    LINGER = 1.2              # 说完后再停留几秒

    def __init__(self, core):
        self.core = core
        self.window = None
        self.hwnd = None
        self.q = queue.Queue()
        self.visible = False
        self.mode = ""            # 正在显示什么：live 正在说 / final 说完的句子 / cmd 语音命令 / rec 电脑录音 / warn 打不进去
        self.anchor = None        # 这次显示的位置（跟着光标 / 屏幕下方），显示期间不变
        threading.Thread(target=self._worker, daemon=True).start()

    def enabled(self):
        return bool(self.core.phone.cfg.get("overlay", True)) and self.window is not None

    def post(self, kind, text=""):
        self.q.put((kind, text))

    def _find(self):
        if not self.hwnd:
            self.hwnd = find_my_window(OVERLAY_TITLE) or user32.FindWindowW(None, OVERLAY_TITLE)
            if self.hwnd:
                # 工具窗口（不在任务栏）+ 不抢焦点 + 总在最前 + 鼠标点穿（不挡下面的东西）
                ex = user32.GetWindowLongW(self.hwnd, -20)
                ex = (ex | 0x80 | 0x08000000 | 0x8 | 0x20 | 0x80000) & ~0x40000
                user32.SetWindowLongW(self.hwnd, -20, ex)
                user32.SetLayeredWindowAttributes(self.hwnd, 0, 246, 2)    # 稍微透一点点
                try:   # Win11 圆角
                    v = ctypes.c_int(2)
                    ctypes.windll.dwmapi.DwmSetWindowAttribute(self.hwnd, 33, ctypes.byref(v), 4)
                except Exception:
                    pass
        return self.hwnd

    @staticmethod
    def _caret():
        """输入光标在屏幕上的位置 (左, 上, 下)；拿不到（浏览器、新式软件常这样）返回 None"""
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

    def _place(self, size, anchor):
        """size：页面量出来的宽高（CSS 像素）。anchor=True 重新找位置（刚出现时）；
        False 只改大小、左上角不动（说话过程中不跟着跳）"""
        hwnd = self._find()
        if not hwnd:
            return False
        if anchor or not self.anchor:
            fg = user32.GetForegroundWindow()
            mon = user32.MonitorFromWindow(fg, 2)   # MONITOR_DEFAULTTONEAREST
            mi = MONITORINFO(cbSize=ctypes.sizeof(MONITORINFO))
            if not user32.GetMonitorInfoW(mon, ctypes.byref(mi)):
                return False
            scale = 1.0
            try:
                dx, dy = ctypes.c_uint(), ctypes.c_uint()
                ctypes.windll.shcore.GetDpiForMonitor(mon, 0, ctypes.byref(dx), ctypes.byref(dy))
                scale = (dx.value or 96) / 96
            except Exception:
                pass
            r = mi.rcWork
            caret = self._caret() if self.core.phone.cfg.get("overlay_pos", "caret") == "caret" else None
            if caret and r.left <= caret[0] < r.right and r.top <= caret[1] < r.bottom:
                self.anchor = ("caret", caret, (r.left, r.top, r.right, r.bottom), scale)
            else:
                self.anchor = ("bottom", None, (r.left, r.top, r.right, r.bottom), scale)
        kind, caret, (L, T, R, B), scale = self.anchor
        w, h = int(max(260, size[0]) * scale), int(max(40, size[1]) * scale)
        gap = int(10 * scale)
        if kind == "caret":
            x = caret[0] - int(20 * scale)            # 和光标左边对齐一点
            y = caret[2] + gap                        # 放在光标这一行下面，不挡正在打的字
            if y + h > B:
                y = caret[1] - gap - h                # 下面放不下就放上面
        else:
            x = L + (R - L - w) // 2
            y = B - h - int(18 * scale)
        x = max(L + gap, min(x, R - w - gap))
        y = max(T + gap, min(y, B - h - gap))
        # HWND_TOPMOST=-1；SWP_NOACTIVATE=0x10
        user32.SetWindowPos(hwnd, ctypes.wintypes.HWND(-1), x, y, w, h, 0x10)
        return True

    def _js(self, code):
        try:
            return self.window.evaluate_js(code)
        except Exception:
            return None

    def _show(self, mode, text):
        if not self.enabled():
            return
        t = self.core.phone.target()
        if t.get("admin") and mode in ("live", "final"):
            mode, text = "warn", "管理员窗口，字打不进去 · 在手机设置或电脑「通用」页切到管理员身份"
        self.mode = mode
        where = t.get("app") or ""
        if t.get("title"):
            where += " · " + t["title"]
        tag = t.get("style_name") if t.get("style") not in (None, "", "normal") else ""
        size = self._js("ov.set(%s, %s, %s, %s)" % (json.dumps(mode), json.dumps(where, ensure_ascii=False),
                                                    json.dumps(tag or "", ensure_ascii=False),
                                                    json.dumps(text or "", ensure_ascii=False)))
        if not isinstance(size, (list, tuple)) or len(size) != 2:
            size = (Overlay.W, Overlay.H)
        # 看窗口真实的显示状态，不只看自己记的：窗口可能被别的原因藏起来了
        showing = self.visible and self._find() and user32.IsWindowVisible(self.hwnd)
        if self._place(size, anchor=not showing) and not showing:
            user32.ShowWindow(self.hwnd, 4)     # SW_SHOWNOACTIVATE：显示但不激活
        self.visible = True

    def hide(self):
        if self._find() and user32.IsWindowVisible(self.hwnd):
            self._js("ov.fade()")               # 先淡出再藏
            time.sleep(0.17)
            user32.ShowWindow(self.hwnd, 0)     # SW_HIDE
        self.visible = False
        self.anchor = None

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
                # 积压了好几条字幕的话只要最后一条
                while kind == "partial" and not self.q.empty():
                    k2, t2 = self.q.get()
                    if k2 != "partial":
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
            if kind == "partial":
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
                self.call("line", rec)
            return
        if kind == "partial":
            self.overlay.post("partial", data)
        elif kind == "command":
            self.overlay.post("command", data)
        elif kind in ("connected", "disconnected", "paused"):
            self.update_tray()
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
                                          "close_to_tray", "overlay", "on_top", "hotkey", "overlay_pos")}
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
                          "label": smart.LABELS.get("newline" if v[0] == "newline" else v[1], v[1])}
                         for k, v in smart.COMMANDS.items()],
            "apps": apps, "styles": smart.STYLE_NAMES, "autostart": get_autostart(),
            "admin": bool(p.cfg.get("admin")), "is_admin": smart.is_admin(),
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
        threading.Timer(1.5, lambda: o.post("final", "这是悬浮条，说话时会在这里实时显示。")).start()

    # ----- 其他 -----
    def toggle(self):
        self._core.toggle()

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
        width=w, height=h, min_size=(420, 520), background_color="#0a0a0d", text_select=True,
        hidden=hidden, on_top=bool(cfg.get("on_top")))
    # 悬浮条：无边框、总在最前、不抢焦点，一开始藏着
    # 没用 transparent：pywebview 在 Windows 上做透明窗口时，页面加载会调用 Activate() 抢焦点，
    # 所以改成深色底 + Win11 圆角，看起来一样
    core.overlay.window = webview.create_window(
        OVERLAY_TITLE, os.path.join(base_dir(), "overlay.html"),
        width=Overlay.W, height=Overlay.H, frameless=True, easy_drag=False, on_top=True,
        focus=False, hidden=True, resizable=False, shadow=True, background_color="#1c1c21",
        min_size=(200, 40))   # pywebview 默认最小高 100，会把悬浮条撑高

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
