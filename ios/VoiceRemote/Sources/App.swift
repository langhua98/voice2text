import SwiftUI

@main
struct VoiceRemoteApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @StateObject private var link = Link()
    @StateObject private var speech = Speech()
    @AppStorage("code") private var code = ""
    @AppStorage("manualHost") private var manualHost = ""
    @AppStorage("realtime") private var realtime = true
    @AppStorage("onDevice") private var onDevice = true
    @State private var history: [String] = []
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            Group {
                if link.isConnected { talkView } else { connectView }
            }
            .navigationTitle("语音输入到电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if link.isConnected {
                    Button("断开") { speech.stop(); link.disconnect() }
                }
            }
        }
        .onAppear(perform: setup)
        .onChange(of: phase) { p in
            if p == .active { link.resume() }
            if p == .background { speech.stop() }   // 进后台苹果不让继续录音
        }
        .onChange(of: link.isConnected) { ok in if !ok { speech.stop() } }
        .onChange(of: onDevice) { v in speech.preferOnDevice = v }
    }

    private func setup() {
        speech.preferOnDevice = onDevice
        speech.onPartial = { t in
            if UserDefaults.standard.object(forKey: "realtime") as? Bool ?? true { link.partial(t) }
        }
        speech.onFinal = { t in
            link.final(t)
            history.append(t)
        }
        link.startBrowsing()
        link.autoConnect()
    }

    // MARK: 连接页
    private var connectView: some View {
        Form {
            Section {
                TextField("电脑上显示的 6 位数字", text: $code)
                    .keyboardType(.numberPad)
                    .font(.title3.monospacedDigit())
                    .onChange(of: code) { v in code = String(v.filter(\.isNumber).prefix(6)) }
            } header: { Text("配对码") } footer: {
                Text("在电脑的「语音转文字」窗口点右上角手机图标就能看到。")
            }

            Section("同一个 WiFi 里的电脑") {
                if link.computers.isEmpty {
                    HStack { ProgressView(); Text("正在找电脑…").foregroundStyle(.secondary) }
                }
                ForEach(link.computers, id: \.self) { name in
                    Button {
                        link.connect(computer: name, code: code)
                    } label: {
                        Label(name, systemImage: "desktopcomputer")
                    }
                    .disabled(code.count != 6)
                }
            }

            Section {
                TextField("例如 192.168.1.183", text: $manualHost)
                    .keyboardType(.decimalPad)
                Button("连接这个地址") { link.connect(host: manualHost, code: code) }
                    .disabled(code.count != 6 || manualHost.isEmpty)
            } header: { Text("找不到？手动填电脑 IP") }

            if case .connecting = link.state {
                Section { HStack { ProgressView(); Text("正在连接…") } }
            }
            if case let .failed(why) = link.state {
                Section { Text(why).foregroundStyle(.red) }
            }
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
                        ForEach(Array(history.enumerated()), id: \.offset) { _, line in
                            Text(line).foregroundStyle(.secondary)
                        }
                        Text(speech.current.isEmpty ? (speech.running ? "在听，说吧…" : "点下面的话筒开始说话") : speech.current)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(speech.current.isEmpty ? .tertiary : .primary)
                            .id("now")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .onChange(of: speech.current) { _ in proxy.scrollTo("now", anchor: .bottom) }
                .onChange(of: history.count) { _ in proxy.scrollTo("now", anchor: .bottom) }
            }

            if let e = speech.error {
                Text(e).font(.footnote).foregroundStyle(.red).padding(.horizontal)
            }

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
                keyButton("退格", "delete.left") { link.key("backspace") }
                keyButton("空格", "space") { link.key("space") }
                keyButton("回车", "return") { link.key("enter") }
            }
            .padding(.horizontal)
            .padding(.top, 8)

            Button { speech.toggle() } label: {
                Image(systemName: speech.running ? "stop.fill" : "mic.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 88, height: 88)
                    .background(Circle().fill(speech.running ? Color.red : Color.indigo))
                    .shadow(color: (speech.running ? Color.red : Color.indigo).opacity(0.4), radius: 10, y: 4)
            }
            .padding(.vertical, 18)
        }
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
            link.backspace(last.unicodeScalars.count)
        }
    }
}
