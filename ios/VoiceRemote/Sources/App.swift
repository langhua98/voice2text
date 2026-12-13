import PhotosUI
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
    var kind: String? = nil    // 不是说的话：clip 手机剪贴板发的 / pcclip 从电脑复制来的 / photo 照片 / file 文件
    var img: String? = nil     // 照片：缩略图文件名（存在 Documents/sent 里）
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
    static let keyTop = dyn(UIColor(red: 0.26, green: 0.26, blue: 0.28, alpha: 1), .white)       // 键帽上半
    static let keyBottom = dyn(UIColor(red: 0.21, green: 0.21, blue: 0.23, alpha: 1), UIColor(red: 0.93, green: 0.93, blue: 0.95, alpha: 1))
    static let blue = Color(red: 0.04, green: 0.52, blue: 1.0)     // 待识别
    static let red = Color(red: 1.0, green: 0.27, blue: 0.23)      // 识别中
    static let green = Color(red: 0.19, green: 0.82, blue: 0.35)   // 已发送
    static let yellow = dyn(UIColor(red: 1.0, green: 0.84, blue: 0.04, alpha: 1), UIColor(red: 0.8, green: 0.6, blue: 0, alpha: 1))   // 已纠正
    static let sec = dyn(UIColor(red: 0.92, green: 0.92, blue: 0.96, alpha: 0.6), UIColor(red: 0.2, green: 0.2, blue: 0.26, alpha: 0.62))
}

/// 说话板和输入框的三种状态：蓝 待识别 / 红 识别中 / 绿 已发送
enum TalkState { case ready, listening, sent }

struct ContentView: View {
    @StateObject var link = Link()
    @StateObject var speech = Speech()          // 手机识别（苹果语音识别，备用）
    @StateObject var recorder = Recorder()      // 电脑识别：只收音发给电脑
    @AppStorage("engine") var engine = "pc"     // pc = 电脑识别（默认）；phone = 手机识别
    @AppStorage("realtime") var realtime = true
    @AppStorage("onDevice") var onDevice = true
    @AppStorage("silence") var silence = 1.0     // 停顿多少秒算一句话说完
    @AppStorage("clipSeen") var clipSeen = -1    // 这次剪贴板内容已经处理过（发过 / 关掉 / 自己复制的）
    @AppStorage("autoStyle") var autoStyle = true // 按电脑上的软件自动调整标点
    @AppStorage("bigPad") var bigPad = false      // 大说话板：按键收起来，手势和语音命令代替
    @AppStorage("flipPause") var flipPause = true // 一直听的时候扣下手机暂停，拿起来接着听
    @AppStorage("headset") var headset = false    // 捏一下耳机开始/结束说话（实验）
    @State var flip = FlipWatcher()
    @State var headsetCtl = HeadsetControl()
    @State var watch = WatchBridge()
    @State var pausedByFlip = false
    @State var island = Island()                // 灵动岛 / 锁屏上的"正在听…"
    @State var listenPending = false            // 快捷指令要开始说话，但电脑还没连上：连上马上开始
    @State var flipToken = 0
    @Environment(\.scenePhase) var phase

