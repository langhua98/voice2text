import Foundation
import Network
import UIKit

/// 和电脑上「语音转文字.exe」的连接：扫电脑上的二维码拿到 IP/端口/配对码，TCP 一行一条命令
/// 二维码内容：v2t://connect?h=192.168.1.183,10.0.0.5&p=47890&c=448564&n=电脑名
final class Link: ObservableObject {
    enum State: Equatable {
        case idle
        case connecting
        case connected(String)   // 电脑名
        case failed(String)      // 原因
    }

    /// 从二维码里解析出来的电脑信息
    struct Target: Equatable {
        var hosts: [String]      // 按优先级排好的 IP
        var port: UInt16
        var code: String         // 6 位配对码
        var name: String         // 电脑名，只用来显示

        /// 解析 v2t://connect?h=...&p=...&c=...&n=...，不对就返回 nil
        init?(url: URL) {
            guard url.scheme?.lowercased() == "v2t",
                  let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            var q: [String: String] = [:]
            for item in comps.queryItems ?? [] { q[item.name] = item.value ?? "" }
            let hosts = (q["h"] ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let code = q["c"] ?? ""
            guard !hosts.isEmpty, code.count == 6, code.allSatisfy(\.isNumber) else { return nil }
            self.init(hosts: hosts, port: UInt16(q["p"] ?? "") ?? Link.defaultPort, code: code, name: q["n"] ?? "")
        }

        init(hosts: [String], port: UInt16, code: String, name: String) {
            self.hosts = hosts
            self.port = port
            self.code = code
            self.name = name
        }
    }

    /// 电脑识别时，电脑发回来的消息
    enum ServerMessage {
        case partial(String)              // S P：正在说的这句
        case final(Int, String)           // S F：这句说完了（已打到电脑上）
        case corrected(Int, String)       // S C：AI 纠错后的这句（电脑上已替换）
        case error(String)                // S E：出错提示
    }

    /// 收到电脑识别的消息（主线程）
    var onMessage: (ServerMessage) -> Void = { _ in }

    static let defaultPort: UInt16 = 47890
    static let unreachable = "连不上电脑，确认手机和电脑在同一个 WiFi"

    @Published var state: State = .idle

    private var target: Target?
    private var hostIndex = 0          // 正在试 target.hosts 里的第几个
    private var conn: NWConnection?
    private var buffer = Data()
    private var pingTimer: Timer?
    private var attemptTimeout: DispatchWorkItem?
    private var wantConnected = false

    var isConnected: Bool { if case .connected = state { return true } else { return false } }
    /// 还记着这台电脑、正在（重新）连：说话页顶部显示「连接中…」
    var reconnecting: Bool { wantConnected && !isConnected }

    // MARK: 保存的电脑信息
    private enum Key {
        static let hosts = "hosts", port = "port", code = "code", name = "pcName"
    }

    private func save(_ t: Target) {
        let d = UserDefaults.standard
        d.set(t.hosts.joined(separator: ","), forKey: Key.hosts)
        d.set(Int(t.port), forKey: Key.port)
        d.set(t.code, forKey: Key.code)
        d.set(t.name, forKey: Key.name)
    }

    private func clearSaved() {
        let d = UserDefaults.standard
        for k in [Key.hosts, Key.port, Key.code, Key.name] { d.removeObject(forKey: k) }
    }

    private func loadSaved() -> Target? {
        let d = UserDefaults.standard
        guard let h = d.string(forKey: Key.hosts), let code = d.string(forKey: Key.code), code.count == 6 else { return nil }
        let hosts = h.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        guard !hosts.isEmpty else { return nil }
        let p = d.integer(forKey: Key.port)
        let port = (1...65535).contains(p) ? UInt16(p) : Link.defaultPort
        return Target(hosts: hosts, port: port, code: code, name: d.string(forKey: Key.name) ?? "")
    }

    // MARK: 连接
    /// 扫到二维码 / 相机打开 App：解析并连接。不是我们的二维码就返回 false
    @discardableResult
    func connect(url: URL) -> Bool {
        guard let t = Target(url: url) else {
            state = .failed("这不是电脑上「语音转文字」的二维码")
            return false
        }
        save(t)
        start(t)
        return true
    }

    /// App 启动时：上次扫过码的，直接连
    func autoConnect() {
        guard !wantConnected, let t = loadSaved() else { return }
        start(t)
    }

    /// 从后台回来：断了就重连
    func resume() {
        if wantConnected, !isConnected, conn == nil, let t = target { start(t) }
    }

    /// 断开并忘掉这台电脑，回到扫码页
    func disconnect() {
        wantConnected = false
        clearSaved()
        close()
        target = nil
        state = .idle
    }

    /// 从第一个 IP 开始逐个试
    private func start(_ t: Target) {
        close()
        target = t
        wantConnected = true
        hostIndex = 0
        state = .connecting
        tryHost()
    }

