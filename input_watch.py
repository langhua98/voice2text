"""监听"真人"按键和鼠标点击（Raw Input）。

为什么不用键盘/鼠标钩子：钩子是同步的，Python 一忙全系统鼠标都会卡；
Raw Input 只是收消息，不会拖慢别的程序。
怎么分辨真人和程序：SendInput 模拟出来的输入没有设备句柄（hDevice 为空），
真键盘、真鼠标都有。
"""
import ctypes
import ctypes.wintypes as wt
import threading

user32 = ctypes.WinDLL("user32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

WM_INPUT = 0x00FF
RID_INPUT = 0x10000003
RIM_TYPEMOUSE, RIM_TYPEKEYBOARD = 0, 1
RIDEV_INPUTSINK = 0x00000100
RI_KEY_BREAK = 0x01
# 鼠标左/右/中/X1/X2 按下
MOUSE_DOWN = 0x0001 | 0x0004 | 0x0010 | 0x0040 | 0x0100
HWND_MESSAGE = wt.HWND(-3)

LRESULT = ctypes.c_ssize_t
WNDPROC = ctypes.WINFUNCTYPE(LRESULT, wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM)


class WNDCLASSW(ctypes.Structure):
    _fields_ = [("style", wt.UINT), ("lpfnWndProc", WNDPROC), ("cbClsExtra", ctypes.c_int),
                ("cbWndExtra", ctypes.c_int), ("hInstance", wt.HINSTANCE), ("hIcon", wt.HICON),
                ("hCursor", ctypes.c_void_p), ("hbrBackground", wt.HBRUSH),
                ("lpszMenuName", wt.LPCWSTR), ("lpszClassName", wt.LPCWSTR)]


class RAWINPUTDEVICE(ctypes.Structure):
    _fields_ = [("usUsagePage", wt.USHORT), ("usUsage", wt.USHORT),
                ("dwFlags", wt.DWORD), ("hwndTarget", wt.HWND)]


class RAWINPUTHEADER(ctypes.Structure):
    _fields_ = [("dwType", wt.DWORD), ("dwSize", wt.DWORD),
                ("hDevice", wt.HANDLE), ("wParam", wt.WPARAM)]


class RAWKEYBOARD(ctypes.Structure):
    _fields_ = [("MakeCode", wt.USHORT), ("Flags", wt.USHORT), ("Reserved", wt.USHORT),
                ("VKey", wt.USHORT), ("Message", wt.UINT), ("ExtraInformation", wt.ULONG)]


user32.DefWindowProcW.argtypes = [wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM]
user32.DefWindowProcW.restype = LRESULT
user32.CreateWindowExW.restype = wt.HWND
user32.CreateWindowExW.argtypes = [wt.DWORD, wt.LPCWSTR, wt.LPCWSTR, wt.DWORD, ctypes.c_int, ctypes.c_int,
                                   ctypes.c_int, ctypes.c_int, wt.HWND, wt.HMENU, wt.HINSTANCE, wt.LPVOID]
user32.GetRawInputData.argtypes = [wt.HANDLE, wt.UINT, ctypes.c_void_p, ctypes.POINTER(wt.UINT), wt.UINT]
user32.GetRawInputData.restype = wt.UINT
user32.RegisterRawInputDevices.argtypes = [ctypes.POINTER(RAWINPUTDEVICE), wt.UINT, wt.UINT]
kernel32.GetModuleHandleW.restype = wt.HMODULE

HDR = ctypes.sizeof(RAWINPUTHEADER)


def start(on_user_input, on_any=None):
    """后台线程里监听；有真人按下键盘或鼠标键就调用 on_user_input()（要很快返回）。
    返回 True/False 表示有没有开起来"""
    ok = threading.Event()
    state = {"ok": False}

    def run():
        buf = ctypes.create_string_buffer(256)

        def wndproc(hwnd, msg, wparam, lparam):
            if msg == WM_INPUT:
                size = wt.UINT(ctypes.sizeof(buf))
                n = user32.GetRawInputData(lparam, RID_INPUT, buf, ctypes.byref(size), HDR)
                if n != 0xFFFFFFFF and n >= HDR:
                    h = RAWINPUTHEADER.from_buffer_copy(buf, 0)
                    if on_any:  # 测试用：所有输入（含程序模拟的）
                        on_any(h.dwType, bool(h.hDevice))
                    if h.hDevice:  # 有设备句柄 = 真人；程序模拟的没有
                        if h.dwType == RIM_TYPEKEYBOARD:
                            k = RAWKEYBOARD.from_buffer_copy(buf, HDR)
                            if not (k.Flags & RI_KEY_BREAK):   # 只算按下
                                on_user_input()
                        elif h.dwType == RIM_TYPEMOUSE:
                            # RAWMOUSE：usFlags(2) + 对齐(2) + usButtonFlags(2) ...
                            flags = int.from_bytes(buf.raw[HDR + 4:HDR + 6], "little")
                            if flags & MOUSE_DOWN:
                                on_user_input()
            return user32.DefWindowProcW(hwnd, msg, wparam, lparam)

        proc = WNDPROC(wndproc)
        hinst = kernel32.GetModuleHandleW(None)
        wc = WNDCLASSW()
        wc.lpfnWndProc = proc
        wc.hInstance = hinst
        wc.lpszClassName = "voice2text_input_watch"
        user32.RegisterClassW(ctypes.byref(wc))
        hwnd = user32.CreateWindowExW(0, wc.lpszClassName, None, 0, 0, 0, 0, 0,
                                      HWND_MESSAGE, None, hinst, None)
        devs = (RAWINPUTDEVICE * 2)(
            RAWINPUTDEVICE(0x01, 0x06, RIDEV_INPUTSINK, hwnd),   # 键盘
            RAWINPUTDEVICE(0x01, 0x02, RIDEV_INPUTSINK, hwnd))   # 鼠标
        state["ok"] = bool(hwnd) and bool(user32.RegisterRawInputDevices(devs, 2, ctypes.sizeof(RAWINPUTDEVICE)))
        ok.set()
        if not state["ok"]:
            return
        msg = wt.MSG()
        while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
            user32.TranslateMessage(ctypes.byref(msg))
            user32.DispatchMessageW(ctypes.byref(msg))
        del proc

    threading.Thread(target=run, daemon=True, name="input_watch").start()
    ok.wait(3)
    return state["ok"]
