import SwiftUI
import UIKit

@main
struct VoiceRemoteApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// 历史记录里的一句话
struct Line: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    var sid: Int? = nil        // 电脑识别时电脑给的编号，AI 纠错按它替换
    var fixed: Bool? = nil     // 被 AI 纠错过
}

struct ContentView: View {
    @StateObject private var link = Link()
    @StateObject private var speech = Speech()          // 手机识别（苹果语音识别，备用）
    @StateObject private var recorder = Recorder()      // 电脑识别：只收音发给电脑
    @AppStorage("engine") private var engine = "pc"     // pc = 电脑识别（默认）；phone = 手机识别
    @State private var pcCurrent = ""                   // 电脑识别时正在说的这句（S P）
    @State private var serverError: String?             // 电脑发来的出错提示（S E）
    @State private var flashIDs: Set<UUID> = []         // 刚被 AI 纠错的句子，短暂高亮
    @AppStorage("realtime") private var realtime = true
    @AppStorage("onDevice") private var onDevice = true
    @AppStorage("silence") private var silence = 1.0     // 停顿多少秒算一句话说完
    @State private var showSettings = false
    @State private var history: [Line] = ContentView.loadHistory()
    @State private var showScanner = false
    @State private var confirmDisconnect = false
    @Environment(\.scenePhase) private var phase

    // 下方输入框
    @State private var draft = ""
    @State private var editingID: UUID?          // 正在改的那句（只有最后一句能在电脑上直接替换）
    @FocusState private var inputFocused: Bool
    /// 最后一句后面电脑上没再按过键，改它时可以退格替换
    @State private var tailIntact = false
    @State private var toast: String?

