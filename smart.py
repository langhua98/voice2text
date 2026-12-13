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


class _GUITHREADINFO(ctypes.Structure):
    _fields_ = [("cbSize", wt.DWORD), ("flags", wt.DWORD), ("hwndActive", wt.HWND), ("hwndFocus", wt.HWND),
                ("hwndCapture", wt.HWND), ("hwndMenuOwner", wt.HWND), ("hwndMoveSize", wt.HWND),
                ("hwndCaret", wt.HWND), ("rcCaret", wt.RECT)]


_user32.GetGUIThreadInfo.argtypes = [wt.DWORD, ctypes.c_void_p]
_user32.GetWindowThreadProcessId.argtypes = [wt.HWND, ctypes.c_void_p]
_user32.MonitorFromWindow.argtypes = [wt.HWND, wt.DWORD]
_user32.GetMonitorInfoW.argtypes = [wt.HANDLE, ctypes.c_void_p]
_user32.SetThreadDpiAwarenessContext.restype = ctypes.c_void_p
_user32.SetThreadDpiAwarenessContext.argtypes = [ctypes.c_void_p]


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
    "删掉一个字": ("key", "backspace"),
    # 先说"全选"再说"删除"：删掉选中的字（没选中就删一个字）
    "删除": ("key", "backspace"), "删掉": ("key", "backspace"), "删除选中": ("key", "backspace"),
    "删掉选中的": ("key", "backspace"), "tab": ("key", "tab"), "制表符": ("key", "tab"),
    "撤销": ("phone", "undo"), "撤回": ("phone", "undo"), "删掉上一句": ("phone", "undo"),
    "删除上一句": ("phone", "undo"), "撤销上一句": ("phone", "undo"), "撤回上一句": ("phone", "undo"),
    "上一句不要了": ("phone", "undo"), "删掉刚才那句": ("phone", "undo"), "删掉这句": ("phone", "undo"),
    "全选": ("key", "selectall"), "全部选中": ("key", "selectall"), "全部选择": ("key", "selectall"),
    "选中全部": ("key", "selectall"), "选择全部": ("key", "selectall"), "全都选中": ("key", "selectall"),
    "全选中": ("key", "selectall"), "复制": ("key", "copy"), "粘贴": ("key", "paste"), "剪切": ("key", "cut"),
    "保存一下": ("key", "save"), "截屏": ("key", "screenshot"), "截图": ("key", "screenshot"),
    "按esc": ("key", "escape"), "esc": ("key", "escape"), "关掉截图": ("key", "escape"),
    "退出截图": ("key", "escape"), "退出截屏": ("key", "escape"),
    # 切到任务栏上的下一个窗口（跟 Alt+Tab 一样）；接着再说就再往后切一个
    "切换窗口": ("switch", ""), "切换一下窗口": ("switch", ""), "换个窗口": ("switch", ""),
    "换一个窗口": ("switch", ""), "换窗口": ("switch", ""), "切窗口": ("switch", ""),
    "切一下窗口": ("switch", ""), "下一个窗口": ("switch", ""), "切换下窗口": ("switch", ""),
    # 说话统计：悬浮条和手机上显示今天说了多少字
    "说话统计": ("stats", ""), "今天说了多少字": ("stats", ""), "今天说了多少": ("stats", ""),
    "统计一下": ("stats", ""), "看看统计": ("stats", ""), "我今天说了多少字": ("stats", ""),
}
LABELS = {"enter": "回车", "space": "空格", "backspace": "退格", "tab": "Tab", "selectall": "全选",
          "copy": "复制", "paste": "粘贴", "cut": "剪切", "save": "保存", "screenshot": "截屏",
          "escape": "Esc", "newline": "换行", "undo": "删掉上一句", "switch": "切换窗口",
          "stats": "说话统计", "open": "打开软件"}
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
    if t and len(t) <= 10 and re.match(r"^(请)?(帮我)?(打开|启动|切到|切换到)", t):
        return True                        # 「打开浏览器」这类：等说完再看是不是命令
    if not t or len(t) > 6:
        return False
    t2 = re.sub(r"(一下|吧)$", "", _PREFIX.sub("", t))
    keys = [k for k in COMMANDS if k not in DISABLED]
    return any(k.startswith(t2) or k.startswith(t) for k in keys) if t2 else True


