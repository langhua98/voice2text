"""手机语音输入：iPhone 在局域网里把识别出的文字实时发过来，这里把字打到电脑当前的输入框。

协议（TCP，UTF-8，一行一条，文字里的换行写成 \\n，反斜杠写成 \\\\）：
  手机 -> 电脑
    HELLO <配对码> <手机名>   第一条必须是它，电脑回 OK <电脑名> 或 ERR <原因>
    P <文字>                  这句话目前识别到的全部文字（会不断变化）
    F <文字>                  这句话说完了，最终文字
    X                         撤掉这句话已经打上去的字
    K enter|backspace|space|tab|escape|screenshot|copy|paste|newline|left|right|up|down|pcundo|redo|delete|home|end
                              （pcundo/redo = Ctrl+Z/Ctrl+Y，delete/home/end 就是那几个键；screenshot = Win+Shift+S 框选截图，escape = 退出截图，copy/paste = Ctrl+C/Ctrl+V）
    D <n>                     连按 n 次退格（手机上"撤销上一句"用）
    PING                     电脑回 PONG
    AUDIO START 16000        开始发声音（16kHz 单声道 16 位 PCM），由电脑识别 + AI 纠错
    A <base64>               一段声音（建议每 100 毫秒一段）
    AUDIO STOP               不说了，电脑把最后一句收尾
    AUDIO HALT               按了停止：马上停，没识别完的声音扔掉，不再打字、不再改字（已经打上去的留着）
  电脑 -> 手机（只在电脑识别时）
    S P <文字>               正在说的这句，实时更新
    S F <编号> <文字>        这句说完了（已经打到电脑上）
    S C <编号> <文字>        AI 纠错后的这句（电脑上已经替换好）
    S E <说明>               出错提示
  电脑 -> 手机（两种识别方式都有）
    S W <软件>\t<窗口标题>\t<风格>\t<admin|空>   字会打到哪儿（前台窗口变了就发）；admin = 管理员窗口，现在打不进去
    S X <命令>\t<说的话>              执行了语音命令（undo 要手机自己删上一句）
    S A on|off|setup                 电脑的身份：on 管理员；off 普通（手机能直接切）；setup 普通（要先在电脑上点一次"是"）
    S T <说明>                       给手机弹一个提示（不是出错）
    S H ip,ip,...                    电脑所有地址（局域网 + Tailscale），手机记下来，在外面也能连
    S I <base64 JPEG>                整个屏幕的截图（手机发 SHOT 要的）
    S B <文字>                       电脑上刚复制的文字（手机剪贴板那一栏显示，点一下复制到手机）
    S V <版本号>                     电脑端版本（代码提交次数），连上就发；只用来显示，不一样也能用
    S U <版本号>                     最新手机安装包的版本；手机比它旧就在顶部显示「有新安装包」
    S X snipdone\t                   框选截图结束了（截完 / Esc / 点了别处），手机的"退出截屏"变回"截屏"
    S R <原句>\t<新句>\t<说的话>      语音改字："把 A 改成 B" 改好了
    S L <词>                          从你的改动里记住了这个词
  手机 -> 电脑（补充）
    L <原句>\t<改后>                  你在手机上改了上一句，电脑从里面学词
    CFG style 0|1                     按软件自动调整标点 关/开
    SHOT                             截整个屏幕发到手机（正在框选截图的先退出）
    VER <版本号>                      手机 App 版本，连上就发（老 App 不发 = 版本 0）
    FB / FC / FE                      发照片、文件（分块，见 file_recv.py）：存到「下载\手机发来的」，粘贴到当前窗口
    CFG admin 0|1                     电脑切到普通 / 管理员身份（会重开电脑端，手机自动重连）
手机通过扫电脑窗口里的二维码（v2t://connect?h=IP,IP&p=端口&c=配对码&n=电脑名）拿到连接信息。
"""
import ctypes
import ctypes.wintypes as wt
import json
import os
import random
import socket
import threading
import time
import urllib.parse

import input_watch
import launcher
import smart
from phone_asr import AudioSession, Corrector, Region
import file_recv
from version import get as _get_version, phone_latest as _phone_latest

VERSION = _get_version()          # 电脑端版本号 = 代码提交次数
PHONE_LATEST = _phone_latest()    # 最新手机安装包的版本号（两边各管各的，不一样也能用）

PORT = 47890

# ---------- 往当前窗口打字 ----------
INPUT_KEYBOARD = 1
KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_UNICODE = 0x0004
VK = {"enter": 0x0D, "backspace": 0x08, "space": 0x20, "tab": 0x09, "escape": 0x1B,
      "left": 0x25, "up": 0x26, "right": 0x27, "down": 0x28,   # 方向键：手机上两指划移动光标
      "delete": 0x2E, "home": 0x24, "end": 0x23}
EXTENDED = {0x25, 0x26, 0x27, 0x28, 0x5B, 0x2E, 0x24, 0x23}   # 这些是扩展键，要带 KEYEVENTF_EXTENDEDKEY
# 组合键：依次按下，再倒序松开。screenshot = Win+Shift+S（Windows 自带框选截图）
COMBO = {"screenshot": [0x5B, 0x10, 0x53],  # Win+Shift+S
         "copy": [0x11, 0x43],                # Ctrl+C
         "paste": [0x11, 0x56],               # Ctrl+V
         "cut": [0x11, 0x58],                 # Ctrl+X
         "selectall": [0x11, 0x41],           # Ctrl+A
         "save": [0x11, 0x53],                # Ctrl+S
         "shiftenter": [0x10, 0x0D],          # Shift+Enter（聊天软件里换行不发送）
         "pcundo": [0x11, 0x5A],              # Ctrl+Z（电脑上撤销）
         "redo": [0x11, 0x59]}                # Ctrl+Y（重做）


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [("wVk", wt.WORD), ("wScan", wt.WORD), ("dwFlags", wt.DWORD),
                ("time", wt.DWORD), ("dwExtraInfo", ctypes.c_size_t)]


class MOUSEINPUT(ctypes.Structure):
    _fields_ = [("dx", wt.LONG), ("dy", wt.LONG), ("mouseData", wt.DWORD),
                ("dwFlags", wt.DWORD), ("time", wt.DWORD), ("dwExtraInfo", ctypes.c_size_t)]


