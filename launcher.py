"""语音命令「打开 ××」：已经开着就切到最前面，没开就启动。

找软件的顺序：
  1. 「浏览器」→ 系统设置里的默认浏览器
  2. 已经开着的窗口：进程名、软件名或窗口标题末尾对得上，就切过去
  3. 开始菜单里的软件（和开始菜单搜索看到的一样，商店装的软件也有）：名字对得上就启动
启动时交给资源管理器去开：这个程序是管理员身份，直接开的话新软件也会变成管理员，
拖文件、输入法都可能出问题。
"""
import ctypes
import ctypes.wintypes as wt
import json
import os
import re
import subprocess
import threading
import time
import winreg

import smart

user32 = ctypes.WinDLL("user32", use_last_error=True)
user32.GetForegroundWindow.restype = wt.HWND
user32.GetWindow.restype = wt.HWND
user32.GetWindow.argtypes = [wt.HWND, ctypes.c_uint]
user32.IsWindowVisible.argtypes = [wt.HWND]
user32.IsIconic.argtypes = [wt.HWND]
user32.ShowWindow.argtypes = [wt.HWND, ctypes.c_int]
user32.SetForegroundWindow.argtypes = [wt.HWND]
user32.BringWindowToTop.argtypes = [wt.HWND]
user32.GetWindowLongW.argtypes = [wt.HWND, ctypes.c_int]
WNDENUMPROC = ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)

BROWSER = "@browser"
# 说的名字 -> 进程名（不带 .exe，小写），可以有好几个，用 | 隔开
ALIASES = {
    "浏览器": BROWSER, "网页": BROWSER, "上网": BROWSER, "默认浏览器": BROWSER,
    "谷歌浏览器": "chrome", "谷歌": "chrome", "chrome": "chrome", "edge": "msedge",
    "火狐": "firefox", "火狐浏览器": "firefox",
    "文件夹": "explorer", "资源管理器": "explorer", "文件管理器": "explorer", "我的电脑": "explorer",
    "此电脑": "explorer", "文件资源管理器": "explorer",
    "vscode": "code", "vs code": "code",
}
# 开始菜单里叫别的名字的
START_ALIAS = {"vscode": "visual studio code", "vs code": "visual studio code", "命令行": "终端",
               "cmd": "命令提示符", "edge": "microsoft edge", "谷歌浏览器": "google chrome",
               "谷歌": "google chrome", "chrome": "google chrome"}
_JUNK = re.compile(r"卸载|uninstall|帮助|help|read ?me|website|网站|documentation|manual|faq|release notes|"
                   r"support|module docs", re.I)

_apps = []            # 开始菜单里的软件 [(名字, AppID)]
_apps_at = 0.0
_apps_lock = threading.Lock()


def default_browser():
    """默认浏览器的程序路径；找不到返回 None"""
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER,
                            r"Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https\UserChoice") as k:
            prog = winreg.QueryValueEx(k, "ProgId")[0]
        with winreg.OpenKey(winreg.HKEY_CLASSES_ROOT, prog + r"\shell\open\command") as k:
            cmd = winreg.QueryValueEx(k, "")[0]
    except OSError:
        return None
    m = re.match(r'\s*"([^"]+)"', cmd) or re.match(r"\s*(\S+\.exe)", cmd, re.I)
    return m.group(1) if m and os.path.exists(m.group(1)) else None


def refresh_apps(force=False):
    """读一遍开始菜单里的软件（要一两秒，十分钟最多读一次；程序启动时在后台先读好）"""
    global _apps, _apps_at
    with _apps_lock:
        if not force and _apps and time.time() - _apps_at < 600:
            return _apps
        try:
            out = subprocess.run(
                ["powershell", "-NoProfile", "-Command",
                 "[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-StartApps | ConvertTo-Json -Compress"],
                capture_output=True, timeout=20, creationflags=0x08000000).stdout
            data = json.loads(out.decode("utf-8-sig") or "[]")
            if isinstance(data, dict):
                data = [data]
            _apps = [(x.get("Name") or "", x.get("AppID") or "") for x in data if x.get("AppID")]
            _apps_at = time.time()
        except Exception as e:
            print("读开始菜单失败:", e)
        return _apps


def warm():
    threading.Thread(target=refresh_apps, daemon=True).start()


def _norm(s):
    return re.sub(r"[\s\-_·.()（）]", "", (s or "").lower())


