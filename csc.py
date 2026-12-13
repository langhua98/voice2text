"""MacBERT 纠错别字（Macropodus/macbert4mdcspell_v3，2026-01，转成了 ONNX）。

比最早用的 shibing624/macbert4csc 准很多：同样的测试，同音错字改对 176/176（原来 151/176），
本来就对的句子一句都没动过；还会改「玩的很开心」→「玩得很开心」这种的地得。

只用处理器，一句十几毫秒，不占显卡（以前用 Ollama 大模型会把核显占满，正在打字的窗口都画不动）。
只做「一个字换一个字」，并且只换成读音相同或相近的字——语音识别的错基本都是同音字，
这样「朝市」能改成「超市」，但不会被改成读音差很远的「城市」。
模型放在 models/macbert/（model.onnx + vocab.txt），第一次用时才加载（约 1 秒、占 400MB 内存）。
"""
import os
import threading

import numpy as np

# 这几组字读音一样、光看句子分不清，模型爱乱换（"他"老被改成"她"、"带上"被改成"戴上"），一律不动。
# 的地得 不在里面：新模型专门练过，实测只改对、不改错
_SAME = ["他她它祂", "做作", "那哪", "像象", "须需", "账帐", "其期", "启起", "带戴"]
_KEEP = {c: g for g in _SAME for c in g}

# 读音相近也算：平翘舌、前后鼻音、n/l 不分
_FUZZY = [("zh", "z"), ("ch", "c"), ("sh", "s"), ("ang", "an"), ("eng", "en"), ("ing", "in"), ("l", "n")]

MAX_CHARS = 500


def _cjk(c):
    return len(c) == 1 and "一" <= c <= "鿿"


class MacBert:
    def __init__(self, model_dir):
        self.dir = model_dir
        self.sess = None
        self.lock = threading.Lock()
        self._py = {}

    def available(self):
        return os.path.exists(os.path.join(self.dir, "model.onnx"))

    def load(self):
        with self.lock:
            if self.sess:
                return
            import onnxruntime as ort
            from pypinyin import Style, pinyin
            self._pinyin, self._style = pinyin, Style.NORMAL
            with open(os.path.join(self.dir, "vocab.txt"), encoding="utf-8") as f:
                self.vocab = {w.rstrip("\n"): i for i, w in enumerate(f)}
            self.inv = {i: w for w, i in self.vocab.items()}
            so = ort.SessionOptions()
            so.intra_op_num_threads = 4
            self.sess = ort.InferenceSession(os.path.join(self.dir, "model.onnx"), so,
                                             providers=["CPUExecutionProvider"])
            self.names = {i.name for i in self.sess.get_inputs()}

    def _sounds(self, c, strict=False):
        """这个字的读音（不管声调）；strict=False 时平翘舌、前后鼻音、n/l 算一样"""
        key = (c, strict)
        s = self._py.get(key)
        if s is None:
            s = set()
            for p in self._pinyin(c, style=self._style, heteronym=True)[0]:
                if not strict:
                    for a, b in _FUZZY:
                        p = p.replace(a, b)
                s.add(p)
            self._py[key] = s
        return s

    def _logp(self, text):
        """每个位置上每个字的对数概率（第 0 行是 [CLS]）"""
        unk = self.vocab["[UNK]"]
        ids = [self.vocab["[CLS]"]] + [self.vocab.get(c.lower(), unk) for c in text] + [self.vocab["[SEP]"]]
        a = np.array([ids], dtype=np.int64)
        feed = {"input_ids": a, "attention_mask": np.ones_like(a), "token_type_ids": np.zeros_like(a)}
        with self.lock:
            lg = self.sess.run(None, {n: v for n, v in feed.items() if n in self.names})[0][0]
        m = lg.max(-1, keepdims=True)
        return lg - m - np.log(np.exp(lg - m).sum(-1, keepdims=True))

    # 换成专有词后，模型给的分数最多可以比原来低这么多。模型不认识你的专有词，分不清
    # "运来的悬浮条"（该换）和"运来的东西"（不该换），所以取保守值：宁可少换，不把通顺的句子改坏。
    # 漏掉的说一次"把运来改成云来"，学会后每次都会直接替换
    HOT_MARGIN = 2.5

    def _hotwords(self, text, words, logp):
        """你加的专有词：句子里有读音完全一样、字不一样的（"运来"之于"云来"），换成你的词"""
        out = list(text)
        for w in words:
            n = len(w)
            if n < 2 or not all(_cjk(c) for c in w) or any(c not in self.vocab for c in w):
                continue
            for i in range(len(text) - n + 1):
                seg = text[i:i + n]
                if seg == w or not all(_cjk(c) and c in self.vocab for c in seg):
                    continue
                if not all(self._sounds(a, True) & self._sounds(b, True) for a, b in zip(seg, w)):
                    continue
                old = sum(logp[i + 1 + j][self.vocab[seg[j]]] for j in range(n))
                new = sum(logp[i + 1 + j][self.vocab[w[j]]] for j in range(n))
                if new > old - self.HOT_MARGIN:
                    out[i:i + n] = list(w)
        return "".join(out)

    def correct(self, text, protect=(), k=10):
        """返回改好的句子；没改返回 None。protect：这些词（你加的专有词）里的字不动"""
        if not text or len(text) > MAX_CHARS or not any(_cjk(c) for c in text):
            return None
        self.load()
        orig = text
        logp = self._logp(text)
        text = self._hotwords(text, protect, logp)
        if text != orig:
            logp = self._logp(text)        # 换了专有词，句子变了，重新算一遍
        keep = set()
        for w in protect:
            start = text.find(w)
            while w and start >= 0:
                keep.update(range(start, start + len(w)))
                start = text.find(w, start + 1)
        logits = logp
        out = list(text)
        for i, c in enumerate(text):
            if not _cjk(c) or i in keep or c in _KEEP:
                continue
            top = np.argpartition(-logits[i + 1], k)[:k]
            top = top[np.argsort(-logits[i + 1][top])]
            if self.inv[int(top[0])] == c:          # 模型觉得这个字没问题
                continue
            for t in top:
                w = self.inv[int(t)]
                if w == c:                          # 原字比读音相近的字排得还靠前：不改
                    break
                if _cjk(w) and w not in _KEEP and self._sounds(w) & self._sounds(c):
                    out[i] = w
                    break
        new = "".join(out)
        return new if new != orig else None