class HARDWAREINPUT(ctypes.Structure):
    _fields_ = [("uMsg", wt.DWORD), ("wParamL", wt.WORD), ("wParamH", wt.WORD)]


class _U(ctypes.Union):
    _fields_ = [("ki", KEYBDINPUT), ("mi", MOUSEINPUT), ("hi", HARDWAREINPUT)]


class INPUT(ctypes.Structure):
    _fields_ = [("type", wt.DWORD), ("u", _U)]


user32 = ctypes.WinDLL("user32", use_last_error=True)
user32.SendInput.argtypes = [wt.UINT, ctypes.POINTER(INPUT), ctypes.c_int]
user32.SendInput.restype = wt.UINT
user32.GetForegroundWindow.restype = wt.HWND


class GUITHREADINFO(ctypes.Structure):
    _fields_ = [("cbSize", wt.DWORD), ("flags", wt.DWORD), ("hwndActive", wt.HWND),
                ("hwndFocus", wt.HWND), ("hwndCapture", wt.HWND), ("hwndMenuOwner", wt.HWND),
                ("hwndMoveSize", wt.HWND), ("hwndCaret", wt.HWND), ("rcCaret", wt.RECT)]


user32.GetWindowThreadProcessId.argtypes = [wt.HWND, ctypes.POINTER(wt.DWORD)]
user32.GetGUIThreadInfo.argtypes = [wt.DWORD, ctypes.POINTER(GUITHREADINFO)]


def focus_target():
    """当前光标所在的输入框：(前台窗口, 有键盘焦点的控件)。
    同一个窗口里换了输入框（比如微信从聊天框点到搜索框）也能分辨出来"""
    fg = user32.GetForegroundWindow()
    info = GUITHREADINFO(cbSize=ctypes.sizeof(GUITHREADINFO))
    tid = user32.GetWindowThreadProcessId(fg, None)
    focus = info.hwndFocus if tid and user32.GetGUIThreadInfo(tid, ctypes.byref(info)) else None
    return (fg, focus)


def _own_window():
    """前台窗口是不是这个程序自己的（开发时进程名是 python，只能按进程号认）"""
    pid = wt.DWORD()
    user32.GetWindowThreadProcessId(user32.GetForegroundWindow(), ctypes.byref(pid))
    return pid.value == os.getpid()


def smart_focus():
    return focus_target()


def _key(vk=0, scan=0, flags=0):
    i = INPUT(type=INPUT_KEYBOARD)
    i.u.ki = KEYBDINPUT(vk, scan, flags, 0, 0)
    return i


def _vk_press(vk):
    ext = 0x0001 if vk in EXTENDED else 0
    return [_key(vk=vk, flags=ext), _key(vk=vk, flags=ext | KEYEVENTF_KEYUP)]


def _combo_press(vks):
    ext = 0x0001  # KEYEVENTF_EXTENDEDKEY：Win 键是扩展键
    down = [_key(vk=v, flags=ext if v == 0x5B else 0) for v in vks]
    up = [_key(vk=v, flags=(ext if v == 0x5B else 0) | KEYEVENTF_KEYUP) for v in reversed(vks)]
    return down + up


def _char_press(ch):
    if ch == "\n":
        return _vk_press(VK["enter"])
    data = ch.encode("utf-16-le")  # 超出 BMP 的字（如 emoji）要拆成两个 UTF-16 单元
    out = []
    for k in range(0, len(data), 2):
        unit = int.from_bytes(data[k:k + 2], "little")
        out += [_key(scan=unit, flags=KEYEVENTF_UNICODE),
                _key(scan=unit, flags=KEYEVENTF_UNICODE | KEYEVENTF_KEYUP)]
    return out


def send_inputs(items):
    if not items:
        return True
    arr = (INPUT * len(items))(*items)
    return user32.SendInput(len(items), arr, ctypes.sizeof(INPUT)) == len(items)


class Typer:
    """记住这句话已经打了哪些字。新结果到了只改不同的部分：多出来的退格删掉，再补上新的。"""

    def __init__(self):
        self.typed = ""
        self.hwnd = None          # 实际是 focus_target() 的结果：(窗口, 输入框)
        self.lock = threading.Lock()
        self.epoch = 0            # 真人按键/点鼠标的次数（input_watch 线程累加）
        self.seen = 0

    def user_input(self):
        """input_watch 回调：真人动了键盘或鼠标。这里只计数，不碰锁，保证马上返回"""
        self.epoch += 1

    def interrupted(self):
        """打了一半的字被打断了吗：真人动过键盘/鼠标，或者光标换了输入框。
        被打断后光标可能不在原来的位置，再按原来的位置退格会删错字"""
        moved = self.epoch != self.seen
        self.seen = self.epoch
        return bool(self.typed) and (moved or focus_target() != self.hwnd)

    def update(self, text, final):
        with self.lock:
            hwnd = focus_target()
            if hwnd != self.hwnd:
                # 换了输入框：不去删别处的字，从头开始
                self.typed = ""
                self.hwnd = hwnd
            n = 0
            m = min(len(self.typed), len(text))
            while n < m and self.typed[n] == text[n]:
                n += 1
            items = []
            for _ in range(len(self.typed) - n):
                items += _vk_press(VK["backspace"])
            for ch in text[n:]:
                items += _char_press(ch)
            ok = send_inputs(items)
            self.typed = "" if final else text
            return ok

    def same_window(self):
        return focus_target() == self.hwnd

    def cancel(self):
        with self.lock:
            if self.typed and focus_target() == self.hwnd and not self.interrupted():
                send_inputs([x for _ in self.typed for x in _vk_press(VK["backspace"])])
            self.typed = ""

    def key(self, name):
        with self.lock:
            self.typed = ""  # 按了别的键，这句话就算结束了
            if name in VK:
                send_inputs(_vk_press(VK[name]))
            elif name in COMBO:
                send_inputs(_combo_press(COMBO[name]))

    def alt_tab(self, n):
        """按住 Alt，按 n 下 Tab，再松开 Alt：切到任务栏上往后第 n 个窗口"""
        with self.lock:
            self.typed = ""
            send_inputs([_key(vk=0x12)])
            for _ in range(n):
                time.sleep(0.03)
                send_inputs(_vk_press(VK["tab"]))
            time.sleep(0.05)
            send_inputs([_key(vk=0x12, flags=KEYEVENTF_KEYUP)])

    def backspace(self, n):
        with self.lock:
            self.typed = ""
            send_inputs([x for _ in range(max(0, min(n, 1000))) for x in _vk_press(VK["backspace"])])


