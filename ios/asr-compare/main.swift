import Foundation
// 临时对比：第一遍的字 和 整句再认一遍的字，各错几个。参数：模型 人声检测 录音目录 环境 第几半
let a = CommandLine.arguments, dir = a[3], cond = a[4], half = Int(a[5])!, rule = Int(a[6])!
let refs = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/ref.json")))
func wav(_ i: Int) -> [Float] {
    let d = try! Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(i).wav"))
    let at = d.range(of: Data("data".utf8))!.upperBound + 4
    return stride(from: at, to: d.count - 1, by: 2).map { Float(Int16(bitPattern: UInt16(d[$0]) | UInt16(d[$0 + 1]) << 8)) / 32768 }
}
func plain(_ s: String) -> [Character] { Array(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
func distance(_ a: [Character], _ b: [Character]) -> Int {
    if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
    var p = Array(0...b.count)
    for i in 0..<a.count { var q = [i + 1]; for j in 0..<b.count { q.append(min(p[j + 1] + 1, q[j] + 1, p[j] + (a[i] == b[j] ? 0 : 1))) }; p = q }
    return p[b.count]
}
/// 说话声比环境声响多少倍（每 0.1 秒一格：第 9 成 / 第 1 成）
func contrast(_ x: [Float]) -> Float {
    var l: [Float] = []
    for k in stride(from: 0, to: x.count - 1599, by: 1600) { var s: Float = 0; for v in x[k..<k + 1600] { s += v * v }; l.append((s / 1600).squareRoot()) }
    guard l.count >= 5 else { return 999 }
    l.sort(); return l[l.count * 9 / 10] / max(l[l.count / 10], 1e-6)
}
var seed: UInt64 = UInt64(7 + half)
func noise() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(seed >> 40) / Float(1 << 24) * 2 - 1 }
let tiny = TinyEngine(); tiny.silence = 1.2; tiny.beam = 4; tiny.settle = rule == 4 ? 0.9 : 0
if let why = tiny.load(model: a[1], vad: a[2], threads: 1) { print(why); exit(1) }
// 连着放 40 段，中间隔 2.5 秒（环境声一直在），和真的对话一样
var x = [Float](repeating: 0, count: 16000), ends: [Double] = [], starts: [Double] = [], ref: [Character] = []
for i in refs.indices where i % 4 == half {
    // 真正开口和说完的时刻：干净录音里第一格、最后一格够响的地方
    let w = wav(i), base = Double(x.count) / 16000
    let l = stride(from: 0, to: w.count - 1599, by: 1600).map { k -> Float in var s: Float = 0; for v in w[k..<k + 1600] { s += v * v }; return (s / 1600).squareRoot() }
    let top = l.sorted()[l.count * 9 / 10] * 0.1
    starts.append(base + Double(l.firstIndex { $0 > top } ?? 0) * 0.1); ends.append(base + Double((l.lastIndex { $0 > top } ?? l.count - 1) + 1) * 0.1)
    x += w
    x += [Float](repeating: 0, count: 40000); ref += plain(refs[i])
}
switch cond {
case "mid": x = x.map { $0 * 0.3 + noise() * 0.003 }
case "far": x = x.map { $0 * 0.15 + noise() * 0.004 }
case "babble":
    var y: [Float] = [], z: [Float] = []; var k = 1
    while y.count < x.count { y += wav((half + 4 * k + 1) % refs.count); z += wav((half + 4 * k + 2) % refs.count); k += 1 }
    while z.count < x.count { z += z }
    x = x.indices.map { x[$0] * 0.5 + (y[$0] + z[$0]) * 0.06 + noise() * 0.0005 }
default: break
}
var got: [(Double, String)] = [], now = 0.0
tiny.onFinal = { got.append((now, $0)) }
if let why = tiny.begin() { print(why); exit(1) }
let t0 = Date()
for k in stride(from: 0, to: x.count, by: 1365) { now = Double(min(k + 1365, x.count)) / 16000; tiny.feed(Array(x[k..<min(k + 1365, x.count)])) }
tiny.finish()
// 说完到定稿隔了几秒；下一段开始前都没定稿的算“连在一起”
var waits: [Double] = [], merged = 0, inside = 0
for (n, e) in ends.enumerated() {
    let next = n + 1 < starts.count ? starts[n + 1] : 1e9
    if let g = got.first(where: { $0.0 >= e - 0.3 && $0.0 < next }) { waits.append(g.0 - e) } else { merged += 1 }
    inside += got.filter { $0.0 >= starts[n] && $0.0 < e - 0.3 }.count
}
waits.sort()
print("数据\t\(cond)\t\(half)\t\(rule)\t\(ref.count)\t\(distance(ref, plain(got.map(\.1).joined())))\t\(got.count)\t\(inside)\t\(merged)\t\(waits.isEmpty ? -1 : waits[waits.count / 2])\t\(waits.isEmpty ? -1 : waits[waits.count * 9 / 10])\t\(Int(Date().timeIntervalSince(t0)))\t\(got.prefix(8).map(\.1).joined(separator: " | "))")
