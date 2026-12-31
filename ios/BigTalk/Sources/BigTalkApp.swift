import AVFoundation
import SwiftUI

// 大字说话：和听障朋友面对面交流
// - 点麦克风说话，说的话用超大字显示（一直听，停顿一下就分一句）
// - 对方在输入框打字回你，可以让手机念出来
// - 「转给对方」把字倒过来，手机平放在桌上，坐对面的人正着看

@main
struct BigTalkApp: App {
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(.dark) }
    }
}

struct Msg: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    var typed: Bool          // true = 对方打的字；false = 说的话
    var t = Date()
}

// MARK: - 听：麦克风的声音转成 16kHz，交给 TinyASR 在手机上识别，不联网。停顿 1.2 秒算一句
// 断句和出字在 TinyEngine.swift 里，和「语音输入」App 共用同一份
final class Listener: ObservableObject {
    @Published var running = false
    @Published var partial = ""
    @Published var error: String?
    @Published var level: Double = 0
    var onSentence: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(TinyEngine.sampleRate),
                                          channels: 1, interleaved: false)!
    private let queue = DispatchQueue(label: "tinyasr", qos: .userInitiated)   // 识别都在这里，不占主线程
    private let tiny = TinyEngine()    // 只在 queue 里用
    private var listening = false      // 只在 queue 里读写：false 时收到的声音不识别

    init() {
        tiny.silence = 1.2
        tiny.onPartial = { [weak self] t in self?.deliver { $0.partial = t } }
        tiny.onFinal = { [weak self] t in self?.deliver { $0.partial = ""; $0.onSentence?(t) } }
        queue.async { self.loadModel() }   // 打开 App 就先加载好，第一次说话不用等
    }

    func toggle() { running ? stop() : start() }

    func start() {
        guard !running else { return }
        AVAudioSession.sharedInstance().requestRecordPermission { ok in
            DispatchQueue.main.async {
                guard ok else { self.error = "请到 设置 → 大字说话，打开「麦克风」"; return }
                guard !self.running else { return }
                self.begin()
            }
        }
    }

    private func begin() {
        let s = AVAudioSession.sharedInstance()
        let input = engine.inputNode
        do {
            try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
            try s.setActive(true, options: .notifyOthersOnDeactivation)
            let inFormat = input.outputFormat(forBus: 0)
            guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
                  let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
                error = "麦克风现在用不了，可能被别的 App 占着"
                return
            }
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buf, _ in
                self?.convert(buf, with: converter)
            }
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.error = "麦克风打不开：\(error.localizedDescription)"
            return
        }
        running = true
        error = nil
        partial = ""
        UIApplication.shared.isIdleTimerDisabled = true
        queue.async {
            self.loadModel()
            if let why = self.tiny.begin() {
                DispatchQueue.main.async {
                    self.stop()
                    self.error = "识别没启动：" + why
                }
                return
            }
            self.listening = true
        }
    }

    /// 停止；正在说的这句收尾、交出去之后才返回（后面可能马上要念字）
    func stop() {
        guard running else { return }
        running = false
        level = 0
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        queue.sync {
            self.listening = false
            self.tiny.finish()
        }
        flush()
        partial = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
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

    // 结果按顺序交给主线程
    private let outLock = NSLock()
    private var out: [(Listener) -> Void] = []

    /// 在 queue 里调用
    private func deliver(_ f: @escaping (Listener) -> Void) {
        outLock.lock(); out.append(f); outLock.unlock()
        DispatchQueue.main.async { self.flush() }
    }

    private func flush() {
        outLock.lock(); let got = out; out = []; outLock.unlock()
        for f in got { f(self) }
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
        let lv = min(1, Double((acc / Float(x.count)).squareRoot()) * 12)
        DispatchQueue.main.async { if self.running { self.level = lv } }
        queue.async {
            guard self.listening else { return }
            self.tiny.feed(x)
        }
    }
}

// MARK: - 念：把对方打的字念出来（念的时候先不听，免得把自己念的又识别进去）
final class Speaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var speaking = false
    private let synth = AVSpeechSynthesizer()
    var onDone: (() -> Void)?

    override init() {
        super.init()
        synth.delegate = self
    }

    func say(_ text: String) {
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
        try? AVAudioSession.sharedInstance().setActive(true)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        u.rate = 0.48
        speaking = true
        synth.speak(u)
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        DispatchQueue.main.async {
            self.speaking = false
            self.onDone?()
        }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.speaking = false }
    }
}

// MARK: - 界面
struct ContentView: View {
    @StateObject private var listener = Listener()
    @StateObject private var speaker = Speaker()
    @AppStorage("fontSize") private var size: Double = 40
    @AppStorage("speakTyped") private var speakTyped = true
    @AppStorage("msgs") private var stored = ""
    @State private var msgs: [Msg] = []
    @State private var input = ""
    @State private var flipped = false
    @State private var confirmClear = false
    @State private var resumeAfterSpeak = false
    @FocusState private var typing: Bool

    private let speechColor = Color.white
    private let typedColor = Color(red: 1, green: 0.84, blue: 0.3)
    private let liveColor = Color(red: 0.45, green: 0.75, blue: 1)

