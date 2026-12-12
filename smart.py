"""手机语音输入的"聪明"部分（电脑端）：
  - 当前光标在哪个软件、哪个窗口（告诉手机"字会打到哪儿"）
  - 按软件调整标点（微信去句号、写代码用英文标点）
  - 语音命令（"回车""发送""删掉上一句"……整句只说这个才算命令）
  - 语音改字（"把明天改成后天"）
  - 从你的改动里学词（改一次，以后就认对）
"""
import ctypes
import ctypes.wintypes as wt
import difflib
import os
import re

# ---------- 当前窗口 ----------
_user32 = ctypes.WinDLL("user32", use_last_error=True)
_kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
_user32.GetForegroundWindow.restype = wt.HWND
_user32.GetWindowTextLengthW.argtypes = [wt.HWND]
_user32.GetWindowTextW.argtypes = [wt.HWND, wt.LPWSTR, ctypes.c_int]
_user32.GetWindowThreadProcessId.argtypes = [wt.HWND, ctypes.POINTER(wt.DWORD)]
_kernel32.OpenProcess.restype = wt.HANDLE
_kernel32.OpenProcess.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]
_kernel32.QueryFullProcessImageNameW.argtypes = [wt.HANDLE, wt.DWORD, wt.LPWSTR, ctypes.POINTER(wt.DWORD)]
_kernel32.CloseHandle.argtypes = [wt.HANDLE]

# 进程名（小写，不带 .exe） -> (显示名, 风格)
# 风格：chat 聊天（句尾不加句号）、code 写代码/命令行（英文标点）、normal 照原样
APPS = {
    "wechat": ("微信", "chat"), "weixin": ("微信", "chat"), "wechatappex": ("微信", "chat"),
    "wxwork": ("企业微信", "chat"), "qq": ("QQ", "chat"), "tim": ("TIM", "chat"),
    "dingtalk": ("钉钉", "chat"), "feishu": ("飞书", "chat"), "lark": ("飞书", "chat"),
    "telegram": ("Telegram", "chat"), "discord": ("Discord", "chat"), "slack": ("Slack", "chat"),
    "whatsapp": ("WhatsApp", "chat"), "line": ("LINE", "chat"), "teams": ("Teams", "chat"),
    "ms-teams": ("Teams", "chat"),
    "code": ("VS Code", "code"), "cursor": ("Cursor", "code"), "devenv": ("Visual Studio", "code"),
    "idea64": ("IntelliJ", "code"), "pycharm64": ("PyCharm", "code"), "clion64": ("CLion", "code"),
    "webstorm64": ("WebStorm", "code"), "rider64": ("Rider", "code"), "goland64": ("GoLand", "code"),
    "sublime_text": ("Sublime", "code"), "notepad++": ("Notepad++", "code"),
    "windowsterminal": ("终端", "code"), "cmd": ("命令提示符", "code"), "powershell": ("PowerShell", "code"),
    "pwsh": ("PowerShell", "code"), "conhost": ("命令行", "code"), "wezterm-gui": ("WezTerm", "code"),
    "mintty": ("Git Bash", "code"), "putty": ("PuTTY", "code"), "openconsole": ("终端", "code"),
    # doc 写文档：正式标点，停顿久了自动另起一段
    "winword": ("Word", "doc"), "wps": ("WPS", "doc"), "wpp": ("WPS 演示", "normal"),
    "et": ("WPS 表格", "normal"), "excel": ("Excel", "normal"), "powerpnt": ("PowerPoint", "normal"),
    "outlook": ("Outlook", "doc"), "olk": ("Outlook", "doc"), "onenote": ("OneNote", "doc"),
    "notepad": ("记事本", "doc"), "typora": ("Typora", "doc"), "obsidian": ("Obsidian", "doc"),
    "notion": ("Notion", "doc"),
    "chrome": ("Chrome", "normal"), "msedge": ("Edge", "normal"), "firefox": ("Firefox", "normal"),
    "explorer": ("文件资源管理器", "normal"), "claude": ("Claude", "normal"),
    "语音转文字": ("语音转文字", "normal"),
}
STYLE_NAMES = {"chat": "聊天", "code": "代码", "doc": "文档", "normal": "正常"}