    @State var history: [Line] = ContentView.loadHistory()
    @State var pcCurrent = ""                   // 电脑识别时正在说的这句（S P）
    @State var serverError: String?             // 电脑发来的出错提示（S E）
    @State var flashIDs: Set<UUID> = []         // 刚被 AI 纠错的句子，短暂高亮
    @State var pcName = ""
    @State var targetApp = ""                   // 字会打到哪儿：电脑上的软件
    @State var targetTitle = ""                 // 窗口标题（聊天对象、网页、文件名）
    @State var targetStyle = "normal"           // chat / code / normal
    @State var targetAdmin = false              // 前台是管理员窗口，电脑现在是普通身份：打不进去
    @State var pcAdmin = ""                     // 电脑身份：on 管理员 / off 普通（能直接切）/ setup 普通（要先在电脑上点一次"是"）
    @State var adminSwitching = false
    @State var screenImage: UIImage?            // 电脑屏幕截图（看屏幕）
    @State var screenTime = Date()
    @State var showScreen = false
    @State var shotLoading = false
    @State var pcVersion: Int?                  // 电脑端版本号；连上 3 秒没报 = 老电脑端（0）
    @State var everConnected = false            // 这次打开后连上过：断线时留在说话页显示「正在重连…」
    @State var justLinked = false               // 断线后刚连回来：顶部胶囊亮一下绿色「已连上」
    @State var showSettings = false
    @State var showHelp = false                 // 设置里的「使用帮助」
    @State var showScanner = false
    @State var confirmDisconnect = false
    @State var showPhrases = false
    @AppStorage("seenPadTip") var seenPadTip = false   // 说话板用法演示看过了
    @AppStorage("appearance") var appearance = "dark"
    @AppStorage("keysTop") var keysTop = "undo,snip,backspace,enter"   // 上面一排四个键
    @AppStorage("keysSide") var keysSide = "copy,paste"               // 说话板左边两个键
    @AppStorage("phrases") var phrasesData = ""                        // 常用短语（JSON）
    @State var toast: String?

    // 状态颜色
    @State var lastSent = ""                    // 刚打到电脑上的这句（绿色时显示）
    @State var showSent = false
    @State var sentToken = 0

    // 说话板：按住说话、松开结束；轻点一直听，再点结束
    @State var pressStart: Date?
    @State var pressWasRunning = false
    @State var rippleAt: CGPoint?                // 手指按下的位置：波纹从这里漾开
    @State var rippleID = 0

    // 历史：点一下选中并复制
    @State var selectedID: UUID?
    @State var openFixIDs: Set<UUID> = []       // 点开看纠正前样子的句子

    // 输入框打字：打的字实时同步到电脑
    @State var typing = false
    @State var draft = ""
    @State var synced = ""                      // 已经打到电脑上的这段
    @State var editingID: UUID?                 // 正在改的那句（只有最后一句能改）
    /// 最后一句后面电脑上没再按过键，改它时可以退格替换
    @State var tailIntact = false

    // 手机剪贴板有新内容
    @State var clipAvailable = false
    @State var clipText = ""                    // 剪贴板里的字（预览用）
    @State var remapKey: String? = nil          // 按住某个键 10 秒：要换成别的键的是哪个（"top0"、"side1"）
    @State var clipReadCount = -1               // 这次的剪贴板已经读过了，别反复读（每读一次 iOS 可能问一次）
    @AppStorage("clipPreview") var clipPreview = true
    @State var phoneLatest: Int?                // 最新手机安装包的版本号（电脑告诉的）
    @State var pcClip = ""                      // 电脑上刚复制的文字（S B），显示在剪贴板那一栏
    // 发照片、文件给电脑
    @State var showPhotoPicker = false
    @State var showFileImporter = false
    @State var photoItems: [PhotosPickerItem] = []
    @State var upload: (name: String, progress: Double)?   // 正在发的文件和进度

    // 截屏：点一次开始框选截图，再点一次退出截图（Esc）
    @State var snipping = false
    @State var snipToken = 0

    var body: some View {
        ZStack {
            Palette.bg.ignoresSafeArea()
            if showTalk { talkView } else { connectView }
            if Demo.on && Demo.shot == "icons" { IconGallery() }   // 截图用：候选图标对比
            if Demo.on && Demo.shot == "styles" { StyleGallery() }  // 截图用：按键画法对比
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
            if micRunning { haltMic() }               // 灵动岛 / 锁屏上点了「结束」：马上停
        }
        .onReceive(recorder.meter.$level) { v in if usePC { island.update(level: v) } }
        .onReceive(speech.meter.$level) { v in if !usePC { island.update(level: v) } }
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
                if everConnected {   // 断了又连回来
                    justLinked = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { justLinked = false }
                }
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

    var showTalk: Bool { link.isConnected || (everConnected && link.reconnecting) }

    func setup() {
        if Demo.on { demoSetup(); return }   // 云端模拟器截图用，手机上不会走到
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
            haltMic()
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
            if micRunning { haltMic() } else { startMic() }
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
}
