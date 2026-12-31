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
    var tidy = false                          // 收拾句尾：说完以后凭空多出来的字删掉，最后的逗号改成句号
    var onPartial: (String) -> Void = { _ in }
    var onDraft: ((String, Int) -> Void)?     // 正在说的这句，前面几个字比较确定了（站住 0.6 秒没变）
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
    private var born: [Double] = []           // 屏上每个字是什么时候出来的
    private var shown = ""
    private var shownSure = 0
    private var lastLoud = 0.0                // 这一段里最后一次有声音的时刻（比 quiet 严：稍微有点动静就算）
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
        pending = []; committed = ""; part = ""; shown = ""; born = []; shownSure = 0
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
        length = 0; lastLoud = 0; committed = ""; part = ""; shown = ""; born = []; shownSure = 0; settledAt = nil; hasText = false; changedAt = 0
        return session == nil ? (models == nil ? "识别模型没加载好" : String(cString: err)) : nil
    }

    private func step(_ b: [Float]) {
        hist.append(b)
        if hist.count > 5 { hist.removeFirst() }
        let loud = isLoud(b)
        quiet = loud.voice ? 0 : quiet + 0.1
        if loud.any { lastLoud = length + 0.1 }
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
            nextSentence(ended: false)                         // 一口气说了很久：有个小停顿就先断开
        } else if length > 60 {
            nextSentence(ended: false)
        } else if !has, length > 20, quiet >= 0.5 {
            nextSentence()                                     // 一直没人说话：换一段，别越攒越多
        }
    }

    /// 这句收尾，马上接着听下一句（补上最近 0.4 秒）。ended = false：话没说完，只是太长先断开
    private func nextSentence(ended: Bool = true) {
        let settled = !committed.isEmpty && part.isEmpty
        let tail = Array(hist.suffix(4)), still = length - lastLoud
        if settled { emitFinal(ended: ended) } else { closeSentence(ended: ended) }
        guard fresh() == nil else { return }
        // 刚收尾的那句最后还有字的话，补进去会重复认一遍：字都定下来了、或者真的安静过才补
        if settled || quiet >= 0.4 { for b in tail { push(b) } }
        lastLoud = max(0, length - still)
    }

    private func closeSentence(ended: Bool = true) {
        if let p = tinyasr_session_finish(session) { handle(p) }
        emitFinal(ended: ended)
    }

    private func emitFinal(ended: Bool) {
        var t = TinyEngine.trimDots(text)
        if tidy, ended { t = TinyEngine.period(t) }
        committed = ""; part = ""; shown = ""; born = []; shownSure = 0
        if !t.isEmpty { onFinal(t) }
    }

    private func push(_ b: [Float]) {
        length += Double(b.count) / Double(TinyEngine.sampleRate)
        if let p = b.withUnsafeBufferPointer({ tinyasr_session_push(session, $0.baseAddress, $0.count) }) { handle(p) }
        if committed.isEmpty || !part.isEmpty { settledAt = nil } else if settledAt == nil { settledAt = length }
        let t = TinyEngine.trimDots(text)
        guard !t.isEmpty else { return }
        if t != shown {                                        // 没变的字留着原来的时间，后面的重新算
            let same = zip(t, shown).prefix { $0 == $1 }.count
            born = Array(born.prefix(same)) + [Double](repeating: length, count: t.count - min(same, born.count))
        }
        let s = born.prefix { length - $0 >= 0.6 - 0.01 }.count
        guard t != shown || s != shownSure else { return }
        shownSure = s
        if t != shown {
            shown = t
            changedAt = length
            onPartial(t)
        }
        onDraft?(t, s)
    }

    /// 这 0.1 秒有没有声音。voice = 算有人在说话：比环境底噪响一截。底噪跟着环境走，小声说、手机拿远一点也听得见
    /// any = 比底噪响一点点就算：周围吵、听不准的时候宁可当成还有人在说，免得把真说的字删掉
    private func isLoud(_ b: [Float]) -> (voice: Bool, any: Bool) {
        var acc: Float = 0
        for v in b { acc += v * v }
        let rms = (acc / Float(max(1, b.count))).squareRoot()
        levels.append(rms)
        if levels.count > 80 { levels.removeFirst() }
        let floor = levels.sorted()[levels.count / 10]
        return (rms > max(floor * 2.5, 0.0006), rms > max(floor * 1.5, 0.0004))
    }

    // MARK: 它吐出来的结果（JSON）
    private struct Word: Decodable {
        let text: String
        let join: Bool?        // true = 和前面的字之间不加空格（中文）
        let start: Double?     // 从这一段开头算起第几秒说的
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
                committed = TinyEngine.join(said(e.words ?? []), after: committed)
                part = ""
            case "partial":
                part = TinyEngine.join(said((e.open ?? []) + (e.tail ?? [])), after: committed, onlyNew: true)
            default:
                break
            }
        }
    }

    /// 去掉句尾没人说过的字。短话后面安静时，这个模型会在录音的最末尾多编几个字（“好”变成“好，好”）。
    /// 两样都对上才删：一、那时早就没声音了（它给每个字都标了时间）；二、跟在标点后面，或者是把前面的话重复一遍。
    /// 只看时间不行：它拿不准的真字有时也会晚出来（“六英尺”会被删成“六英”）
    private func said(_ ws: [Word]) -> [Word] {
        let still = length - lastLoud
        guard tidy, still >= 0.3 - 0.01 else { return ws }
        let end = length - (still >= 0.5 - 0.01 ? 0.5 : 0.4)
        var k = ws.count
        while k > 0, let s = ws[k - 1].start, s >= end { k -= 1 }
        guard k > 0, k < ws.count else { return ws }
        if let j = (k..<ws.count).first(where: { ws[$0 - 1].text.last?.isPunctuation == true }) { return Array(ws[..<j]) }
        let plain = { (w: ArraySlice<Word>) in w.map(\.text).joined().filter { $0.isLetter || $0.isNumber } }
        let extra = plain(ws[k...])
        return extra.count >= 2 && plain(ws[..<k]).hasSuffix(extra) ? Array(ws[..<k]) : ws
    }

    /// 一句说完了，最后却是逗号：换成句号
    private static func period(_ s: String) -> String {
        guard let c = s.last, "，、；：,;:".contains(c) else { return s }
        return String(s.dropLast()) + (c.isASCII ? "." : "。")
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
