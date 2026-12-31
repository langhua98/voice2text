import Foundation

// 识别自测（只在云端编译时跑，不进 App）：拿 zh.wav 走一遍 TinyEngine，看断句和错字。
// zh.wav 是电脑合成的声音念的三句话，中间停 1.5 秒。用法：asrtest 模型 人声检测模型 录音
let want = ["明天上午十点开会记得带上报表", "这个功能下周三之前能做完吗", "我们晚上七点在公司楼下见"]
let args = CommandLine.arguments
let wav = try Data(contentsOf: URL(fileURLWithPath: args[3]))
let at = wav.range(of: Data("data".utf8))!.upperBound + 4
let clean: [Float] = stride(from: at, to: wav.count - 1, by: 2).map {
    Float(Int16(bitPattern: UInt16(wav[$0]) | UInt16(wav[$0 + 1]) << 8)) / 32768
}

func plain(_ s: String) -> [Character] { s.filter { $0.isLetter || $0.isNumber } }
func distance(_ a: [Character], _ b: [Character]) -> Int {
    var p = Array(0...b.count)
    for i in 0..<a.count {
        var q = [i + 1]
        for j in 0..<b.count { q.append(min(p[j + 1] + 1, q[j] + 1, p[j] + (a[i] == b[j] ? 0 : 1))) }
        p = q
    }
    return p[b.count]
}

let tiny = TinyEngine()
if let why = tiny.load(model: args[1], vad: args[2], threads: 2) { print("模型加载失败：\(why)"); exit(1) }

var bad = false
/// 一种情况走一遍：按 85 毫秒一段喂（和手机麦克风差不多）
func run(_ name: String, _ x: [Float], silence: Double, sentences: Int?, times: Int = 1) {
    var got: [String] = [], partials = 0, slowest = 0.0
    tiny.silence = silence
    tiny.onPartial = { _ in partials += 1 }
    tiny.onFinal = { got.append($0) }
    if let why = tiny.begin() { print("没启动：\(why)"); exit(1) }
    let t0 = Date()
    for i in stride(from: 0, to: x.count, by: 1365) {
        let t = Date()
        tiny.feed(Array(x[i..<min(i + 1365, x.count)]))
        slowest = max(slowest, Date().timeIntervalSince(t))
    }
    tiny.finish()
    let used = Date().timeIntervalSince(t0), secs = Double(x.count) / 16000
    let ref = plain(Array(repeating: want.joined(), count: times).joined()), miss = distance(ref, plain(got.joined()))
    let ok = Double(miss) <= Double(ref.count) * 0.15 && (times == 0 || partials > 5) && (sentences == nil || got.count == sentences)
    if !ok { bad = true }
    print("\(ok ? "通过" : "不对") \(name)：错 \(miss)/\(ref.count) 字，\(got.count) 句，中间出字 \(partials) 次，"
          + String(format: "%.1f 秒的声音用了 %.2f 秒，最慢一次 %.0f 毫秒", secs, used, slowest * 1000))
    got.forEach { print("    " + $0) }
}

var seed: UInt64 = 7
func noise() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(seed >> 40) / Float(1 << 24) * 2 - 1 }

run("正常", clean, silence: 1, sentences: 3)
run("小声", clean.map { $0 * 0.05 + noise() * 0.0004 }, silence: 1, sentences: 3)
// 同一个识别器接着用，和手机上一样：上一次剩下的状态不能影响下一次（以前会在开头多冒出一句没说过的话）
for i in 1...3 { run("有噪声，第 \(i) 次", clean.map { $0 * 0.5 + noise() * 0.01 }, silence: 1, sentences: 3) }
run("有噪声，不停连着说两遍", (clean + clean).map { $0 * 0.5 + noise() * 0.02 }, silence: 1, sentences: 6, times: 2)
run("只有噪声，没人说话", (0..<16000 * 20).map { _ in noise() * 0.05 }, silence: 1, sentences: 0, times: 0)
run("停顿 0.6 秒", clean, silence: 0.6, sentences: nil)
exit(bad ? 1 : 0)