# 下面三个由 phone_bridge 按设置填好（界面上改了会马上更新）
OVERRIDES = {}       # 你自己给软件定的风格：进程名 -> 风格（盖过上面 APPS 里的）
DISABLED = set()     # 关掉的语音命令（说了也当普通文字打出去）
PHRASES = {}         # 你自己加的短语："说什么" -> "打出什么"


def _proc_name(hwnd):
    pid = wt.DWORD()
    _user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    if not pid.value:
        return ""
    h = _kernel32.OpenProcess(0x1000, False, pid.value)  # PROCESS_QUERY_LIMITED_INFORMATION
    if not h:
        return ""   # 管理员权限的程序可能打不开
    try:
        buf = ctypes.create_unicode_buffer(1024)
        n = wt.DWORD(1024)
        if not _kernel32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(n)):
            return ""
        return os.path.splitext(os.path.basename(buf.value))[0]
    finally:
        _kernel32.CloseHandle(h)


# ---------- 管理员权限 ----------
# Windows 规定：普通权限的程序不能往管理员权限的窗口里打字、按键（粘贴、截屏快捷键也算）
def is_admin():
    """这个程序自己是不是用管理员身份运行的"""
    try:
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        return False


_adv = ctypes.WinDLL("advapi32", use_last_error=True)
_adv.OpenProcessToken.argtypes = [wt.HANDLE, wt.DWORD, ctypes.POINTER(wt.HANDLE)]
_adv.GetTokenInformation.argtypes = [wt.HANDLE, ctypes.c_int, ctypes.c_void_p, wt.DWORD, ctypes.POINTER(wt.DWORD)]


def _elevated(hwnd):
    """这个窗口是不是管理员权限的程序（打不开它的权限信息，也当它是）"""
    pid = wt.DWORD()
    _user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    if not pid.value:
        return False
    h = _kernel32.OpenProcess(0x1000, False, pid.value)  # PROCESS_QUERY_LIMITED_INFORMATION
    if not h:
        return False
    tok = wt.HANDLE()
    try:
        if not _adv.OpenProcessToken(h, 0x0008, ctypes.byref(tok)):   # TOKEN_QUERY
            return ctypes.get_last_error() == 5     # 拒绝访问：权限比我们高
        try:
            v, n = wt.DWORD(), wt.DWORD()
            ok = _adv.GetTokenInformation(tok, 20, ctypes.byref(v), 4, ctypes.byref(n))  # TokenElevation
            return bool(ok and v.value)
        finally:
            _kernel32.CloseHandle(tok)
    finally:
        _kernel32.CloseHandle(h)


_SNIP_EXES = ("snippingtool", "screenclippinghost")
_user32.MonitorFromWindow.restype = wt.HANDLE
_user32.MonitorFromWindow.argtypes = [wt.HWND, wt.DWORD]
_user32.GetMonitorInfoW.argtypes = [wt.HANDLE, ctypes.c_void_p]


def snipping():
    """Windows 框选截图的遮罩是不是正在屏幕上（截图工具的进程、盖满整个屏幕的窗口）"""
    hwnd = _user32.GetForegroundWindow()
    if not hwnd or _proc_name(hwnd).lower() not in _SNIP_EXES:
        return False
    r = wt.RECT()
    _user32.GetWindowRect(hwnd, ctypes.byref(r))
    mon = _user32.MonitorFromWindow(hwnd, 2)
    class MI(ctypes.Structure):
        _fields_ = [("cbSize", wt.DWORD), ("rcMonitor", wt.RECT), ("rcWork", wt.RECT), ("dwFlags", wt.DWORD)]
    mi = MI(); mi.cbSize = ctypes.sizeof(MI)
    if not _user32.GetMonitorInfoW(mon, ctypes.byref(mi)):
        return True
    m = mi.rcMonitor
    return r.right - r.left >= m.right - m.left and r.bottom - r.top >= m.bottom - m.top


def _title(hwnd):
    n = _user32.GetWindowTextLengthW(hwnd)
    if n <= 0:
        return ""
    buf = ctypes.create_unicode_buffer(n + 1)
    _user32.GetWindowTextW(hwnd, buf, n + 1)
    return buf.value


