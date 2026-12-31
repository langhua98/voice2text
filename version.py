"""版本号 = 代码提交次数（git rev-list --count HEAD）。
电脑端和手机 App 各管各的：电脑随时打包随时更新；手机只有手机代码改了，云端才编译新安装包。
两边版本号不一样照样能用，只是新功能要装了新版才有。
PHONE = 最新那个手机安装包的版本号（最后一次改手机代码时的提交次数），电脑用它判断"手机有没有新安装包"。
打包时 spec 会把两个数写进 _version.py（打包后的程序里没有 git）。"""
import os
import subprocess

# 「大字说话」是另一个 App，它的提交不算进这个版本号


_HERE = os.path.dirname(os.path.abspath(__file__))
PHONE_PATHS = ["ios/VoiceRemote", "ios/tinyasr.sh", ".github/workflows/ios.yml"]   # 改了这些，云端才编译手机 App（和 ios.yml 的 paths 一致）


def _git(*args):
    r = subprocess.run(["git", *args], cwd=_HERE, capture_output=True, text=True, timeout=5, creationflags=0x08000000)
    return r.stdout.strip()


def _git_count(rev="HEAD"):
    try:
        return int(_git("rev-list", "--count", rev, "--", ".", ":(exclude)ios/BigTalk"))
    except Exception:
        return 0


def _phone_count():
    """最后一次改手机代码的那个提交，数到它为止的提交次数 = 最新手机安装包的版本号"""
    try:
        sha = _git("log", "-1", "--format=%H", "--", *PHONE_PATHS)
        return _git_count(sha) if sha else 0
    except Exception:
        return 0


def get():
    try:
        from _version import VERSION
        return int(VERSION)
    except Exception:
        return _git_count()


def phone_latest():
    try:
        from _version import PHONE
        return int(PHONE)
    except Exception:
        return _phone_count()


def write_frozen():
    """打包前调用：把版本号写死"""
    v = _git_count()
    with open(os.path.join(_HERE, "_version.py"), "w", encoding="utf-8") as f:
        f.write("VERSION = %d\nPHONE = %d\n" % (v, _phone_count()))
    return v
