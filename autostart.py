"""开机自启、管理员身份（计划任务）"""
import ctypes
import ctypes.wintypes
import os
import subprocess
import sys
import tempfile
import winreg

import smart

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
