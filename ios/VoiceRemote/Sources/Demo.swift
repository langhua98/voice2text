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
                recorder.running = true
                recorder.meter.level = 0.55
                pcCurrent = "下周三下午我们再碰一下"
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
