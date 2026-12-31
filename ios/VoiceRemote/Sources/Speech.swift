import AVFoundation
import UIKit

/// 收音 + 识别：麦克风的声音转成 16kHz，交给 TinyASR 在手机上识别，一边说一边出字。
/// 停顿一下（默认 1 秒）就算一句话说完，接着听下一句。不联网。
/// 声音全部交给它，不按音量丢（以前收音时太小声的会被丢掉，认出来的字就乱了）。
final class Speech: ObservableObject {
    @Published var running = false
    @Published var current = ""        // 正在说的这句
    @Published var error: String?
    let meter = LevelMeter()           // 音量：说话板的声波和灵动岛跟着跳

    var onPartial: (String) -> Void = { _ in }
    var onFinal: (String) -> Void = { _ in }
    var silence: TimeInterval = 1.0 { didSet { let v = silence; queue.async { self.tiny.silence = v } } }

    /// 耳机模式：麦克风一直开着待命（App 在后台也能开始说话），不说话时不识别
    private(set) var standingBy = false

    private let engine = AVAudioEngine()
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(TinyEngine.sampleRate),
                                          channels: 1, interleaved: false)!
    private let queue = DispatchQueue(label: "tinyasr", qos: .userInitiated)   // 识别都在这里，不占主线程
    private let tiny = TinyEngine()    // 只在 queue 里用
    private var listening = false      // 只在 queue 里读写：false 时收到的声音不识别
    private var epoch = 0              // 主线程：丢掉一句、马上停时加一，之前的结果迟到了就不要
    private var liveEpoch = 0          // 只在 queue 里读写：现在识别的是哪一轮的

    init() {
        // 来电话、闹钟、别的 App 抢了麦克风：先停下，已经说的字照样发出去
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.stop()
        }
        tiny.onPartial = { [weak self] t in self?.deliver { $0.current = t; $0.onPartial(t) } }
        tiny.onFinal = { [weak self] t in self?.deliver { $0.current = ""; $0.onFinal(t) } }
        queue.async { self.loadModel() }   // 打开 App 就先加载好，第一次说话不用等
    }

    // MARK: 开始 / 停止
    func start() {
        guard !running else { return }
        if engine.isRunning {              // 耳机模式待命中：直接开始识别
            began()
            return
        }
        AVAudioSession.sharedInstance().requestRecordPermission { ok in
            DispatchQueue.main.async {
                guard ok else { self.error = "请到 设置 里允许使用「麦克风」"; return }
                guard !self.running, self.openMic() else { return }
                self.began()
            }
        }
    }

    private func began() {
        error = nil
        current = ""
        running = true
        UIApplication.shared.isIdleTimerDisabled = true   // 说话时不锁屏
        restart()
    }

    /// 停止，正在说的这句收尾发出去。
    /// wait = true：等它收尾完再返回（后面马上要往电脑上打别的字、按键，顺序不能乱）
    func stop(wait: Bool = true) {
        guard running else { return }
        closeMic()
        let work = {
            self.listening = false
            self.tiny.finish()
        }
        if wait {
            queue.sync(execute: work)
            flush()
        } else {
            queue.async(execute: work)
        }
    }

    /// 按了停止：马上停，正在说的这句不再发出去（返回已经显示出来的半句）
    @discardableResult
    func halt() -> String {
        guard running else { return "" }
        closeMic()
        epoch += 1
        queue.async {
            self.listening = false
            self.tiny.cancel()
        }
        let t = current
        current = ""
        return t
    }

    /// 不要正在说的这句了，重新开始听
    func dropSentence() {
        epoch += 1
        current = ""
        if running { restart() }
    }

    private func restart() {
        let e = epoch
        queue.async {
            self.liveEpoch = e
            self.loadModel()
            if let why = self.tiny.begin() {
                self.listening = false
                DispatchQueue.main.async {
                    _ = self.halt()
                    self.error = "识别没启动：" + why
                }
                return
            }
            self.listening = true
        }
    }

    /// 只在 queue 里
    private func loadModel() {
        guard !tiny.isLoaded else { return }
        guard let m = Bundle.main.path(forResource: "zh", ofType: "tzf"),
              let v = Bundle.main.path(forResource: "silero_vad", ofType: "onnx") else {
            NSLog("TinyASR：安装包里没有模型")
            return
        }
        var cores: Int32 = 2               // 只用性能核：大小核混着用反而慢
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) != 0 { cores = 2 }
        if let why = tiny.load(model: m, vad: v, threads: Int(min(4, cores))) { NSLog("TinyASR：%@", why) }
    }

    // MARK: 结果交给主线程（按顺序）
    private let outLock = NSLock()
    private var out: [(Int, (Speech) -> Void)] = []

    /// 在 queue 里调用
    private func deliver(_ f: @escaping (Speech) -> Void) {
        outLock.lock(); out.append((liveEpoch, f)); outLock.unlock()
        DispatchQueue.main.async { self.flush() }
    }

    /// 主线程：把攒着的结果按顺序交出去，过期的扔掉
    private func flush() {
        outLock.lock(); let got = out; out = []; outLock.unlock()
        for (e, f) in got where e == epoch { f(self) }
    }

    // MARK: 麦克风
    /// 耳机模式开/关：开着时麦克风常开待命
    func standby(_ on: Bool) {
        if on == standingBy { return }
        standingBy = on
        if on {
            AVAudioSession.sharedInstance().requestRecordPermission { ok in
                DispatchQueue.main.async {
                    guard ok, self.standingBy, !self.engine.isRunning else { return }
                    self.openMic()
                }
            }
        } else if !running {
            teardown()
        }
    }

    @discardableResult
    private func openMic() -> Bool {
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
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buf, _ in
                self?.convert(buf, with: converter)
            }
            engine.prepare()
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            self.error = "麦克风打不开：\(error.localizedDescription)"
            return false
        }
        return true
    }

    private func teardown() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 界面马上回到平时的样子；耳机模式时麦克风留着待命
    private func closeMic() {
        running = false
        meter.level = 0
        UIApplication.shared.isIdleTimerDisabled = false
        if !standingBy { teardown() }
    }

    /// 录音线程里：转成 16kHz，交给识别队列
    private func convert(_ buf: AVAudioPCMBuffer, with converter: AVAudioConverter) {
        let ratio = outFormat.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 64
        guard let pcm = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var given = false
        var err: NSError?
        let status = converter.convert(to: pcm, error: &err) { _, st in
            if given { st.pointee = .noDataNow; return nil }
            given = true
            st.pointee = .haveData
            return buf
        }
        guard status != .error, pcm.frameLength > 0, let ch = pcm.floatChannelData else { return }
        let x = Array(UnsafeBufferPointer(start: ch[0], count: Int(pcm.frameLength)))
        var acc: Float = 0
        for v in x { acc += v * v }
        let lv = min(1, Double((acc / Float(x.count)).squareRoot()) * 8)
        DispatchQueue.main.async { if self.running { self.meter.level = lv } }   // 一秒约 10 次
        queue.async {
            guard self.listening else { return }
            self.tiny.feed(x)
        }
    }
}

/// 音量（0~1）。只有声波条和灵动岛看它：一秒变 10 次，整个页面不跟着重画（省电、不卡）
final class LevelMeter: ObservableObject {
    @Published var level: Double = 0
}