    private func tryHost() {
        guard let t = target, hostIndex < t.hosts.count, let port = NWEndpoint.Port(rawValue: t.port) else { return }
        close()
        let host = t.hosts[hostIndex]
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 5
            tcp.connectionTimeout = 3
        }
        let c = NWConnection(to: .hostPort(host: NWEndpoint.Host(host), port: port), using: params)
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c, c === self.conn else { return }
            switch st {
            case .ready:
                self.write("HELLO \(t.code) \(Link.escape(UIDevice.current.name))")
                self.receive(on: c)
            case .failed, .waiting:
                self.attemptFailed()
            default:
                break
            }
        }
        conn = c
        // 3 秒内没收到 OK 就换下一个 IP
        let w = DispatchWorkItem { [weak self, weak c] in
            guard let self, let c, c === self.conn, !self.isConnected else { return }
            self.attemptFailed()
        }
        attemptTimeout = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
        c.start(queue: .main)
    }

    /// 还没连上时这个 IP 不行：试下一个；都不行就提示并过一会儿从头再试
    private func attemptFailed() {
        close()
        guard wantConnected, let t = target else { return }
        hostIndex += 1
        if hostIndex < t.hosts.count {
            tryHost()
            return
        }
        state = .failed(Link.unreachable)
        scheduleRetry()
    }

    /// 连上之后断了：从头重连
    private func lost() {
        close()
        guard wantConnected else { return }
        state = .failed("电脑断开了，正在重连…")
        scheduleRetry()
    }

    private func scheduleRetry() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.wantConnected, self.conn == nil, self.target != nil else { return }
            self.hostIndex = 0
            self.tryHost()   // 失败原因先留在界面上，连上了再换成「已连接」
        }
    }

    private func close() {
        attemptTimeout?.cancel()
        attemptTimeout = nil
        pingTimer?.invalidate()
        pingTimer = nil
        conn?.cancel()
        conn = nil
        buffer = Data()
    }

    private func receive(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, err in
            guard let self, c === self.conn else { return }
            if let data { self.buffer.append(data); self.readLines() }
            guard c === self.conn else { return }   // readLines 里可能已经关掉了
            if done || err != nil {
                if self.isConnected { self.lost() } else { self.attemptFailed() }
                return
            }
            self.receive(on: c)
        }
    }

    private func readLines() {
        while let i = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeSubrange(buffer.startIndex...i)
            if line.hasPrefix("S ") {
                handleServer(line)
            } else if line.hasPrefix("OK") {
                attemptTimeout?.cancel()
                attemptTimeout = nil
                // 连上的这个 IP 放到最前面，下次先试它
                if var t = target, hostIndex > 0, hostIndex < t.hosts.count {
                    t.hosts.insert(t.hosts.remove(at: hostIndex), at: 0)
                    hostIndex = 0
                    target = t
                    save(t)
                }
                let name = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                state = .connected(name.isEmpty ? (target?.name ?? "电脑") : name)
                pingTimer?.invalidate()
                pingTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                    self?.write("PING")
                }
            } else if line.hasPrefix("ERR") {
                // 配对码不对等：忘掉这台电脑，回扫码页重新扫
                wantConnected = false
                clearSaved()
                close()
                target = nil
                let why = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                state = .failed(why.isEmpty ? "配对码不对，请重新扫码" : why)
                return
            }
        }
    }

    /// 解析 S P/F/C/E
    private func handleServer(_ line: String) {
        let body = line.dropFirst(2)
        guard let kind = body.first else { return }
        let rest = body.dropFirst().drop(while: { $0 == " " })
        switch kind {
        case "P":
            onMessage(.partial(Link.unescape(String(rest))))
        case "E":
            onMessage(.error(Link.unescape(String(rest))))
        case "F", "C":
            let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = parts.first, let id = Int(first) else { return }
            let text = parts.count > 1 ? Link.unescape(String(parts[1])) : ""
            onMessage(kind == "F" ? .final(id, text) : .corrected(id, text))
        default:
            break
        }
    }

    // MARK: 发命令
    /// 电脑识别：开始发声音
    func audioStart() { send("AUDIO START 16000") }
    /// 一段 16kHz 单声道 Int16 小端 PCM
    func audio(_ pcm: Data) { send("A " + pcm.base64EncodedString()) }
    /// 不说了，电脑把最后一句收尾
    func audioStop() { send("AUDIO STOP") }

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

    /// 和电脑端 _unescape 一样：\\n 是换行，\\x 是 x
    static func unescape(_ s: String) -> String {
        var out = ""
        var it = s.makeIterator()
        while let c = it.next() {
            if c == "\\" {
                if let n = it.next() { out.append(n == "n" ? "\n" : n) } else { out.append(c) }
            } else {
                out.append(c)
            }
        }
        return out
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}
