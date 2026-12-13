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
        case target(String, String, String)          // S W：字会打到哪儿（软件、窗口标题、风格）
        case command(String, String)                 // S X：执行了语音命令（命令名、说的话）
        case replaced(String, String, String)        // S R：语音改字（原句、新句、说的话）
        case learned(String)                         // S L：记住了一个词
        case windowAdmin(Bool)                       // S W 第 4 段：前台是管理员窗口，现在打不进去
        case adminState(String)                      // S A：电脑身份 on / off / setup
        case tip(String)                             // S T：电脑发来的提示（不是出错）
        case pcVersion(Int)                          // S V：电脑端版本号（代码提交次数）
        case pcClip(String)                          // S B：电脑上刚复制的文字
        case phoneLatest(Int)                        // S U：最新手机安装包的版本号
        case screen(Data)                            // S I：电脑整个屏幕的截图（JPEG）
    }

    /// 收到电脑识别的消息（主线程）
    var onMessage: (ServerMessage) -> Void = { _ in }

    static let defaultPort: UInt16 = 47890
    static let unreachable = "连不上电脑，确认手机和电脑在同一个 WiFi"
    static let unreachableOut = "连不上电脑：在外面要打开手机上的 Tailscale"

    /// Tailscale 的地址（100.64.0.0/10）：不在同一个 WiFi 也能连
    static func isTailscale(_ h: String) -> Bool {
        let p = h.split(separator: ".").compactMap { Int($0) }
        return p.count == 4 && p[0] == 100 && (64...127).contains(p[1])
    }

    /// 这台电脑有没有 Tailscale 地址（有的话出门也能连）
    var hasRemote: Bool { target?.hosts.contains(where: Link.isTailscale) ?? false }

    @Published var state: State = .idle
    /// 来回一趟要多久（秒），PING 到 PONG；nil = 还不知道。顶部信号点用
    @Published var rtt: Double?
    /// 这次连接走的是 Tailscale（在外面）还是家里局域网。顶部胶囊用
    @Published var remote = false
    private var pingSent: Date?

    private var target: Target?
    private var hostIndex = 0          // 正在试 target.hosts 里的第几个
    private var conn: NWConnection?
    private var buffer = Data()
    private var pingTimer: Timer?
    private var attemptTimeout: DispatchWorkItem?
    private var wantConnected = false
    private var lastRx = Date()        // 最后一次收到电脑消息的时间（判断连接是不是已经死了）
    private var retryWork: DispatchWorkItem?

    // 电脑换了 IP 时在局域网里找它
    private var scanning = false
    private var lastScan = Date.distantPast
    private var probes: [NWConnection] = []
    private var fromScan: Set<String> = []   // 扫出来、还没验证过配对码的 IP

    var isConnected: Bool { if case .connected = state { return true } else { return false } }
    /// 手机里存着配对过的电脑
    var hasSaved: Bool { loadSaved() != nil }
    /// 存着的电脑名
    var savedName: String { UserDefaults.standard.string(forKey: Key.name) ?? "" }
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

    /// 从后台回来：没连着就马上重连；看着连着但可能早断了（电脑关过、睡过），发个 PING 试一下
    func resume() {
        guard wantConnected else {
            autoConnect()
            return
        }
        if !isConnected {
            if !scanning, let t = target { start(t) }
        } else if Date().timeIntervalSince(lastRx) > 4 {
            write("PING")   // 电脑会回 PONG；收不到的话 ping 定时器会判定断线并重连
        }
    }

    /// 断开并忘掉这台电脑，回到扫码页
    func disconnect() {
        wantConnected = false
        clearSaved()
        stopScan()
        close()
        target = nil
        state = .idle
    }

    /// 从第一个 IP 开始逐个试
    private func start(_ t: Target) {
        stopScan()
        close()
        // 连着 WiFi：先试局域网地址（快）；没连 WiFi（在外面用流量）：先试 Tailscale 地址
        var t = t
        let ts = t.hosts.filter(Link.isTailscale), lan = t.hosts.filter { !Link.isTailscale($0) }
        t.hosts = Link.wifiAddress() == nil ? ts + lan : lan + ts
        target = t
        fromScan = []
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
            tcp.connectionTimeout = Link.isTailscale(host) ? 8 : 3   // 走 Tailscale 第一次打通慢一点
        }
        let c = NWConnection(to: .hostPort(host: NWEndpoint.Host(host), port: port), using: params)
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c, c === self.conn else { return }
            switch st {
            case .ready:
                self.remote = Link.isTailscale(host)
                self.write("HELLO \(t.code) \(Link.escape(UIDevice.current.name))")
                self.receive(on: c)
            case .failed, .waiting:
                if self.isConnected { self.lost() } else { self.attemptFailed() }
            default:
                break
            }
        }
        conn = c
        // 3 秒内没收到 OK 就换下一个 IP（Tailscale 等 8 秒）
        let w = DispatchWorkItem { [weak self, weak c] in
            guard let self, let c, c === self.conn, !self.isConnected else { return }
            self.attemptFailed()
        }
        attemptTimeout = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (Link.isTailscale(host) ? 8 : 3), execute: w)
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
        // 记着的 IP 都连不上：可能电脑换了 IP，在局域网里找一找（最多 20 秒找一次）
        if !scanning, Date().timeIntervalSince(lastScan) > 20 {
            startScan()
            return
        }
        if !scanning { state = .failed(unreachableText) }
        scheduleRetry()
    }

    /// 连不上时的提示：没连 WiFi 而电脑有 Tailscale 地址，提示打开 Tailscale
    private var unreachableText: String {
        hasRemote && Link.wifiAddress() == nil ? Link.unreachableOut : Link.unreachable
    }

    /// 连上之后断了：从头重连
    private func lost() {
        close()
        guard wantConnected else { return }
        state = .failed("电脑断开了，正在重连…")
        scheduleRetry()
    }

    private func scheduleRetry(after delay: Double = 2) {
        retryWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.wantConnected, !self.isConnected, !self.scanning,
                  self.conn == nil, self.target != nil else { return }
            self.hostIndex = 0
            self.tryHost()   // 失败原因先留在界面上，连上了再换成「已连接」
        }
        retryWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    // MARK: 在局域网里找电脑（电脑 IP 变了，不用重新扫码）
    /// 本机 WiFi 的 IPv4 地址和子网掩码（主机字节序）
    private static func wifiAddress() -> (ip: UInt32, mask: UInt32)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            guard let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), let nm = a.ifa_netmask,
                  String(cString: a.ifa_name) == "en0" else { continue }
            let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            return (ip, mask)
        }
        return nil
    }

    private static func ipString(_ v: UInt32) -> String {
        "\(v >> 24 & 255).\(v >> 16 & 255).\(v >> 8 & 255).\(v & 255)"
    }

    /// 同一网段里所有开着这个端口的机器都找出来，再逐个用配对码验证（配对码对了才算是这台电脑）
    private func startScan() {
        guard let t = target, let me = Link.wifiAddress(),
              let port = NWEndpoint.Port(rawValue: t.port) else {
            state = .failed(unreachableText)
            scheduleRetry()
            return
        }
        lastScan = Date()
        scanning = true
        state = .failed("正在局域网里找电脑…")
        // 网段太大时只扫手机所在的那 /24 段
        let mask = max(me.mask, 0xFFFF_FF00)
        let net = me.ip & mask
        let count = Int(~mask)   // 不含网络地址和广播地址：1...count-1
        var pending = (1..<max(count, 1)).map { net | UInt32($0) }.filter { $0 != me.ip }.map(Link.ipString)
        pending.removeAll { t.hosts.contains($0) }   // 记着的刚试过了
        var found: [String] = []
        var running = 0

        func finish() {
            guard scanning else { return }
            scanning = false
            stopScan()
            guard wantConnected, var t2 = target else { return }
            let fresh = found.filter { !t2.hosts.contains($0) }
            if fresh.isEmpty {
                state = .failed(unreachableText)
                scheduleRetry()
                return
            }
            hostIndex = t2.hosts.count
            t2.hosts += fresh
            fromScan.formUnion(fresh)
            target = t2
            tryHost()
        }

        func launchNext() {
            guard scanning else { return }
            if pending.isEmpty {
                if running == 0 { finish() }
                return
            }
            let host = pending.removeFirst()
            running += 1
            let params = NWParameters.tcp
            if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                tcp.connectionTimeout = 1
            }
            let c = NWConnection(to: .hostPort(host: NWEndpoint.Host(host), port: port), using: params)
            var done = false
            let end: (Bool) -> Void = { [weak self, weak c] ok in
                guard let self, !done else { return }
                done = true
                if ok { found.append(host) }
                c?.cancel()
                self.probes.removeAll { $0 === c }
                running -= 1
                launchNext()
            }
            c.stateUpdateHandler = { st in
                switch st {
                case .ready: end(true)
                case .failed, .waiting, .cancelled: end(false)
                default: break
                }
            }
            probes.append(c)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { end(false) }
            c.start(queue: .main)
        }

        for _ in 0..<48 { launchNext() }
        if running == 0 { finish() }
    }

    private func stopScan() {
        let ps = probes
        probes = []
        scanning = false
        for p in ps { p.cancel() }
    }

    private func close() {
        retryWork?.cancel()
        retryWork = nil
        attemptTimeout?.cancel()
        attemptTimeout = nil
        pingTimer?.invalidate()
        pingTimer = nil
        pingSent = nil
        rtt = nil
        conn?.cancel()
        conn = nil
        buffer = Data()
    }

    private func receive(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self, c === self.conn else { return }
            if let data { self.lastRx = Date(); self.buffer.append(data); self.readLines() }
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
            if line == "PONG" {
                if let p = pingSent {
                    let r = Date().timeIntervalSince(p)
                    rtt = rtt.map { $0 * 0.6 + r * 0.4 } ?? r   // 平滑一下，别一跳一跳
                    pingSent = nil
                }
            } else if line.hasPrefix("S ") {
                handleServer(line)
            } else if line.hasPrefix("OK") {
                attemptTimeout?.cancel()
                attemptTimeout = nil
                let name = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                // 连上的这个 IP 放到最前面，下次先试它；电脑名也更新一下。扫出来的 IP 验证过了，记下来
                if var t = target, hostIndex < t.hosts.count {
                    let h = t.hosts[hostIndex]
                    t.hosts.removeAll { $0 == h || fromScan.contains($0) }
                    t.hosts.insert(h, at: 0)
                    let ts = t.hosts.filter { Link.isTailscale($0) && $0 != h }
                    t.hosts = Array(t.hosts.filter { !ts.contains($0) }.prefix(6)) + ts   // Tailscale 地址一直留着
                    if !name.isEmpty { t.name = name }
                    hostIndex = 0
                    fromScan = []
                    target = t
                    save(t)
                }
                state = .connected(name.isEmpty ? (target?.name ?? "电脑") : name)
                write("VER \(Link.appVersion)")   // 告诉电脑手机 App 是哪个版本
                lastRx = Date()
                pingTimer?.invalidate()
                pingTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    // 电脑每次都回 PONG：15 秒什么都没收到，说明连接已经断了（电脑关了/睡了/换网了）
                    if Date().timeIntervalSince(self.lastRx) > 15 {
                        self.lost()
                        return
                    }
                    if self.pingSent == nil { self.pingSent = Date() }
                    self.write("PING")
                }
            } else if line.hasPrefix("ERR") {
                let why = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                if let t = target, hostIndex < t.hosts.count, fromScan.contains(t.hosts[hostIndex]) {
                    // 局域网里找到的另一台电脑（配对码对不上）：不是它，试下一个，不能因此忘掉自己的电脑
                    attemptFailed()
                    return
                }
                if why.contains("试错太多") {
                    // 被别的设备猜码连累锁住了：配对信息还是对的，等一会儿再连
                    close()
                    state = .failed(why)
                    scheduleRetry(after: 60)
                    return
                }
                // 配对码真的不对（电脑上点了“换配对码”）：忘掉这台电脑，回扫码页重新扫
                wantConnected = false
                clearSaved()
                close()
                target = nil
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
        case "W", "X", "R":
            let f = String(rest).components(separatedBy: "\t").map(Link.unescape)
            func at(_ i: Int) -> String { i < f.count ? f[i] : "" }
            switch kind {
            case "W":
                onMessage(.target(at(0), at(1), at(2)))
                onMessage(.windowAdmin(at(3) == "admin"))
            case "X": onMessage(.command(at(0), at(1)))
            default: onMessage(.replaced(at(0), at(1), at(2)))
            }
        case "L":
            onMessage(.learned(Link.unescape(String(rest))))
        case "A":
            onMessage(.adminState(String(rest).trimmingCharacters(in: .whitespaces)))
        case "T":
            onMessage(.tip(Link.unescape(String(rest))))
        case "H":
            // 电脑的所有地址（含 Tailscale）：记下来，不用重新扫码，出门也能连
            let got = String(rest).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if var t = target, !got.isEmpty {
                let add = got.filter { !t.hosts.contains($0) }
                if !add.isEmpty {
                    t.hosts += add
                    target = t
                    save(t)
                }
            }
        case "I":
            if let d = Data(base64Encoded: String(rest).trimmingCharacters(in: .whitespaces)) { onMessage(.screen(d)) }
        case "B":
            onMessage(.pcClip(Link.unescape(String(rest))))
        case "U":
            if let v = Int(String(rest).trimmingCharacters(in: .whitespaces)) { onMessage(.phoneLatest(v)) }
        case "V":
            onMessage(.pcVersion(Int(String(rest).trimmingCharacters(in: .whitespaces)) ?? 0))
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
    /// 按了停止：电脑马上停，没识别完的声音不要了，也不再打字、不再改字
    func audioHalt() { send("AUDIO HALT") }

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
    /// 你在手机上改了上一句：电脑从改动里学词
    func learn(old: String, new: String) { send("L " + Link.escape(old) + "\t" + Link.escape(new)) }
    /// 按软件自动调整标点 开/关
    /// 手机 App 版本 = 代码提交次数（云端编译时写进 CFBundleVersion），和电脑端是同一个数
    static let appVersion: Int = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0

    func setAutoStyle(_ on: Bool) { send("CFG style " + (on ? "1" : "0")) }
    /// 电脑切到管理员 / 普通身份（电脑端会重开，连接断一下再自动连回来）
    func setAdmin(_ on: Bool) { send("CFG admin " + (on ? "1" : "0")) }

    /// 要电脑整个屏幕的截图（电脑回 S I）
    func requestScreen() { send("SHOT") }

    private var fileSeq = 0
    /// 发一个文件（照片、文件）给电脑：分成 48KB 一块发，电脑存好后粘贴到当前窗口，回一条 S T。
    /// progress 在主线程回调 0~1；连接断了返回 false
    @discardableResult
    func sendFile(name: String, data: Data, progress: @escaping (Double) -> Void) -> Bool {
        guard isConnected, let c = conn else { return false }
        fileSeq += 1
        let id = fileSeq
        let chunk = 48 * 1024
        let total = max(1, (data.count + chunk - 1) / chunk)
        DispatchQueue.global(qos: .userInitiated).async {
            func line(_ s: String, _ done: (() -> Void)? = nil) {
                c.send(content: (s + "\n").data(using: .utf8), completion: .contentProcessed { _ in done?() })
            }
            line("FB \(id) \(data.count)\t" + Link.escape(name))
            var sent = 0
            var off = 0
            while off < data.count {
                let part = data.subdata(in: off..<min(off + chunk, data.count))
                line("FC \(id) " + part.base64EncodedString()) {
                    DispatchQueue.main.async { sent += 1; progress(Double(sent) / Double(total)) }
                }
                off += chunk
            }
            line("FE \(id)") { DispatchQueue.main.async { progress(1) } }
        }
        return true
    }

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