# ---------- 配对码、本机地址 ----------
def _config_path():
    d = os.path.join(os.environ.get("APPDATA", os.path.expanduser("~")), "voice2text")
    os.makedirs(d, exist_ok=True)
    return os.path.join(d, "phone.json")


DEFAULTS = {"correct": True, "model": "macbert", "words": [],
            "auto_style": True,      # 按软件自动调整标点
            "para_gap": 6,           # 写文档时停顿超过这么多秒，下一句另起一段（0 = 不分段）
            "learned": {},           # "错词|对词" -> 改过几次
            "replace": {},           # 改过两次以上的：以后直接替换
            "phones": {},            # 连过的手机：名字 -> 上次连上的时间
            "commands_off": [],      # 关掉的语音命令
            "phrases": {},           # 自己加的短语："说什么" -> "打出什么"
            "app_styles": {},        # 自己给软件定的风格：进程名 -> chat/code/doc/normal
            # 下面是电脑端程序本身的设置
            "close_to_tray": True,   # 点窗口的 × 时缩到托盘，不退出
            "overlay": True,         # 说话时屏幕下方显示悬浮条
            "on_top": False,         # 窗口置顶
            "hotkey": {"vk": 0x6E, "mods": [], "label": "小键盘 ."}}   # 电脑麦克风开始/停止的快捷键

# 界面能改的设置
EDITABLE = ("correct", "model", "words", "auto_style", "para_gap", "learned", "replace",
            "commands_off", "phrases", "app_styles", "close_to_tray", "overlay", "on_top", "hotkey", "admin", "overlay_pos", "overlay_style", "overlay_xy")


def load_config():
    """配对码 + 纠错设置，存在 %APPDATA%\\voice2text\\phone.json"""
    cfg = {}
    for p in (_config_path(), _config_path() + ".tmp"):   # 主文件坏了，试试上次没替换完的临时文件
        try:
            with open(p, encoding="utf-8") as f:
                cfg = json.load(f)
            if isinstance(cfg, dict) and cfg.get("code"):
                break
        except Exception:
            cfg = {}
    if not isinstance(cfg, dict):
        cfg = {}
    for k, v in DEFAULTS.items():
        if not isinstance(cfg.get(k, v), type(v)) and not (isinstance(v, (int, float)) and isinstance(cfg.get(k), (int, float))):
            cfg[k] = v                    # 类型不对（手改坏了）：用默认值
        cfg.setdefault(k, json.loads(json.dumps(v)))   # 复制一份，免得改到 DEFAULTS
    if not cfg.get("csc_v1"):
        # 以前默认用 Ollama 大模型纠错（占满核显，打字的窗口都卡）：升级后换成 MacBERT，只换一次，之后听你的
        cfg["model"], cfg["csc_v1"] = "macbert", True
        save_config(cfg)
    code = str(cfg.get("code", ""))
    if not (len(code) == 6 and code.isdigit()):
        cfg["code"] = "%06d" % random.SystemRandom().randint(0, 999999)
        save_config(cfg)
    return cfg


