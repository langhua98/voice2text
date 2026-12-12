"""版本号 = 代码提交次数（git rev-list --count HEAD）。
手机 App 在云端编译时用同一个数，所以两边一样就是同一版代码；谁小谁旧。
打包时 spec 会把它写进 _version.py（打包后的程序里没有 git）。"""
import os
import subprocess

# 「大字说话」是另一个 App，它的提交不算进这个版本号


def _git_count():
    try:
        r = subprocess.run(["git", "rev-list", "--count", "HEAD", "--", ".", ":(exclude)ios/BigTalk"], cwd=os.path.dirname(os.path.abspath(__file__)),
                           capture_output=True, text=True, timeout=5, creationflags=0x08000000)
        return int(r.stdout.strip())
    except Exception:
        return 0


def get():
    try:
        from _version import VERSION
        return int(VERSION)
    except Exception:
        return _git_count()


def write_frozen():
    """打包前调用：把版本号写死"""
    v = _git_count()
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "_version.py"), "w", encoding="utf-8") as f:
        f.write("VERSION = %d\n" % v)
    return v
