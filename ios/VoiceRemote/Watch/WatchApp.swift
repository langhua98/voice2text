import SwiftUI
import WatchConnectivity
import WatchKit

/// Apple Watch：抬手说一句，字打到电脑上（经过手机转发）
@main
struct VoiceWatchApp: App {
    var body: some Scene {
        WindowGroup { WatchView() }
    }
}

final class PhoneLink: NSObject, ObservableObject, WCSessionDelegate {
    @Published var status = "点话筒说一句"

    override init() {
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    func send(_ m: [String: Any], label: String) {
        let s = WCSession.default
        guard s.activationState == .activated else {
            status = "手表还没连上手机"
            return
        }
        if s.isReachable {
            status = "发送中…"
            s.sendMessage(m, replyHandler: { r in
                DispatchQueue.main.async {
                    let ok = r["ok"] as? Bool ?? true
                    self.status = ok ? "✓ " + label : (r["why"] as? String ?? "没发出去")
                }
            }, errorHandler: { e in
                DispatchQueue.main.async { self.status = "没发出去：" + e.localizedDescription }
            })
        } else {
            s.transferUserInfo(m)   // 手机暂时不在身边：系统会在连上后送过去
            status = "手机不在身边，连上后补发"
        }
        WKHaptic.click()
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {}
}

enum WKHaptic {
    static func click() {
        #if os(watchOS)
        WKInterfaceDevice.current().play(.click)
        #endif
    }
}

struct WatchView: View {
    @StateObject private var link = PhoneLink()

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                TextFieldLink(prompt: Text("说一句话")) {
                    VStack(spacing: 4) {
                        Image(systemName: "mic.fill").font(.system(size: 30, weight: .bold))
                        Text("说话").font(.headline)
                    }
                    .frame(maxWidth: .infinity, minHeight: 86)
                } onSubmit: { t in
                    let x = t.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !x.isEmpty { link.send(["text": x], label: x) }
                }
                .tint(.blue)

                HStack(spacing: 8) {
                    Button { link.send(["key": "undo"], label: "撤销") } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    Button { link.send(["key": "enter"], label: "回车") } label: {
                        Image(systemName: "return")
                    }
                }

                Text(link.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
        }
    }
}
