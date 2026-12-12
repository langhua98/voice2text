import SwiftUI
import UIKit

@main
struct VoiceRemoteApp: App {
    @AppStorage("appearance") private var appearance = "dark"   // dark 深色 / light 浅色 / system 跟随系统

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(appearance == "light" ? .light : appearance == "system" ? nil : .dark)
        }
    }
}

/// 历史记录里的一句话
struct Line: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    var sid: Int? = nil        // 电脑识别时电脑给的编号，AI 纠错按它替换
    var fixed: Bool? = nil     // 被 AI 纠错过
    var t: Double? = Date().timeIntervalSince1970   // 什么时候说的（老记录没有）
    var orig: String? = nil    // 纠错前的样子（点开对比用）
    var count: Int? = nil      // 连着说了几遍一样的（显示 ×2）
}

/// 配色：颜色只用来表示状态，按钮都是石墨灰
enum Palette {
    /// 深色、浅色各一个颜色，跟着系统/设置切换
    static func dyn(_ dark: UIColor, _ light: UIColor) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .light ? light : dark })
    }
    static let bg = dyn(UIColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1), UIColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1))
    static let fg = dyn(.white, UIColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1))           // 正文、图标
    static let toast = dyn(UIColor(white: 0.18, alpha: 1), .white)
    static let keyTop = dyn(UIColor(red: 0.23, green: 0.23, blue: 0.25, alpha: 1), .white)       // 键帽上半
    static let keyBottom = dyn(UIColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1), UIColor(red: 0.93, green: 0.93, blue: 0.95, alpha: 1))
    static let blue = Color(red: 0.04, green: 0.52, blue: 1.0)     // 待识别
    static let red = Color(red: 1.0, green: 0.27, blue: 0.23)      // 识别中
    static let green = Color(red: 0.19, green: 0.82, blue: 0.35)   // 已发送
    static let yellow = dyn(UIColor(red: 1.0, green: 0.84, blue: 0.04, alpha: 1), UIColor(red: 0.8, green: 0.6, blue: 0, alpha: 1))   // 已纠正
    static let sec = dyn(UIColor(red: 0.92, green: 0.92, blue: 0.96, alpha: 0.6), UIColor(red: 0.2, green: 0.2, blue: 0.26, alpha: 0.62))
}

/// 说话板和输入框的三种状态：蓝 待识别 / 红 识别中 / 绿 已发送
enum TalkState { case ready, listening, sent }

struct ContentView: View {
    @StateObject private var link = Link()
    @StateObject private var speech = Speech()          // 手机识别（苹果语音识别，备用）
    @StateObject private var recorder = Recorder()      // 电脑识别：只收音发给电脑
    @AppStorage("engine") private var engine = "pc"     // pc = 电脑识别（默认）；phone = 手机识别
    @AppStorage("realtime") private var realtime = true
    @AppStorage("onDevice") private var onDevice = true
    @AppStorage("silence") private var silence = 1.0     // 停顿多少秒算一句话说完
    @AppStorage("clipSeen") private var clipSeen = -1    // 这次剪贴板内容已经处理过（发过 / 关掉 / 自己复制的）
    @AppStorage("autoStyle") private var autoStyle = true // 按电脑上的软件自动调整标点
    @AppStorage("bigPad") private var bigPad = false      // 大说话板：按键收起来，手势和语音命令代替
    @AppStorage("flipPause") private var flipPause = true // 一直听的时候扣下手机暂停，拿起来接着听
    @AppStorage("headset") private var headset = false    // 捏一下耳机开始/结束说话（实验）
    @State private var flip = FlipWatcher()
    @State private var headsetCtl = HeadsetControl()
    @State private var watch = WatchBridge()
    @State private var pausedByFlip = false
    @State private var island = Island()                // 灵动岛 / 锁屏上的"正在听…"
    @State private var listenPending = false            // 快捷指令要开始说话，但电脑还没连上：连上马上开始
    @State private var flipToken = 0
    @Environment(\.scenePhase) private var phase

    @State private var history: [Line] = ContentView.loadHistory()
    @State private var pcCurrent = ""                   // 电脑识别时正在说的这句（S P）
    @State private var serverError: String?             // 电脑发来的出错提示（S E）
    @State private var flashIDs: Set<UUID> = []         // 刚被 AI 纠错的句子，短暂高亮
    @State private var pcName = ""
    @State private var targetApp = ""                   // 字会打到哪儿：电脑上的软件
    @State private var targetTitle = ""                 // 窗口标题（聊天对象、网页、文件名）
    @State private var targetStyle = "normal"           // chat / code / normal
    @State private var targetAdmin = false              // 前台是管理员窗口，电脑现在是普通身份：打不进去
    @State private var pcAdmin = ""                     // 电脑身份：on 管理员 / off 普通（能直接切）/ setup 普通（要先在电脑上点一次"是"）
    @State private var adminSwitching = false
    @State private var screenImage: UIImage?            // 电脑屏幕截图（看屏幕）
    @State private var screenTime = Date()
    @State private var showScreen = false
    @State private var shotLoading = false
    @State private var pcVersion: Int?                  // 电脑端版本号；连上 3 秒没报 = 老电脑端（0）
    @State private var everConnected = false            // 这次打开后连上过：断线时留在说话页显示「连接中…」
    @State private var showSettings = false
    @State private var showScanner = false
    @State private var confirmDisconnect = false
    @State private var showPhrases = false
    @AppStorage("seenPadTip") private var seenPadTip = false   // 说话板用法演示看过了
    @AppStorage("appearance") private var appearance = "dark"
    @AppStorage("keysTop") private var keysTop = "undo,snip,backspace,enter"   // 上面一排四个键
    @AppStorage("keysSide") private var keysSide = "copy,paste"               // 说话板左边两个键
    @AppStorage("phrases") private var phrasesData = ""                        // 常用短语（JSON）
    @State private var toast: String?

    // 状态颜色
    @State private var lastSent = ""                    // 刚打到电脑上的这句（绿色时显示）
    @State private var showSent = false
    @State private var sentToken = 0
    @State private var awaiting = false                 // 松开后等电脑给出这句的最后结果

    // 说话板：按住说话、松开结束；轻点一直听，再点结束
    @State private var pressStart: Date?
    @State private var pressWasRunning = false

    // 历史：点一下选中并复制
    @State private var selectedID: UUID?
    @State private var openFixIDs: Set<UUID> = []       // 点开看纠正前样子的句子

    // 输入框打字：打的字实时同步到电脑
    @State private var typing = false
    @State private var draft = ""
    @State private var synced = ""                      // 已经打到电脑上的这段
    @State private var editingID: UUID?                 // 正在改的那句（只有最后一句能改）
    /// 最后一句后面电脑上没再按过键，改它时可以退格替换
    @State private var tailIntact = false

    // 手机剪贴板有新内容
    @State private var clipAvailable = false
    @State private var clipText = ""                    // 剪贴板里的字（预览用）
    @State private var clipReadCount = -1               // 这次的剪贴板已经读过了，别反复读（每读一次 iOS 可能问一次）
    @AppStorage("clipPreview") private var clipPreview = true

    // 截屏：点一次开始框选截图，再点一次退出截图（Esc）
    @State private var snipping = false
    @State private var snipToken = 0