def _windows():
    """任务栏上的那些窗口：[(hwnd, 进程名小写, 标题)]，按前后顺序（最近用过的在前）"""
    out = []

    def cb(h, _):
        if not user32.IsWindowVisible(h) or user32.GetWindow(h, 4):        # 4 = GW_OWNER：弹出的小窗不算
            return True
        if user32.GetWindowLongW(h, -20) & 0x80:                           # WS_EX_TOOLWINDOW：悬浮条之类
            return True
        title = smart._title(h)
        if title:
            out.append((h, smart._proc_name(h).lower(), title))
        return True

    user32.EnumWindows(WNDENUMPROC(cb), 0)
    return out


def _start_match(spoken):
    """开始菜单里最像的一个 (名字, AppID)；名字完全一样最好，其次是名字以它开头、包含它"""
    s = _norm(START_ALIAS.get(spoken.strip().lower(), spoken))
    if not s:
        return None
    best = None
    for name, aid in refresh_apps():
        n = _norm(name)
        if not n or _JUNK.search(name):
            continue
        if n == s:
            rank = 0
        elif n.startswith(s) and len(s) >= 2:
            rank = 1
        elif s in n and len(s) >= 2:
            rank = 2
        else:
            continue
        key = (rank, len(n))
        if best is None or key < best[0]:
            best = (key, name, aid)
    return best and (best[1], best[2])


def _exe_of(aid):
    """开始菜单 AppID 是程序路径的话，取出进程名"""
    m = re.search(r"([^\\/]+)\.exe$", aid or "", re.I)
    return m.group(1).lower() if m else None


def find(spoken):
    """能打开的话返回 (做法, 目标, 给人看的名字)：("switch", hwnd, 名) / ("launch", 要开的东西, 名)；
    认不出来返回 None（就当普通的一句话打出去）"""
    s = spoken.strip().lower()
    if not s or len(s) > 20:
        return None
    alias = ALIASES.get(s)
    exes = set()
    browser = None
    if alias == BROWSER:
        browser = default_browser()
        exes.add(os.path.splitext(os.path.basename(browser))[0].lower() if browser else "msedge")
    elif alias:
        exes.update(alias.split("|"))
    for exe, (name, _) in smart.APPS.items():          # "微信" -> weixin / wechat ...
        if _norm(name) == _norm(s):
            exes.add(exe)
    exes.add(_norm(s))
    hit = None if alias else _start_match(spoken)
    if hit and _exe_of(hit[1]):
        exes.add(_exe_of(hit[1]))
    shown = "浏览器" if alias == BROWSER else (hit[0] if hit else spoken.strip())
    wins = _windows()
    if "explorer" in exes:                              # 文件夹：开着的话切到最近那个，没有就开「此电脑」
        for h, exe, title in wins:
            if exe == "explorer":
                return "switch", h, "文件夹"
        return "launch", "shell:MyComputerFolder", "文件夹"
    # 1. 已经开着：切过去
    for h, exe, title in wins:
        if exe in exes:
            return "switch", h, shown
    if len(_norm(s)) >= 2:
        for h, exe, title in wins:                      # 窗口标题最后是这个名字（"文档 - Notion"）
            if exe != "explorer" and _norm(re.split(r"\s+[-–—|]\s+", title)[-1]) == _norm(s):
                return "switch", h, shown
    # 2. 没开：启动
    if browser:
        return "launch", browser, shown
    if alias and not hit:
        hit = _start_match(spoken)
    if hit:
        return "launch", "shell:AppsFolder\\" + hit[1], hit[0]
    return None


def activate(hwnd):
    if user32.IsIconic(hwnd):
        user32.ShowWindow(hwnd, 9)                      # SW_RESTORE：最小化了先还原
    # Windows 只让"刚有过按键"的程序把别的窗口放到最前面：先按一下 Alt（中间夹一个没用到的键 0x07，
    # 这样 Alt 不会单独松开，原来那个窗口的菜单栏不会被激活）
    try:
        import phone_bridge as pb
        pb.send_inputs([pb._key(vk=0x12), pb._key(vk=0x07), pb._key(vk=0x07, flags=0x0002),
                        pb._key(vk=0x12, flags=0x0002)])
    except Exception:
        pass
    user32.BringWindowToTop(hwnd)
    user32.SetForegroundWindow(hwnd)
    for _ in range(15):                                 # 切换要一小会儿才生效，等着看（最多 0.3 秒）
        if user32.GetForegroundWindow() == hwnd:
            return True
        time.sleep(0.02)
    return False


def run(target):
    kind, what, _ = target
    if kind == "switch":
        return activate(what)
    # 交给资源管理器开：新开的软件是普通权限
    subprocess.Popen(["explorer.exe", what], creationflags=0x08000000)
    return True
