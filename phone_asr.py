"""手机只收音，电脑来识别 + AI 纠错。

流程：手机把 16kHz 单声道 PCM 发过来 -> VAD 断句
  -> 说话中每 0.4 秒用 SenseVoice 识别一次当前这句（实时出字）
  -> 一句说完：识别最终结果，立刻打到电脑上
  -> 纠错（默认 MacBERT：处理器上十几毫秒，只换同音字；也可以选 Ollama 里的大模型），回来后只改错的那几个字
"""
import base64
import difflib
import json
import os
import queue
import re
import subprocess
import sys
import threading
import time
import urllib.request

import numpy as np

import csc

SAMPLE_RATE = 16000
OLLAMA = "http://127.0.0.1:11434"
MACBERT = "macbert"      # 设置里的模型名是这个：用 MacBERT，不用 Ollama
BERT_DIR = os.path.join(getattr(sys, "_MEIPASS", os.path.dirname(os.path.abspath(__file__))), "models", "macbert")


# ---------- 电脑上已经打出去、还可能被改的文字 ----------
class Region:
    """几句"已说完但还没纠错完"的话 + 正在说的这句。
    每次有变化就把整段文字交给 Typer，Typer 只改不同的部分。
    你自己动了键盘/鼠标、或者换了输入框：之前打的字就不再碰，正在说的这句剩下的也不打了。"""

    def __init__(self, typer):
        self.typer = typer
        self.segs = []        # [id, 文字, 是否不会再变]
        self.partial = ""
        self.skip = False     # 这句话说到一半被你打断了：剩下的部分不打
        self.lock = threading.Lock()

    def _check(self):
        if self.typer.interrupted():
            self.skip = bool(self.partial)
            self.segs = []
            self.partial = ""
            self.typer.typed = ""

    def _render(self):
        t = self.typer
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
            self._check()
            if self.skip:
                self.skip = bool(text)   # 这句结束了（空字幕）就恢复
                return
            self.partial = text
            self._render()

    def add_final(self, sid, text, settled):
        """返回 False 表示这句被你打断了，没打上去"""
        with self.lock:
            self._check()
            if self.skip:
                self.skip = False
                return False
            self.partial = ""
            self.segs.append([sid, text, settled])
            self._render()
            return True

    def settle(self, sid, new_text=None):
        """纠错回来了（new_text 为 None 表示不用改）"""
        with self.lock:
            self._check()
            for s in self.segs:
                if s[0] == sid:
                    if new_text is not None:
                        s[1] = new_text
                    s[2] = True
                    self._render()
                    return True
            return False  # 已经换了输入框或你动过键盘鼠标，这句不管了

    def replace_last(self, a, b):
        """语音改字：上一句还没定下来（在等纠错）的话直接在里面改，返回 (原句, 新句)；改不了返回 None"""
        with self.lock:
            self._check()
            for s in reversed(self.segs):
                if a in s[1]:
                    old = s[1]
                    s[1] = old.replace(a, b, 1)
                    s[0] = None           # 你亲口改过了，纠错结果不再覆盖它
                    s[2] = True
                    self._render()
                    return old, s[1]
            return None

    def reset(self):
        with self.lock:
            self.segs = []
            self.partial = ""
            self.skip = False


# ---------- 大模型纠错 ----------
# 只让模型输出"改了哪里"，大部分句子只回一个"无"，比让它重写整句快好几倍
PROMPT = (
    "找出语音识别句子里的同音错字、近音错字并改正。只改读不通的字词，对的不要动，不要润色，不要加空格。"
    "只输出改动，格式：错词→对词。错词要连同前后的字一起写，至少两个字；多处用；分隔。没有错误只输出：无\n"
    "例：输入\"明天再会议室开会，讨论第二机度计划\" 输出\"再会议室→在会议室；第二机度→第二季度\""
)
WORDS_RULE = "\n专有词（原样保留；读音像这些词的，改成这些词）：{}"

# 程序自己开一个 Ollama：用核显加速（Ollama 默认不用核显），端口和你自己的 Ollama 分开
OWN_PORT = 11435


def find_ollama():
    import shutil
    p = shutil.which("ollama")
    if p:
        return p
    p = os.path.join(os.environ.get("LOCALAPPDATA", ""), "Programs", "Ollama", "ollama.exe")
    return p if os.path.exists(p) else None