def save_config(cfg):
    """先写临时文件再替换：写到一半程序被关掉也不会把文件写坏。
    文件坏了会重新生成配对码，所有配对过的手机就都得重新扫码"""
    path = _config_path()
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=1)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def _mins(m):
    """分钟数 -> 「35 分钟」/「2 小时 5 分钟」"""
    m = int(m or 0)
    return "%d 分钟" % m if m < 60 else ("%d 小时" % (m // 60) + (" %d 分钟" % (m % 60) if m % 60 else ""))


def _escape(s):
    return s.replace("\\", "\\\\").replace("\r", "").replace("\n", "\\n")


def lan_ips():
    ips = []
    try:  # 走默认路由的那块网卡排第一（不会真的发包）
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("10.255.255.255", 1))
        ips.append(s.getsockname()[0])
        s.close()
    except Exception:
        pass
    try:
        for ip in socket.gethostbyname_ex(socket.gethostname())[2]:
            if ip not in ips and not ip.startswith(("127.", "169.254.")):
                ips.append(ip)
    except Exception:
        pass
    return ips


def tailscale_ips():
    """Tailscale 的地址（100.x.x.x）：手机在外面（不在同一个 WiFi）也能通过它连到电脑"""
    exe = os.path.join(os.environ.get("ProgramFiles", r"C:\Program Files"), "Tailscale", "tailscale.exe")
    if not os.path.exists(exe):
        return []
    try:
        import subprocess
        r = subprocess.run([exe, "ip", "-4"], capture_output=True, text=True, timeout=4, creationflags=0x08000000)
        return [x.strip() for x in r.stdout.split() if x.strip().startswith("100.")]
    except Exception:
        return []


_ts_cache = {"t": 0, "ips": []}


def all_ips():
    """手机要试的地址：局域网的排前面（在家快），Tailscale 的排最后（在外面用）"""
    if time.time() - _ts_cache["t"] > 30:
        _ts_cache["ips"], _ts_cache["t"] = tailscale_ips(), time.time()
    ips = [ip for ip in lan_ips() if not ip.startswith("100.")]
    return ips + [ip for ip in _ts_cache["ips"] if ip not in ips]


def qr_svg(text):
    """手机扫的二维码。深色码、白底，深色界面里也好扫"""
    try:
        import segno
        return segno.make(text, error="m").svg_inline(border=2, dark="#111", light="#fff", omitsize=True)
    except Exception:
        return ""


def _unescape(s):
    out, i = [], 0
    while i < len(s):
        c = s[i]
        if c == "\\" and i + 1 < len(s):
            out.append("\n" if s[i + 1] == "n" else s[i + 1])
            i += 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


# ---------- 服务 ----------
class PhoneBridge:
    """on_event(kind, data) 把状态告诉界面：
    ('listening', {...}) ('connected', 手机名) ('disconnected', 手机名)
    ('partial', 文字) ('final', {"id", "text"}) ('corrected', {"id", "text"})
    ('target', 前台窗口) ('command', 命令名) ('paused', True/False) ('error', 说明)"""

    def __init__(self, on_event, engine_getter=lambda: None):
        self.on_event = on_event
        self.stats_getter = None       # 主程序填：history.stats（「说话统计」命令用）
        launcher.warm()                # 先在后台读好开始菜单里的软件，说「打开 ××」时不用等
        self.engine_getter = engine_getter     # 电脑上的 SenseVoice（手机只收音时用）
        self.admin_state = lambda: "on"        # 电脑是不是管理员身份：on / off（手机能直接切）/ setup（要先在电脑上点一次）
        self.on_admin = None                   # 手机要切管理员身份：on_admin(True/False) -> 给手机的说明
        self.cfg = load_config()
        self.code = self.cfg["code"]
        self.typer = Typer()
        self.region = Region(self.typer)
        self.corrector = Corrector(
            lambda: self.cfg,
            lambda st: self.on_event("llm", st if self.cfg["correct"] else "已关闭"))
        self.client = None
        self.client_name = ""
        self.phone_ver = None               # 连着的手机 App 的版本号
        self.lock = threading.Lock()
        self.send_lock = threading.Lock()
        self.sid = 0
        self.context = []                      # 最近几句，给纠错当上文
        self.code_lock = threading.Lock()
        self.fails = []                        # 最近输错配对码的时间
        self.locked_until = 0
        self.text_skip = False                 # 手机识别模式：这句被你打断了，剩下的不打
        self.cmd_hold = False                  # 手机识别模式：这句像命令，先没打出来
        self.fg = smart.foreground()           # 前台窗口（字会打到哪儿）
        self.sw_at, self.sw_fg, self.sw_n = 0.0, None, 0   # 「切换窗口」连着说：往后切第几个
        self.last_text = None                  # 最后打上去的一句（语音改字用）
        self.last_epoch = -1
        self.last_focus = None
        self.last_final_at = 0.0               # 上一句打完的时间（写文档时判断要不要分段）
        self.para = None                       # 这句要不要另起一段（这句第一次出字时定下来）
        self.paused = False                    # 暂停接收：手机发来的字和按键都不打
        self.pause_told = False                # 暂停后已经告诉过手机了
        self.sessions = set()                  # 正在收音的会话（暂停时停掉）
        self.files = file_recv.FileReceiver()  # 手机发来的照片、文件
        self._apply_smart()

    def _apply_smart(self):
        """把设置里的命令开关、短语、软件风格交给 smart（马上生效）"""
        smart.DISABLED = set(self.cfg.get("commands_off") or [])
        smart.PHRASES = dict(self.cfg.get("phrases") or {})
        smart.OVERRIDES = {k.lower(): v for k, v in (self.cfg.get("app_styles") or {}).items()
                           if v in smart.STYLE_NAMES}

    # ----- 纠错设置（界面调用）-----
    def settings(self):
        return {"correct": self.cfg["correct"], "model": self.cfg["model"],
                "words": self.cfg["words"], "status": self.corrector.status,
                "auto_style": self.cfg["auto_style"]}

    def set_settings(self, s):
        self.update(s)

    def update(self, s):
        """界面改了设置：存起来，马上生效"""
        llm = False
        with self.lock:
            for k in EDITABLE:
                if k in s:
                    if k in ("correct", "model") and s[k] != self.cfg.get(k):
                        llm = True
                    self.cfg[k] = s[k]
            if "words" in s:
                self.cfg["words"] = [w for w in self.cfg["words"] if isinstance(w, str) and w.strip()][-200:]
            save_config(self.cfg)
        self._apply_smart()
        if llm:
            self.corrector.model = None        # 模型可能换了，下次重新检查
            threading.Thread(target=self._check_llm, daemon=True).start()
        if "app_styles" in s or "auto_style" in s:
            exe = self.fg.get("exe", "")       # 当前软件的风格按新规则重算
            self.fg = dict(self.fg, style=smart.OVERRIDES.get(exe, smart.APPS.get(exe, ("", "normal"))[1]))
            self.on_event("target", self.target())
            if self.client:
                self._send_where(self.client)

    def target(self):
        """字会打到哪儿（给界面）：软件名、窗口标题、风格"""
        fg = dict(self.fg)
        fg["style"] = self._style()
        fg["style_name"] = smart.STYLE_NAMES.get(fg["style"], "")
        return fg

    def phones(self):
        """连过的手机，最近连的在前：[{"name", "t", "online"}]"""
        cur = self.client_name if self.client else ""
        return [{"name": n, "t": t, "online": n == cur}
                for n, t in sorted(self.cfg.get("phones", {}).items(), key=lambda x: -x[1])]

    def set_paused(self, on):
        """暂停接收手机：连接不断（断了手机会以为配对码错了），只是字和按键都不打"""
        self.paused = bool(on)
        self.pause_told = False
        if self.paused:
            for s in list(self.sessions):
                s.drop()
            self.region.reset()
            self.typer.typed = ""
        self.on_event("paused", self.paused)

    def _tell_paused(self, conn):
        if not self.pause_told:
            self.pause_told = True
            self._send(conn, "S E " + _escape("电脑端暂停接收了，字不会打到电脑上（在电脑托盘菜单里取消暂停）"))

    def _check_llm(self):
        if self.cfg["correct"]:
            self.corrector.check()
        self.on_event("llm", self.corrector.status if self.cfg["correct"] else "已关闭")

    def shutdown(self):
        """程序退出时调用"""
        self.corrector.shutdown()

    def _send(self, conn, line):
        with self.send_lock:
            try:
                conn.sendall((line + "\n").encode("utf-8"))
            except OSError:
                pass

    # ----- 电脑识别的结果 -----
    def _asr_partial(self, conn, text):
        # 像命令的开头（"回车""删掉上一句"）先不打，免得字闪一下又删掉
        self.region.set_partial("" if smart.maybe_command(text) else self._para() + self._fmt(text, False))
        self._send(conn, "S P " + _escape(text))
        self.on_event("partial", text)

    def _asr_final(self, conn, text):
        rep = smart.phrase(text)
        if rep:                                # 你加的短语：原样打出去，不纠错
            pre = self._para()
            self._sentence_done()
            self.sid += 1
            self.region.add_final(self.sid, pre + rep, settled=True)
            self._send(conn, "S F %d %s" % (self.sid, _escape(rep)))
            self.on_event("final", {"id": self.sid, "text": rep, "phrase": text})
            self._mark_last(pre + rep)
            return
        if self._special(conn, text, lambda: self.region.set_partial("")):
            self.para = None
            return
        text = self._fmt(text, True)
        pre = self._para()                     # 另起一段的话前面多一个回车（不给手机、不给纠错）
        self._sentence_done()
        self.sid += 1
        sid = self.sid
        fix = bool(self.cfg["correct"])
        typed = self.region.add_final(sid, pre + text, settled=not fix)
        self._send(conn, "S F %d %s" % (sid, _escape(text)))
        self.on_event("final", {"id": sid, "text": text})
        if fix and typed:
            ctx = self.context[-2:]

            def done(i, new):
                if new:
                    new = self._fmt(new, True)
                    if self.last_text == pre + text:
                        self.last_text = pre + new
                if self.region.settle(i, pre + new if new else None) and new:
                    self._send(conn, "S C %d %s" % (i, _escape(new)))
                    self.on_event("corrected", {"id": i, "text": new})
                    self.context = [new if c == text else c for c in self.context]

            self.corrector.submit(sid, text, ctx, done)
        self.context = (self.context + [text])[-5:]
        if typed:
            self._mark_last(pre + text)

    # ----- 聪明的部分：按软件调标点、语音命令、语音改字、学词 -----
    def _style(self):
        return self.fg.get("style", "normal") if self.cfg.get("auto_style", True) else "normal"

    def _fmt(self, text, final):
        """学过的词直接换掉，再按当前软件调整标点"""
        return smart.styled(smart.apply_replacements(text, self.cfg.get("replace")), self._style(), final)

    def _para(self):
        """写文档（Word、记事本、Outlook…）时，和上一句隔了好几秒就另起一段：返回 "\n" 或 """""
        if self.para is None:
            gap = float(self.cfg.get("para_gap") or 0)
            self.para = bool(
                gap > 0 and self._style() == "doc" and self.last_text
                and time.time() - self.last_final_at > gap
                and self.typer.epoch == self.last_epoch and smart_focus() == self.last_focus)
        return "\n" if self.para else ""

    def _sentence_done(self):
        self.para = None
        self.last_final_at = time.time()

    def _mark_last(self, text):
        """记下最后打上去的一句，之后可以说"把 A 改成 B"来改它"""
        self.last_text = text
        self.last_epoch = self.typer.epoch
        self.last_focus = smart_focus()

    def _forget_last(self):
        self.last_text = None

    def _special(self, conn, text, clear_partial):
        """语音命令 / 语音改字：处理了返回 True（这句话不当文字打出去）"""
        cmd = smart.command(text)
        if cmd:
            clear_partial()
            self._do_cmd(conn, cmd, text)
            self.on_event("partial", "")
            return True
        app = smart.open_command(text)
        if app:
            target = launcher.find(app)
            if target:                         # 电脑上找不到这个软件：当普通的一句话打出去
                clear_partial()
                self._open_app(conn, target, text)
                self.on_event("partial", "")
                return True
        ed = smart.edit_command(text)
        if ed:
            clear_partial()
            if self._edit_last(conn, ed[0], ed[1], text):
                self.on_event("partial", "")
                return True
            # 上一句里没有这个词，或者改不了（你动过键盘鼠标）：就当普通的一句话
        return False

    def _do_cmd(self, conn, cmd, spoken):
        kind, name = cmd
        if kind == "newline":
            name = "shiftenter" if self._style() == "chat" else "enter"
            kind = "key"
        if kind == "key":
            self.region.reset()
            self.typer.key(name)
        if kind == "switch":
            self.region.reset()
            self._switch_window()
            name = "switch"
        if kind == "stats":
            name = "stats"
        self._forget_last()
        label = "newline" if cmd[0] == "newline" else name
        # 手机认不得的命令名会原样显示，所以新命令直接发中文名（不用等手机更新）
        shown = smart.LABELS[label] if label in ("switch", "stats") else label
        if label == "stats":
            shown = self._stats_text() or shown
        self._send(conn, "S X %s\t%s" % (shown, _escape(spoken)))
        if name == "screenshot":
            self._watch_snip(conn)
        self.on_event("command", shown if label == "stats" else smart.LABELS.get(label, label))

    def _stats_text(self):
        """「说话统计」：今天说了多少字、省了多少分钟（一句话，悬浮条和手机上都放得下）"""
        if not self.stats_getter:
            return None
        try:
            st = self.stats_getter()
        except Exception:
            return None
        t, w = st["today"], st["week"]
        return "今天 %d 字 · 省 %s · 这周 %d 字" % (t["chars"], _mins(t["saved_min"]), w["chars"])

    def _open_app(self, conn, target, spoken):
        """「打开 ××」：开着就切过去，没开就启动"""
        self.region.reset()
        self._forget_last()
        kind, _, name = target
        ok = launcher.run(target)
        shown = ("切到 " if kind == "switch" else "打开 ") + name
        if not ok:
            shown += "（没切过去）"
        self._send(conn, "S X %s\t%s" % (shown, _escape(spoken)))
        self.on_event("command", shown)

    def _switch_window(self):
        """说「切换窗口」：切到上一个用过的窗口。8 秒内接着说、中间没自己点别的窗口，
        就再往后切一个（Alt 按住多按几下 Tab），这样能一个个轮过去，不会只在两个窗口之间来回"""
        now = time.time()
        fg = user32.GetForegroundWindow()
        if now - self.sw_at < 8 and fg and fg == self.sw_fg:
            self.sw_n += 1
        else:
            self.sw_n = 1
        self.typer.alt_tab(self.sw_n)
        self.sw_at = now

        def note():
            time.sleep(0.4)
            self.sw_fg = user32.GetForegroundWindow()
        threading.Thread(target=note, daemon=True).start()

    def _watch_snip(self, conn):
        """按了截屏：等框选截图的遮罩出来，再等它消失（截完、按了 Esc、点了别处），
        然后告诉手机「截完了」，手机上的「退出截屏」变回「截屏」"""
        self.snip_epoch = getattr(self, "snip_epoch", 0) + 1
        me = self.snip_epoch

        def run():
            t0 = time.time()
            seen = False
            gone = 0
            while time.time() - t0 < 180 and me == self.snip_epoch:
                time.sleep(0.25)
                on = smart.snipping()
                if on:
                    seen, gone = True, 0
                elif seen or time.time() - t0 > 4:   # 4 秒还没出来：没截成
                    gone += 1
                    if gone >= 2 or not seen:
                        break
            if me == self.snip_epoch and self.client is conn:
                self._send(conn, "S X snipdone\t")

        threading.Thread(target=run, daemon=True).start()

    def _got_file(self, conn, path):
        """手机发来的文件收好了：放进剪贴板，粘贴到当前窗口（暂停接收时只存不贴）"""
        name = os.path.basename(path)
        kind = "照片" if file_recv.is_image(path) else "文件"
        if self.paused:
            self._send(conn, "S T " + _escape("电脑暂停接收：%s存在 下载\手机发来的" % kind))
            return
        from winapi import set_clipboard_files
        dib = file_recv.dib_of(path) if file_recv.is_image(path) else None
        if not set_clipboard_files([path], dib):
            self._send(conn, "S T " + _escape("%s存好了，但剪贴板被占用，没粘贴：%s" % (kind, name)))
            return
        self.region.reset()
        self.text_skip = False
        self._forget_last()
        time.sleep(0.05)
        self.typer.key("paste")
        self._send(conn, "S T " + _escape("%s已贴到电脑：%s" % (kind, name)))
        self.on_event("command", "收到%s · 已粘贴" % kind)

    def _send_screen(self, conn):
        """手机要看电脑屏幕：正在框选截图的先退出，截整个屏幕（鼠标所在那块）发给手机"""
        def run():
            if smart.snipping():
                self.snip_epoch = getattr(self, "snip_epoch", 0) + 1   # 不用等截图框了
                self.typer.key("escape")
                for _ in range(12):
                    time.sleep(0.1)
                    if not smart.snipping():
                        break
                time.sleep(0.25)                                       # 等遮罩的淡出动画完
                self._send(conn, "S X snipdone\t")
            data = smart.grab_screen()
            if not data:
                self._send(conn, "S T 截不了电脑屏幕")
                return
            import base64
            self._send(conn, "S I " + base64.b64encode(data).decode("ascii"))
            self.on_event("command", "截屏发到手机")

        threading.Thread(target=run, daemon=True).start()

    def _edit_last(self, conn, a, b, spoken):
        """把上一句里的 a 换成 b：电脑上只退格改动的部分，再补上新字"""
        got = self.region.replace_last(a, b)      # 电脑识别：上一句可能还在等纠错，直接在里面改
        if got:
            old, new = got
        else:
            old = self.last_text
            if not old or a not in old or self.typer.typed:
                return False
            if self.typer.epoch != self.last_epoch or smart_focus() != self.last_focus:
                return False                      # 你动过键盘鼠标或换了输入框：光标不一定还在句尾
            new = old.replace(a, b, 1)
            n = 0
            while n < min(len(old), len(new)) and old[n] == new[n]:
                n += 1
            self.typer.backspace(len(old) - n)
            self.typer.update(new[n:], final=True)
        self._mark_last(new)
        self.context = [new if c == old else c for c in self.context]
        o, n2 = old.lstrip("\n"), new.lstrip("\n")   # 分段加的回车不给手机看
        self._send(conn, "S R %s\t%s\t%s" % (_escape(o), _escape(n2), _escape(spoken)))
        self.on_event("corrected", {"id": None, "text": n2})
        self._learn(o, n2, quiet=True)
        return True

    def _learn(self, old, new, quiet=False):
        """你改了一句话：从改动里找出"词"。新词加进常用词（AI 纠错会照它改）；
        同样的改动出现两次，以后直接替换"""
        pairs = smart.learn(old, new)
        if not pairs:
            return []
        added = []
        with self.lock:
            for a, b in pairs:
                key = a + "|" + b
                n = self.cfg["learned"].get(key, 0) + 1
                self.cfg["learned"][key] = n
                if n >= 2 and a not in b:
                    self.cfg["replace"][a] = b
                if not quiet and b not in self.cfg["words"]:
                    self.cfg["words"].append(b)
                    added.append(b)
            self.cfg["words"] = self.cfg["words"][-200:]
            save_config(self.cfg)
        if added:
            self.on_event("words", self.cfg["words"])
        return added

    def _watch_focus(self):
        """前台窗口变了就告诉手机：字会打到哪儿"""
        last = None
        while True:
            time.sleep(0.4)
            try:
                fg = smart.foreground()
            except Exception:
                continue
            if fg.get("exe") == "语音转文字" or _own_window():
                continue          # 点了这个程序自己的窗口（主窗口、悬浮条），不算换了地方
            self.fg = fg
            key = (fg["exe"], fg["title"], self._style(), fg.get("admin"))
            if key != last:
                last = key
                self.on_event("target", self.target())
                c = self.client
                if c:
                    self._send_where(c)   # 管理员窗口：手机上会出"切到管理员"按钮

    def _phone_version(self, conn, v):
        """手机报来的版本号（None = 超时没报）。只报一次给界面"""
        if conn is not self.client:
            return
        if v is None:
            if self.phone_ver is not None:
                return
            v = 0
        try:
            self.phone_ver = int(v)
        except ValueError:
            self.phone_ver = 0
        self.on_event("version", self.version_info())

    def version_info(self):
        """{"pc": 电脑版本, "phone": 手机版本或 None（没连）, "latest": 最新手机安装包版本,
            "old": "phone"（有更新的手机安装包，装不装随你）/ ""}"""
        ph = self.phone_ver if self.client else None
        old = "phone" if ph is not None and ph < PHONE_LATEST else ""
        return {"pc": VERSION, "phone": ph, "latest": PHONE_LATEST, "old": old}

    def _send_where(self, conn):
        fg = self.fg
        self._send(conn, "S W %s\t%s\t%s\t%s" % (_escape(fg["app"]), _escape(fg["title"]), self._style(),
                                               "admin" if fg.get("admin") else ""))

    # ----- 配对码防暴力猜 -----
    MAX_FAILS, FAIL_WINDOW, LOCK_SECS = 10, 600, 300

    def _check_code(self, conn, code):
        """所有连接排队检查（同时开很多连接也只能每秒试一次）；
        10 分钟内错 10 次就锁 5 分钟，期间谁都连不上"""
        with self.code_lock:
            now = time.time()
            if now < self.locked_until:
                left = int(self.locked_until - now + 59) // 60
                self._send(conn, "ERR 配对码试错太多，%d 分钟后再连" % left)
                return False
            if code == self.code:
                self.fails = []
                return True
            time.sleep(1)
            self.fails = [t for t in self.fails if now - t < self.FAIL_WINDOW] + [now]
            if len(self.fails) >= self.MAX_FAILS:
                self.locked_until = now + self.LOCK_SECS
                self.fails = []
                self.on_event("error", "有设备连续输错配对码，已暂停连接 5 分钟。可以点“换配对码”")
            self._send(conn, "ERR 配对码不对")
            return False

    def new_code(self):
        """换一个配对码：旧二维码作废，已经连着的手机不受影响（下次重连要重新扫）"""
        with self.code_lock:
            self.cfg["code"] = "%06d" % random.SystemRandom().randint(0, 999999)
            self.code = self.cfg["code"]
            save_config(self.cfg)
            self.locked_until = 0
            self.fails = []
        self.on_event("info", self.info())

    def info(self):
        ips = all_ips()
        url = "v2t://connect?" + urllib.parse.urlencode(
            {"h": ",".join(ips), "p": PORT, "c": self.code, "n": socket.gethostname()}, safe=",")
        return {"code": self.code, "ips": ips, "port": PORT, "url": url, "qr": qr_svg(url),
                "host": socket.gethostname(), "phone": self.client_name if self.client else ""}

    def start(self):
        threading.Thread(target=self._serve, daemon=True).start()
        threading.Thread(target=self._watch_ips, daemon=True).start()
        threading.Thread(target=self._watch_focus, daemon=True).start()
        threading.Thread(target=self._watch_clipboard, daemon=True).start()
        threading.Thread(target=self._check_llm, daemon=True).start()  # 提前把纠错模型加载好
        if not input_watch.start(self.typer.user_input):
            self.on_event("error", "没能监听键盘鼠标：说话时请别动键盘鼠标，免得删错字")

    def _watch_clipboard(self):
        """电脑上复制了文字：发给手机，手机的剪贴板那一栏显示出来，点一下就复制到手机上"""
        from winapi import clipboard_seq, get_clipboard_text
        last = clipboard_seq()
        while True:
            time.sleep(0.5)
            try:
                seq = clipboard_seq()
                if seq == last:
                    continue
                last = seq
                t = (get_clipboard_text() or "").strip()
                if not t:
                    continue
                # 记下来：手机这会儿没连着（App 在后台、锁屏）的话，等它连上再补发
                self.clip_last = (t[:5000], time.time(), self.client)
                c = self.client
                if c:
                    self._send(c, "S B " + _escape(t[:5000]))
            except Exception:
                pass

    def _watch_ips(self):
        # 换了 WiFi、IP 变了：二维码跟着更新，手机重新扫就能连
        last = all_ips()
        while True:
            time.sleep(5)
            ips = all_ips()
            if ips != last:
                last = ips
                self.on_event("info", self.info())

    def _serve(self):
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        for i in range(30):          # 切换管理员身份时老的那个还没退完：等它放出端口（最多 15 秒）
            try:
                srv.bind(("0.0.0.0", PORT))
                break
            except OSError:
                if i == 29:
                    self.on_event("error", "端口 %d 被占用，是不是已经开了一个？" % PORT)
                    return
                time.sleep(0.5)
        srv.listen(4)
        self.on_event("listening", self.info())
        while True:
            conn, addr = srv.accept()
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn):
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        conn.settimeout(10)  # 配对前 10 秒内必须说 HELLO
        f = conn.makefile("rb")
        name = ""
        session = None
        try:
            first = f.readline().decode("utf-8", "replace").rstrip("\r\n")
            parts = first.split(" ", 2)
            if len(parts) < 2 or parts[0] != "HELLO":
                return
            if not self._check_code(conn, parts[1]):
                return
            name = _unescape(parts[2]) if len(parts) > 2 else "iPhone"
            with self.lock:
                old = self.client
                self.client, self.client_name = conn, name
                self.phone_ver = None
            if old:  # 只保留一部手机
                try:
                    old.close()
                except Exception:
                    pass
            conn.sendall(("OK %s\n" % socket.gethostname()).encode("utf-8"))
            conn.settimeout(None)
            with self.lock:
                self.cfg.setdefault("phones", {})[name] = time.time()
                save_config(self.cfg)
            self.on_event("connected", name)
            self._send_where(conn)
            self._send(conn, "S A " + self.admin_state())
            self._send(conn, "S V %d" % VERSION)
            self._send(conn, "S U %d" % PHONE_LATEST)   # 最新手机安装包的版本：手机比它旧就在顶部提示一下
            self._send(conn, "S H " + ",".join(all_ips()))   # 电脑所有地址（含 Tailscale）：手机记下，出门也能连
            # 两分钟内电脑上复制过字、但当时手机没连着（或是断了又连上）：补发一次，手机上剪贴板那一栏照样出来
            cl = getattr(self, "clip_last", None)
            if cl and time.time() - cl[1] < 120 and cl[2] is not conn:
                self.clip_last = (cl[0], cl[1], conn)
                self._send(conn, "S B " + _escape(cl[0]))
            # 手机 3 秒内没报版本：是加版本号之前的老 App，当作版本 0
            threading.Timer(3, lambda c=conn: self._phone_version(c, None)).start()
            self.corrector.warm()   # 模型闲置被释放了的话，趁手机刚连上先加载回来
            for raw in f:
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                cmd, _, arg = line.partition(" ")
                if self.paused and cmd in ("A", "AUDIO", "P", "F", "X", "K", "D"):
                    # 暂停接收：字和按键都不打；正在收音的话停掉
                    if session:
                        session.stop()
                        self.sessions.discard(session)
                        session = None
                    if cmd != "A":
                        self._tell_paused(conn)
                    continue
                if cmd == "A":                       # 一段音频（最常见，放最前）
                    if session:
                        session.feed_b64(arg)
                elif cmd == "AUDIO":
                    if arg.startswith("START"):
                        if session:
                            session.stop()
                            self.sessions.discard(session)
                        eng = self.engine_getter()
                        if eng is None:
                            self._send(conn, "S E " + _escape("电脑上的识别模型还在加载，稍等几秒再试"))
                            session = None
                        else:
                            session = AudioSession(
                                eng, lambda t, c=conn: self._asr_partial(c, t),
                                lambda t, c=conn: self._asr_final(c, t))
                            session.on_level = lambda v: self.on_event("level", v)
                            self.sessions.add(session)
                    elif arg.startswith("STOP") and session:
                        session.stop()
                        self.sessions.discard(session)
                        session = None
                    elif arg.startswith("HALT"):
                        if session:
                            session.abort()
                            self.sessions.discard(session)
                            session = None
                        self.region.reset()        # 还在等纠错的句子不改了
                        self.typer.typed = ""      # 已经打上去的半句留着，下一句别把它删掉
                        self.text_skip = False
                        self._forget_last()
                        self.on_event("partial", "")
                elif cmd == "P":
                    text = _unescape(arg)
                    self.region.reset()
                    if self.typer.interrupted():   # 你动了键盘鼠标：这句剩下的不打了
                        self.typer.typed = ""
                        self.text_skip = True
                    if not self.text_skip:
                        # 像命令的开头先不打
                        self.typer.update("" if smart.maybe_command(text) else self._para() + self._fmt(text, False),
                                          final=False)
                    self.on_event("partial", text)
                elif cmd == "F":
                    text = _unescape(arg)
                    self.region.reset()
                    if self.typer.interrupted():
                        self.typer.typed = ""
                        self.text_skip = True
                    rep = smart.phrase(text)
                    said = None                    # 当文字记下来的那句（命令不记）
                    if self.text_skip:
                        self.text_skip = False
                        said = text                # 被你打断了，没打完，但还是记到历史里
                    elif rep:                      # 你加的短语：原样打出去
                        pre = self._para()
                        self.typer.update(pre + rep, final=True)
                        self._mark_last(pre + rep)
                        self._sentence_done()
                        said = rep
                    elif not self._special(conn, text, lambda: self.typer.update("", final=True)):
                        text = self._fmt(text, True)
                        pre = self._para()
                        self.typer.update(pre + text, final=True)
                        self._mark_last(pre + text)
                        self._sentence_done()
                        said = text
                    self.para = None
                    if said:
                        self.on_event("final", {"id": None, "text": said, "phrase": text if rep else None})
                    else:
                        self.on_event("partial", "")
                elif cmd == "X":
                    if session:
                        session.drop()
                    self.region.set_partial("")
                    self._forget_last()
                    self.typer.cancel()
                    self.region.reset()
                    self.on_event("partial", "")
                elif cmd == "K":
                    self.region.reset()
                    self.text_skip = False
                    self._forget_last()
                    k = arg.strip()
                    if k == "newline":   # 手机右划：聊天软件里换行不发送
                        k = "shiftenter" if self._style() == "chat" else "enter"
                    elif k in ("up", "down"):   # 手机两指上下划：别让输入框翻出以前发过的话
                        k = smart.safe_vertical(k)
                    self.typer.key(k)
                    if k == "screenshot":
                        self._watch_snip(conn)
                elif cmd == "D" and arg.strip().isdigit():
                    self.region.reset()
                    self.text_skip = False
                    self._forget_last()
                    self.typer.backspace(int(arg))
                elif cmd == "L":
                    old, _, new = arg.partition("\t")
                    for w in self._learn(_unescape(old), _unescape(new)):
                        self._send(conn, "S L " + _escape(w))
                elif cmd == "CFG":
                    k, _, v = arg.partition(" ")
                    if k == "style":
                        self.cfg["auto_style"] = v.strip() == "1"
                        save_config(self.cfg)
                        self._send_where(conn)
                    elif k == "admin" and self.on_admin:
                        msg = self.on_admin(v.strip() == "1")
                        if msg:
                            self._send(conn, "S T " + _escape(msg))
                elif cmd == "FC":                    # 文件的一块（发文件时最多，放前面）
                    fid, _, b64 = arg.partition(" ")
                    try:
                        self.files.chunk(fid, b64)
                    except (ValueError, OSError):       # 这块坏了：整个文件作废，FE 时告诉手机
                        self.files.abort(fid)
                elif cmd == "FB":
                    head, _, fname = arg.partition("\t")
                    fid, _, size = head.partition(" ")
                    try:
                        err = self.files.begin(fid, int(size) if size.isdigit() else 0, _unescape(fname))
                    except OSError as e:
                        err = "电脑存不了文件：%s" % e
                    if err:
                        self._send(conn, "S T " + _escape(err))
                elif cmd == "FE":
                    path, err = self.files.end(arg.strip())
                    if err:
                        self._send(conn, "S T " + _escape(err))
                    else:
                        self._got_file(conn, path)
                elif cmd == "SHOT":
                    self._send_screen(conn)
                elif cmd == "VER":
                    self._phone_version(conn, arg.strip())
                elif cmd == "PING":
                    self._send(conn, "PONG")
        except (OSError, ValueError):
            pass
        finally:
            if session:
                session.stop()
                self.sessions.discard(session)
            self.files.abort()                       # 没收完的文件丢掉
            with self.lock:
                mine = self.client is conn
                if mine:
                    self.client, self.client_name = None, ""
            try:
                conn.close()
            except Exception:
                pass
            if mine and name:
                self.typer.typed = ""
                self.on_event("disconnected", name)
