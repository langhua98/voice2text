"""手机语音输入：iPhone 在局域网里把识别出的文字实时发过来，这里把字打到电脑当前的输入框。

协议（TCP，UTF-8，一行一条，文字里的换行写成 \\n，反斜杠写成 \\\\）：
  手机 -> 电脑
    HELLO <配对码> <手机名>   第一条必须是它，电脑回 OK <电脑名> 或 ERR <原因>
    P <文字>                  这句话目前识别到的全部文字（会不断变化）
    F <文字>                  这句话说完了，最终文字
    X                         撤掉这句话已经打上去的字
    K enter|backspace|space|tab|escape|screenshot|copy|paste   （screenshot = Win+Shift+S 框选截图，escape = 退出截图，copy/paste = Ctrl+C/Ctrl+V）
    D <n>                     连按 n 次退格（手机上"撤销上一句"用）
    PING                     电脑回 PONG
    AUDIO START 16000        开始发声音（16kHz 单声道 16 位 PCM），由电脑识别 + AI 纠错
    A <base64>               一段声音（建议每 100 毫秒一段）
    AUDIO STOP               不说了，电脑把最后一句收尾
  电脑 -> 手机（只在电脑识别时）
    S P <文字>               正在说的这句，实时更新
    S F <编号> <文字>        这句说完了（已经打到电脑上）
    S C <编号> <文字>        AI 纠错后的这句（电脑上已经替换好）
    S E <说明>               出错提示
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
from phone_asr import AudioSession, Corrector, Region

PORT = 47890

# ---------- 往当前窗口打字 ----------
INPUT_KEYBOARD = 1
KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_UNICODE = 0x0004
VK = {"enter": 0x0D, "backspace": 0x08, "space": 0x20, "tab": 0x09, "escape": 0x1B}
# 组合键：依次按下，再倒序松开。screenshot = Win+Shift+S（Windows 自带框选截图）
COMBO = {"screenshot": [0x5B, 0x10, 0x53],  # Win+Shift+S
         "copy": [0x11, 0x43],                # Ctrl+C
         "paste": [0x11, 0x56]}               # Ctrl+V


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


def _key(vk=0, scan=0, flags=0):
    i = INPUT(type=INPUT_KEYBOARD)
    i.u.ki = KEYBDINPUT(vk, scan, flags, 0, 0)
    return i


def _vk_press(vk):
    return [_key(vk=vk), _key(vk=vk, flags=KEYEVENTF_KEYUP)]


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

    def backspace(self, n):
        with self.lock:
            self.typed = ""
            send_inputs([x for _ in range(max(0, min(n, 1000))) for x in _vk_press(VK["backspace"])])


# ---------- 配对码、本机地址 ----------
def _config_path():
    d = os.path.join(os.environ.get("APPDATA", os.path.expanduser("~")), "voice2text")
    os.makedirs(d, exist_ok=True)
    return os.path.join(d, "phone.json")


DEFAULTS = {"correct": True, "model": "qwen3.5:latest", "words": []}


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
        cfg.setdefault(k, v)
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
    ('partial', 文字) ('final', 文字) ('error', 说明)"""

    def __init__(self, on_event, engine_getter=lambda: None):
        self.on_event = on_event
        self.engine_getter = engine_getter     # 电脑上的 SenseVoice（手机只收音时用）
        self.cfg = load_config()
        self.code = self.cfg["code"]
        self.typer = Typer()
        self.region = Region(self.typer)
        self.corrector = Corrector(
            lambda: self.cfg,
            lambda st: self.on_event("llm", st if self.cfg["correct"] else "已关闭"))
        self.client = None
        self.client_name = ""
        self.lock = threading.Lock()
        self.send_lock = threading.Lock()
        self.sid = 0
        self.context = []                      # 最近几句，给纠错当上文
        self.code_lock = threading.Lock()
        self.fails = []                        # 最近输错配对码的时间
        self.locked_until = 0
        self.text_skip = False                 # 手机识别模式：这句被你打断了，剩下的不打

    # ----- 纠错设置（界面调用）-----
    def settings(self):
        return {"correct": self.cfg["correct"], "model": self.cfg["model"],
                "words": self.cfg["words"], "status": self.corrector.status}

    def set_settings(self, s):
        for k in ("correct", "model", "words"):
            if k in s:
                self.cfg[k] = s[k]
        save_config(self.cfg)
        self.corrector.model = None            # 模型可能换了，下次重新检查
        threading.Thread(target=self._check_llm, daemon=True).start()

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
        self.region.set_partial(text)
        self._send(conn, "S P " + _escape(text))
        self.on_event("partial", text)

    def _asr_final(self, conn, text):
        self.sid += 1
        sid = self.sid
        fix = bool(self.cfg["correct"])
        typed = self.region.add_final(sid, text, settled=not fix)
        self._send(conn, "S F %d %s" % (sid, _escape(text)))
        self.on_event("final", {"id": sid, "text": text})
        if fix and typed:
            ctx = self.context[-2:]

            def done(i, new):
                if self.region.settle(i, new) and new:
                    self._send(conn, "S C %d %s" % (i, _escape(new)))
                    self.on_event("corrected", {"id": i, "text": new})
                    self.context = [new if c == text else c for c in self.context]

            self.corrector.submit(sid, text, ctx, done)
        self.context = (self.context + [text])[-5:]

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
        ips = lan_ips()
        url = "v2t://connect?" + urllib.parse.urlencode(
            {"h": ",".join(ips), "p": PORT, "c": self.code, "n": socket.gethostname()}, safe=",")
        return {"code": self.code, "ips": ips, "port": PORT, "url": url, "qr": qr_svg(url),
                "host": socket.gethostname(), "phone": self.client_name if self.client else ""}

    def start(self):
        threading.Thread(target=self._serve, daemon=True).start()
        threading.Thread(target=self._watch_ips, daemon=True).start()
        threading.Thread(target=self._check_llm, daemon=True).start()  # 提前把纠错模型加载好
        if not input_watch.start(self.typer.user_input):
            self.on_event("error", "没能监听键盘鼠标：说话时请别动键盘鼠标，免得删错字")

    def _watch_ips(self):
        # 换了 WiFi、IP 变了：二维码跟着更新，手机重新扫就能连
        last = lan_ips()
        while True:
            time.sleep(5)
            ips = lan_ips()
            if ips != last:
                last = ips
                self.on_event("info", self.info())

    def _serve(self):
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        try:
            srv.bind(("0.0.0.0", PORT))
        except OSError:
            self.on_event("error", "端口 %d 被占用，是不是已经开了一个？" % PORT)
            return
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
            if old:  # 只保留一部手机
                try:
                    old.close()
                except Exception:
                    pass
            conn.sendall(("OK %s\n" % socket.gethostname()).encode("utf-8"))
            conn.settimeout(None)
            self.on_event("connected", name)
            self.corrector.warm()   # 模型闲置被释放了的话，趁手机刚连上先加载回来
            for raw in f:
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                cmd, _, arg = line.partition(" ")
                if cmd == "A":                       # 一段音频（最常见，放最前）
                    if session:
                        session.feed_b64(arg)
                elif cmd == "AUDIO":
                    if arg.startswith("START"):
                        if session:
                            session.stop()
                        eng = self.engine_getter()
                        if eng is None:
                            self._send(conn, "S E " + _escape("电脑上的识别模型还在加载，稍等几秒再试"))
                            session = None
                        else:
                            session = AudioSession(
                                eng, lambda t, c=conn: self._asr_partial(c, t),
                                lambda t, c=conn: self._asr_final(c, t))
                    elif arg.startswith("STOP") and session:
                        session.stop()
                        session = None
                elif cmd == "P":
                    text = _unescape(arg)
                    self.region.reset()
                    if self.typer.interrupted():   # 你动了键盘鼠标：这句剩下的不打了
                        self.typer.typed = ""
                        self.text_skip = True
                    if not self.text_skip:
                        self.typer.update(text, final=False)
                    self.on_event("partial", text)
                elif cmd == "F":
                    text = _unescape(arg)
                    self.region.reset()
                    if self.typer.interrupted():
                        self.typer.typed = ""
                        self.text_skip = True
                    if self.text_skip:
                        self.text_skip = False
                    else:
                        self.typer.update(text, final=True)
                    self.on_event("final", {"id": None, "text": text})
                elif cmd == "X":
                    if session:
                        session.drop()
                    self.region.set_partial("")
                    self.typer.cancel()
                    self.region.reset()
                    self.on_event("partial", "")
                elif cmd == "K":
                    self.region.reset()
                    self.text_skip = False
                    self.typer.key(arg.strip())
                elif cmd == "D" and arg.strip().isdigit():
                    self.region.reset()
                    self.text_skip = False
                    self.typer.backspace(int(arg))
                elif cmd == "PING":
                    self._send(conn, "PONG")
        except (OSError, ValueError):
            pass
        finally:
            if session:
                session.stop()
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