class Corrector:
    IDLE = "30m"   # 闲置这么久就把模型移出内存（约 5.6GB），下次说话时自动重新加载

    def __init__(self, settings, on_status=lambda s: None):
        self.settings = settings          # 函数，返回 {"correct": bool, "model": str, "words": [..]}
        self.on_status = on_status        # 状态变了告诉界面
        self.q = queue.Queue()
        self.model = None
        self.base = None                  # 实际用的 Ollama 地址
        self.proc = None                  # 这次是我们自己开的 Ollama 的话，记下进程，退出时关掉
        self.status = "未检查"
        self.bert = csc.MacBert(BERT_DIR)
        self.llm_used = None              # 用过的 Ollama 模型（换成 MacBERT 时把它移出内存）
        threading.Thread(target=self._worker, daemon=True).start()
        threading.Thread(target=self._watch_mem, daemon=True).start()

    def _set_status(self, s):
        if s != self.status:
            self.status = s
            self.on_status(s)

    def _loaded_size(self):
        """模型现在占多少内存（GB）；没加载返回 None"""
        try:
            for m in self._call("/api/ps", timeout=3).get("models", []):
                if m.get("name") == self.model or m.get("model") == self.model:
                    return m.get("size", 0) / 1e9, bool(m.get("size_vram"))
        except Exception:
            pass
        return None

    def _use_bert(self):
        return (self.settings().get("model") or MACBERT) == MACBERT

    def _ready_text(self):
        if self.model == MACBERT:
            return "就绪（MacBERT，处理器运行，一句十几毫秒，不占显卡）"
        got = self._loaded_size()
        if not got:
            return "就绪（%s，空闲已释放内存，说话时自动加载）" % self.model
        gb, gpu = got
        return "就绪（%s，%s，占内存 %.1fGB）" % (self.model, "核显加速" if gpu else "CPU", gb)

    def _watch_mem(self):
        # 每分钟看一次：模型是不是因为闲置被释放了，界面上跟着变
        while True:
            time.sleep(60)
            if self.model and self.model != MACBERT and self.status.startswith("就绪"):
                self._set_status(self._ready_text())

    def warm(self):
        """手机连上时提前把模型加载好，免得第一句纠错要等十几秒"""
        def run():
            try:
                if self.settings().get("correct", True) and (self.model or self.check()):
                    if self.model != MACBERT and not self._loaded_size():
                        self._set_status("正在加载纠错模型…")
                        self._ask("你好", [], timeout=180)
                    self._set_status(self._ready_text())
            except Exception:
                pass
        threading.Thread(target=run, daemon=True).start()

    def shutdown(self):
        """程序退出：自己开的 Ollama 关掉；用的是别人开的就只把模型移出内存"""
        try:
            if self.base and self.llm_used:
                self._call("/api/generate", {"model": self.llm_used, "keep_alive": 0}, timeout=2)
        except Exception:
            pass
        if self.proc:
            try:
                self.proc.terminate()
            except Exception:
                pass

    def _call(self, path, body=None, timeout=30, base=None):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request((base or self.base) + path, data, {"Content-Type": "application/json"})
        return json.load(urllib.request.urlopen(req, timeout=timeout))

    def _alive(self, base):
        try:
            self._call("/api/version", timeout=2, base=base)
            return True
        except Exception:
            return False

    def _server(self):
        """优先用程序自己开的、带核显加速的 Ollama；开不起来就用你平时的 Ollama"""
        own = "http://127.0.0.1:%d" % OWN_PORT
        if self._alive(own):
            return own, True
        exe = find_ollama()
        if exe:
            env = dict(os.environ, OLLAMA_HOST="127.0.0.1:%d" % OWN_PORT,
                       OLLAMA_VULKAN="1", OLLAMA_IGPU_ENABLE="1")
            try:
                self.proc = subprocess.Popen([exe, "serve"], env=env, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL,
                                 creationflags=0x08000000)  # 不弹黑窗口
                for _ in range(40):
                    time.sleep(0.5)
                    if self._alive(own):
                        return own, True
            except OSError:
                pass
        return OLLAMA, False

    def check(self):
        """找可用的模型，顺便把它加载进内存（第一次要等十几秒）"""
        if self._use_bert():
            if not self.bert.available():
                self.model, self.status = None, "没找到 MacBERT 模型文件（models\\macbert）"
                return False
            try:
                self.bert.load()
            except Exception as e:
                self.model, self.status = None, "MacBERT 加载失败：%s" % e
                return False
            if self.base and self.llm_used:        # 刚从大模型换过来：把它移出内存，显卡和内存都空出来
                try:
                    self._call("/api/generate", {"model": self.llm_used, "keep_alive": 0}, timeout=3)
                except Exception:
                    pass
                self.llm_used = None
            self.model = MACBERT
            self.status = self._ready_text()
            return True
        want = self.settings().get("model") or ""
        self.base, self.fast = self._server()
        try:
            names = [m["name"] for m in self._call("/api/tags", timeout=3).get("models", [])]
        except Exception:
            self.model, self.status = None, "没找到 Ollama，请先安装并打开 Ollama"
            return False
        if not names:
            self.model, self.status = None, "Ollama 里还没有模型"
            return False
        self.model = want if want in names else names[0]
        self.llm_used = self.model
        try:
            self._ask("你好", [], timeout=180)
            self.status = self._ready_text()
            return True
        except Exception as e:
            self.model, self.status = None, "模型加载失败：%s" % e
            return False

    def models(self):
        """能选的模型（界面下拉框用）：MacBERT + Ollama 里装了的。还没连过 Ollama 的话先试自己开的，再试平时的"""
        head = [MACBERT] if self.bert.available() else []
        for base in [self.base, "http://127.0.0.1:%d" % OWN_PORT, OLLAMA]:
            if not base:
                continue
            try:
                return head + [m["name"] for m in self._call("/api/tags", timeout=3, base=base).get("models", [])]
            except Exception:
                continue
        return head

    def test(self, text):
        """界面上的"试一试"：马上纠一句，返回 {"ok", "text", "msg"}（会等模型，别在界面线程里调）"""
        text = (text or "").strip()
        if not text:
            return {"ok": False, "text": "", "msg": "先输入一句话"}
        try:
            if not (self.model or self.check()):
                return {"ok": False, "text": text, "msg": self.status}
            t0 = time.time()
            new = self._fix(text, [])
            ms = int((time.time() - t0) * 1000)
            if self.status.startswith("就绪") or self.status.startswith("正在加载"):
                self._set_status(self._ready_text())
            return {"ok": True, "text": new or text, "changed": bool(new),
                    "msg": ("改了" if new else "没发现错字") + (
                        "，用时 %d 毫秒" % ms if ms < 1000 else "，用时 %.1f 秒" % (ms / 1000))}
        except Exception as e:
            self.model = None
            return {"ok": False, "text": text, "msg": "纠错出错：%s" % e}

    def _ask(self, text, context, timeout=20):
        s = self.settings()
        words = [w.strip() for w in s.get("words", []) if w.strip()]
        system = PROMPT + (WORDS_RULE.format("、".join(words)) if words else "")
        # 不带上文：实测带了上文模型反而容易乱改，还多花时间
        user = "输入：" + text
        r = self._call("/api/chat", {
            # 闲置 30 分钟释放内存；手机连上时 warm() 会提前加载回来
            "model": self.model, "stream": False, "think": False,
            "keep_alive": self.IDLE,
            "options": {"temperature": 0, "num_predict": 64},
            "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
        }, timeout=timeout)
        return r["message"]["content"]

    def _fix(self, text, context):
        """改好的句子；没改返回 None"""
        if self.model == MACBERT:
            words = [w.strip() for w in self.settings().get("words", []) if w.strip()]
            return self.bert.correct(text, protect=words)
        # 模型闲置被释放过的话要重新加载，多给点时间
        return apply_fixes(text, self._ask(text, context, timeout=90))

    def submit(self, sid, text, context, done):
        self.q.put((sid, text, list(context), done))

    def _worker(self):
        while True:
            sid, text, context, done = self.q.get()
            result = None
            try:
                if self.settings().get("correct", True) and (self.model or self.check()):
                    # 模型闲置被释放过的话要重新加载，多给点时间
                    result = self._fix(text, context)
            except Exception as e:
                self.status = "纠错出错：%s" % e
                self.model = None  # 下次重新检查
            done(sid, result)


