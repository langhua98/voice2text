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
    @Published var sure = 0            // partial 里前面几个字比较确定，后面的还会变，显示淡一点
    @Published var error: String?
    @Published var level: Double = 0
    var onSentence: ((String) -> Void)?

    private var engine: AVAudioEngine?         // 每次开麦克风都换新的：旧的会记着以前的麦克风格式，声音进不来
    private var watch: Timer?                  // 看着麦克风，没声音进来就重开
    private var lastSound = Date()             // 上次收到声音的时间
    private var retries = 0                    // 连着重开了几次
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(TinyEngine.sampleRate),
                                          channels: 1, interleaved: false)!
    private let queue = DispatchQueue(label: "tinyasr", qos: .userInitiated)   // 识别都在这里，不占主线程
    private let tiny = TinyEngine()    // 只在 queue 里用
    private var listening = false      // 只在 queue 里读写：false 时收到的声音不识别

    init() {
        tiny.silence = 1.2
        tiny.settle = 0.9                  // 还在出字就不切：吵的时候一句话不会被切碎
        tiny.beam = 4                      // 用它最仔细的一档
        tiny.tidy = true                   // 说完以后凭空多出来的字删掉，句尾的逗号改成句号
        tiny.onDraft = { [weak self] t, n in self?.deliver { $0.partial = t; $0.sure = n } }
        tiny.onFinal = { [weak self] t in self?.deliver { $0.partial = ""; $0.onSentence?(t) } }
        queue.async { _ = self.loadModel() }   // 打开 App 就先加载好，第一次说话不用等

        let nc = NotificationCenter.default
        // 来电话、别的 App 抢了麦克风、切到后台：停下，已经说的字留着，按钮变回「开始说话」
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.stop()
        }
        // 连上或断开耳机时系统会把麦克风停掉：重开，接着听（不能在通知里直接换掉它，会卡死，所以晚一步）
        nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] n in
            let from = n.object as? AVAudioEngine
            DispatchQueue.main.async {
                guard let self, let e = self.engine, e === from, !e.isRunning else { return }
                self.reopen()
            }
        }
    }

    func toggle() { running ? stop() : start() }

    /// 对方刚打的字：你接话多半会提到里面的人名、词，识别时优先认成这些。
    /// 识别库只认三个字以上的词，最多 32 个，所以把句子切成三个字一组，留最新的
    func expect(_ texts: [String]) {
        var words: [String] = []
        for t in texts {
            for part in t.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where part.count >= 3 {
                let c = Array(part)
                for i in 0...(c.count - 3) { words.append(String(c[i..<i + 3])) }
            }
        }
        let s = words.suffix(32).joined(separator: " ")
        queue.async { self.tiny.context = s }
    }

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
        retries = 0
        if let why = openMic() { error = why; return }
        running = true
        error = nil
        partial = ""
        UIApplication.shared.isIdleTimerDisabled = true
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.running, Date().timeIntervalSince(self.lastSound) > 2 else { return }
            self.reopen()
        }
        RunLoop.main.add(t, forMode: .common)
        watch = t
        queue.async {
            if let why = self.loadModel() ?? self.tiny.begin() {
                DispatchQueue.main.async {
                    self.stop()
                    self.error = "识别没启动：" + why
                }
                return
            }
            self.listening = true
        }
    }

    /// 开麦克风。返回 nil 是成功，否则是原因。
    /// 顺序不能乱：先告诉系统要录音，再去拿麦克风，不然可能拿到一个没声音的
    private func openMic() -> String? {
        let s = AVAudioSession.sharedInstance()
        var why = "麦克风现在用不了，可能被别的 App 占着"
        do {
            try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
            try s.setActive(true, options: .notifyOthersOnDeactivation)
            let e = AVAudioEngine()
            engine = e
            let input = e.inputNode
            let inFormat = input.outputFormat(forBus: 0)
            if inFormat.sampleRate > 0, inFormat.channelCount > 0,
               let converter = AVAudioConverter(from: inFormat, to: outFormat) {
                input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buf, _ in
                    self?.convert(buf, with: converter)
                }
                e.prepare()
                try e.start()
                lastSound = Date()
                return nil
            }
        } catch {
            why = "麦克风打不开：\(error.localizedDescription)"
        }
        closeMic()
        try? s.setActive(false, options: .notifyOthersOnDeactivation)
        return why
    }

    private func closeMic() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    /// 正在听，可是没声音进来了：重开麦克风，正在说的这句不丢。连着三次都不行就停下，说清楚
    private func reopen() {
        guard running else { return }
        retries += 1
        closeMic()
        let why: String? = retries > 3 ? "麦克风没有声音进来，点一下重新开始" : openMic()
        if let why {
            stop()
            error = why
        }
    }

    /// 停止；正在说的这句收尾、交出去之后才返回（后面可能马上要念字）
    func stop() {
        guard running else { return }
        running = false
        level = 0
        watch?.invalidate()
        watch = nil
        closeMic()
        queue.sync {
            self.listening = false
            self.tiny.finish()
        }
        flush()
        partial = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// 只在 queue 里。返回 nil 是成功，否则是原因
    private func loadModel() -> String? {
        guard !tiny.isLoaded else { return nil }
        guard let m = Bundle.main.path(forResource: "zh", ofType: "tzf"),
              let v = Bundle.main.path(forResource: "silero_vad", ofType: "onnx") else {
            return "安装包里没有识别模型"
        }
        var cores: Int32 = 2               // 只用性能核：大小核混着用反而慢
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) != 0 { cores = 2 }
        return tiny.load(model: m, vad: v, threads: Int(min(4, cores))).map { "模型加载失败，" + $0 }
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
        DispatchQueue.main.async {
            guard self.running else { return }
            self.level = lv
            self.lastSound = Date()
            self.retries = 0
        }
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
            guard !s.isSpeaking else { return }   // 后面还排着别的要念：全念完才接着听，不然会把自己念的听进去
            self.speaking = false
            self.onDone?()
        }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.speaking = false }
    }
}