_OPEN = re.compile(r"^(?:请)?(?:帮我)?(?:打开一下|开一下|打开|启动|切换到|切到)(.{1,12}?)(?:一下|吧)?$")


def open_command(text):
    """"打开浏览器""打开微信" -> 要打开的名字，否则 None（找不找得到这个软件由 launcher 判断）"""
    if "打开软件" in DISABLED:
        return None
    t = re.sub(r"[\s，。！？、,!?~～…；;：:\"'“”‘’]", "", (text or "").strip())
    m = _OPEN.match(t)
    return m.group(1) if m else None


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


# ---------- 两指上下划：别翻出输入框的历史 ----------
# 很多输入框（Claude、终端、聊天软件）光标在第一行按 ↑ 会翻出以前发过的话，在最后一行按 ↓ 也会翻。
# 所以：光标已经在第一行时 ↑ 改成 Home（到行首），在最后一行时 ↓ 改成 End（到行尾）
class _GUID(ctypes.Structure):
    _fields_ = [("a", ctypes.c_uint32), ("b", ctypes.c_uint16), ("c", ctypes.c_uint16), ("d", ctypes.c_ubyte * 8)]


class _VARIANT(ctypes.Structure):   # 64 位下 24 字节
    _fields_ = [("vt", ctypes.c_ushort), ("r1", ctypes.c_ushort), ("r2", ctypes.c_ushort), ("r3", ctypes.c_ushort),
                ("data", ctypes.c_ulonglong * 2)]


_IID_IAcc = _GUID(0x618736E0, 0x3C3D, 0x11CF, (ctypes.c_ubyte * 8)(0x81, 0x0C, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71))
_oleacc = ctypes.WinDLL("oleacc")
_oleacc.AccessibleObjectFromWindow.argtypes = [wt.HWND, wt.DWORD, ctypes.POINTER(_GUID), ctypes.POINTER(ctypes.c_void_p)]
_LOC = ctypes.WINFUNCTYPE(ctypes.c_long, ctypes.c_void_p, ctypes.POINTER(ctypes.c_long), ctypes.POINTER(ctypes.c_long),
                          ctypes.POINTER(ctypes.c_long), ctypes.POINTER(ctypes.c_long), _VARIANT)
_FOCUS = ctypes.WINFUNCTYPE(ctypes.c_long, ctypes.c_void_p, ctypes.POINTER(_VARIANT))
_QI = ctypes.WINFUNCTYPE(ctypes.c_long, ctypes.c_void_p, ctypes.POINTER(_GUID), ctypes.POINTER(ctypes.c_void_p))
_REL = ctypes.WINFUNCTYPE(ctypes.c_ulong, ctypes.c_void_p)
_TERMINALS = ("windowsterminal", "powershell", "pwsh", "cmd", "conhost", "openconsole", "wezterm-gui",
              "alacritty", "mintty", "putty", "kitty", "tabby", "hyper")


def _vt(p):
    return ctypes.cast(ctypes.cast(p, ctypes.POINTER(ctypes.c_void_p))[0], ctypes.POINTER(ctypes.c_void_p))


def _acc(hwnd, objid):
    p = ctypes.c_void_p()
    if _oleacc.AccessibleObjectFromWindow(hwnd, objid, ctypes.byref(_IID_IAcc), ctypes.byref(p)) != 0 or not p.value:
        return None
    return p


def _location(p, child=0):
    l, t, w, h = ctypes.c_long(), ctypes.c_long(), ctypes.c_long(), ctypes.c_long()
    v = _VARIANT()
    v.vt = 3
    v.data[0] = child
    if _LOC(_vt(p)[22])(p, ctypes.byref(l), ctypes.byref(t), ctypes.byref(w), ctypes.byref(h), v) != 0 or h.value <= 0:
        return None
    return l.value, t.value, l.value + w.value, t.value + h.value


def _caret_rect(hwnd):
    """输入光标 (左, 上, 右, 下)"""
    p = _acc(hwnd, 0xFFFFFFF8)   # OBJID_CARET
    if not p:
        return None
    try:
        r = _location(p)
        return r if r and not (r[0] == 0 and r[1] == 0) else None
    finally:
        _REL(_vt(p)[2])(p)