def foreground():
    """当前前台窗口：{"exe": 进程名小写, "app": 显示名, "title": 窗口标题（去掉软件名）, "style": 风格}"""
    hwnd = _user32.GetForegroundWindow()
    if not hwnd:
        return {"exe": "", "app": "", "title": "", "style": "normal", "admin": False}
    exe = _proc_name(hwnd).lower()
    title = _title(hwnd).strip()
    app, style = APPS.get(exe, (None, "normal"))
    style = OVERRIDES.get(exe, style)
    if not app:
        # 不认识的软件：标题最后一段一般是软件名（"文档 - 软件名"）
        parts = re.split(r"\s+[-–—|]\s+", title)
        app = parts[-1] if len(parts) > 1 else (exe or "未知窗口")
    # 标题里去掉软件名，只留"在干什么"（网页标题、文件名、聊天对象）
    t = title
    parts = re.split(r"\s+[-–—|]\s+", t)
    if len(parts) > 1:
        tail = parts[-1].lower()
        if exe and (exe in tail.replace(" ", "") or app.lower() in tail or tail in ("google chrome", "microsoft edge",
                                                                                    "mozilla firefox", "visual studio code")):
            parts = parts[:-1]
        t = " - ".join(parts)
    # 去掉标题里的"和另外 N 个页面"、"个人 - Microsoft Edge"之类
    t = re.sub(r"\s*(和另外 \d+ 个页面|and \d+ more pages?)\s*", "", t)
    if t.strip().lower() == app.lower():
        t = ""
    return {"exe": exe, "app": app, "title": t.strip()[:60], "style": style,
            "admin": _elevated(hwnd) and not is_admin()}   # 打不进去：窗口是管理员的，我们不是


# ---------- 按软件调整标点 ----------
_HALF = str.maketrans({"，": ", ", "。": ". ", "？": "? ", "！": "! ", "：": ": ", "；": "; ",
                       "（": "(", "）": ")", "“": '"', "”": '"', "‘": "'", "’": "'", "、": ", "})


def styled(text, style, final):
    """partial（还在说）也按同样规则处理，这样定稿时不会大改"""
    if not text:
        return text
    if style == "chat":
        # 聊天：句尾的句号去掉（问号、感叹号留着），句中的句号换成空格
        t = re.sub(r"。+$", "", text)
        t = re.sub(r"。(?=.)", " ", t)
        return t
    if style == "code":
        # 写代码/命令行：中文标点换成英文的，句尾标点去掉
        t = text.translate(_HALF)
        t = re.sub(r"\s+", " ", t).strip()
        t = re.sub(r"[.,;:!?]+$", "", t)
        return t
    return text


# ---------- 语音命令 ----------
# 整句只说这几个字才算命令；前面可以带"按/按一下/点一下"
# 动作：("key", 名字) 电脑按键；("phone", 名字) 交给手机做（撤销上一句要用手机上的记录）
COMMANDS = {
    # "确定""取消""好的"这类聊天里常单独回复的词不当命令
    "回车": ("key", "enter"), "发送": ("key", "enter"), "发出去": ("key", "enter"),
    "换行": ("newline", ""), "下一行": ("newline", ""), "另起一行": ("newline", ""),
    "空格": ("key", "space"), "退格": ("key", "backspace"), "删一个字": ("key", "backspace"),
    "删掉一个字": ("key", "backspace"), "tab": ("key", "tab"), "制表符": ("key", "tab"),
    "撤销": ("phone", "undo"), "撤回": ("phone", "undo"), "删掉上一句": ("phone", "undo"),
    "删除上一句": ("phone", "undo"), "撤销上一句": ("phone", "undo"), "撤回上一句": ("phone", "undo"),
    "上一句不要了": ("phone", "undo"), "删掉刚才那句": ("phone", "undo"), "删掉这句": ("phone", "undo"),
    "全选": ("key", "selectall"), "复制": ("key", "copy"), "粘贴": ("key", "paste"), "剪切": ("key", "cut"),
    "保存一下": ("key", "save"), "截屏": ("key", "screenshot"), "截图": ("key", "screenshot"),
    "按esc": ("key", "escape"), "esc": ("key", "escape"), "关掉截图": ("key", "escape"),
    "退出截图": ("key", "escape"), "退出截屏": ("key", "escape"),
}
LABELS = {"enter": "回车", "space": "空格", "backspace": "退格", "tab": "Tab", "selectall": "全选",
          "copy": "复制", "paste": "粘贴", "cut": "剪切", "save": "保存", "screenshot": "截屏",
          "escape": "Esc", "newline": "换行", "undo": "删掉上一句"}