// MARK: - 界面
/// 颜色：白 = 你说的，黄 = 对方打的，浅蓝 = 正在说的
private enum Ink {
    static let back = LinearGradient(colors: [Color(red: 0.05, green: 0.08, blue: 0.15), .black], startPoint: .top, endPoint: .center)
    static let panel = Color.white.opacity(0.11)
    static let speech = Color.white
    static let typed = Color(red: 1, green: 0.83, blue: 0.36)
    static let live = Color(red: 0.45, green: 0.75, blue: 1)
    static let go = LinearGradient(colors: [Color(red: 0.27, green: 0.54, blue: 1), Color(red: 0.15, green: 0.38, blue: 0.90)], startPoint: .top, endPoint: .bottom)
    static let stop = LinearGradient(colors: [Color(red: 0.96, green: 0.35, blue: 0.33), Color(red: 0.82, green: 0.20, blue: 0.22)], startPoint: .top, endPoint: .bottom)
}

/// 跟着说话声跳的几根竖条
private struct LevelBars: View {
    var level: Double
    private let weight = [0.55, 0.85, 1, 0.75, 0.5]
    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<5, id: \.self) { i in
                Capsule().frame(width: 5, height: 8 + 28 * min(1, level * 1.4) * weight[i])
            }
        }
        .frame(width: 44, height: 38)
        .animation(.easeOut(duration: 0.12), value: level)
    }
}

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
    @Environment(\.verticalSizeClass) private var vSize

    private var wide: Bool { vSize == .compact }          // 手机横着拿：高度不够，下面两样排成一行，多留地方给字
    private var empty: Bool { msgs.isEmpty && listener.partial.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            conversation
                .overlay { if empty { welcome } }
                .rotationEffect(.degrees(flipped ? 180 : 0))
                .animation(.easeInOut(duration: 0.3), value: flipped)
                .mask(fade)
            if let e = listener.error { errorBar(e) }
            let bottom = wide ? AnyLayout(HStackLayout(alignment: .bottom, spacing: 10)) : AnyLayout(VStackLayout(spacing: 10))
            bottom {
                inputBar
                micButton.frame(maxWidth: wide ? 250 : .infinity)
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 8)
        }
        .background(Ink.back.ignoresSafeArea())
        .onAppear {
            msgs = (try? JSONDecoder().decode([Msg].self, from: Data(stored.utf8))) ?? []
            listener.onSentence = { t in add(Msg(text: t, typed: false)) }
            speaker.onDone = {
                if resumeAfterSpeak { resumeAfterSpeak = false; listener.start() }
            }
        }
        .onChange(of: msgs) { all in listener.expect(all.filter(\.typed).suffix(3).map(\.text)) }
        .confirmationDialog("清空所有对话？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { msgs = []; save() }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: 上面一排
    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                sizeButton("字小一点", 17, off: size <= 24) { size = max(24, size - 6) }
                Rectangle().fill(Color.white.opacity(0.18)).frame(width: 1, height: 22)
                sizeButton("字大一点", 27, off: size >= 110) { size = min(110, size + 6) }
            }
            .background(Capsule().fill(Ink.panel))
            Spacer()
            Button { flipped.toggle() } label: {
                Label(flipped ? "转回来" : "转给对方", systemImage: flipped ? "arrow.uturn.backward" : "arrow.up.arrow.down")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(flipped ? Color.black : Color.white)
                    .padding(.horizontal, 16)
                    .frame(height: 46)
                    .background(Capsule().fill(flipped ? Color.white : Ink.panel))
            }
            Menu {
                Toggle(isOn: $speakTyped) { Label("念出对方打的字", systemImage: "speaker.wave.2") }
                Button(role: .destructive) { confirmClear = true } label: { Label("清空对话", systemImage: "trash") }
                    .disabled(msgs.isEmpty)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(Ink.panel))
            }
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func sizeButton(_ label: String, _ font: CGFloat, off: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("字")
                .font(.system(size: font, weight: .bold))
                .foregroundStyle(.white.opacity(off ? 0.3 : 1))
                .frame(width: 56, height: 46)
                .contentShape(Rectangle())
        }
        .disabled(off)
        .accessibilityLabel(label)
    }

    // MARK: 大字
    /// 上下两头淡出，字滚到边上不会被硬切一刀
    private var fade: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 14)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 14)
        }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: size * 0.4) {
                    ForEach(Array(msgs.enumerated()), id: \.element.id) { i, m in
                        let last = i == msgs.count - 1 && listener.partial.isEmpty
                        row(m, last: last)
                    }
                    if !listener.partial.isEmpty {
                        (Text(String(listener.partial.prefix(listener.sure))).foregroundColor(Ink.live)
                            + Text(String(listener.partial.dropFirst(listener.sure))).foregroundColor(Ink.live.opacity(0.6)))
                            .font(.system(size: size, weight: .bold))
                            .lineSpacing(size * 0.1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                            .textSelection(.enabled)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
            }
            .onChange(of: msgs.count) { _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: listener.partial) { _ in proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: size) { _ in proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: typing) { _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    /// 还没有对话时：告诉两个人怎么用
    private var welcome: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text(listener.running ? "正在听，请说话" : "说话，变成大字")
                .font(.system(size: 36, weight: .heavy))
                .foregroundStyle(listener.running ? Ink.live : .white)
            if !wide {
                hint("mic.fill", Ink.live, "点下面的蓝按钮说话，字会显示在这里")
                hint("keyboard", Ink.typed, "对方在输入框打字回你，手机会念出来")
                hint("arrow.up.arrow.down", .white, "点「转给对方」，字倒过来给对面的人看")
            }
        }
        .padding(.horizontal, 26)
        .frame(maxWidth: 520, alignment: .leading)
        .allowsHitTesting(false)
    }

    private func hint(_ icon: String, _ color: Color, _ text: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 46, height: 46)
                .background(Circle().fill(color.opacity(0.15)))
            Text(text)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 最新一句最大最亮；旧的小一点、暗一点。对方打的字放在黄底的框里，一眼分得清是谁的话
    private func row(_ m: Msg, last: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if m.typed {
                Label("对方打字", systemImage: "keyboard")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Ink.typed.opacity(last ? 0.9 : 0.6))
            }
            Text(m.text)
                .font(.system(size: last ? size : size * 0.72, weight: last ? .bold : .semibold))
                .lineSpacing((last ? size : size * 0.72) * 0.1)
                .foregroundStyle((m.typed ? Ink.typed : Ink.speech).opacity(last ? 1 : 0.6))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(.horizontal, m.typed ? 16 : 4)
        .padding(.vertical, m.typed ? 14 : 0)
        .background {
            if m.typed { RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Ink.typed.opacity(last ? 0.15 : 0.08)) }
        }
        .contextMenu {
            Button { UIPasteboard.general.string = m.text } label: { Label("复制", systemImage: "doc.on.doc") }
            Button { speak(m.text) } label: { Label("念出来", systemImage: "speaker.wave.2") }
            Button(role: .destructive) { msgs.removeAll { $0.id == m.id }; save() } label: { Label("删掉", systemImage: "trash") }
        }
    }

    // MARK: 下面
    private func errorBar(_ e: String) -> some View {
        Label(e, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(.orange)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.orange.opacity(0.15)))
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("", text: $input, prompt: Text("对方在这里打字…").foregroundColor(.white.opacity(0.45)), axis: .vertical)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(.white)
                .tint(Ink.typed)
                .lineLimit(1...4)
                .focused($typing)
                .submitLabel(.send)
                .onSubmit(sendTyped)
                .onChange(of: input) { t in if t.hasSuffix("\n") { sendTyped() } }     // 多行输入框里按「发送」只会换行，所以自己发
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .frame(minHeight: 56)
                .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(Ink.panel))
                .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(Ink.typed.opacity(typing ? 0.7 : 0), lineWidth: 2))
            if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: sendTyped) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(Ink.typed))
                }
                .accessibilityLabel("显示出来")
            } else if typing {
                Button { typing = false } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(Ink.panel))
                }
                .accessibilityLabel("收起键盘")
            }
        }
    }

    private var micButton: some View {
        let small = typing || wide
        return Button {
            typing = false
            listener.error = nil
            listener.toggle()
        } label: {
            HStack(spacing: 12) {
                if listener.running {
                    LevelBars(level: listener.level)
                } else {
                    Image(systemName: speaker.speaking ? "speaker.wave.2.fill" : "mic.fill")
                        .font(.system(size: small ? 24 : 30, weight: .bold))
                        .frame(width: 44)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(listener.running ? "正在听" : speaker.speaking ? "正在念" : "点一下说话")
                        .font(.system(size: small ? 21 : 26, weight: .bold))
                    if listener.running && !small {
                        Text("点一下停").font(.system(size: 15, weight: .medium)).opacity(0.85)
                    }
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: small ? 56 : 84)
            .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(listener.running ? Ink.stop : Ink.go))
        }
        .animation(.easeInOut(duration: 0.2), value: listener.running)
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
