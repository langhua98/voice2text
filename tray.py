"""右下角托盘图标（不用第三方库，直接调 Windows）。
左键：显示窗口；右键：菜单。图标右下角的小圆点：绿 = 手机连着，灰 = 没连。"""
import ctypes
import ctypes.wintypes as wt
import threading

user32 = ctypes.WinDLL("user32", use_last_error=True)
shell32 = ctypes.WinDLL("shell32", use_last_error=True)
gdi32 = ctypes.WinDLL("gdi32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

LRESULT = ctypes.c_ssize_t
WNDPROC = ctypes.WINFUNCTYPE(LRESULT, wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM)

WM_USER, WM_COMMAND, WM_DESTROY = 0x0400, 0x0111, 0x0002
WM_LBUTTONUP, WM_RBUTTONUP, WM_LBUTTONDBLCLK = 0x0202, 0x0205, 0x0203
CB_MSG = WM_USER + 20
UPDATE_MSG = WM_USER + 21
NIM_ADD, NIM_MODIFY, NIM_DELETE = 0, 1, 2
NIF_MESSAGE, NIF_ICON, NIF_TIP = 1, 2, 4
MF_STRING, MF_CHECKED, MF_SEPARATOR, MF_GRAYED = 0, 8, 0x800, 1
TPM_RETURNCMD, TPM_RIGHTBUTTON = 0x100, 0x2


class WNDCLASSW(ctypes.Structure):
    _fields_ = [("style", wt.UINT), ("lpfnWndProc", WNDPROC), ("cbClsExtra", ctypes.c_int),
                ("cbWndExtra", ctypes.c_int), ("hInstance", wt.HINSTANCE), ("hIcon", wt.HICON),
                ("hCursor", wt.HANDLE), ("hbrBackground", wt.HBRUSH), ("lpszMenuName", wt.LPCWSTR),
                ("lpszClassName", wt.LPCWSTR)]


class NOTIFYICONDATAW(ctypes.Structure):
    _fields_ = [("cbSize", wt.DWORD), ("hWnd", wt.HWND), ("uID", wt.UINT), ("uFlags", wt.UINT),
                ("uCallbackMessage", wt.UINT), ("hIcon", wt.HICON), ("szTip", wt.WCHAR * 128),
                ("dwState", wt.DWORD), ("dwStateMask", wt.DWORD), ("szInfo", wt.WCHAR * 256),
                ("uVersion", wt.UINT), ("szInfoTitle", wt.WCHAR * 64), ("dwInfoFlags", wt.DWORD),
                ("guidItem", ctypes.c_byte * 16), ("hBalloonIcon", wt.HICON)]


class ICONINFO(ctypes.Structure):
    _fields_ = [("fIcon", wt.BOOL), ("xHotspot", wt.DWORD), ("yHotspot", wt.DWORD),
                ("hbmMask", wt.HBITMAP), ("hbmColor", wt.HBITMAP)]


user32.DefWindowProcW.argtypes = [wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM]
user32.DefWindowProcW.restype = LRESULT
user32.CreateWindowExW.restype = wt.HWND
user32.CreateWindowExW.argtypes = [wt.DWORD, wt.LPCWSTR, wt.LPCWSTR, wt.DWORD, ctypes.c_int, ctypes.c_int,
                                   ctypes.c_int, ctypes.c_int, wt.HWND, wt.HMENU, wt.HINSTANCE, wt.LPVOID]
user32.LoadImageW.restype = wt.HANDLE
user32.LoadImageW.argtypes = [wt.HINSTANCE, wt.LPCWSTR, wt.UINT, ctypes.c_int, ctypes.c_int, wt.UINT]
user32.CreatePopupMenu.restype = wt.HMENU
user32.AppendMenuW.argtypes = [wt.HMENU, wt.UINT, ctypes.c_size_t, wt.LPCWSTR]
user32.TrackPopupMenu.argtypes = [wt.HMENU, wt.UINT, ctypes.c_int, ctypes.c_int, ctypes.c_int, wt.HWND, wt.LPVOID]
user32.PostMessageW.argtypes = [wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM]
user32.RegisterWindowMessageW.argtypes = [wt.LPCWSTR]
user32.GetIconInfo.argtypes = [wt.HICON, ctypes.POINTER(ICONINFO)]
user32.CreateIconIndirect.argtypes = [ctypes.POINTER(ICONINFO)]
user32.CreateIconIndirect.restype = wt.HICON
shell32.Shell_NotifyIconW.argtypes = [wt.DWORD, ctypes.POINTER(NOTIFYICONDATAW)]
gdi32.CreateCompatibleDC.restype = wt.HDC
gdi32.CreateCompatibleDC.argtypes = [wt.HDC]
gdi32.SelectObject.argtypes = [wt.HDC, wt.HGDIOBJ]
gdi32.SelectObject.restype = wt.HGDIOBJ
gdi32.CreateSolidBrush.restype = wt.HBRUSH
gdi32.CreatePen.restype = wt.HANDLE
gdi32.Ellipse.argtypes = [wt.HDC, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int]
gdi32.DeleteObject.argtypes = [wt.HGDIOBJ]
gdi32.DeleteDC.argtypes = [wt.HDC]
kernel32.GetModuleHandleW.restype = wt.HMODULE


class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [("biSize", wt.DWORD), ("biWidth", ctypes.c_long), ("biHeight", ctypes.c_long),
                ("biPlanes", wt.WORD), ("biBitCount", wt.WORD), ("biCompression", wt.DWORD),
                ("biSizeImage", wt.DWORD), ("biXPelsPerMeter", ctypes.c_long), ("biYPelsPerMeter", ctypes.c_long),
                ("biClrUsed", wt.DWORD), ("biClrImportant", wt.DWORD)]


gdi32.GetDIBits.argtypes = [wt.HDC, wt.HBITMAP, wt.UINT, wt.UINT, ctypes.c_void_p, ctypes.c_void_p, wt.UINT]
gdi32.SetDIBits.argtypes = [wt.HDC, wt.HBITMAP, wt.UINT, wt.UINT, ctypes.c_void_p, ctypes.c_void_p, wt.UINT]
gdi32.CreateBitmap.restype = wt.HBITMAP
gdi32.CreateBitmap.argtypes = [ctypes.c_int, ctypes.c_int, wt.UINT, wt.UINT, ctypes.c_void_p]
gdi32.CreateCompatibleBitmap.restype = wt.HBITMAP
gdi32.CreateCompatibleBitmap.argtypes = [wt.HDC, ctypes.c_int, ctypes.c_int]
user32.LoadIconW.restype = wt.HICON
user32.LoadIconW.argtypes = [wt.HINSTANCE, ctypes.c_void_p]
user32.DestroyMenu.argtypes = [wt.HMENU]
user32.SetForegroundWindow.argtypes = [wt.HWND]
user32.GetMessageW.argtypes = [ctypes.POINTER(wt.MSG), wt.HWND, wt.UINT, wt.UINT]
user32.RegisterClassW.argtypes = [ctypes.POINTER(WNDCLASSW)]
user32.GetDC.restype = wt.HDC
user32.GetDC.argtypes = [wt.HWND]
user32.ReleaseDC.argtypes = [wt.HWND, wt.HDC]


def _dot_icon(base, rgb):
    """在图标右下角画一个实心小圆点（逐个像素改，带透明度），rgb = (r, g, b)"""
    size = 32
    info = ICONINFO()
    if not user32.GetIconInfo(base, ctypes.byref(info)) or not info.hbmColor:
        return base
    bmi = BITMAPINFOHEADER(biSize=ctypes.sizeof(BITMAPINFOHEADER), biWidth=size, biHeight=-size,
                           biPlanes=1, biBitCount=32)
    buf = (ctypes.c_ubyte * (size * size * 4))()
    sdc = user32.GetDC(None)
    try:
        if not gdi32.GetDIBits(sdc, info.hbmColor, 0, size, buf, ctypes.byref(bmi), 0):
            return base
        has_alpha = any(buf[i] for i in range(3, len(buf), 4))
        if not has_alpha:   # 老式图标没有透明通道：不透明的地方补上 255
            for i in range(3, len(buf), 4):
                buf[i] = 255
        cx = cy = size - 8.0
        r = 7.0
        for y in range(size):
            for x in range(size):
                d = ((x + 0.5 - cx) ** 2 + (y + 0.5 - cy) ** 2) ** 0.5
                if d <= r + 1.5:
                    i = (y * size + x) * 4
                    if d <= r:     # 圆点
                        buf[i], buf[i + 1], buf[i + 2], buf[i + 3] = rgb[2], rgb[1], rgb[0], 255
                    else:          # 白边，看得清
                        buf[i], buf[i + 1], buf[i + 2], buf[i + 3] = 255, 255, 255, 255
        color = gdi32.CreateCompatibleBitmap(sdc, size, size)
        gdi32.SetDIBits(sdc, color, 0, size, buf, ctypes.byref(bmi), 0)
        zeros = (ctypes.c_ubyte * (size * size // 8))()     # 全 0 的遮罩：透明度全靠颜色位图里的 alpha
        mask = gdi32.CreateBitmap(size, size, 1, 1, zeros)
        new = ICONINFO(fIcon=True, hbmMask=mask, hbmColor=color)
        icon = user32.CreateIconIndirect(ctypes.byref(new))
        gdi32.DeleteObject(color)
        gdi32.DeleteObject(mask)
        return icon or base
    finally:
        user32.ReleaseDC(None, sdc)
        gdi32.DeleteObject(info.hbmColor)
        gdi32.DeleteObject(info.hbmMask)


class Tray:
    """menu() 返回 [(文字, 回调, 是否打勾)]，None 是分隔线；每次右键时重新取，勾选状态总是新的"""

    def __init__(self, icon_path, tip, on_click, menu):
        self.icon_path = icon_path
        self.tip = tip
        self.on_click = on_click
        self.menu = menu
        self.hwnd = None
        self.linked = False
        self.icons = {}
        self._proc = WNDPROC(self._wndproc)   # 留着引用，免得被回收
        threading.Thread(target=self._run, daemon=True).start()

    def set_status(self, linked, tip):
        self.linked, self.tip = linked, tip
        if self.hwnd:
            user32.PostMessageW(self.hwnd, UPDATE_MSG, 0, 0)

    def remove(self):
        if self.hwnd:
            nid = self._nid()
            shell32.Shell_NotifyIconW(NIM_DELETE, ctypes.byref(nid))

    def _nid(self):
        nid = NOTIFYICONDATAW()
        nid.cbSize = ctypes.sizeof(NOTIFYICONDATAW)
        nid.hWnd = self.hwnd
        nid.uID = 1
        nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP
        nid.uCallbackMessage = CB_MSG
        nid.hIcon = self.icons.get(self.linked) or self.icons.get(None)
        nid.szTip = self.tip[:127]
        return nid

    def _run(self):
        hinst = kernel32.GetModuleHandleW(None)
        wc = WNDCLASSW()
        wc.lpfnWndProc = self._proc
        wc.hInstance = hinst
        wc.lpszClassName = "Voice2TextTray"
        user32.RegisterClassW(ctypes.byref(wc))
        self.hwnd = user32.CreateWindowExW(0, wc.lpszClassName, "Voice2TextTray", 0, 0, 0, 0, 0,
                                           None, None, hinst, None)
        base = user32.LoadImageW(None, self.icon_path, 1, 32, 32, 0x10)   # IMAGE_ICON, LR_LOADFROMFILE
        if not base:
            base = user32.LoadIconW(None, ctypes.c_void_p(32512))   # 系统默认图标
        self.icons = {None: base, True: _dot_icon(base, (48, 209, 88)), False: _dot_icon(base, (150, 150, 150))}
        self.taskbar_msg = user32.RegisterWindowMessageW("TaskbarCreated")
        shell32.Shell_NotifyIconW(NIM_ADD, ctypes.byref(self._nid()))
        msg = wt.MSG()
        while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
            user32.TranslateMessage(ctypes.byref(msg))
            user32.DispatchMessageW(ctypes.byref(msg))

    def _show_menu(self):
        items = self.menu()
        m = user32.CreatePopupMenu()
        for i, it in enumerate(items):
            if it is None:
                user32.AppendMenuW(m, MF_SEPARATOR, 0, None)
            else:
                text, _, checked = it
                user32.AppendMenuW(m, MF_STRING | (MF_CHECKED if checked else 0), i + 1, text)
        pt = wt.POINT()
        user32.GetCursorPos(ctypes.byref(pt))
        user32.SetForegroundWindow(self.hwnd)   # 不这样的话点菜单外面菜单不会消失
        cmd = user32.TrackPopupMenu(m, TPM_RETURNCMD | TPM_RIGHTBUTTON, pt.x, pt.y, 0, self.hwnd, None)
        user32.PostMessageW(self.hwnd, 0, 0, 0)  # WM_NULL：微软文档要求的，菜单下次才能正常弹出/消失
        user32.DestroyMenu(m)
        if cmd and items[cmd - 1]:
            try:
                items[cmd - 1][1]()
            except Exception:
                pass

    def _wndproc(self, hwnd, msg, wp, lp):
        if msg == CB_MSG:
            if lp in (WM_LBUTTONUP, WM_LBUTTONDBLCLK):
                self.on_click()
            elif lp == WM_RBUTTONUP:
                self._show_menu()
            return 0
        if msg == UPDATE_MSG:
            shell32.Shell_NotifyIconW(NIM_MODIFY, ctypes.byref(self._nid()))
            return 0
        if msg == getattr(self, "taskbar_msg", -1):   # 资源管理器重启了：图标重新放上去
            shell32.Shell_NotifyIconW(NIM_ADD, ctypes.byref(self._nid()))
            return 0
        return user32.DefWindowProcW(hwnd, msg, wp, lp)
