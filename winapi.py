"""Windows 接口：窗口、屏幕、剪贴板、读屏接口问光标位置"""
import ctypes
import ctypes.wintypes
import os
import struct
import time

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
user32.GetCursorPos.argtypes = [ctypes.POINTER(ctypes.wintypes.POINT)]
user32.GetClassNameW.argtypes = [ctypes.wintypes.HWND, ctypes.wintypes.LPWSTR, ctypes.c_int]
user32.GetWindowRect.argtypes = [ctypes.wintypes.HWND, ctypes.POINTER(ctypes.wintypes.RECT)]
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


def clipboard_seq():
    """剪贴板换了内容这个数就变（不用打开剪贴板，很便宜）"""
    return ctypes.windll.user32.GetClipboardSequenceNumber()


def get_clipboard_text():
    """剪贴板里的文字；没有文字（比如复制的是文件、图片）返回 None"""
    kernel32 = ctypes.windll.kernel32
    u32 = ctypes.windll.user32
    u32.GetClipboardData.restype = ctypes.c_void_p
    kernel32.GlobalLock.restype = ctypes.c_void_p
    kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
    kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
    u32.OpenClipboard.argtypes = [ctypes.c_void_p]
    if not u32.IsClipboardFormatAvailable(13):
        return None
    for _ in range(10):
        if u32.OpenClipboard(None):
            break
        time.sleep(0.03)
    else:
        return None
    try:
        h = u32.GetClipboardData(13)                   # CF_UNICODETEXT
        if not h:
            return None
        p = kernel32.GlobalLock(h)
        if not p:
            return None
        try:
            return ctypes.wstring_at(p)
        finally:
            kernel32.GlobalUnlock(h)
    finally:
        u32.CloseClipboard()


def set_clipboard_files(paths, dib=None):
    """把文件放进剪贴板（和在资源管理器里复制文件一样，CF_HDROP），Ctrl+V 能贴进微信、文件夹等。
    dib：图片的位图数据，一起放进去，Word、画图这种只认图片的软件也能贴"""
    kernel32 = ctypes.windll.kernel32
    u32 = ctypes.windll.user32
    kernel32.GlobalAlloc.restype = ctypes.c_void_p
    kernel32.GlobalAlloc.argtypes = [ctypes.c_uint, ctypes.c_size_t]
    kernel32.GlobalLock.restype = ctypes.c_void_p
    kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
    kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
    u32.SetClipboardData.argtypes = [ctypes.c_uint, ctypes.c_void_p]
    u32.OpenClipboard.argtypes = [ctypes.c_void_p]
    u32.RegisterClipboardFormatW.argtypes = [ctypes.c_wchar_p]

    def blob(data):
        h = kernel32.GlobalAlloc(0x0042, len(data))   # GMEM_MOVEABLE | GMEM_ZEROINIT
        p = kernel32.GlobalLock(h)
        ctypes.memmove(p, data, len(data))
        kernel32.GlobalUnlock(h)
        return h

    # DROPFILES：文件列表从第 20 字节开始，宽字符；每个路径以 \0 结尾，最后再一个 \0
    names = "".join(os.path.abspath(p) + "\0" for p in paths) + "\0"
    drop = struct.pack("<IiiII", 20, 0, 0, 0, 1) + names.encode("utf-16-le")
    effect = struct.pack("<I", 1)                      # Preferred DropEffect = 复制（不是剪切）
    for _ in range(10):
        if u32.OpenClipboard(None):
            break
        time.sleep(0.03)
    else:
        return False
    try:
        u32.EmptyClipboard()
        u32.SetClipboardData(15, blob(drop))           # CF_HDROP
        u32.SetClipboardData(u32.RegisterClipboardFormatW("Preferred DropEffect"), blob(effect))
        if dib:
            u32.SetClipboardData(8, blob(dib))         # CF_DIB
    finally:
        u32.CloseClipboard()
    return True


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
