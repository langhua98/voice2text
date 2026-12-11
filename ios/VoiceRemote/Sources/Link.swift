import Foundation
import Network
import UIKit

/// 和电脑上「语音转文字.exe」的连接：Bonjour 自动发现 + TCP 一行一条命令
final class Link: ObservableObject {
    enum State: Equatable {
        case idle
        case connecting
        case connected(String)   // 电脑名
        case failed(String)      // 原因
    }

    static let port: UInt16 = 47890

    @Published var state: State = .idle
    @Published var computers: [String] = []   // 局域网里找到的电脑

    private var endpoints: [String: NWEndpoint] = [:]
    private var browser: NWBrowser?
    private var conn: NWConnection?
    private var buffer = Data()
    private var pingTimer: Timer?
    private var target: (endpoint: NWEndpoint, code: String)?
    private var wantConnected = false

    var isConnected: Bool { if case .connected = state { return true } else { return false } }

    // MARK: 找电脑
    func startBrowsing() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_voice2text._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            self?.update(results)
        }
        b.start(queue: .main)
        browser = b
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var map: [String: NWEndpoint] = [:]
        for r in results {
            if case let .service(name, _, _, _) = r.endpoint { map[name] = r.endpoint }
        }
        endpoints = map
        computers = map.keys.sorted()
        // 上次连过的电脑出现了，自动连上
        let d = UserDefaults.standard
        if !wantConnected, d.string(forKey: "lastHost") == nil,
           let last = d.string(forKey: "lastComputer"), let ep = map[last],
           let code = d.string(forKey: "code"), code.count == 6 {
            open(ep, code)
        }
    }

    // MARK: 连接
    func connect(computer: String, code: String) {
        guard let ep = endpoints[computer] else { return }
        UserDefaults.standard.set(computer, forKey: "lastComputer")
        UserDefaults.standard.removeObject(forKey: "lastHost")
        open(ep, code)
    }

    func connect(host: String, code: String) {
        let h = host.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty, let port = NWEndpoint.Port(rawValue: Link.port) else { return }
        UserDefaults.standard.set(h, forKey: "lastHost")
        open(.hostPort(host: NWEndpoint.Host(h), port: port), code)
    }

    /// App 启动时：上次是手动填 IP 的，直接连
    func autoConnect() {
        let d = UserDefaults.standard
        if let h = d.string(forKey: "lastHost"), let code = d.string(forKey: "code"), code.count == 6 {
            connect(host: h, code: code)
        }
    }

    /// 从后台回来：断了就重连
    func resume() {
        if wantConnected, !isConnected, let t = target { open(t.endpoint, t.code) }
    }

    func disconnect() {
        wantConnected = false
        UserDefaults.standard.removeObject(forKey: "lastComputer")
        UserDefaults.standard.removeObject(forKey: "lastHost")
        close()
        state = .idle
    }

    private func open(_ ep: NWEndpoint, _ code: String) {
        close()
        target = (ep, code)
        wantConnected = true
        state = .connecting
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 5
        }
        let c = NWConnection(to: ep, using: params)
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c, c === self.conn else { return }
            switch st {
            case .ready:
                self.write("HELLO \(code) \(Link.escape(UIDevice.current.name))")
                self.receive(on: c)
            case .failed(let e):
                self.lost("连接失败：\(e.localizedDescription)")
            case .waiting(let e):
                self.lost("连不上电脑：\(e.localizedDescription)")
            default:
                break
            }
        }
        conn = c
        c.start(queue: .main)
    }

    private func close() {
        pingTimer?.invalidate()
        pingTimer = nil
        conn?.cancel()
        conn = nil
        buffer = Data()
    }

    private func lost(_ why: String) {
        close()
        guard wantConnected else { return }
        state = .failed(why + "，正在重连…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.wantConnected, self.conn == nil, let t = self.target else { return }
            self.open(t.endpoint, t.code)
        }
    }

    private func receive(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, err in
            guard let self, c === self.conn else { return }
            if let data { self.buffer.append(data); self.readLines() }
            if done || err != nil { self.lost("电脑断开了"); return }
            self.receive(on: c)
        }
    }

    private func readLines() {
        while let i = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...i)
            if line.hasPrefix("OK") {
                state = .connected(String(line.dropFirst(3)))
                pingTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                    self?.write("PING")
                }
            } else if line.hasPrefix("ERR") {
                wantConnected = false
                close()
                state = .failed(String(line.dropFirst(4)))
                return
            }
        }
    }

    // MARK: 发命令
    /// 识别中的整句（会不断变化）
    func partial(_ text: String) { send("P " + Link.escape(text)) }
    /// 这句话说完了
    func final(_ text: String) { send("F " + Link.escape(text)) }
    /// 撤掉这句话已经打上去的字
    func cancelSentence() { send("X") }
    /// 连按 n 次退格
    func backspace(_ n: Int) { if n > 0 { send("D \(n)") } }
    /// enter / backspace / space / tab
    func key(_ name: String) { send("K " + name) }

    private func send(_ line: String) {
        guard isConnected else { return }
        write(line)
    }

    private func write(_ line: String) {
        conn?.send(content: (line + "\n").data(using: .utf8), completion: .contentProcessed { _ in })
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}
