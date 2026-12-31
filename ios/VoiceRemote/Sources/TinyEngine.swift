import Foundation

/// TinyASR（Telegram 出的离线语音识别）：喂 16kHz 声音进来，吐出正在说的这句、说完的这句。
/// 全部在手机上算，不联网。只在一个队列里用（不是线程安全的）；不碰麦克风和界面，云端编译时能单独拿录音测。
///
/// 怎么断句：安静够 silence 秒就算一句说完，整句收尾后换一段新的重新听
/// （每句一段：避开它中文实时出字的一个毛病——同一段里上一句定稿后，下一句的字会晚几秒才出来）。
final class TinyEngine {
    static let sampleRate = 16000
    static let block = 1600                   // 一次喂 0.1 秒

    var silence = 1.0                         // 停顿多少秒算一句话说完
    var settle = 0.0                          // 还要多少秒没出新字才切。周围吵时光听音量会以为没人说话，把一句切碎；0 = 只听音量
    var beam: UInt32 = 1                      // 重认整句时同时比较几种可能：1 最快，4 更仔细；下一段开始生效
    var context = "" {                        // 可能会说到的词，空格隔开（三个字以上的才算）：优先认成这些
        didSet {
            guard context != oldValue, session != nil else { return }
            tinyasr_session_set_context(session, nil, context.isEmpty ? nil : context, nil, 0)
        }
    }
    var onPartial: (String) -> Void = { _ in }
    var onFinal: (String) -> Void = { _ in }

    private var models: OpaquePointer?
    private var session: OpaquePointer?
    private var pending: [Float] = []         // 还不够 0.1 秒的
    private var hist: [[Float]] = []          // 最近 0.5 秒，换新的一段时补进去，开头的字不会丢
    private var levels: [Float] = []          // 最近 8 秒每 0.1 秒有多响，用来估计环境底噪
    private var quiet = 0.0                   // 已经安静了多少秒
    private var length = 0.0                  // 这一段听了多少秒
    private var committed = ""                // 这句里已经定下来的字
    private var part = ""                     // 还会变的字
    private var settledAt: Double?            // 字全部定下来、后面没有新字的时刻（它判断这句话说完了）
    private var shown = ""
    private var changedAt = 0.0               // 上次出新字的时刻
    private var hasText = false               // 这一段已经出过字了

    deinit {
        tinyasr_session_free(session)
        tinyasr_free(models)
    }

    var isLoaded: Bool { models != nil }

    /// 加载模型（约 0.2 秒）。返回 nil 是成功，否则是原因
    func load(model: String, vad: String, threads: Int) -> String? {
        guard models == nil else { return nil }
        var err = [CChar](repeating: 0, count: 512)
        guard let m = tinyasr_load_file(model, vad, &err, err.count) else { return String(cString: err) }
        tinyasr_set_threads(m, UInt32(max(1, threads)))
        models = m
        return nil
    }

    /// 开始听。返回 nil 是成功，否则是原因
    func begin() -> String? {
        pending = []; hist = []; levels = []; quiet = 0
        return fresh()
    }

    /// 不听了：正在说的这句收尾，交给 onFinal
    func finish() {
        guard session != nil else { return }
        if !pending.isEmpty { push(pending); pending = [] }
        closeSentence()
        cancel()
    }

    /// 不听了，没说完的不要
    func cancel() {
        tinyasr_session_free(session)
        session = nil
        pending = []; committed = ""; part = ""; shown = ""
    }

    func feed(_ x: [Float]) {
        guard session != nil else { return }
        pending += x
        while pending.count >= TinyEngine.block, session != nil {
            let b = Array(pending.prefix(TinyEngine.block))
            pending.removeFirst(TinyEngine.block)
            step(b)
        }
    }

    // MARK: 里面的
    private var text: String { (committed + part).trimmingCharacters(in: .whitespaces) }

    private func fresh() -> String? {
        tinyasr_session_free(session)
        var err = [CChar](repeating: 0, count: 512)
        session = tinyasr_session_new(models, "zh-Hans", nil, beam, 0, &err, err.count)
        if !context.isEmpty { tinyasr_session_set_context(session, nil, context, nil, 0) }
        length = 0; committed = ""; part = ""; shown = ""; settledAt = nil; hasText = false; changedAt = 0
        return session == nil ? (models == nil ? "识别模型没加载好" : String(cString: err)) : nil
    }

