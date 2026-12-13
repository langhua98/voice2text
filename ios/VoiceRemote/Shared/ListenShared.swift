import ActivityKit
import AppIntents
import Foundation

/// "开始说话"：快捷指令、操作按钮（机身侧面那个键）、轻点背面、控制中心、锁屏按钮都用它。
/// 会打开 App 并马上开始听（一直听，再点说话板结束）。
struct StartListeningIntent: AppIntent {
    static var title: LocalizedStringResource = "开始说话"
    static var description = IntentDescription("打开语音输入并马上开始听，说的话打到电脑上。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        ListenRequest.post()
        return .result()
    }
}

/// 灵动岛 / 锁屏上的"结束"按钮：App 在后台也能停（在 App 里跑，不用打开 App）
@available(iOS 17.0, *)
struct StopListeningIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "结束说话"
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        await MainActor.run { NotificationCenter.default.post(name: ListenRequest.stopNote, object: nil) }
        return .result()
    }
}

/// 把"开始说话"的请求交给 App：App 可能刚被打开、还没准备好，所以先记下时间，准备好了再取
enum ListenRequest {
    static let note = Notification.Name("v2t.startListening")
    static let stopNote = Notification.Name("v2t.stopListening")
    private static let key = "listenRequestAt"

    static func post() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        NotificationCenter.default.post(name: note, object: nil)
    }

    /// 15 秒内有请求就取走（取一次就没了）
    static func take() -> Bool {
        let t = UserDefaults.standard.double(forKey: key)
        guard t > 0 else { return false }
        UserDefaults.standard.removeObject(forKey: key)
        return Date().timeIntervalSince1970 - t < 15
    }
}

/// 灵动岛 / 锁屏上的"正在听…"
struct ListenActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var listening: Bool       // true 在听；false 停了（马上会消失）
        var text: String          // 正在说的这句
        var level: Double         // 音量 0~1
        var target: String        // 字会打到哪儿（"微信 · 张三"）
    }

    var pc: String                // 电脑名
    var start: Date = Date()      // 开始听的时间：灵动岛上的计时从这里算，系统自己走，不用 App 推
}