    var body: some View {
        NavigationStack {
            Group {
                if link.isConnected { talkView } else { connectView }
            }
            .navigationTitle("语音输入到电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if link.isConnected {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button { showSettings = true } label: { Image(systemName: "gearshape") }
                            .accessibilityLabel("设置")
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("断开") { confirmDisconnect = true }
                    }
                }
            }
            .sheet(isPresented: $showSettings) { settingsView }
            .confirmationDialog("断开后要重新扫码才能连上", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("断开", role: .destructive) { stopMic(); link.disconnect() }
                Button("取消", role: .cancel) {}
            }
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 60)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .onAppear(perform: setup)
        .onOpenURL { url in   // 用系统相机扫码打开 App
            stopMic()
            showScanner = false
            link.connect(url: url)
        }
        .onChange(of: phase) { p in
            if p == .active { link.resume() }
            if p == .background { stopMic() }   // 进后台苹果不让继续录音
        }
        .onChange(of: link.isConnected) { ok in
            if !ok { stopMic(); pcCurrent = ""; inputFocused = false }
        }
        .onChange(of: onDevice) { v in speech.preferOnDevice = v }
        .onChange(of: silence) { v in speech.silence = v }
        .onChange(of: engine) { _ in stopMic(); pcCurrent = ""; serverError = nil }
        .onChange(of: history) { h in ContentView.saveHistory(h) }
    }

    private func setup() {
        speech.preferOnDevice = onDevice
        speech.silence = silence
        speech.onPartial = { t in
            if UserDefaults.standard.object(forKey: "realtime") as? Bool ?? true { link.partial(t) }
        }
        speech.onFinal = { t in
            link.final(t)
            history.append(Line(text: t))
            tailIntact = true
        }
        // 电脑识别：声音发给电脑，电脑回识别结果
        recorder.onStart = { serverError = nil; link.audioStart() }
        recorder.onChunk = { pcm in link.audio(pcm) }
        recorder.onStop = { link.audioStop() }
        link.onMessage = { m in handleServer(m) }
        link.autoConnect()   // 上次扫过码的，直接连
    }

    // MARK: 连接页（扫码）
    private var connectView: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 80))
                .foregroundStyle(.indigo)
            Text("在电脑的「语音转文字」窗口点右上角手机图标，会显示一个二维码")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button { showScanner = true } label: {
                Label("扫码连接", systemImage: "qrcode.viewfinder")
                    .font(.title2.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 64)
            }
            .buttonStyle(.borderedProminent)
            .tint(.indigo)
            .padding(.horizontal, 32)

            Text("也可以直接用 iPhone 相机扫电脑上的二维码")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if case .connecting = link.state {
                HStack { ProgressView(); Text("正在连接…") }
            }
            if case let .failed(why) = link.state {
                Text(why)
                    .foregroundStyle(.red)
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
            if case let .connected(pc) = link.state {
                Label("已连接 \(pc) · 文字会打到电脑光标处", systemImage: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.green)
                    .padding(.vertical, 6)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(history) { line in historyRow(line) }
                        Text(currentText.isEmpty ? (micRunning ? "在听，说吧…" : placeholder) : currentText)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(currentText.isEmpty ? HierarchicalShapeStyle.tertiary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("now")
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: currentText) { _ in proxy.scrollTo("now", anchor: .bottom) }
                .onChange(of: history.count) { _ in withAnimation { proxy.scrollTo("now", anchor: .bottom) } }
                .onChange(of: inputFocused) { f in
                    if f { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { proxy.scrollTo("now", anchor: .bottom) } }
                }
            }

            if let e = micError {
                Text(e).font(.footnote).foregroundStyle(.red).padding(.horizontal)
            }

            inputBar
                .padding(.horizontal)
                .padding(.vertical, 8)

            // 打字的时候把下面的按钮收起来，给键盘和记录腾地方
            if !inputFocused {
                HStack(spacing: 8) {
                    keyButton("复制", "doc.on.doc") { pressKey("copy") }
                    keyButton("粘贴", "doc.on.clipboard") { pressKey("paste") }
                    keyButton("空格", "space") { pressKey("space") }
                }
                .padding(.horizontal)

                // 截屏 · 话筒 · 撤销
                HStack {
                    roundButton("截屏", "camera.viewfinder") { pressKey("screenshot") }
                    Spacer()
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        toggleMic()
                    } label: {
                        Image(systemName: micRunning ? "stop.fill" : "mic.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 76, height: 76)
                            .background(Circle().fill(micRunning ? Color.red : Color.indigo))
                            .shadow(color: (micRunning ? Color.red : Color.indigo).opacity(0.4), radius: 10, y: 4)
                    }
                    .accessibilityLabel(micRunning ? "停止说话" : "开始说话")
                    Spacer()
                    roundButton("撤销", "arrow.uturn.backward") { undo() }
                }
                .padding(.horizontal, 32)
                .padding(.top, 14)
                .padding(.bottom, 10)
            }
        }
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
                    Text("复制、粘贴按的是电脑上的 Ctrl+C、Ctrl+V；截屏按的是 Win+Shift+S（框选截图）。输入框左边是电脑退格，右边没字时是电脑回车、有字时是发送。")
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

    private var placeholder: String {
        history.isEmpty ? "点下面的话筒开始说话" : "点话筒接着说；点上面的字可以复制，点最后一句可以改"
    }

    // MARK: 历史记录：点一下复制（最后一句是改），长按有更多选项
    private func historyRow(_ line: Line) -> some View {
        let isLast = line.id == history.last?.id
        let editing = line.id == editingID
        let flashing = flashIDs.contains(line.id)
        return (Text(line.text) + Text(line.fixed == true ? " ✦" : "").font(.caption).foregroundColor(.orange))
            .foregroundStyle(editing ? Color.accentColor : flashing ? Color.orange : .secondary)
            .padding(.vertical, flashing ? 2 : 0)
            .background(flashing ? Color.orange.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .animation(.easeInOut(duration: 0.3), value: flashing)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                if isLast { beginEdit(line) } else { copy(line.text, "已复制") }
            }
            .contextMenu {
                Button { copy(line.text, "已复制") } label: { Label("复制", systemImage: "doc.on.doc") }
                Button { beginEdit(line) } label: {
                    Label(isLast && tailIntact ? "修改（电脑上替换这句）" : "修改后重新发送", systemImage: "pencil")
                }
                Button { sendText(line.text) } label: { Label("再发一次到电脑", systemImage: "arrow.up.circle") }
                Button(role: .destructive) { history.removeAll { $0.id == line.id } } label: {
                    Label("从记录里删掉", systemImage: "trash")
                }
            }
    }

    // MARK: 下方输入框：只有点它的时候才弹系统键盘
    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if editingID != nil {
                HStack {
                    Text(canReplace ? "正在改上一句，发送后电脑上会直接替换" : "改好后作为新的一句发到电脑")
                    Spacer()
                    Button("取消") { cancelEdit() }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                // 左边：电脑上退格
                Button { pressKey("backspace") } label: {
                    Image(systemName: "delete.left.fill").font(.system(size: 22))
                        .frame(width: 40, height: 40)
                }
                .accessibilityLabel("电脑上退格")

                TextField("识别错了点这里用键盘改，也可以直接打字", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
                    .onChange(of: draft) { v in
                        // 多行输入框里按「发送」会变成换行：当成发送
                        if v.contains("\n") {
                            draft = v.replacingOccurrences(of: "\n", with: "")
                            submitDraft()
                        }
                    }
                    .onChange(of: inputFocused) { f in if f { stopMic() } }   // 打字时先停掉录音

                // 右边：有字就发送这段字，没字就是电脑上的回车
                let hasDraft = !draft.trimmingCharacters(in: .whitespaces).isEmpty
                Button {
                    if hasDraft { submitDraft() } else { pressKey("enter") }
                } label: {
                    Image(systemName: hasDraft ? "arrow.up.circle.fill" : "return")
                        .font(.system(size: hasDraft ? 34 : 22, weight: .semibold))
                        .frame(width: 40, height: 40)
                }
                .accessibilityLabel(hasDraft ? "发送到电脑" : "电脑上回车")
            }
        }
    }

    private var canReplace: Bool { editingID != nil && editingID == history.last?.id && tailIntact }

    private func beginEdit(_ line: Line) {
        stopMic()
        editingID = line.id
        draft = line.text
        inputFocused = true
    }

    private func cancelEdit() {
        editingID = nil
        draft = ""
        inputFocused = false
    }

    private func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if canReplace, let i = history.indices.last {
            // 只退格改动的部分，再补上新字
            let old = Array(history[i].text.unicodeScalars), new = Array(text.unicodeScalars)
            var n = 0
            while n < min(old.count, new.count) && old[n] == new[n] { n += 1 }
            link.backspace(old.count - n)
            var rest = String.UnicodeScalarView()
            rest.append(contentsOf: new[n...])
            if !rest.isEmpty { link.final(String(rest)) }
            history[i].text = text
            history[i].sid = nil      // 自己改过了，之后电脑的纠错不再覆盖它
            showToast("已改好")
        } else {
            sendText(text)
        }
        editingID = nil
        draft = ""
        inputFocused = false
    }

    private func sendText(_ text: String) {
        link.final(text)
        history.append(Line(text: text))
        tailIntact = true
    }

    private func pressKey(_ name: String) {
        link.key(name)
        tailIntact = false   // 电脑上光标后面多了别的，不能再退格替换上一句
    }

    private func copy(_ text: String, _ msg: String) {
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast(msg)
    }

    private func showToast(_ msg: String) {
        toast = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if toast == msg { toast = nil } }
    }

    private func clearHistory() {
        history.removeAll()
        cancelEdit()
        tailIntact = false
    }

    /// 话筒两边的小圆按钮
    private func roundButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 20))
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color(.secondarySystemBackground)))
                Text(title).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(title)
    }

    private func keyButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 17))
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
    }

    // MARK: 两种识别方式
    private var usePC: Bool { engine != "phone" }
    private var micRunning: Bool { usePC ? recorder.running : speech.running }
    private var currentText: String { usePC ? pcCurrent : speech.current }
    private var micError: String? { usePC ? (recorder.error ?? serverError) : speech.error }

    private func toggleMic() {
        if usePC { recorder.toggle() } else { speech.toggle() }
    }

    private func stopMic() {
        recorder.stop()
        speech.stop()
    }

    /// 电脑识别的结果
    private func handleServer(_ m: Link.ServerMessage) {
        switch m {
        case .partial(let t):
            pcCurrent = t
            serverError = nil
        case .final(let id, let t):
            pcCurrent = ""
            serverError = nil
            if !t.isEmpty {
                history.append(Line(text: t, sid: id))
                tailIntact = true
            }
        case .corrected(let id, let t):
            guard let i = history.lastIndex(where: { $0.sid == id }), history[i].text != t else { return }
            let old = history[i].text
            history[i].text = t
            history[i].fixed = true
            let uid = history[i].id
            if editingID == uid && draft == old { draft = t }   // 正在改这句但还没动：换成纠错后的
            flashIDs.insert(uid)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { flashIDs.remove(uid) }
        case .error(let e):
            serverError = e
            recorder.stop()
        }
    }

    /// 正在说的那句没说完：整句撤掉；否则删掉上一句打出去的字
    private func undo() {
        if !currentText.isEmpty {
            if usePC {
                pcCurrent = ""            // 电脑丢掉这句并删掉已打的字
            } else {
                speech.dropSentence()
            }
            link.cancelSentence()
        } else if let last = history.popLast() {
            link.backspace(last.text.unicodeScalars.count)
            if last.id == editingID { cancelEdit() }
        }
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
