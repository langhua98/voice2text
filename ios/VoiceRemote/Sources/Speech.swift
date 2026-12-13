import AVFoundation
import Speech
import UIKit

/// 用苹果自带的语音识别，一边说一边出字。
/// 停顿一下（默认 1 秒）就算一句话说完，接着听下一句。
final class Speech: ObservableObject {
    @Published var running = false
    @Published var current = ""        // 正在说的这句
    @Published var error: String?

    var onPartial: (String) -> Void = { _ in }
    var onFinal: (String) -> Void = { _ in }
    var silence: TimeInterval = 1.0
    var preferOnDevice = true          // 手机上离线识别：快、没有次数限制
    let meter = LevelMeter()           // 音量：说话板的声波和灵动岛跟着跳
    private var lastMeter = Date.distantPast

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var task: SFSpeechRecognitionTask?
    private var gen = 0                // 每句一个编号，旧任务迟到的回调直接丢掉
    private var silenceWork: DispatchWorkItem?
    private var segmentStart = Date()

    // 录音线程和主线程都会碰 request，加个锁
    private let lock = NSLock()
    private var _request: SFSpeechAudioBufferRecognitionRequest?
    private var request: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.lock(); defer { lock.unlock() }; return _request }
        set { lock.lock(); _request = newValue; lock.unlock() }
    }

    var onDeviceSupported: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    init() {
        // 来电话、闹钟、别的 App 抢了麦克风：先停下，已经说的字照样发出去
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.stop()
        }
    }

    func toggle() { running ? stop() : start() }

    func start() {
        guard !running else { return }
        SFSpeechRecognizer.requestAuthorization { st in
            DispatchQueue.main.async {
                guard st == .authorized else { self.error = "请到 设置 里允许「语音识别」"; return }
                AVAudioSession.sharedInstance().requestRecordPermission { ok in
                    DispatchQueue.main.async {
                        guard ok else { self.error = "请到 设置 里允许使用「麦克风」"; return }
                        self.begin()
                    }
                }
            }
        }
    }

    private func begin() {
        guard let recognizer, recognizer.isAvailable else {
            error = "语音识别现在用不了，检查一下网络"
            return
        }
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.record, mode: .measurement, options: .duckOthers)
            try s.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                error = "麦克风现在用不了，可能被别的 App 占着"
                return
            }
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
                self?.request?.append(buf)
                self?.measure(buf)
            }
            engine.prepare()
            try engine.start()
        } catch {
            self.error = "麦克风打不开：\(error.localizedDescription)"
            return
        }
        error = nil
        running = true
        UIApplication.shared.isIdleTimerDisabled = true   // 说话时不锁屏
        newSegment()
    }

    /// 录音线程里算音量，一秒最多 10 次，和电脑识别时的算法一样
    private func measure(_ buf: AVAudioPCMBuffer) {
        let now = Date()
        guard now.timeIntervalSince(lastMeter) > 0.1, let ch = buf.floatChannelData, buf.frameLength > 0 else { return }
        lastMeter = now
        let n = Int(buf.frameLength)
        var acc: Float = 0
        for i in 0..<n { let x = ch[0][i]; acc += x * x }
        let lv = min(1, Double((acc / Float(n)).squareRoot()) * 8)
        DispatchQueue.main.async { self.meter.level = lv }
    }

    func stop() {
        guard running else { return }
        meter.level = 0
        running = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        UIApplication.shared.isIdleTimerDisabled = false
        commit(current)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 按了停止：马上停，正在说的这句不再发出去（返回已经显示出来的半句）
    @discardableResult
    func halt() -> String {
        guard running else { return "" }
        meter.level = 0
        running = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        UIApplication.shared.isIdleTimerDisabled = false
        silenceWork?.cancel()
        gen += 1                     // 旧任务迟到的结果直接丢掉
        task?.cancel()
        task = nil
        request = nil
        let t = current
        current = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return t
    }

    /// 不要正在说的这句了，重新开始听
    func dropSentence() {
        silenceWork?.cancel()
        current = ""
        if running { newSegment() }
    }

    private func newSegment() {
        gen += 1
        let g = gen
        task?.cancel()
        guard let recognizer else { return }
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.shouldReportPartialResults = true
        if #available(iOS 16, *) { r.addsPunctuation = true }
        if preferOnDevice && recognizer.supportsOnDeviceRecognition { r.requiresOnDeviceRecognition = true }
        request = r
        current = ""
        segmentStart = Date()
        task = recognizer.recognitionTask(with: r) { [weak self] result, err in
            DispatchQueue.main.async {
                guard let self, g == self.gen else { return }
                if let result {
                    let t = result.bestTranscription.formattedString
                    if result.isFinal { self.commit(t); return }
                    if t != self.current {
                        self.current = t
                        self.onPartial(t)
                    }
                    self.armSilence()
                } else if err != nil {
                    // 出错了（比如一直没说话、到了时长上限）：已有的字定下来，接着听
                    self.commit(self.current)
                }
            }
        }
    }

    private func armSilence() {
        silenceWork?.cancel()
        if Date().timeIntervalSince(segmentStart) > 50 {   // 苹果单次识别有约 1 分钟上限
            commit(current)
            return
        }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.commit(self.current)
        }
        silenceWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + silence, execute: w)
    }

    private func commit(_ text: String) {
        silenceWork?.cancel()
        let t = text.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { onFinal(t) }
        current = ""
        if running {
            newSegment()
        } else {
            gen += 1
            task?.cancel()
            task = nil
            request = nil
        }
    }
}
