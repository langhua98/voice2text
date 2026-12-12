import Foundation
import WatchConnectivity

/// 手机这边接 Apple Watch：手表上说的话、按的键转给电脑。
/// 电脑还没连上时先存着，连上后补发。
final class WatchBridge: NSObject, WCSessionDelegate {
    /// 返回 false 表示现在发不了（电脑没连上），会存起来稍后补发
    var onText: (String) -> Bool = { _ in false }
    var onKey: (String) -> Bool = { _ in false }
    /// 有手表消息但电脑没连上：试着重连
    var onWake: () -> Void = {}

    private var pending: [[String: Any]] = []

    func start() {
        guard WCSession.isSupported() else { return }
        let s = WCSession.default
        s.delegate = self
        s.activate()
    }

    /// 电脑连上了：把存着的补发出去
    func flush() {
        let q = pending
        pending = []
        for m in q where !handle(m) { pending.append(m) }
    }

    private func handle(_ m: [String: Any]) -> Bool {
        if let t = m["text"] as? String {
            let x = t.trimmingCharacters(in: .whitespacesAndNewlines)
            return x.isEmpty ? true : onText(x)
        }
        if let k = m["key"] as? String { return onKey(k) }
        return true
    }

    private func receive(_ m: [String: Any], reply: (([String: Any]) -> Void)?) {
        DispatchQueue.main.async {
            if self.handle(m) {
                reply?(["ok": true])
            } else {
                self.pending.append(m)
                if self.pending.count > 50 { self.pending.removeFirst() }
                self.onWake()
                reply?(["ok": false, "why": "电脑还没连上，连上后补发"])
            }
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        receive(message, reply: replyHandler)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        receive(message, reply: nil)
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        receive(userInfo, reply: nil)
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {}
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}
