import ActivityKit
import AppIntents
import Foundation

/// 快捷指令 App 里直接出现"开始说话"，操作按钮、轻点背面、Siri 都能选它
struct VoiceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartListeningIntent(),
                    phrases: ["用\(.applicationName)说话", "\(.applicationName)开始说话", "打开\(.applicationName)说话"],
                    shortTitle: "开始说话",
                    systemImageName: "mic.fill")
    }
}

/// 说话时在灵动岛和锁屏上显示"正在听…"、这句话和音量；切到别的 App 也看得到
final class Island {
    private var activity: Any?          // Activity<ListenActivityAttributes>（iOS 16.2 以上才有）
    private var state = ListenActivityAttributes.ContentState(listening: false, text: "", level: 0, target: "")
    private var lastPush = Date.distantPast
    private var scheduled = false
    private var lastSaid = ""           // 这次说过的最后一句：结束时显示"已发送"和这句话

    func start(pc: String, target: String) {
        guard #available(iOS 16.2, *) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        endNow()
        lastSaid = ""
        state = .init(listening: true, text: "", level: 0, target: target)
        activity = try? Activity.request(attributes: ListenActivityAttributes(pc: pc),
                                         content: .init(state: state, staleDate: nil), pushType: nil)
        lastPush = Date()
    }

    /// 改了哪个就传哪个；最多一秒推两次（苹果限制更新频率，太频繁也费电）
    func update(text: String? = nil, level: Double? = nil, target: String? = nil) {
        guard activity != nil else { return }
        var s = state
        if let text { s.text = text; if !text.isEmpty { lastSaid = text } }
        if let level { s.level = (level * 4).rounded() / 4 }   // 只分 5 档，没变化就不推
        if let target { s.target = target }
        guard s != state else { return }
        state = s
        let wait = 0.5 - Date().timeIntervalSince(lastPush)
        if wait <= 0 {
            push()
        } else if !scheduled {
            scheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.scheduled = false
                self?.push()
            }
        }
    }

    private func push() {
        guard #available(iOS 16.2, *), let a = activity as? Activity<ListenActivityAttributes> else { return }
        lastPush = Date()
        let s = state
        Task { await a.update(.init(state: s, staleDate: nil)) }
    }

    /// 不听了：显示"已发送"（没说话就是"已结束"）两秒再消失
    func end() {
        guard #available(iOS 16.2, *), let a = activity as? Activity<ListenActivityAttributes> else { return }
        activity = nil
        var s = state
        s.listening = false
        s.level = 0
        if s.text.isEmpty { s.text = lastSaid }
        Task { await a.end(.init(state: s, staleDate: nil), dismissalPolicy: .after(.now + 2)) }
    }

    private func endNow() {
        guard #available(iOS 16.2, *) else { return }
        activity = nil
        for a in Activity<ListenActivityAttributes>.activities {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
