"""手机发来的照片和文件：分块收下来，存到「下载\\手机发来的」，再放进剪贴板粘贴到当前窗口。

协议（手机 -> 电脑，一行一条）：
  FB <编号> <字节数>\\t<文件名>   开始一个文件（文件名按协议转义）
  FC <编号> <base64>             一块（手机每块 48KB）
  FE <编号>                      发完了
"""
import base64
import io
import os
import re
import time

MAX_SIZE = 200 * 1024 * 1024        # 单个文件最大 200MB
IMAGE_EXT = {".jpg", ".jpeg", ".png", ".gif", ".bmp", ".webp", ".heic", ".tif", ".tiff"}


def save_dir():
    d = os.path.join(os.path.expanduser("~"), "Downloads", "手机发来的")
    os.makedirs(d, exist_ok=True)
    return d


def _safe_name(name):
    name = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "_", (name or "").strip()).strip(" .")
    return name[:120] or time.strftime("手机文件_%Y%m%d_%H%M%S")


def _unique(path):
    if not os.path.exists(path):
        return path
    stem, ext = os.path.splitext(path)
    n = 2
    while os.path.exists("%s (%d)%s" % (stem, n, ext)):
        n += 1
    return "%s (%d)%s" % (stem, n, ext)


class FileReceiver:
    def __init__(self):
        self.cur = {}      # 编号 -> {"f", "tmp", "path", "name", "size", "got"}

    def begin(self, fid, size, name):
        """返回出错原因（None = 可以开始收）"""
        self.abort(fid)
        if size > MAX_SIZE:
            return "文件太大了（最大 200MB）：" + name
        path = _unique(os.path.join(save_dir(), _safe_name(name)))
        tmp = path + ".part"
        self.cur[fid] = {"f": open(tmp, "wb"), "tmp": tmp, "path": path, "name": os.path.basename(path),
                         "size": size, "got": 0}
        return None

    def chunk(self, fid, b64):
        c = self.cur.get(fid)
        if not c:
            return
        data = base64.b64decode(b64)
        c["got"] += len(data)
        if c["got"] > MAX_SIZE:
            self.abort(fid)
            return
        c["f"].write(data)

    def end(self, fid):
        """收完：返回 (保存的路径, 出错原因)"""
        c = self.cur.pop(fid, None)
        if not c:
            return None, "文件没收全"
        c["f"].close()
        if c["got"] != c["size"]:
            _remove(c["tmp"])
            return None, "文件没收全：" + c["name"]
        os.replace(c["tmp"], c["path"])
        return c["path"], None

    def abort(self, fid=None):
        """断线或重发：丢掉没收完的"""
        for k in ([fid] if fid is not None else list(self.cur)):
            c = self.cur.pop(k, None)
            if c:
                try:
                    c["f"].close()
                except OSError:
                    pass
                _remove(c["tmp"])


def _remove(p):
    try:
        os.remove(p)
    except OSError:
        pass


def is_image(path):
    return os.path.splitext(path)[1].lower() in IMAGE_EXT


def dib_of(path):
    """图片转成剪贴板的位图格式（CF_DIB），Word、画图这类只认图片的软件能直接贴；转不了返回 None"""
    try:
        from PIL import Image
        with Image.open(path) as im:
            buf = io.BytesIO()
            im.convert("RGB").save(buf, "BMP")
        return buf.getvalue()[14:]          # 去掉 14 字节的 BMP 文件头，剩下就是 DIB
    except Exception:
        return None
