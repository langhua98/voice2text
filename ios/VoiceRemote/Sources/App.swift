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
    @AppStorage("realtime") private var realtime = true
    @AppStorage("onDevice") private var onDevice = true
    @State private var history: [String] = []
    @State private var showScanner = false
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
        .onOpenURL { url in   // 用系统相机扫码打开 App
            speech.stop()
            showScanner = false
            link.connect(url: url)
        }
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
