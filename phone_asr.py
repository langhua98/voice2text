"""手机只收音，电脑来识别 + AI 纠错。

流程：手机把 16kHz 单声道 PCM 发过来 -> VAD 断句
  -> 说话中每 0.4 秒用 SenseVoice 识别一次当前这句（实时出字）
  -> 一句说完：识别最终结果，立刻打到电脑上
  -> 交给本机 Ollama 里的大模型纠错，回来后只改错的那几个字
"""
import base64
import difflib
import json
import queue
import re
import threading
import time
import urllib.request

import numpy as np

SAMPLE_RATE = 16000
OLLAMA = "http://127.0.0.1:11434"


# ---------- 电脑上已经打出去、还可能被改的文字 ----------
class Region:
    """几句"已说完但还没纠错完"的话 + 正在说的这句。
    每次有变化就把整段文字交给 Typer，Typer 只改不同的部分。"""

    def __init__(self, typer):
        self.typer = typer
        self.segs = []        # [id, 文字, 是否不会再变]
        self.partial = ""
        self.lock = threading.Lock()

    def _render(self):
        t = self.typer
        if t.typed and not t.same_window():
            # 换了窗口：前面的句子留在原窗口，不再去改
            self.segs = []
            t.typed = ""
        t.update("".join(s[1] for s in self.segs) + self.partial, final=False)
        # 开头已经定下来的句子移出去，以后不会再碰它们
        while self.segs and self.segs[0][2]:
            done = self.segs.pop(0)[1]
            if t.typed.startswith(done):
                t.typed = t.typed[len(done):]
            else:
                t.typed = ""
                self.segs = []
                break

    def set_partial(self, text):
        with self.lock:
            self.partial = text
            self._render()

    def add_final(self, sid, text, settled):
        with self.lock:
            self.partial = ""
            self.segs.append([sid, text, settled])
            self._render()

    def settle(self, sid, new_text=None):
        """纠错回来了（new_text 为 None 表示不用改）"""
        with self.lock:
            for s in self.segs:
                if s[0] == sid:
                    if new_text is not None:
                        s[1] = new_text
                    s[2] = True
                    self._render()
                    return True
            return False  # 已经换了窗口或按过别的键，这句不管了

    def reset(self):
        with self.lock:
            self.segs = []
            self.partial = ""


# ---------- 大模型纠错 ----------
PROMPT = (
    "你是语音识别纠错器。用户给你一句语音识别结果，里面常有同音字、近音字、错别字和标点错误，你要把它们改对。\n"
    "规则：\n"
    "1. 读不通、不合常理的字词，换成读音相同或相近、放进句子里通顺的词。例如\"再会议室\"→\"在会议室\"，\"第二机度\"→\"第二季度\"。\n"
    "2. 意思、语气、口头禅都不要变，不要润色，不要增删内容。本来就对的句子原样输出。\n"
    "3. 不要在中文和英文、数字之间加空格。\n"
    "4. 只输出改好的这一句，不要解释，不要加引号。"
)
WORDS_RULE = "\n5. 用户的专有词（原样保留；读音像这些词的，改成这些词）：{}"


class Corrector:
    def __init__(self, settings):
        self.settings = settings          # 函数，返回 {"correct": bool, "model": str, "words": [..]}
        self.q = queue.Queue()
        self.model = None
        self.status = "未检查"
        threading.Thread(target=self._worker, daemon=True).start()

    @staticmethod
    def _call(path, body=None, timeout=30):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(OLLAMA + path, data, {"Content-Type": "application/json"})
        return json.load(urllib.request.urlopen(req, timeout=timeout))

    def check(self):
        """找可用的模型，顺便把它加载进内存（第一次要等十几秒）"""
        want = self.settings().get("model") or ""
        try:
            names = [m["name"] for m in self._call("/api/tags", timeout=3).get("models", [])]
        except Exception:
            self.model, self.status = None, "没连上 Ollama，请先打开 Ollama"
            return False
        if not names:
            self.model, self.status = None, "Ollama 里还没有模型"
            return False
        self.model = want if want in names else names[0]
        try:
            self._ask("你好", [], timeout=120)
            self.status = "就绪（%s）" % self.model
            return True
        except Exception as e:
            self.model, self.status = None, "模型加载失败：%s" % e
            return False

    def _ask(self, text, context, timeout=20):
        s = self.settings()
        words = [w.strip() for w in s.get("words", []) if w.strip()]
        system = PROMPT + (WORDS_RULE.format("、".join(words)) if words else "")
        user = ""
        if context:
            user += "上文（只做参考，不要输出）：" + "".join(context) + "\n"
        user += "要纠错的句子：" + text
        r = self._call("/api/chat", {
            "model": self.model, "stream": False, "think": False, "keep_alive": -1,
            "options": {"temperature": 0, "num_predict": max(32, len(text) * 3)},
            "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
        }, timeout=timeout)
        return r["message"]["content"]

    def submit(self, sid, text, context, done):
        self.q.put((sid, text, list(context), done))

    def _worker(self):
        while True:
            sid, text, context, done = self.q.get()
            result = None
            try:
                if self.settings().get("correct", True) and (self.model or self.check()):
                    result = clean(text, self._ask(text, context))
            except Exception as e:
                self.status = "纠错出错：%s" % e
                self.model = None  # 下次重新检查
            done(sid, result)


