import AVFoundation
import UIKit

/// 电脑识别模式：手机只收音，转成 16kHz 单声道 16 位 PCM，每 100 毫秒交出一段
final class Recorder: ObservableObject {
    @Published var running = false
    @Published var error: String?
    @Published var level: Double = 0        // 音量 0~1，给话筒按钮的光圈用

    /// 开始收音前调用（发 AUDIO START），主线程
    var onStart: () -> Void = {}
    /// 一段 3200 字节的声音，主线程
    var onChunk: (Data) -> Void = { _ in }
    /// 停止后、最后一段声音交出去之后调用（发 AUDIO STOP），主线程
    var onStop: () -> Void = {}

    static let sampleRate = 16000.0
    private static let chunkBytes = 3200    // 100 毫秒

    private let engine = AVAudioEngine()
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Recorder.sampleRate,
                                          channels: 1, interleaved: true)!
    private let queue = DispatchQueue(label: "recorder.chunks")   // 攒数据、切段都在这里，不占主线程
    private var pending = Data()
    private var sending = false        // 只在 queue 里读写：false 时收到的声音直接丢掉
    /// 耳机模式：麦克风一直开着待命（App 在后台也能开始说话），不说话时不发声音
    private(set) var standingBy = false

    init() {
        // 来电话、闹钟、别的 App 抢了麦克风：停下
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.stop()
        }
    }

    func toggle() { running ? stop() : start() }

    /// 耳机模式开/关：开着时麦克风常开待命
    func standby(_ on: Bool) {
        if on == standingBy { return }
        standingBy = on
        if on {
            AVAudioSession.sharedInstance().requestRecordPermission { ok in
                DispatchQueue.main.async {
                    guard ok, self.standingBy, !self.engine.isRunning else { return }
                    self.startEngine(sendNow: false)
                }
            }
        } else if !running {
            teardown()
        }
    }

    func start() {
        guard !running else { return }
        if engine.isRunning {
            // 待命中：直接开始发
            queue.sync { pending = Data(); sending = true }
            onStart()
            error = nil
            running = true
            UIApplication.shared.isIdleTimerDisabled = true
            return
        }
        AVAudioSession.sharedInstance().requestRecordPermission { ok in
            DispatchQueue.main.async {
                guard ok else { self.error = "请到 设置 里允许使用「麦克风」"; return }
                self.begin()
            }
        }
    }

    private func begin() {
        guard !running else { return }
        if startEngine(sendNow: true) {
            error = nil
            running = true
            UIApplication.shared.isIdleTimerDisabled = true   // 说话时不锁屏
        }
    }

    /// 打开麦克风。sendNow = false 是耳机模式的待命
    @discardableResult
    private func startEngine(sendNow: Bool) -> Bool {
        do {
            let s = AVAudioSession.sharedInstance()
            if standingBy {
                // 耳机模式：能放能录，用蓝牙耳机的麦克风
                try s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
            } else {
                try s.setCategory(.record, mode: .default, options: .duckOthers)
            }
            try s.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let inFormat = input.outputFormat(forBus: 0)
            guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
                  let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
                error = "麦克风现在用不了，可能被别的 App 占着"
                return false
            }
            queue.sync { pending = Data(); sending = sendNow }
            if sendNow { onStart() }
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buf, _ in
                self?.convert(buf, with: converter)
            }
            engine.prepare()
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            self.error = "麦克风打不开：\(error.localizedDescription)"
            if sendNow { onStop() }
            return false
        }
        return true
    }

    private func teardown() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func stop() {
        guard running else { return }
        running = false
        level = 0
        if !standingBy { engine.stop(); engine.inputNode.removeTap(onBus: 0) }
        UIApplication.shared.isIdleTimerDisabled = false
        // 剩下不够 100 毫秒的也发出去，然后再告诉电脑停了（同一个队列，顺序不会乱）
        queue.async { [weak self] in
            guard let self else { return }
            self.sending = false
            let rest = self.pending
            self.pending = Data()
            DispatchQueue.main.async {
                if !rest.isEmpty { self.onChunk(rest) }
                self.onStop()
            }
        }
        if !standingBy {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// 这段声音有多响（0~1，说话一般在 0.2~0.8）
    private static func rms(_ d: Data) -> Double {
        let sum: Double = d.withUnsafeBytes { raw in
            var acc = 0.0
            for v in raw.bindMemory(to: Int16.self) { let x = Double(v) / 32768; acc += x * x }
            return acc
        }
        let n = Double(max(1, d.count / 2))
        return min(1, (sum / n).squareRoot() * 8)
    }

    /// 录音线程里：转成 16kHz Int16，交给队列去攒
    private func convert(_ buf: AVAudioPCMBuffer, with converter: AVAudioConverter) {
        let ratio = Recorder.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var given = false
        var err: NSError?
        let status = converter.convert(to: out, error: &err) { _, st in
            if given { st.pointee = .noDataNow; return nil }
            given = true
            st.pointee = .haveData
            return buf
        }
        guard status != .error, out.frameLength > 0, let ch = out.int16ChannelData else { return }
        let data = Data(bytes: ch[0], count: Int(out.frameLength) * MemoryLayout<Int16>.size)
        queue.async { [weak self] in
            guard let self, self.sending else { return }
            self.pending.append(data)
            while self.pending.count >= Recorder.chunkBytes {
                let chunk = self.pending.prefix(Recorder.chunkBytes)
                self.pending.removeFirst(Recorder.chunkBytes)
                let d = Data(chunk)
                let lv = Recorder.rms(d)
                DispatchQueue.main.async {
                    self.level = lv
                    self.onChunk(d)
                }
            }
        }
    }
}
