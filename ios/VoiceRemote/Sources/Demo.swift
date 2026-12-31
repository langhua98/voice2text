import SwiftUI

/// 演示模式：只在云端模拟器截图时用（启动参数带 -demo）。手机上正常打开不会走到这里。
/// 装作已经连上电脑，填几句示例记录；-shot 决定截哪个画面。
enum Demo {
    static let args = ProcessInfo.processInfo.arguments
    static var on: Bool { args.contains("-demo") }
    /// -shot 后面那个词：talk（默认）/ settings / pcclip / clip / phrases / empty / listen / settings-bottom / help
    static var shot: String {
        if let i = args.firstIndex(of: "-shot"), i + 1 < args.count { return args[i + 1] }
        return "talk"
    }
}

extension ContentView {
    func demoSetup() {
        let now = Date().timeIntervalSince1970
        history = [
            Line(text: "明天上午十点开会，记得带上周的报表。", t: now - 3900),
            Line(text: "好的，我等下发给你。", t: now - 3880),
            Line(text: "这个功能下周三之前能做完吗？", t: now - 600, orig: "这个功能下周三之前能做玩吗？"),
            Line(text: "会议纪要.docx", t: now - 420, kind: "file"),
            Line(text: "收到，谢谢！", t: now - 300, count: 2),
            Line(text: "我们晚上七点在公司楼下见，不见不散。", t: now - 40),
        ]
        history[2].fixed = true
        seenPadTip = true
        everConnected = true
        pcName = "书房电脑"
        targetApp = "微信"
        targetTitle = "文件传输助手"
        targetStyle = "chat"
        pcAdmin = "off"
        link.rtt = 0.04
        link.state = .connected("书房电脑")
        switch Demo.shot {
        case "settings", "settings-bottom": DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { showSettings = true }
        case "help":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { showSettings = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { showHelp = true }
        case "phrases": DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { showPhrases = true }
        case "pcclip": pcClip = "https://github.com/langhua98/voice2text"
        case "clip": DispatchQueue.main.asyncAfter(deadline: .now() + 1) { clipText = "地址：纽约第五大道 350 号"; clipAvailable = true }
        case "empty": history = []
        case "listen":   // 一直在听：说话板变红，输入框里是说到一半的字
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                speech.running = true
                speech.meter.level = 0.55
                speech.current = "下周三下午我们再碰一下"
            }
        default: break
        }
    }
}

/// 截图用：把候选图标做成真实键帽摆出来，方便挑（-shot icons）
struct IconGallery: View {
    private let rows: [(String, [String])] = [
        ("复制", ["doc.on.doc", "doc.on.doc.fill", "square.on.square", "plus.square.on.square", "rectangle.on.rectangle"]),
        ("粘贴", ["doc.on.clipboard", "doc.on.clipboard.fill", "clipboard", "list.clipboard", "arrow.down.doc"]),
        ("全选", ["selection.pin.in.out", "square.dashed.inset.filled", "character.textbox", "checkmark.rectangle", "text.badge.checkmark"]),
    ]

    var body: some View {
        ZStack {
            Palette.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 26) {
                ForEach(rows, id: \.0) { title, icons in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(title).font(.system(size: 17, weight: .bold)).foregroundStyle(Palette.fg)
                        HStack(spacing: 10) {
                            ForEach(Array(icons.enumerated()), id: \.offset) { i, name in
                                Button {} label: {
                                    VStack(spacing: 4) {
                                        Image(systemName: name).font(.system(size: 25, weight: .medium))
                                        Text("\(i + 1)").font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(Palette.fg.opacity(0.7))
                                    }
                                    .foregroundStyle(Palette.fg)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 86)
                                }
                                .buttonStyle(KeyCap(radius: 20))
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }
}

/// 截图用：同样三个键（复制、粘贴、全选）换 5 种完全不同的画法（-shot styles）
struct StyleGallery: View {
    private let names = ["复制", "粘贴", "全选"]

    var body: some View {
        ZStack {
            Palette.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 18) {
                row("A  纯文字") { i in
                    Text(names[i]).font(.system(size: 22, weight: .bold)).foregroundStyle(Palette.fg)
                }
                row("B  快捷键") { i in
                    VStack(spacing: 5) {
                        Text(["Ctrl C", "Ctrl V", "Ctrl A"][i])
                            .font(.system(size: 19, weight: .bold, design: .rounded))
                            .foregroundStyle(Palette.fg)
                        Text(names[i]).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.fg.opacity(0.6))
                    }
                }
                row("C  彩色图标") { i in
                    VStack(spacing: 5) {
                        Image(systemName: ["square.on.square", "list.clipboard", "character.textbox"][i])
                            .font(.system(size: 25, weight: .semibold))
                            .foregroundStyle([Palette.blue, Palette.green, Color.orange][i])
                        Text(names[i]).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.fg.opacity(0.7))
                    }
                }
                row("D  彩色圆底") { i in
                    VStack(spacing: 6) {
                        Image(systemName: ["square.on.square.fill", "list.clipboard.fill", "character.textbox"][i])
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill([Palette.blue, Palette.green, Color.orange][i].gradient))
                        Text(names[i]).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.fg.opacity(0.7))
                    }
                }
                row("E  自己画的") { i in
                    VStack(spacing: 6) {
                        drawn(i).frame(width: 34, height: 34)
                        Text(names[i]).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.fg.opacity(0.7))
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func row<V: View>(_ title: String, @ViewBuilder _ face: @escaping (Int) -> V) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 15, weight: .bold)).foregroundStyle(Palette.fg.opacity(0.8))
            HStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { i in
                    Button {} label: { face(i).frame(maxWidth: .infinity).frame(height: 76) }
                        .buttonStyle(KeyCap(radius: 20))
                }
            }
        }
    }

    /// 自己画：复制 = 后面一张空的、前面一张蓝的；粘贴 = 一张纸往下落进框里；全选 = 虚线框把几行字全框住
    @ViewBuilder private func drawn(_ i: Int) -> some View {
        let r = RoundedRectangle(cornerRadius: 6, style: .continuous)
        switch i {
        case 0:
            ZStack {
                r.strokeBorder(Palette.fg.opacity(0.75), lineWidth: 2.2).frame(width: 22, height: 22).offset(x: -5, y: -5)
                r.fill(Palette.blue.gradient).frame(width: 22, height: 22).offset(x: 5, y: 5)
            }
        case 1:
            ZStack(alignment: .bottom) {
                r.strokeBorder(Palette.fg.opacity(0.75), lineWidth: 2.2).frame(width: 30, height: 20)
                VStack(spacing: 1) {
                    Image(systemName: "arrow.down").font(.system(size: 13, weight: .heavy)).foregroundStyle(Palette.green)
                    r.fill(Palette.green.gradient).frame(width: 18, height: 10)
                }
                .padding(.bottom, 4)
            }
        default:
            ZStack {
                r.strokeBorder(Palette.fg.opacity(0.75), style: StrokeStyle(lineWidth: 2, dash: [3.5, 2.5])).frame(width: 32, height: 28)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach([18.0, 14, 16], id: \.self) { w in
                        Capsule().fill(Color.orange).frame(width: w, height: 3.5)
                    }
                }
            }
        }
    }
}
