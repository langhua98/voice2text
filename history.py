"""说过的话都存下来：能搜、能按天看、能导出，顺便算统计。
存在 %APPDATA%\\voice2text\\history.json，最多留 20000 句。"""
import json
import os
import threading
import time

MAX = 20000
CHARS_PER_MIN_TYPING = 40      # 估算"省了多少打字时间"：普通人打中文大约每分钟 40 字


def _path():
    d = os.path.join(os.environ.get("APPDATA", os.path.expanduser("~")), "voice2text")
    os.makedirs(d, exist_ok=True)
    return os.path.join(d, "history.json")


class History:
    def __init__(self):
        self.lock = threading.Lock()
        self.items = []          # {"id", "t", "text", "src": phone|pc, "orig": 纠错前（有的话）}
        self.next_id = 1
        self.keys = {}           # 手机那边的句子编号 -> 我们的 id（纠错回来按它找）
        self.dirty = False
        try:
            with open(_path(), encoding="utf-8") as f:
                self.items = json.load(f)[-MAX:]
            self.next_id = max([x["id"] for x in self.items] + [0]) + 1
        except Exception:
            self.items = []
        threading.Thread(target=self._saver, daemon=True).start()

    def _saver(self):
        while True:
            time.sleep(2)
            if self.dirty:
                self.save()

    def save(self):
        with self.lock:
            self.dirty = False
            data = json.dumps(self.items[-MAX:], ensure_ascii=False)
        tmp = _path() + ".tmp"
        try:
            with open(tmp, "w", encoding="utf-8") as f:
                f.write(data)
            os.replace(tmp, _path())
        except OSError:
            pass

    def add(self, text, src, key=None):
        with self.lock:
            rec = {"id": self.next_id, "t": time.time(), "text": text, "src": src}
            self.next_id += 1
            self.items.append(rec)
            if key is not None:
                self.keys[key] = rec["id"]
            self.dirty = True
            return dict(rec)

    def correct(self, key, text):
        """纠错 / 语音改字回来了。key 是手机句子编号；None 表示改最后一句手机的话"""
        with self.lock:
            rid = self.keys.get(key) if key is not None else None
            rec = None
            if rid is not None:
                rec = next((x for x in reversed(self.items) if x["id"] == rid), None)
            elif key is None:
                rec = next((x for x in reversed(self.items) if x["src"] == "phone"), None)
            if not rec or rec["text"] == text:
                return None
            prev = rec["text"]
            rec.setdefault("orig", prev)
            rec["text"] = text
            self.dirty = True
            return dict(rec, prev=prev)     # prev：这次改之前的样子（悬浮条显示改了什么）

    def edit(self, rid, text):
        with self.lock:
            for x in self.items:
                if x["id"] == rid:
                    x["text"] = text
                    self.dirty = True
                    return True
        return False

    def delete(self, rid):
        with self.lock:
            self.items = [x for x in self.items if x["id"] != rid]
            self.dirty = True

    def clear(self, day=None):
        """清空：day 给了就只清那一天（"2026-12-11"）"""
        with self.lock:
            if day:
                self.items = [x for x in self.items if _day(x["t"]) != day]
            else:
                self.items = []
            self.dirty = True

    def query(self, q="", day=None, limit=500):
        """搜索：q 是关键字，day 是哪一天（None = 全部）。返回最新的 limit 条，按时间正序"""
        q = (q or "").strip().lower()
        with self.lock:
            out = [dict(x) for x in self.items
                   if (not day or _day(x["t"]) == day) and (not q or q in x["text"].lower())]
        return out[-limit:]

    def days(self):
        """有记录的日子，最新的在前：[{"day", "count"}]"""
        with self.lock:
            cnt = {}
            for x in self.items:
                d = _day(x["t"])
                cnt[d] = cnt.get(d, 0) + 1
        return [{"day": d, "count": n} for d, n in sorted(cnt.items(), reverse=True)]

    def export_text(self, q="", day=None):
        lines = []
        last = None
        for x in self.query(q, day, limit=MAX):
            d = _day(x["t"])
            if d != last:
                lines.append(("\n" if last else "") + "【%s】" % d)
                last = d
            lines.append("%s  %s" % (time.strftime("%H:%M", time.localtime(x["t"])), x["text"]))
        return "\n".join(lines) + "\n"

    def stats(self):
        """今天 / 一共：多少字、多少句、AI 纠正了几处、省了多少分钟"""
        today = _day(time.time())
        with self.lock:
            items = list(self.items)

        def calc(xs):
            chars = sum(len(x["text"]) for x in xs)
            return {"chars": chars, "lines": len(xs),
                    "fixed": sum(1 for x in xs if x.get("orig")),
                    "saved_min": round(chars / CHARS_PER_MIN_TYPING)}

        now = time.time()
        lt = time.localtime(now)
        week0 = now - (lt.tm_wday * 86400 + lt.tm_hour * 3600 + lt.tm_min * 60 + lt.tm_sec)   # 这周一 0 点
        last7 = []                                       # 最近 7 天每天多少字（画小柱子）
        for d in range(6, -1, -1):
            day = _day(now - d * 86400)
            last7.append({"day": day, "chars": sum(len(x["text"]) for x in items if _day(x["t"]) == day)})
        return {"today": calc([x for x in items if _day(x["t"]) == today]),
                "week": calc([x for x in items if x["t"] >= week0]),
                "all": calc(items), "last7": last7}


def _day(t):
    return time.strftime("%Y-%m-%d", time.localtime(t))
