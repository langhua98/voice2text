"""全局快捷键（键盘钩子）"""
import ctypes
import ctypes.wintypes

from winapi import user32

VK_DECIMAL = 0x6E  # 小键盘的「.」键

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