    private func step(_ b: [Float]) {
        hist.append(b)
        if hist.count > 5 { hist.removeFirst() }
        quiet = isLoud(b) ? 0 : quiet + 0.1
        push(b)

        let has = !text.isEmpty
        // 刚出第一个字 = 刚开口：开口前安静了多久不算数，不然第一个字还没说全就被当成一句说完（会蹦出没说过的话）
        if has, !hasText { quiet = min(quiet, 0.2) }
        hasText = has
        if has, quiet >= silence - 0.01, length - changedAt >= settle - 0.01 {
            nextSentence()                                     // 安静够久了
        } else if let at = settledAt, length - at >= max(0.3, silence - 0.5) {
            nextSentence()                                     // 环境吵、听不出安静：听它自己判断的
        } else if has, length > 30, quiet >= 0.3 {
            nextSentence()                                     // 一口气说了很久：有个小停顿就先断开
        } else if length > 60 {
            nextSentence()
        } else if !has, length > 20, quiet >= 0.5 {
            nextSentence()                                     // 一直没人说话：换一段，别越攒越多
        }
    }

    /// 这句收尾，马上接着听下一句（补上最近 0.4 秒）
    private func nextSentence() {
        let settled = !committed.isEmpty && part.isEmpty
        let tail = Array(hist.suffix(4))
        if settled { emitFinal() } else { closeSentence() }
        guard fresh() == nil else { return }
        // 刚收尾的那句最后还有字的话，补进去会重复认一遍：字都定下来了、或者真的安静过才补
        if settled || quiet >= 0.4 { for b in tail { push(b) } }
    }

    private func closeSentence() {
        if let p = tinyasr_session_finish(session) { handle(p) }
        emitFinal()
    }

    private func emitFinal() {
        let t = TinyEngine.trimDots(text)
        committed = ""; part = ""; shown = ""
        if !t.isEmpty { onFinal(t) }
    }

    private func push(_ b: [Float]) {
        length += Double(b.count) / Double(TinyEngine.sampleRate)
        if let p = b.withUnsafeBufferPointer({ tinyasr_session_push(session, $0.baseAddress, $0.count) }) { handle(p) }
        if committed.isEmpty || !part.isEmpty { settledAt = nil } else if settledAt == nil { settledAt = length }
        let t = TinyEngine.trimDots(text)
        if t != shown, !t.isEmpty {
            shown = t
            changedAt = length
            onPartial(t)
        }
    }

    /// 这 0.1 秒算不算有人在说话：比环境底噪响一截就算。底噪跟着环境走，小声说、手机拿远一点也听得见
    private func isLoud(_ b: [Float]) -> Bool {
        var acc: Float = 0
        for v in b { acc += v * v }
        let rms = (acc / Float(max(1, b.count))).squareRoot()
        levels.append(rms)
        if levels.count > 80 { levels.removeFirst() }
        let floor = levels.sorted()[levels.count / 10]
        return rms > max(floor * 2.5, 0.0006)
    }

    // MARK: 它吐出来的结果（JSON）
    private struct Word: Decodable {
        let text: String
        let join: Bool?        // true = 和前面的字之间不加空格（中文）
    }
    private struct Event: Decodable {
        let type: String
        let words: [Word]?
        let open: [Word]?
        let tail: [Word]?
    }

    private func handle(_ p: UnsafePointer<CChar>) {
        let n = strlen(p)
        guard n > 2, let ev = try? JSONDecoder().decode([Event].self, from: Data(bytes: p, count: n)) else { return }
        for e in ev {
            switch e.type {
            case "commit":
                let w = e.words ?? []
                committed = TinyEngine.join(w, after: committed)
                part = ""
            case "partial":
                part = TinyEngine.join((e.open ?? []) + (e.tail ?? []), after: committed, onlyNew: true)
            default:
                break
            }
        }
    }

    /// 把词拼成一句：中文不加空格，英文单词之间加
    private static func join(_ ws: [Word], after head: String, onlyNew: Bool = false) -> String {
        var s = head
        for w in ws {
            if !s.isEmpty && w.join != true { s += " " }
            s += w.text
        }
        return onlyNew ? String(s.dropFirst(head.count)) : s
    }

    /// 它觉得话没说完时会在末尾加 "..."，不往电脑上打
    private static func trimDots(_ s: String) -> String {
        var t = s
        while t.hasSuffix("...") || t.hasSuffix("…") { t.removeLast(t.hasSuffix("…") ? 1 : 3) }
        return t.trimmingCharacters(in: .whitespaces)
    }
}