def clean(orig, out):
    """大模型的回答不靠谱时宁可不改"""
    out = out.strip().strip("\"'“”‘’「」").splitlines()[0].strip() if out.strip() else ""
    for p in ("要纠错的句子：", "纠错后：", "改好的句子："):
        if out.startswith(p):
            out = out[len(p):].strip()
    # 模型爱在中文和英文/数字之间加空格；原句没有的话就去掉
    cjk = r"[　-〿㐀-鿿＀-￯]"
    if not re.search(cjk + r" | " + cjk, orig):
        out = re.sub(r"(?<=" + cjk + r") +| +(?=" + cjk + r")", "", out)
    if not out or out == orig:
        return None
    if not (0.6 <= len(out) / max(1, len(orig)) <= 1.6):
        return None
    if difflib.SequenceMatcher(None, orig, out).ratio() < 0.6:
        return None  # 改得太多，多半是模型自己发挥了
    return out


# ---------- 一部手机的收音会话 ----------
class AudioSession:
    """喂 PCM 进来；回调 on_partial(文字)、on_final(句子编号, 文字)"""

    def __init__(self, engine, on_partial, on_final):
        self.engine = engine
        self.on_partial = on_partial
        self.on_final = on_final
        self.q = queue.Queue()
        self.drop_flag = False
        threading.Thread(target=self._worker, daemon=True).start()

    def feed_b64(self, s):
        pcm = np.frombuffer(base64.b64decode(s), dtype="<i2").astype(np.float32) / 32768.0
        self.q.put(pcm)

    def stop(self):
        self.q.put(None)

    def drop(self):
        """不要正在说的这句了"""
        self.drop_flag = True

    def _worker(self):
        eng = self.engine
        vad = eng.new_vad()
        win = eng.window
        buf = np.zeros(0, dtype=np.float32)
        hist = np.zeros(0, dtype=np.float32)   # 最近的原始音频
        hist_off = 0                           # hist[0] 是第几个采样
        total = 0
        last_end = 0                           # 上一句结束的位置
        last_partial_at = 0.0
        shown = ""
        pad_a, pad_b = int(0.3 * SAMPLE_RATE), int(0.2 * SAMPLE_RATE)

        def finals():
            nonlocal last_end, shown
            while not vad.empty():
                seg = vad.front
                samples = np.array(seg.samples, dtype=np.float32)
                seg_end = seg.start + len(samples)
                a = seg.start - pad_a - hist_off
                b = seg_end + pad_b - hist_off
                if a >= 0 and b > a:
                    samples = hist[a:min(b, len(hist))]
                vad.pop()
                last_end = seg_end
                text = eng.recognize(samples)
                shown = ""
                if text:
                    self.on_final(text)
                else:
                    self.on_partial("")

        while True:
            chunk = self.q.get()
            if chunk is None:
                if len(buf):
                    vad.accept_waveform(buf)
                vad.flush()
                finals()
                if shown:
                    self.on_partial("")
                return
            if self.drop_flag:
                self.drop_flag = False
                vad.reset()
                buf = np.zeros(0, dtype=np.float32)
                last_end = total + len(chunk)
                shown = ""
            hist = np.concatenate([hist, chunk])
            total += len(chunk)
            buf = np.concatenate([buf, chunk])
            while len(buf) >= win:
                vad.accept_waveform(buf[:win])
                buf = buf[win:]
            finals()
            # 说话中：隔一会儿把这句从头识别一遍，做成实时字幕
            now = time.time()
            if vad.is_speech_detected() and now - last_partial_at > 0.4:
                last_partial_at = now
                start = max(last_end - pad_a, total - 25 * SAMPLE_RATE, hist_off)
                text = eng.recognize(hist[start - hist_off:])
                if text and text != shown:
                    shown = text
                    self.on_partial(text)
            extra = len(hist) - SAMPLE_RATE * 60
            if extra > 0:
                hist = hist[extra:]
                hist_off += extra