def apply_fixes(orig, out):
    """把"错词→对词；..."套到原句上。错词在句子里必须正好出现一次，免得改错地方"""
    out = (out or "").strip().strip("\"'“”")
    if not out or out.startswith("无"):
        return None
    new = orig
    for part in re.split(r"[；;\n]", out):
        if "→" not in part:
            continue
        a, b = (x.strip().strip("\"'“”") for x in part.split("→", 1))
        if new.count(a) != 1:
            a = re.sub(r"\s+", "", a)     # 模型抄错词时爱多加空格
        if new.count(a) == 0 and new.count(b) == 1:
            a, b = b, a                   # 模型偶尔把左右写反（"在吗→再吗"），错词一定在原句里
        if a and a != b and new.count(a) == 1:
            new = new.replace(a, b, 1)
    return clean(orig, new)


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
    if len(orig) >= 10 and difflib.SequenceMatcher(None, orig, out).ratio() < 0.6:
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
        self.aborted = False            # 按了停止：剩下的声音不识别，结果也不交出去
        self.on_level = None            # 每段声音的大小 0~1（悬浮条音量条用）
        threading.Thread(target=self._worker, daemon=True).start()

    def feed_b64(self, s):
        pcm = np.frombuffer(base64.b64decode(s), dtype="<i2").astype(np.float32) / 32768.0
        self.q.put(pcm)
        if self.on_level and len(pcm):
            self.on_level(min(1.0, float(np.sqrt(np.mean(pcm * pcm))) * 14))

    def stop(self):
        self.q.put(None)

    def abort(self):
        """按了停止：马上结束，排着队的声音和正在识别的都不要了"""
        self.aborted = True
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
                if self.aborted:
                    return
                text = eng.recognize(samples)
                shown = ""
                if self.aborted:
                    return
                if text:
                    self.on_final(text)
                else:
                    self.on_partial("")

        while True:
            chunk = self.q.get()
            if self.aborted:
                return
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
                if self.aborted:
                    return
                if text and text != shown:
                    shown = text
                    self.on_partial(text)
            extra = len(hist) - SAMPLE_RATE * 60
            if extra > 0:
                hist = hist[extra:]
                hist_off += extra
