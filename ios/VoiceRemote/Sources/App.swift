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
}

struct ContentView: View {
    @StateObject private var link = Link()
    @StateObject private var speech = Speech()
    @AppStorage("realtime") private var realtime = true
    @AppStorage("onDevice") private var onDevice = true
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
                        Menu {
                            Button { copy(history.map(\.text).joined(separator: "\n"), "已复制全部记录") } label: {
                                Label("复制全部记录", systemImage: "doc.on.doc")
                            }
                            .disabled(history.isEmpty)
                            Button(role: .destructive) { clearHistory() } label: {
                                Label("清空记录", systemImage: "trash")
                            }
                            .disabled(history.isEmpty)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("断开") { confirmDisconnect = true }
                    }
                }
            }
            .confirmationDialog("断开后要重新扫码才能连上", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("断开", role: .destructive) { speech.stop(); link.disconnect() }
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
            speech.stop()
            showScanner = false
            link.connect(url: url)
        }
        .onChange(of: phase) { p in
            if p == .active { link.resume() }
            if p == .background { speech.stop() }   // 进后台苹果不让继续录音
        }
        .onChange(of: link.isConnected) { ok in
            if !ok { speech.stop(); inputFocused = false }
        }
        .onChange(of: onDevice) { v in speech.preferOnDevice = v }
        .onChange(of: history) { h in ContentView.saveHistory(h) }
    }

    private func setup() {
        speech.preferOnDevice = onDevice
        speech.onPartial = { t in
            if UserDefaults.standard.object(forKey: "realtime") as? Bool ?? true { link.partial(t) }
        }
        speech.onFinal = { t in
            link.final(t)
            history.append(Line(text: t))
            tailIntact = true
        }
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
                        Text(speech.current.isEmpty ? (speech.running ? "在听，说吧…" : placeholder) : speech.current)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(speech.current.isEmpty ? HierarchicalShapeStyle.tertiary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("now")
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: speech.current) { _ in proxy.scrollTo("now", anchor: .bottom) }
                .onChange(of: history.count) { _ in withAnimation { proxy.scrollTo("now", anchor: .bottom) } }
                .onChange(of: inputFocused) { f in
                    if f { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { proxy.scrollTo("now", anchor: .bottom) } }
                }
            }

            if let e = speech.error {
                Text(e).font(.footnote).foregroundStyle(.red).padding(.horizontal)
            }

            inputBar
                .padding(.horizontal)
                .padding(.vertical, 8)

            // 打字的时候把下面的按钮收起来，给键盘和记录腾地方
            if !inputFocused {
                HStack {
                    Toggle("实时上屏", isOn: $realtime)
                    if speech.onDeviceSupported {
                        Toggle("离线识别", isOn: $onDevice)
                    }
                }
                .font(.footnote)
                .padding(.horizontal)

                HStack(spacing: 10) {
                    keyButton("撤销上句", "arrow.uturn.backward") { undo() }
                    keyButton("退格", "delete.left") { pressKey("backspace") }
                    keyButton("空格", "space") { pressKey("space") }
                    keyButton("回车", "return") { pressKey("enter") }
                }
                .padding(.horizontal)
                .padding(.top, 8)

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    speech.toggle()
                } label: {
                    Image(systemName: speech.running ? "stop.fill" : "mic.fill")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 88, height: 88)
                        .background(Circle().fill(speech.running ? Color.red : Color.indigo))
                        .shadow(color: (speech.running ? Color.red : Color.indigo).opacity(0.4), radius: 10, y: 4)
                }
                .accessibilityLabel(speech.running ? "停止说话" : "开始说话")
                .padding(.vertical, 18)
            }
        }
    }

    private var placeholder: String {
        history.isEmpty ? "点下面的话筒开始说话" : "点话筒接着说；点上面的字可以复制，点最后一句可以改"
    }

    // MARK: 历史记录：点一下复制（最后一句是改），长按有更多选项
    private func historyRow(_ line: Line) -> some View {
        let isLast = line.id == history.last?.id
        let editing = line.id == editingID
        return Text(line.text)
            .foregroundStyle(editing ? Color.accentColor : .secondary)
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
                    .onChange(of: inputFocused) { f in if f { speech.stop() } }   // 打字时先停掉录音

                if inputFocused || !draft.isEmpty {
                    Button(action: submitDraft) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 34))
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("发送到电脑")
                }
            }
        }
    }

    private var canReplace: Bool { editingID != nil && editingID == history.last?.id && tailIntact }

    private func beginEdit(_ line: Line) {
        speech.stop()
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

    private func keyButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.bordered)
    }

    /// 正在说的那句没说完：整句撤掉；否则删掉上一句打出去的字
    private func undo() {
        if !speech.current.isEmpty {
            speech.dropSentence()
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
