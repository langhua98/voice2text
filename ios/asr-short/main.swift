import Foundation
// 临时测试。参数：模型 人声检测 录音目录 模式(short|stop|draft) 环境
let a = CommandLine.arguments, dir = a[3], mode = a[4], cond = a[5]
let refs = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/ref.json")))
func wav(_ n: String) -> [Float] {
    let d = try! Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(n).wav")), at = d.range(of: Data("data".utf8))!.upperBound + 4
    return stride(from: at, to: d.count - 1, by: 2).map { Float(Int16(bitPattern: UInt16(d[$0]) | UInt16(d[$0 + 1]) << 8)) / 32768 }
}
func plain(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
var seed: UInt64 = 11
func noise() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(seed >> 40) / Float(1 << 24) * 2 - 1 }
let (gain, nz): (Float, Float) = ["quiet": (0.3, 0.0005), "mid": (0.3, 0.003), "far": (0.15, 0.004)][cond]!
/// 去掉结尾的安静，再加上 pad 秒
func cut(_ x: [Float], _ pad: Double) -> [Float] {
    let top = x.map { abs($0) }.max()! * 0.03, n = (x.lastIndex { abs($0) > top } ?? x.count - 1) + 1
    return Array(x[0..<n]) + [Float](repeating: 0, count: Int(pad * 16000))
}
func env(_ x: [Float]) -> [Float] { x.map { $0 * gain + noise() * nz } }
let tiny = TinyEngine(); tiny.silence = 1.2; tiny.settle = 0.9; tiny.beam = 4
if let why = tiny.load(model: a[1], vad: a[2], threads: 1) { print(why); exit(1) }
var got: [String] = [], now = 0.0, draftTime = 0.0, showTime = 0.0, last = (0, 0), flick = 0
tiny.onFinal = { got.append($0); last = (0, 0) }
tiny.onDraft = { t, n in last = (t.count, n) }
func listen(_ x: [Float]) -> [String] {
    got = []; last = (0, 0)
    if let why = tiny.begin() { print(why); exit(1) }
    for k in stride(from: 0, to: x.count, by: 1365) {
        tiny.feed(Array(x[k..<min(k + 1365, x.count)]))
        if last.0 > 0 { showTime += 1; if last.1 < last.0 { draftTime += 1 } }
    }
    tiny.finish(); return got
}
if mode == "short" {
    for v in ["h", "t"] { for pad in [0.1, 0.3, 0.5, 2.5] {
        var res: [Bool: (Int, Int, [String])] = [:]
        for on in [false, true] {
            tiny.tidy = on; seed = 11; var bad = 0, comma = 0, list: [String] = []
            for (i, r) in refs.enumerated() {
                let g = listen(env([Float](repeating: 0, count: 8000) + cut(wav("\(v)\(i)"), pad))).joined()
                if plain(g) != r { bad += 1; list.append("\(r)→\(g)") }
                if let c = g.last, "，、；：".contains(c) { comma += 1 }
            }
            res[on] = (bad, comma, list)
        }
        for on in [false, true] { let q = res[on]!; print("短话\t\(cond)\t\(v)\t说完等\(pad)秒\t\(on ? "新" : "旧")\t不对 \(q.0)/\(refs.count)\t逗号收尾 \(q.1)\t\(q.2.joined(separator: " "))") }
    } }
} else {
    // 真人录音：同一段新旧各听一遍，看新的有没有把真说的字删掉
    for pad in [0.0, 0.3, 2.0] {
        var cutN = 0, n = 0, list: [String] = []
        for i in stride(from: Int(a[6])!, to: 160, by: 8) {
            var o: [String] = []
            for on in [false, true] { tiny.tidy = on; seed = UInt64(100 + i); o.append(plain(listen(env(cut(wav("\(i)"), pad))).joined())) }
            n += 1
            if o[0] != o[1] { cutN += 1; list.append("原话尾\(plain(refs[i]).suffix(6)) 旧\(o[0].suffix(8)) 新\(o[1].suffix(8))") }
        }
        print("真人\t\(cond)\t说完等\(pad)秒\t新旧不一样 \(cutN)/\(n)\t\(list.joined(separator: " ； "))")
    }
}
print("淡色\t\(mode)\t\(cond)\t有字在屏上的时间里，带淡色字的占 \(Int(100 * draftTime / max(1, showTime)))%")