_PUNCT = r"[\s，。！？、,.!?~～…·；;：:\"'“”‘’]"
_PREFIX = re.compile(r"^(请)?(帮我)?(按一下|按下|按|点一下|点|再)?")


def _bare(text):
    return re.sub(_PUNCT, "", text or "").lower()


def command(text):
    """是语音命令就返回 (类型, 名字)，否则 None"""
    t = _bare(text)
    if not t or len(t) > 8:
        return None
    if t in COMMANDS:
        return None if t in DISABLED else COMMANDS[t]
    t2 = _PREFIX.sub("", t)
    t2 = re.sub(r"(一下|吧)$", "", t2)
    if t2 in DISABLED:
        return None
    return COMMANDS.get(t2)


def phrase(text):
    """整句只说了你加的某个短语（"发我邮箱"）：返回要打出去的字，否则 None"""
    t = _bare(text)
    if not t:
        return None
    for k, v in PHRASES.items():
        if k and v and _bare(k) == t:
            return v
    return None


def maybe_command(partial):
    """正在说的这句像是命令的开头：先别打出来，免得"回车"两个字闪一下又被删掉"""
    t = _bare(partial)
    if not t or len(t) > 6:
        return False
    t2 = re.sub(r"(一下|吧)$", "", _PREFIX.sub("", t))
    keys = [k for k in COMMANDS if k not in DISABLED]
    return any(k.startswith(t2) or k.startswith(t) for k in keys) if t2 else True


_EDIT = re.compile(r"^(?:请)?(?:帮我)?把(.+?)(?:改成|换成|替换成|改为|换为|改作)(.+?)$")


def edit_command(text):
    """"把 A 改成 B" -> (A, B)，否则 None"""
    t = re.sub(r"[。！!.?？\s]+$", "", (text or "").strip())
    m = _EDIT.match(t)
    if not m:
        return None
    a, b = (re.sub(r"^[\"'“”‘’「」]+|[\"'“”‘’「」]+$", "", x.strip()) for x in m.groups())
    if not a or a == b or len(a) > 20 or len(b) > 30:
        return None
    return a, b


# ---------- 从改动里学词 ----------
_WORDISH = re.compile(r"^[\w㐀-鿿]+$")


def learn(old, new):
    """比较改之前和改之后：返回 [(错的, 对的)]，只要像"词"的那几处（2~12 个字，不含标点）"""
    out = []
    sm = difflib.SequenceMatcher(None, old, new)
    for op, i1, i2, j1, j2 in sm.get_opcodes():
        if op != "replace":
            continue
        a, b = old[i1:i2], new[j1:j2]
        # 只改了一个字的话带上前后文，凑成一个词（"运来"->"云来"，而不是"运"->"云"）
        # 先往后带一个字，到句尾了再往前带
        while len(b) < 2 and i2 < len(old) and j2 < len(new):
            i2, j2 = i2 + 1, j2 + 1
            a, b = old[i1:i2], new[j1:j2]
        while len(b) < 2 and (i1 > 0 and j1 > 0):
            i1, j1 = i1 - 1, j1 - 1
            a, b = old[i1:i2], new[j1:j2]
        if 2 <= len(b) <= 12 and _WORDISH.match(b) and a and _WORDISH.match(a) and len(a) <= 14:
            out.append((a, b))
    return out


def apply_replacements(text, rep):
    """学过的"错词->对词"直接替换（比等大模型纠错更快更稳）"""
    if not rep or not text:
        return text
    for a, b in rep.items():
        if a and a not in b and a in text:   # a 是 b 的一部分的话会越换越长，跳过
            text = text.replace(a, b)
    return text