    var body: some View {
        VStack(spacing: 0) {
            topBar
            conversation
                .rotationEffect(.degrees(flipped ? 180 : 0))
                .animation(.easeInOut(duration: 0.3), value: flipped)
            if let e = listener.error {
                Text(e).font(.system(size: 17, weight: .medium)).foregroundStyle(.orange)
                    .padding(.horizontal, 16).padding(.vertical, 6)
            }
            inputBar
            micButton
        }
        .background(Color.black.ignoresSafeArea())
        .onAppear {
            msgs = (try? JSONDecoder().decode([Msg].self, from: Data(stored.utf8))) ?? []
            listener.onSentence = { t in add(Msg(text: t, typed: false)) }
            speaker.onDone = {
                if resumeAfterSpeak { resumeAfterSpeak = false; listener.start() }
            }
        }
        .confirmationDialog("清空所有对话？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { msgs = []; save() }
            Button("取消", role: .cancel) {}
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            barButton("textformat.size.smaller", "字小一点") { size = max(24, size - 6) }
            barButton("textformat.size.larger", "字大一点") { size = min(110, size + 6) }
            Spacer()
            barButton(flipped ? "arrow.uturn.backward" : "arrow.up.arrow.down", flipped ? "转回来" : "转给对方") { flipped.toggle() }
            barButton(speakTyped ? "speaker.wave.2.fill" : "speaker.slash.fill", speakTyped ? "念出打的字" : "不念") { speakTyped.toggle() }
            barButton("trash", "清空") { confirmClear = true }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func barButton(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .background(Circle().fill(Color.white.opacity(0.12)))
        }
        .accessibilityLabel(label)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: size * 0.45) {
                    if msgs.isEmpty && listener.partial.isEmpty {
                        Text("点下面的麦克风说话，\n说的话会用大字显示在这里。\n\n对方可以在输入框打字回你。")
                            .font(.system(size: 26, weight: .medium))
                            .foregroundStyle(.white.opacity(0.45))
                            .padding(.top, 40)
                    }
                    ForEach(Array(msgs.enumerated()), id: \.element.id) { i, m in
                        let last = i == msgs.count - 1 && listener.partial.isEmpty
                        row(m, last: last)
                    }
                    if !listener.partial.isEmpty {
                        Text(listener.partial)
                            .font(.system(size: size, weight: .bold))
                            .foregroundStyle(liveColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
            .onChange(of: msgs.count) { _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: listener.partial) { _ in proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: size) { _ in proxy.scrollTo("end", anchor: .bottom) }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    /// 最新一句最大最亮；旧的小一点、暗一点
    private func row(_ m: Msg, last: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if m.typed {
                Label("对方打字", systemImage: "keyboard")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(typedColor.opacity(0.8))
            }
            Text(m.text)
                .font(.system(size: last ? size : size * 0.72, weight: last ? .bold : .semibold))
                .foregroundStyle((m.typed ? typedColor : speechColor).opacity(last ? 1 : 0.6))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .contextMenu {
            Button { UIPasteboard.general.string = m.text } label: { Label("复制", systemImage: "doc.on.doc") }
            Button { speak(m.text) } label: { Label("念出来", systemImage: "speaker.wave.2") }
            Button(role: .destructive) { msgs.removeAll { $0.id == m.id }; save() } label: { Label("删掉", systemImage: "trash") }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            TextField("对方在这里打字…", text: $input, axis: .vertical)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1...4)
                .focused($typing)
                .submitLabel(.send)
                .onSubmit(sendTyped)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.1)))
            if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: sendTyped) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(typedColor))
                }
                .accessibilityLabel("显示出来")
            } else if typing {
                Button { typing = false } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                }
                .accessibilityLabel("收起键盘")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    private var micButton: some View {
        Button {
            typing = false
            listener.error = nil
            listener.toggle()
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    if listener.running {
                        Circle().fill(Color.white.opacity(0.25))
                            .frame(width: 44 + 26 * listener.level, height: 44 + 26 * listener.level)
                            .animation(.easeOut(duration: 0.1), value: listener.level)
                    }
                    Image(systemName: listener.running ? "stop.fill" : "mic.fill")
                        .font(.system(size: 30, weight: .bold))
                }
                .frame(width: 70, height: 56)
                Text(listener.running ? "正在听… 点一下停" : speaker.speaking ? "正在念…" : "点一下开始说话")
                    .font(.system(size: 26, weight: .bold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: typing ? 64 : 96)
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(listener.running ? Color(red: 0.9, green: 0.22, blue: 0.2) : Color(red: 0.2, green: 0.45, blue: 0.95))
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityLabel(listener.running ? "停止说话" : "开始说话")
    }

    private func sendTyped() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        input = ""
        add(Msg(text: t, typed: true))
        if speakTyped { speak(t) }
    }

    private func speak(_ t: String) {
        if listener.running {
            resumeAfterSpeak = true
            listener.stop()
        }
        speaker.say(t)
    }

    private func add(_ m: Msg) {
        msgs.append(m)
        if msgs.count > 300 { msgs.removeFirst(msgs.count - 300) }
        save()
    }

    private func save() {
        stored = String(decoding: (try? JSONEncoder().encode(msgs)) ?? Data("[]".utf8), as: UTF8.self)
    }
}