def _focused_rect(hwnd):
    """有焦点的那个输入框的范围（浏览器、Electron 里是网页上的那个框）"""
    p = _acc(hwnd, 0xFFFFFFFC)   # OBJID_CLIENT
    if not p:
        return None
    try:
        v = _VARIANT()
        if _FOCUS(_vt(p)[18])(p, ctypes.byref(v)) != 0:
            return None
        if v.vt == 3:                                   # 子元素编号
            return _location(p, int(v.data[0] & 0xFFFFFFFF))
        if v.vt == 9 and v.data[0]:                     # 另一个对象
            d = ctypes.c_void_p(v.data[0])
            q = ctypes.c_void_p()
            try:
                if _QI(_vt(d)[0])(d, ctypes.byref(_IID_IAcc), ctypes.byref(q)) == 0 and q.value:
                    try:
                        return _location(q)
                    finally:
                        _REL(_vt(q)[2])(q)
            finally:
                _REL(_vt(d)[2])(d)
        return None
    finally:
        _REL(_vt(p)[2])(p)


def safe_vertical(key):
    """key 是 "up" / "down"：光标已经在输入框第一行（↑）/ 最后一行（↓）就换成 home / end。
    看不出来的就照原样按（记事本、文档这类多行编辑器一般看得出来）"""
    if key not in ("up", "down"):
        return key
    fg = _user32.GetForegroundWindow()
    if not fg:
        return key
    if _proc_name(fg).lower() in _TERMINALS:            # 终端里 ↑↓ 就是翻命令历史
        return "home" if key == "up" else "end"
    try:
        ctypes.windll.ole32.CoInitialize(None)
        info = _GUITHREADINFO(cbSize=ctypes.sizeof(_GUITHREADINFO))
        tid = _user32.GetWindowThreadProcessId(fg, None)
        focus = info.hwndFocus if tid and _user32.GetGUIThreadInfo(tid, ctypes.byref(info)) else None
        h = focus or fg
        c = _caret_rect(h)
        box = _focused_rect(h)
    except OSError:
        return key
    if not c or not box:
        return key
    line = max(8, c[3] - c[1])
    if key == "up" and c[1] - box[1] < line * 1.3:      # 上面放不下一整行：已经在第一行
        return "home"
    if key == "down" and box[3] - c[3] < line * 1.3:    # 下面放不下一整行：已经在最后一行
        return "end"
    return key


# ---------- 截整个屏幕发到手机 ----------
def grab_screen(max_side=1800, quality=68):
    """鼠标所在的那块屏幕截下来，压成 JPEG 返回 bytes（截不了返回 None）"""
    try:
        from PIL import ImageGrab
        import io
    except ImportError:
        return None
    try:
        old = _user32.SetThreadDpiAwarenessContext(ctypes.c_void_p(-4))   # 按真实像素算屏幕范围
    except Exception:
        old = None
    try:
        pt = wt.POINT()
        _user32.GetCursorPos(ctypes.byref(pt))
        _user32.MonitorFromPoint.restype = wt.HANDLE
        _user32.MonitorFromPoint.argtypes = [wt.POINT, wt.DWORD]
        mon = _user32.MonitorFromPoint(pt, 2)

        class MI(ctypes.Structure):
            _fields_ = [("cbSize", wt.DWORD), ("rcMonitor", wt.RECT), ("rcWork", wt.RECT), ("dwFlags", wt.DWORD)]
        mi = MI(); mi.cbSize = ctypes.sizeof(MI)
        if mon and _user32.GetMonitorInfoW(mon, ctypes.byref(mi)):
            m = mi.rcMonitor
            img = ImageGrab.grab(bbox=(m.left, m.top, m.right, m.bottom), all_screens=True)
        else:
            img = ImageGrab.grab()
    except Exception:
        return None
    finally:
        if old:
            try:
                _user32.SetThreadDpiAwarenessContext(ctypes.c_void_p(old))
            except Exception:
                pass
    img = img.convert("RGB")
    w, h = img.size
    k = max(w, h) / max_side
    if k > 1:
        img = img.resize((round(w / k), round(h / k)))
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=quality, optimize=True)
    return buf.getvalue()