    var body: some View {
        ZStack {
            Palette.bg.ignoresSafeArea()
            if showTalk { talkView } else { connectView }
        }
        .overlay(alignment: .top) {
            if let toast {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark").foregroundStyle(Palette.green)
                    Text(toast)
                }
                .font(.system(size: S(14), weight: .semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Capsule().fill(Palette.toast))
                .overlay(Capsule().strokeBorder(Palette.fg.opacity(0.1)))
                .shadow(color: .black.opacity(0.5), radius: 12, y: 8)
                .padding(.top, 58)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .sheet(isPresented: $showSettings) { settingsView }
        .fullScreenCover(isPresented: $showScreen) {
            if let img = screenImage {
                ScreenViewer(image: img, time: screenTime, loading: shotLoading) { requestScreen() }
            }
        }
        .sheet(isPresented: $showPhrases) {
            PhrasesSheet(phrases: phrasesBinding) { t in
                guard link.isConnected else { showToast("电脑还没连上"); return }
                stopMic()
                sendText(t)
            }
        }
        .confirmationDialog("断开后要重新扫码才能连上", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("断开", role: .destructive) {
                stopMic()
                everConnected = false
                link.disconnect()
            }
            Button("取消", role: .cancel) {}
        }
        .onAppear(perform: setup)
        .onOpenURL { url in
            switch url.host?.lowercased() {
            case "listen":            // 锁屏 / 主屏小组件"开始说话"
                requestListen()
            case "connect":           // 用系统相机扫码打开 App
                stopMic()
                showScanner = false
                link.connect(url: url)
            default:                  // 点灵动岛：只是回到 App
                break
            }
        }
        // 快捷指令、操作按钮、轻点背面、控制中心："开始说话"
        // App 在后台时指令会先到，那时苹果不让开麦克风：先不取，等回到前台（下面 phase == .active）再开始
        .onReceive(NotificationCenter.default.publisher(for: ListenRequest.note)) { _ in
            if phase == .active || headsetCtl.active, ListenRequest.take() { requestListen() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ListenRequest.stopNote)) { _ in
            if micRunning { stopMic(wait: true) }     // 灵动岛 / 锁屏上点了「结束」
        }
        .onReceive(recorder.meter.$level) { v in island.update(level: v) }
        .onChange(of: currentText) { t in island.update(text: t) }
        .onChange(of: targetApp + targetTitle) { _ in island.update(target: targetLabel) }
        .onChange(of: phase) { p in
            if p == .active {
                link.resume()
                checkClipboard()
                if ListenRequest.take() {
                    // 刚从后台回来，录音还开不起来：等一下再开
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { requestListen() }
                }
            }
            // 切到别的 App：正在听就接着听（后台音频权限），灵动岛上看得到、点「结束」停；没在听就不用管
            if p == .background && !headsetCtl.active && !micRunning { endFlipPause() }
        }
        .onChange(of: micRunning) { on in
            updateFlip()
            if on { island.start(pc: pcName, target: targetLabel) } else { island.end() }
        }
        .onChange(of: flipPause) { _ in updateFlip() }
        .onChange(of: headset) { _ in updateHeadset() }
        .onChange(of: link.state) { s in
            if case let .connected(name) = s {
                pcName = name
                everConnected = true
                link.setAutoStyle(autoStyle)
                pcVersion = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {   // 老电脑端不报版本
                    if link.isConnected && pcVersion == nil { pcVersion = 0 }
                }
                checkClipboard()
                updateHeadset()
                watch.flush()
                if listenPending {
                    listenPending = false
                    startMic()
                }
            } else {
                stopMic()
                pcCurrent = ""
                awaiting = false
                finishTyping()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in checkClipboard() }
        // 剪贴板可能被清空或过期（有的 App 复制的内容会自动失效）：提示显示着的时候隔 2 秒再看一眼，没字了就收起
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            if clipAvailable { checkClipboard() }
        }
        .onChange(of: onDevice) { v in speech.preferOnDevice = v }
        .onChange(of: silence) { v in speech.silence = v }
        .onChange(of: engine) { _ in stopMic(); pcCurrent = ""; serverError = nil; updateHeadset() }
        .onChange(of: autoStyle) { v in link.setAutoStyle(v) }
        .onChange(of: history) { h in ContentView.saveHistory(h) }
    }

    private var showTalk: Bool { link.isConnected || (everConnected && link.reconnecting) }

    private func setup() {
        speech.preferOnDevice = onDevice
        speech.silence = silence
        speech.onPartial = { t in
            if UserDefaults.standard.object(forKey: "realtime") as? Bool ?? true { link.partial(t) }
        }
        speech.onFinal = { t in
            link.final(t)
            appendLine(Line(text: t))
            tailIntact = true
            markSent(t)
        }
        // 电脑识别：声音发给电脑，电脑回识别结果
        recorder.onStart = { serverError = nil; link.audioStart() }
        recorder.onChunk = { pcm in link.audio(pcm) }
        recorder.onStop = { link.audioStop() }
        link.onMessage = { m in handleServer(m) }
        // 扣下手机暂停、拿起来接着听
        flip.onFaceDown = {
            guard micRunning, pressStart == nil else { return }   // 只管"轻点一直听"，按住说话的不管
            stopMic(wait: true)
            pausedByFlip = true
            UIApplication.shared.isIdleTimerDisabled = true      // 屏幕别锁，拿起来才能接着听
            flipToken += 1
            let tk = flipToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 600) { if flipToken == tk { endFlipPause() } }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        flip.onPickUp = {
            guard pausedByFlip else { return }
            pausedByFlip = false
            UIApplication.shared.isIdleTimerDisabled = false
            if link.isConnected { startMic() }
        }
        // 捏一下耳机：开始 / 结束说话
        headsetCtl.onToggle = {
            if micRunning { stopMic(wait: true) } else { startMic() }
        }
        // Apple Watch 上说的话：打到电脑上
        watch.onText = { t in
            guard link.isConnected else { return false }
            sendText(t)
            return true
        }
        watch.onKey = { k in
            guard link.isConnected else { return false }
            if k == "undo" { undo() } else { pressKey(k) }
            return true
        }
        watch.onWake = { link.resume() }
        watch.start()
        // 上次扫过码的，直接连，而且直接进说话页（顶部显示「连接中…」），电脑晚点开也会自己连上，不用再扫
        if link.hasSaved {
            everConnected = true
            if pcName.isEmpty { pcName = link.savedName }
        }
        link.autoConnect()
        if ListenRequest.take() { requestListen() }   // 被快捷指令打开的
        // 刚打开时剪贴板里原有的旧内容不算：只提示打开 App 之后新复制的
        clipSeen = UIPasteboard.general.changeCount
        clipAvailable = false
    }

    // MARK: 连接页（扫码）
    private var connectView: some View {
        VStack(spacing: 20) {
            Spacer()
            ScanIllustration()
                .padding(.bottom, 6)
            Text("在电脑的「语音转文字」窗口点右上角手机图标，会显示一个二维码")
                .font(.callout)
                .foregroundStyle(Palette.sec)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button { showScanner = true } label: {
                Label("扫码连接", systemImage: "qrcode.viewfinder")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .background(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(LinearGradient(colors: [Color(red: 0.18, green: 0.55, blue: 1), Color(red: 0.04, green: 0.42, blue: 1)],
                                                 startPoint: .top, endPoint: .bottom)))
            }
            .buttonStyle(PressScale())
            .padding(.horizontal, 32)

            Text("也可以直接用 iPhone 相机扫电脑上的二维码")
                .font(.footnote)
                .foregroundStyle(Palette.sec)

            if case .connecting = link.state {
                HStack { ProgressView(); Text("正在连接…") }
                    .foregroundStyle(Palette.sec)
            }
            if case let .failed(why) = link.state {
                Text(why)
                    .foregroundStyle(Palette.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            Spacer()
            Spacer()
        }
        .sheet(isPresented: $showScanner) {
            ScannerSheet { url in link.connect(url: url) }
        }
    }

    // MARK: 说话页
    private var talkView: some View {
        VStack(spacing: 0) {
            topBar
            historyList
            controls
        }
    }

    /// 顶部：设置 · 实时状态（像微信的「对方正在输入…」）· 断开
    private var topBar: some View {
        HStack {
            Button { finishTyping(); showSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: S(18), weight: .medium))
                    .foregroundStyle(Palette.fg)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(KeyCap(radius: 13))
            .accessibilityLabel("设置")

            Spacer()
            VStack(spacing: 2) {
                HStack(spacing: 7) {
                    if link.isConnected {
                        signalDot
                    } else {
                        ProgressView().tint(Palette.fg).scaleEffect(0.8)
                    }
                    Text(titleText)
                }
                .font(.system(size: S(17), weight: .semibold))
                .foregroundStyle(Palette.fg)
                .animation(.easeInOut(duration: 0.15), value: titleText)
                if link.isConnected && !targetApp.isEmpty {
                    targetLine
                }
                if link.isConnected && targetAdmin { adminChip }
                if link.isConnected && snipping { snipChip }
                if link.isConnected, let v = pcVersion, v != Link.appVersion { versionChip(v) } else if !link.isConnected, let why = offlineReason {
                    Text(why)
                        .font(.system(size: S(11.5), weight: .medium))
                        .foregroundStyle(Palette.red.opacity(0.9))
                }
            }
            .lineLimit(1)
            Spacer()

            // 原来的"断开"挪进设置里了（太红、离手指太近，容易误点）；这里放常用短语
            Button { finishTyping(); showPhrases = true } label: {
                Image(systemName: "text.bubble")
                    .font(.system(size: S(17), weight: .semibold))
                    .foregroundStyle(Palette.fg)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(KeyCap(radius: 13))
            .accessibilityLabel("常用短语")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .frame(height: 56)
    }

    /// 信号点：绿 = 很快，黄 = 有点慢，红 = 很慢（来回一趟的时间）
    private var signalDot: some View {
        let r = link.rtt ?? 0
        let c = r < 0.15 ? Palette.green : r < 0.5 ? Palette.yellow : Palette.red
        let word = r < 0.15 ? "连接很好" : r < 0.5 ? "连接有点慢" : "连接很慢"
        return Circle()
            .fill(c)
            .frame(width: 8, height: 8)
            .shadow(color: c.opacity(0.7), radius: 3)
            .accessibilityLabel(word)
    }

    /// 断开时说清楚为什么
    private var offlineReason: String? {
        if case let .failed(why) = link.state {
            if why == Link.unreachable { return "电脑没开，或者手机和电脑不在同一个 WiFi" }
            if why == Link.unreachableOut { return "在外面：打开手机上的 Tailscale 才能连电脑" }
            return why
        }
        return nil
    }

    /// 字会打到哪儿：电脑上当前的软件和窗口
    private var targetLine: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: S(9), weight: .bold))
            Text(targetTitle.isEmpty ? targetApp : targetApp + " · " + targetTitle)
                .truncationMode(.tail)
            if autoStyle && targetStyle != "normal" {
                Text(targetStyle == "chat" ? "聊天" : targetStyle == "doc" ? "文档" : "代码")
                    .font(.system(size: S(9.5), weight: .bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Palette.fg.opacity(0.14)))
            }
        }
        .font(.system(size: S(11.5), weight: .medium))
        .foregroundStyle(Palette.sec)
        .frame(maxWidth: 230)
        .id(targetApp + targetTitle)
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.2), value: targetApp + targetTitle)
        .accessibilityLabel("字会打到 \(targetApp) \(targetTitle)")
    }

    /// 前台是管理员窗口：一键让电脑切到管理员身份
    private var adminChip: some View {
        Button { switchAdmin(true) } label: {
            HStack(spacing: 4) {
                Image(systemName: adminSwitching ? "hourglass" : "lock.shield.fill")
                Text(adminSwitching ? "电脑正在切换…" : "管理员窗口打不进去 · 点这里切到管理员")
            }
            .font(.system(size: S(11.5), weight: .semibold))
            .foregroundStyle(Color.orange)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.orange.opacity(0.15)))
        }
        .buttonStyle(.plain)
        .disabled(adminSwitching)
        .accessibilityLabel("这个窗口是管理员权限，打不进去。点一下让电脑切到管理员身份")
    }

    /// 正在框选截图：人不在电脑前的话，直接截整个屏幕发到手机看
    private var snipChip: some View {
        Button { requestScreen() } label: {
            HStack(spacing: 4) {
                Image(systemName: shotLoading ? "hourglass" : "iphone.and.arrow.forward")
                Text(shotLoading ? "正在截电脑屏幕…" : "不在电脑前？截整个屏幕发到手机")
            }
            .font(.system(size: S(11.5), weight: .semibold))
            .foregroundStyle(Palette.fg)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Palette.fg.opacity(0.14)))
        }
        .buttonStyle(.plain)
        .disabled(shotLoading)
    }

    /// 看电脑屏幕：电脑截整个屏幕（正在框选截图的先退出）发过来
    private func requestScreen() {
        guard link.isConnected, !shotLoading else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        shotLoading = true
        link.requestScreen()
        if !showScreen { showToast("正在截电脑屏幕…") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            if shotLoading { shotLoading = false; showToast("电脑没发截图过来") }
        }
    }

    /// 手机和电脑版本对不上：告诉你哪边旧了
    private func versionChip(_ pc: Int) -> some View {
        let phoneOld = Link.appVersion < pc
        return Button { showSettings = true } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.2.circlepath")
                Text(phoneOld ? "手机 App 旧了，要更新" : "电脑端旧了，要更新")
            }
            .font(.system(size: S(11.5), weight: .semibold))
            .foregroundStyle(Palette.yellow)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(Palette.yellow.opacity(0.15)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(phoneOld ? "手机 App 版本旧了，要更新" : "电脑端版本旧了，要更新")
    }

    private func switchAdmin(_ on: Bool) {
        guard link.isConnected else { showToast("电脑还没连上"); return }
        adminSwitching = true
        link.setAdmin(on)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { adminSwitching = false }
    }

    private var titleText: String {
        if !link.isConnected { return "连接中…" }
        if micRunning { return "正在听…" }
        if awaiting { return "识别中…" }
        if showSent { return "已发送" }
        return pcName.isEmpty ? "电脑" : pcName
    }

    // MARK: 历史记录：最新一句最亮，越往上越淡；隔了 5 分钟以上插一个时间；点一下选中并复制
    /// 第 i 句前面要不要插时间（和上一句隔了 5 分钟以上，或者是第一句）
    private func divider(at i: Int) -> String? {
        guard let t = history[i].t else { return nil }
        if i > 0, let p = history[i - 1].t, t - p < 300 { return nil }
        let d = Date(timeIntervalSince1970: t)
        let cal = Calendar.current
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        if cal.isDateInToday(d) { f.dateFormat = "HH:mm" }
        else if cal.isDateInYesterday(d) { f.dateFormat = "昨天 HH:mm" }
        else { f.dateFormat = "M月d日 HH:mm" }
        return f.string(from: d)
    }

    private func timeDivider(_ s: String) -> some View {
        Text(s)
            .font(.system(size: S(11), weight: .medium))
            .foregroundStyle(Palette.sec.opacity(0.8))
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .accessibilityLabel("时间 " + s)
    }

    private var historyList: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if history.isEmpty {
                            Text("按住下面的蓝色板说话")
                                .font(.system(size: S(15)))
                                .foregroundStyle(Palette.sec.opacity(0.7))
                                .frame(maxWidth: .infinity)
                                .padding(.bottom, 40)
                        }
                        ForEach(Array(history.enumerated()), id: \.element.id) { i, line in
                            if let d = divider(at: i) { timeDivider(d) }
                            historyRow(line, age: history.count - 1 - i)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 40)
                    .padding(.bottom, 10)
                    .frame(minHeight: geo.size.height, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onTapGesture { finishTyping() }   // 点空白处收起键盘
                }
                .scrollDismissesKeyboard(.interactively)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0),
                                             .init(color: .black, location: 0.3)],
                                     startPoint: .top, endPoint: .bottom))
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: history.count) { _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: typing) { _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { proxy.scrollTo("end", anchor: .bottom) }
                }
                // 下面多了 / 少了剪贴板那一栏：记录跟着滚到底，最后一句不被压住
                .onChange(of: clipAvailable) { _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                .onChange(of: geo.size.height) { _ in proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }

    /// age：倒数第几句（0 = 最新）。最新一句亮白，越旧越淡，最淡到一半
    private func historyRow(_ line: Line, age: Int) -> some View {
        let sel = selectedID == line.id
        let flashing = flashIDs.contains(line.id)
        let isLast = age == 0
        let open = openFixIDs.contains(line.id)
        let fade = max(0.5, 1.0 - Double(age) * 0.1)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(line.text)
                    .font(.system(size: S(isLast ? 16 : 15), weight: isLast ? .medium : .regular))
                    .foregroundStyle(Palette.fg.opacity(sel ? 1 : fade * (isLast ? 1 : 0.82)))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                if let n = line.count, n > 1 {
                    Text("×\(n)")
                        .font(.system(size: S(11), weight: .bold))
                        .foregroundStyle(Palette.sec)
                        .padding(.horizontal, 5)
                        .background(Capsule().fill(Palette.fg.opacity(0.1)))
                        .fixedSize()
                        .accessibilityLabel("说了 \(n) 遍")
                }
                if line.fixed == true {
                    // 纠正过：小图标，点一下看改了哪里
                    Button {
                        if open { openFixIDs.remove(line.id) } else { openFixIDs.insert(line.id) }
                    } label: {
                        Image(systemName: open ? "sparkles" : "sparkle")
                            .font(.system(size: S(11), weight: .bold))
                            .foregroundStyle(Palette.yellow)
                            .frame(width: 22, height: 18)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(open ? "收起纠正前的样子" : "AI 纠正过，看纠正前的样子")
                }
                Spacer(minLength: 0)
                if sel {
                    Label("已复制", systemImage: "checkmark")
                        .font(.system(size: S(11.5), weight: .semibold))
                        .foregroundStyle(Palette.blue)
                        .fixedSize()
                }
            }
            if open, let o = line.orig, o != line.text {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("原来")
                        .font(.system(size: S(10), weight: .bold))
                        .foregroundStyle(Palette.yellow)
                    Text(o)
                        .font(.system(size: S(13)))
                        .strikethrough(true, color: Palette.sec)
                        .foregroundStyle(Palette.sec)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(sel ? Palette.blue.opacity(0.2) : flashing ? Palette.yellow.opacity(0.12) : Color.clear))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(sel ? Palette.blue.opacity(0.55) : Color.clear, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { select(line) }
        .contextMenu {
            Button { select(line) } label: { Label("复制", systemImage: "doc.on.doc") }
            if isLast && tailIntact {
                Button { beginEdit(line) } label: { Label("修改（电脑上跟着改）", systemImage: "pencil") }
            }
            Button { sendText(line.text) } label: { Label("再发一次到电脑", systemImage: "arrow.up.circle") }
            Button { addPhrase(line.text) } label: { Label("加入常用短语", systemImage: "text.bubble") }
            Button(role: .destructive) { history.removeAll { $0.id == line.id } } label: {
                Label("从记录里删掉", systemImage: "trash")
            }
        }
        .animation(.easeInOut(duration: 0.2), value: sel)
        .animation(.easeInOut(duration: 0.3), value: flashing)
        .animation(.easeInOut(duration: 0.2), value: open)
    }

    // MARK: 下方操作区
    private var controls: some View {
        VStack(spacing: 0) {
            if let e = micError {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.red)
                    .padding(.bottom, 8)
                    .padding(.horizontal, 16)
            }
            if clipAvailable && !typing && link.isConnected { clipChip }
            inputBox
            if !typing && bigPad {
                // 大说话板：整块都是说话板，盲操作也不会按错
                talkPad
                    .frame(height: 340)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 8)
            } else if !typing {
                // 撤销 · 截屏 · 退格 · 回车
                HStack(spacing: 10) {
                    ForEach(Array(slots(keysTop, 4, KeyAction.defaultTop).enumerated()), id: \.offset) { i, a in
                        keyButton(a, slot: i, side: false)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 14)

                // 左边复制 / 粘贴，右边说话板
                HStack(spacing: 10) {
                    VStack(spacing: 10) {
                        ForEach(Array(slots(keysSide, 2, KeyAction.defaultSide).enumerated()), id: \.offset) { i, a in
                            sideButton(a, slot: i)
                        }
                    }
                    .frame(width: 86)
                    talkPad
                }
                .frame(height: 196)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            } else {
                Color.clear.frame(height: 8)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: clipAvailable)
    }

    /// 手机剪贴板有新内容：点一下直接打到电脑上
    private var clipChip: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: S(14), weight: .semibold))
                    .foregroundStyle(Palette.fg)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.fg.opacity(0.1)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("剪贴板 · 点一下打到电脑上")
                        .font(.system(size: S(10), weight: .semibold))
                        .foregroundStyle(Palette.sec)
                    Text(clipText)
                        .font(.system(size: S(14), weight: .medium))
                        .foregroundStyle(Palette.fg)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { pasteClipboard() }

            Button { dismissClip() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: S(13), weight: .bold))
                    .foregroundStyle(Palette.fg.opacity(0.5))
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("不用了")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(minHeight: 44)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.fg.opacity(0.06)))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Palette.fg.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    /// 输入框：左上角状态小字 + 这句话；键盘按钮在框里靠右
    private var inputBox: some View {
        let st = boxState
        let color = st == .listening ? Palette.red : st == .sent ? Palette.green : Palette.blue
        let label = st == .listening ? "识别中" : st == .sent ? "已发送" : "待识别"
        return ZStack(alignment: .trailing) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: 7, height: 7)
                    Text(label)
                        .font(.system(size: S(10), weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(color)
                    if st == .ready && !typing {
                        Text("点这里打字")
                            .font(.system(size: S(12)))
                            .foregroundStyle(Palette.sec)
                    }
                }
                if typing {
                    LiveField(text: $draft,
                              onCommit: { t in syncDraft(t) },
                              onReturn: { returnPressed() },
                              onEnd: { finishTyping() })
                        .frame(height: 24)
                } else if st == .ready {
                    EmptyView()    // 平时只占一行，说话时才展开显示这句话
                } else {
                    Text(boxText)
                        .font(.system(size: S(17), weight: .semibold))
                        .foregroundStyle(Palette.fg)
                        .lineLimit(1)
                        .truncationMode(.head)   // 太长时显示最后说的部分
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 58)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { if !typing { startTyping() } }

            Button { typing ? finishTyping() : startTyping() } label: {
                Image(systemName: typing ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: S(18), weight: .medium))
                    .foregroundStyle(Palette.fg)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(KeyCap(radius: 12))
            .padding(.trailing, 8)
            .accessibilityLabel(typing ? "收起键盘" : "打字")
        }
        .frame(height: st == .ready && !typing ? 44 : 58)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(LinearGradient(colors: [Palette.fg.opacity(0.07), Palette.fg.opacity(0.03)],
                                     startPoint: .top, endPoint: .bottom)))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(color.opacity(st == .ready ? 0.35 : 0.5), lineWidth: 1))
        .background(
            RoundedRectangle(cornerRadius: 21, style: .continuous)
                .stroke(color.opacity(st == .ready ? 0 : 0.12), lineWidth: 3)
                .padding(-2))
        .padding(.horizontal, 16)
        .animation(.easeInOut(duration: 0.2), value: st)
    }

    /// 输入框的状态：打字时已同步到电脑就是「已发送」
    private var boxState: TalkState {
        if typing { return synced.isEmpty ? .ready : .sent }
        return talkState
    }

    private var talkState: TalkState {
        if micRunning || awaiting { return .listening }
        if showSent { return .sent }
        return .ready
    }

    private var boxText: String {
        switch talkState {
        case .listening: return currentText.isEmpty ? "…" : currentText
        case .sent: return lastSent
        case .ready: return ""
        }
    }

    /// 说话板：蓝 平时 / 红 在听 / 绿 识别完成
    private var talkPad: some View {
        let st = talkState
        let colors: [Color] = {
            switch st {
            case .ready: return [Color(red: 0.18, green: 0.55, blue: 1), Color(red: 0.04, green: 0.42, blue: 1), Color(red: 0.29, green: 0.29, blue: 1)]
            case .listening: return [Color(red: 1, green: 0.38, blue: 0.35), Color(red: 1, green: 0.23, blue: 0.19), Color(red: 1, green: 0.18, blue: 0.44)]
            case .sent: return [Color(red: 0.3, green: 0.88, blue: 0.48), Color(red: 0.19, green: 0.82, blue: 0.35), Color(red: 0.12, green: 0.71, blue: 0.31)]
            }
        }()
        let glow = st == .listening ? Palette.red : st == .sent ? Palette.green : Palette.blue
        let holding = pressStart != nil && !pressWasRunning
        let big: String
        let small: String
        switch st {
        case .ready: big = "按住说话"; small = "←撤销 →换行 ↑发送 · 两指移光标"
        case .listening:
            if awaiting && !micRunning { big = "识别中…"; small = "马上就好" }
            else { big = holding ? "正在听…" : "一直在听"; small = holding ? "松开结束" : "轻点结束 · 扣下手机暂停" }
        case .sent: big = "识别完成"; small = "已打到电脑上"
        }
        return ZStack {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(LinearGradient(stops: [.init(color: Color.white.opacity(0.22), location: 0),
                                             .init(color: Color.white.opacity(0), location: 0.45)],
                                     startPoint: .top, endPoint: .bottom))
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            VStack(spacing: 6) {
                Group {
                    switch st {
                    case .ready:
                        badge("mic.fill")
                    case .listening:
                        WaveBars(meter: usePC ? recorder.meter : nil, active: micRunning)
                    case .sent:
                        badge("checkmark")
                    }
                }
                .frame(height: 62)
                .padding(.bottom, 6)
                Text(big)
                    .font(.system(size: S(22), weight: .bold))
                    .tracking(1)
                Text(small)
                    .font(.system(size: S(12.5), weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.82))
            }
            .foregroundStyle(.white)
        }
        .overlay {
            // 一直在听（轻点开的）：边上一圈呼吸灯，免得忘了关
            if micRunning && pressStart == nil {
                BreathingBorder(radius: 30)
            }
        }
        .overlay {
            if !seenPadTip && st == .ready { PadTip { seenPadTip = true } }
        }
        .shadow(color: glow.opacity(0.55), radius: 16, y: 12)
        .scaleEffect(pressStart != nil ? 0.97 : 1)
        .animation(.easeOut(duration: 0.12), value: pressStart != nil)
        .animation(.easeInOut(duration: 0.25), value: st)
        .contentShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(
            PadTouches(onDown: { padDown() },
                       onUp: { m in padUp(m) },
                       onTwoFingers: { cursorBegin() },
                       onTwoFingersEnd: { cursorEnd() },
                       onCursor: { k in link.key(k) }))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(micRunning ? "结束说话" : "开始说话")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { micRunning ? stopMic(wait: true) : startMic() }
        // 读屏时划不了：上下划选这几个动作代替手势
        .accessibilityAction(named: "撤销上一句") { undo() }
        .accessibilityAction(named: "换行") { pressKey("newline") }
        .accessibilityAction(named: "发送（回车）") { pressKey("enter") }
    }

    private func badge(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: S(26), weight: .bold))
            .frame(width: 62, height: 62)
            .background(Circle().fill(Color.white.opacity(0.2)))
            .overlay(Circle().strokeBorder(Color.white.opacity(0.25)))
    }

    private func padDown() {
        guard pressStart == nil else { return }
        pressStart = Date()
        pressWasRunning = micRunning
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if !micRunning { startMic() }
    }

    private func padUp(_ move: CGSize = .zero) {
        let held = Date().timeIntervalSince(pressStart ?? Date())
        pressStart = nil
        // 快速划（不当说话）：左划撤销、右划换行、上划发送
        let horiz = abs(move.width) > 70 && abs(move.width) > abs(move.height) * 1.5
        let up = move.height < -70 && abs(move.height) > abs(move.width) * 1.5
        if held < 0.8, horiz || up {
            if !pressWasRunning { stopMic() }
            if up {
                pressKey("enter")
                showToast("发送")
            } else if move.width < 0 {
                undo()
                showToast("撤销")
            } else {
                pressKey("newline")   // 聊天软件里是 Shift+回车（换行不发送），别的软件就是回车
                showToast("换行")
            }
            return
        }
        if pressWasRunning {
            stopMic(wait: true)               // 一直听的时候轻点：结束
        } else if held >= 0.35 {
            stopMic(wait: true)               // 按住说话：松开结束
        }                                     // 轻点：一直听
        if pressWasRunning || held >= 0.35 {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    /// 两根手指放上来：不说话了，改成移动光标
    private func cursorBegin() {
        if !pressWasRunning { stopMic() }
        pressStart = nil
        tailIntact = false   // 光标动了，不能再退格替换上一句
        snipping = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func cursorEnd() {
        pressStart = nil
    }

    // MARK: 按键
    /// 存着的键位（逗号分隔）-> 键；不认识的用默认的补上
    private func slots(_ stored: String, _ n: Int, _ def: [KeyAction]) -> [KeyAction] {
        let got = stored.split(separator: ",").compactMap { KeyAction(rawValue: String($0)) }
        return (0..<n).map { $0 < got.count ? got[$0] : def[$0] }
    }

    private func setSlot(_ a: KeyAction, _ i: Int, side: Bool) {
        var cur = side ? slots(keysSide, 2, KeyAction.defaultSide) : slots(keysTop, 4, KeyAction.defaultTop)
        cur[i] = a
        let v = cur.map(\.rawValue).joined(separator: ",")
        if side { keysSide = v } else { keysTop = v }
        showToast("换成了「\(a.title)」")
    }

    private func run(_ a: KeyAction) {
        switch a {
        case .undo: undo()
        case .snip: toggleSnip()
        case .screen: requestScreen()
        default: pressKey(a.pcKey)
        }
    }

    /// 长按任何一个键：换成别的
    private func keyMenu(slot: Int, side: Bool) -> some View {
        ForEach(KeyAction.allCases, id: \.self) { a in
            Button { setSlot(a, slot, side: side) } label: { Label(a.title, systemImage: a.icon) }
        }
    }

    /// 上面一排：石墨色实体键帽，图标铺满
    private func keyButton(_ a: KeyAction, slot: Int, side: Bool) -> some View {
        let active = a == .snip && snipping
        let title = active ? "退出截屏" : a.title
        return Button { run(a) } label: {
            VStack(spacing: 4) {
                Image(systemName: active ? "xmark" : a.icon).font(.system(size: S(24), weight: .semibold))
                Text(title)
                    .font(.system(size: S(12), weight: .medium))
                    .tracking(active ? 0 : 0.8)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(active ? Palette.red : Palette.fg.opacity(0.72))
            }
            .foregroundStyle(active ? Palette.red : Palette.fg)
            .frame(maxWidth: .infinity)
            .frame(height: 68)
        }
        .buttonStyle(KeyCap(radius: 18))
        .contextMenu {
            Text("把这个键换成…")
            keyMenu(slot: slot, side: side)
        }
        .accessibilityLabel(title)
        .accessibilityHint("长按可以换成别的键")
    }

    /// 说话板左边两个大键
    private func sideButton(_ a: KeyAction, slot: Int) -> some View {
        Button { run(a) } label: {
            VStack(spacing: 4) {
                Image(systemName: a.icon).font(.system(size: S(27), weight: .semibold))
                    .padding(.bottom, 1)
                Text(a.title)
                    .font(.system(size: S(13), weight: .medium))
                    .tracking(0.5)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(Palette.fg.opacity(0.8))
                if !a.hint.isEmpty {
                    Text(a.hint)
                        .font(.system(size: S(10), weight: .medium))
                        .foregroundStyle(Palette.fg.opacity(0.38))
                }
            }
            .foregroundStyle(Palette.fg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(KeyCap(radius: 24))
        .contextMenu {
            Text("把这个键换成…")
            keyMenu(slot: slot, side: true)
        }
        .accessibilityLabel(a.title)
        .accessibilityHint("长按可以换成别的键")
    }

    // MARK: 设置
    private var settingsView: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("识别方式", selection: $engine) {
                        Text("电脑识别").tag("pc")
                        Text("手机识别").tag("phone")
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("识别方式")
                } footer: {
                    Text(usePC
                         ? "推荐。手机只负责收音，电脑识别并用 AI 纠错，字总是实时打到电脑上。"
                         : "备用。用苹果的语音识别，在手机上出字再发给电脑，没有 AI 纠错。")
                }
                if !usePC {
                Section {
                    Toggle("实时上屏", isOn: $realtime)
                } footer: {
                    Text("开：边说边在电脑上出字，会随识别结果改动。关：一句话说完才打到电脑上。")
                }
                Section {
                    Toggle("离线识别", isOn: $onDevice)
                        .disabled(!speech.onDeviceSupported)
                } footer: {
                    Text(speech.onDeviceSupported
                         ? "在手机上识别，不用联网、更快、没有次数限制；关掉用苹果服务器识别，可能更准。"
                         : "这台手机不支持中文离线识别，会用苹果服务器识别（要联网）。")
                }
                Section {
                    Picker("停顿多久算一句", selection: $silence) {
                        Text("0.6 秒").tag(0.6)
                        Text("1 秒").tag(1.0)
                        Text("1.5 秒").tag(1.5)
                        Text("2 秒").tag(2.0)
                    }
                } footer: {
                    Text("说话中间停顿超过这个时间，就把这句话定下来，接着听下一句。")
                }
                }
                Section {
                    Toggle("按电脑上的软件调整标点", isOn: $autoStyle)
                } header: {
                    Text("智能")
                } footer: {
                    Text("微信、QQ 等聊天软件：句尾不加句号，说“换行”是 Shift+回车。写代码和命令行：用英文标点。Word、记事本、邮件：停顿 6 秒以上再说，自动另起一段。顶部会显示字会打到哪个软件。\n在手机上改过的词，电脑会记住，下次就认对了。")
                }
                Section {
                    Toggle("大说话板（收起按键）", isOn: $bigPad)
                } footer: {
                    Text("按键都收起来，整块屏幕是说话板，不看屏幕也不会按错。撤销、换行、发送、移光标用手势；回车、全选、截屏等用语音命令。")
                }
                Section {
                    Text("• 快捷指令 App 里有「开始说话」：可以设给操作按钮（15 Pro 以后机身侧面那个键），或 设置 → 辅助功能 → 触控 → 轻点背面。\n• 控制中心、锁屏底部的按钮：长按控制中心空白处 → 添加控制 → 搜「语音输入」。\n• 锁屏小组件：长按锁屏 → 自定 → 添加小组件 → 语音输入。\n• 说话时灵动岛和锁屏会显示「正在听…」和这句话。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("更快开始说话")
                }
                Section {
                    Toggle("扣下手机暂停，拿起来接着听", isOn: $flipPause)
                    Toggle("捏一下耳机开始/结束说话", isOn: $headset)
                } header: {
                    Text("不用拿手机")
                } footer: {
                    Text("扣下暂停：只在“轻点一直听”时起作用。\n耳机：AirPods 捏一下耳机柄（有线耳机按播放键）开始说话，再捏一下结束；打开后 App 放后台、手机放口袋里也能用，会用耳机的麦克风。麦克风会一直开着待命，比较费电，不用时请关掉。这是实验功能。\nApple Watch：手表上打开“语音输入”，点话筒说一句，字就打到电脑上。")
                }
                Section {
                    DisclosureGroup("语音命令（整句只说这几个字才算）") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("回车 · 发送 · 换行 · 空格 · 退格")
                            Text("删掉上一句 · 撤销")
                            Text("全选 · 复制 · 粘贴 · 剪切 · 保存一下")
                            Text("截屏 · 退出截图")
                            Text("把「明天」改成「后天」：改上一句")
                            Text("说话板：左划撤销，右划换行，上划发送；两根手指上下左右划移动光标")
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Toggle("新复制的字提示一下", isOn: $clipPreview)
                } footer: {
                    Text("手机上新复制了文字，下面会显示前两行，点一下打到电脑上。iOS 会问「允许粘贴」：到 设置 → 语音输入 → 从其他 App 粘贴，选「允许」就不再问。")
                }
                Section {
                    Picker("外观", selection: $appearance) {
                        Text("深色").tag("dark")
                        Text("浅色").tag("light")
                        Text("跟随系统").tag("system")
                    }
                    Button("再看一遍说话板用法") {
                        seenPadTip = false
                        showSettings = false
                    }
                } header: {
                    Text("外观")
                } footer: {
                    Text("字的大小跟着 设置 → 显示与亮度 → 文字大小。上面一排和说话板左边的键，长按可以换成别的。")
                }
                Section("记录") {
                    Button {
                        showSettings = false   // 关掉设置页才看得到「已复制」提示
                        copy(history.map(\.text).joined(separator: "\n"), "已复制全部记录")
                    } label: {
                        Label("复制全部记录", systemImage: "doc.on.doc")
                    }
                    .disabled(history.isEmpty)
                    Button(role: .destructive) { clearHistory() } label: {
                        Label("清空记录", systemImage: "trash")
                    }
                    .disabled(history.isEmpty)
                }
                Section {
                    Toggle(isOn: Binding(get: { pcAdmin == "on" }, set: { switchAdmin($0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("电脑用管理员身份运行")
                            if adminSwitching { Text("电脑正在切换，几秒后自动连回来").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .disabled(!link.isConnected || pcAdmin.isEmpty || adminSwitching)
                } header: {
                    Text("电脑权限")
                } footer: {
                    Text(pcAdmin == "setup"
                         ? "管理员窗口（比如「管理员: PowerShell」）里要打字、粘贴、截屏，电脑得用管理员身份。第一次打开时电脑上会弹 Windows 确认框，要在电脑上点「是」；以后手机上直接切，不会再弹。"
                         : pcAdmin.isEmpty ? "电脑端版本太旧，更新后才能在手机上切。"
                         : "管理员窗口（比如「管理员: PowerShell」）里要打字、粘贴、截屏，电脑得用管理员身份。切换时电脑端会重开，几秒后自动连回来。")
                }
                Section {
                    LabeledContent("手机 App 版本", value: "\(Link.appVersion)")
                    LabeledContent("电脑端版本", value: pcVersion.map { $0 == 0 ? "太旧，没有版本号" : "\($0)" } ?? "没连上")
                    if let v = pcVersion, v != Link.appVersion {
                        if Link.appVersion < v {
                            SwiftUI.Link("下载最新手机安装包（在电脑上签名安装）",
                                  destination: URL(string: "https://github.com/langhua98/voice2text/releases/latest")!)
                        }
                    }
                } header: {
                    Text("版本")
                } footer: {
                    Text(pcVersion.map { v in
                        v == Link.appVersion ? "两边版本一样。"
                        : Link.appVersion < v ? "手机 App 比电脑端旧，新功能可能用不了。在电脑上下载最新安装包，签名后装到手机上。"
                        : "电脑端比手机 App 旧，新功能可能用不了。在电脑上重新打包电脑端。"
                    } ?? "连上电脑后会比一比两边的版本。")
                }
                Section {
                    Button(role: .destructive) {
                        showSettings = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { confirmDisconnect = true }
                    } label: {
                        Label("断开并忘掉这台电脑", systemImage: "power")
                    }
                    .disabled(!link.isConnected && !link.reconnecting)
                } footer: {
                    Text("断开后要重新扫电脑上的二维码才能连上。")
                }
                Section {
                    Text("撤销：删掉刚打到电脑上的一句。截屏按的是电脑上的 Win+Shift+S（框选截图），再点一次是 Esc 退出截图；复制、粘贴是 Ctrl+C、Ctrl+V。点输入框可以打字，打的字直接同步到电脑上。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showSettings = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: 打字：实时同步到电脑
    private func startTyping() {
        stopMic()
        editingID = nil
        draft = ""
        synced = ""
        typing = true
    }

    /// 改最后一句：电脑上只退格改动的部分
    private func beginEdit(_ line: Line) {
        stopMic()
        finishTyping()
        editingID = line.id
        draft = line.text
        synced = line.text
        typing = true
    }

    /// 选好字后（拼音没在拼）：和电脑上的对比，只退格改动的部分再补上新字
    private func syncDraft(_ t: String) {
        let old = Array(synced.unicodeScalars), new = Array(t.unicodeScalars)
        var n = 0
        while n < min(old.count, new.count) && old[n] == new[n] { n += 1 }
        link.backspace(old.count - n)
        if n < new.count {
            var rest = String.UnicodeScalarView()
            rest.append(contentsOf: new[n...])
            link.final(String(rest))
        }
        synced = t
    }

    /// 打的这段存进记录
    private func commitTyped() {
        let t = synced
        if let id = editingID, let i = history.firstIndex(where: { $0.id == id }) {
            if t.isEmpty {
                history.remove(at: i)
            } else if history[i].text != t {
                link.learn(old: history[i].text, new: t)   // 电脑从你的改动里学词，下次就认对了
                history[i].text = t
                history[i].sid = nil      // 自己改过了，之后电脑的纠错不再覆盖它
            }
            tailIntact = true
        } else if !t.isEmpty {
            appendLine(Line(text: t))
            tailIntact = true
            markSent(t)
        }
        editingID = nil
        draft = ""
        synced = ""
    }

    /// 键盘上的换行：这段存进记录，电脑上按回车，接着打下一段
    private func returnPressed() {
        commitTyped()
        link.key("enter")
        tailIntact = false
    }

    private func finishTyping() {
        guard typing else { return }
        typing = false
        commitTyped()
    }

    // MARK: 剪贴板
    /// 只有真读到了「打开 App 之后新复制的、不是空的字」才显示剪贴板那一栏；
    /// 没连电脑、App 不在前台、读不到（iOS 没允许）、只有空格换行，都不显示
    private func checkClipboard() {
        let pb = UIPasteboard.general
        guard clipPreview, pb.hasStrings, pb.changeCount != clipSeen else {   // 先只看有没有新字（不会弹「允许粘贴」）
            clipAvailable = false
            return
        }
        guard link.isConnected, phase == .active else {
            clipAvailable = false          // 先不读；连上电脑、回到前台再看
            return
        }
        // 每份新内容只读一次（读一次 iOS 可能问一次「允许粘贴」）
        if clipReadCount != pb.changeCount {
            clipReadCount = pb.changeCount
            let t = (pb.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            clipText = t
            if t.isEmpty {                 // 空的、读不到：这份就算看过了，不再提示
                clipSeen = pb.changeCount
            }
        }
        clipAvailable = !clipText.isEmpty
    }

    private func dismissClip() {
        clipSeen = UIPasteboard.general.changeCount
        clipAvailable = false
    }

    private func pasteClipboard() {
        let s = clipText.isEmpty
            ? (UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : clipText
        dismissClip()
        guard !s.isEmpty else {
            showToast("剪贴板是空的")
            return
        }
        stopMic()
        sendText(s)
    }

    // MARK: 小工具
    private func select(_ line: Line) {
        finishTyping()
        copy(line.text, "已复制")
        selectedID = line.id
        let id = line.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if selectedID == id { selectedID = nil } }
    }

    private func sendText(_ text: String) {
        link.final(text)
        appendLine(Line(text: text))
        tailIntact = true
        markSent(text)
    }

    /// 变绿 1.5 秒：已发送
    private func markSent(_ text: String) {
        lastSent = text
        showSent = true
        sentToken += 1
        let tk = sentToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if sentToken == tk { showSent = false } }
    }

    /// 截屏键：第一次框选截图，第二次退出截图。电脑截完会告诉手机（S X snipdone）；老版电脑端不说，就 20 秒后自动复原
    private func toggleSnip() {
        if snipping {
            pressKey("escape")
        } else {
            pressKey("screenshot")
            snipping = true
            snipToken += 1
            let tk = snipToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { if snipToken == tk { snipping = false } }
        }
    }

    private func pressKey(_ name: String) {
        if name != "screenshot" { snipping = false }   // 按了别的键：截图已结束或被退出
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        link.key(name)
        tailIntact = false   // 电脑上光标后面多了别的，不能再退格替换上一句
    }

    private func copy(_ text: String, _ msg: String) {
        UIPasteboard.general.string = text
        clipSeen = UIPasteboard.general.changeCount   // 自己复制的不用提示
        clipAvailable = false
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast(msg)
    }

    private func showToast(_ msg: String) {
        toast = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if toast == msg { toast = nil } }
    }

    private func clearHistory() {
        history.removeAll()
        finishTyping()
        tailIntact = false
    }

    // MARK: 常用短语（存在手机里）
    private var phrasesBinding: Binding<[String]> {
        Binding(get: {
            (try? JSONDecoder().decode([String].self, from: Data(phrasesData.utf8))) ?? []
        }, set: { v in
            phrasesData = String(decoding: (try? JSONEncoder().encode(v)) ?? Data("[]".utf8), as: UTF8.self)
        })
    }

    private func addPhrase(_ t: String) {
        var p = phrasesBinding.wrappedValue
        if !p.contains(t) { p.insert(t, at: 0) }
        phrasesBinding.wrappedValue = p
        showToast("已加入常用短语")
    }

    // MARK: 更快开始说话
    private var targetLabel: String {
        targetTitle.isEmpty ? targetApp : targetApp + " · " + targetTitle
    }

    /// 快捷指令 / 小组件 / 控制中心："开始说话"（一直听，再点说话板结束）
    private func requestListen() {
        guard !micRunning else { return }
        if link.isConnected {
            startMic()
        } else {
            listenPending = true
            link.resume()
            showToast("正在连电脑，连上马上开始听")
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { listenPending = false }
        }
    }

    // MARK: 免拿手机
    private func updateFlip() {
        if flipPause && (micRunning || pausedByFlip) { flip.start() } else { flip.stop() }
    }

    private func endFlipPause() {
        guard pausedByFlip else { return }
        pausedByFlip = false
        UIApplication.shared.isIdleTimerDisabled = false
        updateFlip()
    }

    private func updateHeadset() {
        let on = headset && link.isConnected
        if on {
            headsetCtl.start()
            if usePC { recorder.standby(true) }
        } else {
            recorder.standby(false)
            headsetCtl.stop()
        }
    }

    // MARK: 两种识别方式
    private var usePC: Bool { engine != "phone" }
    private var micRunning: Bool { usePC ? recorder.running : speech.running }
    private var currentText: String { usePC ? pcCurrent : speech.current }
    private var micError: String? { usePC ? (recorder.error ?? serverError) : speech.error }

    private func startMic() {
        finishTyping()
        if usePC { recorder.start() } else { speech.start() }
    }

    /// wait：电脑识别时，松开后等电脑把这句最后的结果发回来（最多 3 秒）
    private func stopMic(wait: Bool = false) {
        let pending = usePC && recorder.running && !pcCurrent.isEmpty
        recorder.stop()
        speech.stop()
        if wait && pending {
            awaiting = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { awaiting = false }
        }
    }

    /// 电脑识别的结果
    private func handleServer(_ m: Link.ServerMessage) {
        switch m {
        case .partial(let t):
            pcCurrent = t
            serverError = nil
        case .final(let id, let t):
            pcCurrent = ""
            awaiting = false
            serverError = nil
            if !t.isEmpty {
                appendLine(Line(text: t, sid: id))
                tailIntact = true
                markSent(t)
            }
        case .corrected(let id, let t):
            guard let i = history.lastIndex(where: { $0.sid == id }), history[i].text != t else { return }
            if history[i].orig == nil { history[i].orig = history[i].text }
            history[i].text = t
            history[i].fixed = true
            let uid = history[i].id
            if editingID == uid && synced != t {
                // 正在改这句：电脑上已经换成纠错后的，跟着换
                synced = t
                draft = t
            }
            flashIDs.insert(uid)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { flashIDs.remove(uid) }
        case .error(let e):
            serverError = e
            awaiting = false
            recorder.stop()
        case .windowAdmin(let a):
            targetAdmin = a
        case .adminState(let st):
            pcAdmin = st
            adminSwitching = false
        case .tip(let t):
            showToast(t)
        case .pcVersion(let v):
            pcVersion = v
        case .screen(let d):
            shotLoading = false
            if let img = UIImage(data: d) {
                screenImage = img
                screenTime = Date()
                snipping = false
                showScreen = true
            }
        case .target(let app, let title, let style):
            if app != targetApp && !targetApp.isEmpty {
                UISelectionFeedbackGenerator().selectionChanged()   // 换了软件：轻轻震一下
            }
            targetApp = app
            targetTitle = title
            targetStyle = style
        case .command("snipdone", _):
            // 电脑说框选截图结束了（截完 / Esc / 点了别处）
            snipToken += 1
            snipping = false
        case .command(let name, let spoken):
            dropSpoken(spoken)
            switch name {
            case "undo": undo()
            case "screenshot":
                snipping = true
                snipToken += 1
                let tk = snipToken
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { if snipToken == tk { snipping = false } }
            default:
                snipping = false
                tailIntact = false
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showToast("语音命令：" + (Self.commandNames[name] ?? name))
        case .replaced(let old, let new, let spoken):
            dropSpoken(spoken)
            if let i = history.lastIndex(where: { $0.text == old }) {
                history[i].text = new
                history[i].sid = nil
                let uid = history[i].id
                flashIDs.insert(uid)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { flashIDs.remove(uid) }
            }
            tailIntact = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            showToast("已改好")
        case .learned(let w):
            showToast("记住了：" + w)
        }
    }

    private static let commandNames = ["enter": "回车", "newline": "换行", "space": "空格", "backspace": "退格",
                                       "tab": "Tab", "undo": "删掉上一句", "selectall": "全选", "copy": "复制",
                                       "paste": "粘贴", "cut": "剪切", "save": "保存", "screenshot": "截屏",
                                       "escape": "Esc"]

    /// 语音命令 / 语音改字那句话本身不算记录：手机识别时它已经进了记录，删掉；电脑识别时清掉正在说的
    private func dropSpoken(_ spoken: String) {
        pcCurrent = ""
        awaiting = false
        if !usePC, let last = history.last, last.text == spoken { history.removeLast() }
    }

    /// 正在说的那句没说完：整句撤掉；否则删掉上一句打出去的字
    private func undo() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if !currentText.isEmpty {
            if usePC {
                pcCurrent = ""            // 电脑丢掉这句并删掉已打的字
            } else {
                speech.dropSentence()
            }
            link.cancelSentence()
        } else if let last = history.last {
            // 合并过的（×2）：电脑上打了好几遍，撤销一遍
            if let n = last.count, n > 1 {
                history[history.count - 1].count = n - 1 > 1 ? n - 1 : nil
            } else {
                history.removeLast()
            }
            link.backspace(last.text.unicodeScalars.count)
            showSent = false
        }
    }

    /// 加一句记录：和上一句一模一样、一分钟内说的，合并成一条显示 ×2
    private func appendLine(_ l: Line) {
        if let last = history.last, last.text == l.text,
           let t0 = last.t, let t1 = l.t, t1 - t0 < 60 {
            history[history.count - 1].count = (last.count ?? 1) + 1
            history[history.count - 1].t = t1
            return
        }
        history.append(l)
    }

    // MARK: 记录存在手机里，下次打开还在（最多留 300 句）
    private static let historyKey = "history"

    private static func loadHistory() -> [Line] {
        guard let d = UserDefaults.standard.data(forKey: historyKey),
              let h = try? JSONDecoder().decode([Line].self, from: d) else { return [] }
        return h
    }

    private static func saveHistory(_ h: [Line]) {
        if let d = try? JSONEncoder().encode(Array(h.suffix(300))) {
            UserDefaults.standard.set(d, forKey: historyKey)
        }
    }
}

// MARK: - 小组件

/// 石墨色实体键帽：按下去会往下沉一点
struct KeyCap: ButtonStyle {
    var radius: CGFloat = 18

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return configuration.label
            .background(
                shape
                    .fill(LinearGradient(colors: [Palette.keyTop, Palette.keyBottom],
                                         startPoint: .top, endPoint: .bottom))
                    .overlay(shape.strokeBorder(
                        LinearGradient(colors: [Palette.fg.opacity(0.18), Palette.fg.opacity(0.06)],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.6), radius: 0, x: 0, y: pressed ? 1 : 3)
                    .shadow(color: Color.black.opacity(0.35), radius: 8, x: 0, y: pressed ? 3 : 7))
            .brightness(pressed ? 0.06 : 0)
            .offset(y: pressed ? 2 : 0)
            .animation(.easeOut(duration: 0.08), value: pressed)
    }
}

/// 按下时轻轻缩一下
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 说话时的声波：跟着音量跳。
/// 省电：不再每秒刷新 30 次，只在音量变化时（一秒 10 次）动；没在听就完全静止
struct WaveBars: View {
    var meter: LevelMeter?          // 电脑识别时有音量；手机识别时没有，用慢速的起伏代替
    var active: Bool

    var body: some View {
        if let meter {
            MeterBars(meter: meter, active: active)
        } else {
            TimelineView(.periodic(from: .now, by: 0.25)) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                Bars(level: active ? 0.45 + 0.2 * sin(t * 3) : 0, seed: Int(t * 4))
            }
        }
    }
}

private struct MeterBars: View {
    @ObservedObject var meter: LevelMeter
    var active: Bool
    @State private var tick = 0

    var body: some View {
        Bars(level: active ? meter.level : 0, seed: tick)
            .onChange(of: meter.level) { _ in tick &+= 1 }
    }
}

private struct Bars: View {
    var level: Double
    var seed: Int
    private let base: [Double] = [16, 30, 46, 26, 40, 58, 34, 48, 22, 44, 28, 14]

    var body: some View {
        HStack(spacing: 5) {
            ForEach(base.indices, id: \.self) { i in
                // 每根条子按 seed 稍微错开高度，看起来在跳
                let wobble = 0.78 + 0.22 * sin(Double(seed) * 1.7 + Double(i) * 1.3)
                let k = level > 0 ? (0.35 + min(1, level) * 0.75) * wobble : 0.35
                Capsule()
                    .fill(Color.white.opacity(0.95))
                    .frame(width: 5, height: max(6, base[i] * k))
            }
        }
        .frame(height: 62)
        .animation(.easeOut(duration: 0.12), value: seed)
    }
}

/// 输入框：拼音还没选字时不往电脑上发，选好字才同步
struct LiveField: UIViewRepresentable {
    @Binding var text: String
    var onCommit: (String) -> Void
    var onReturn: () -> Void
    var onEnd: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let f = UITextField()
        f.font = .systemFont(ofSize: 17, weight: .semibold)
        f.textColor = .label                 // 深色白字、浅色黑字
        f.tintColor = UIColor(red: 0.04, green: 0.52, blue: 1, alpha: 1)
        f.returnKeyType = .default
        f.keyboardAppearance = .default
        f.delegate = context.coordinator
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        f.text = text
        DispatchQueue.main.async { f.becomeFirstResponder() }
        return f
    }

    func updateUIView(_ f: UITextField, context: Context) {
        context.coordinator.parent = self
        if f.markedTextRange == nil && f.text != text { f.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: LiveField
        init(_ p: LiveField) { parent = p }

        @objc func changed(_ f: UITextField) {
            guard f.markedTextRange == nil else { return }   // 还在拼音，没选字
            let t = f.text ?? ""
            parent.text = t
            parent.onCommit(t)
        }

        func textFieldShouldReturn(_ f: UITextField) -> Bool {
            parent.onReturn()
            f.text = ""
            return false
        }

        func textFieldDidEndEditing(_ f: UITextField) { parent.onEnd() }
    }
}
