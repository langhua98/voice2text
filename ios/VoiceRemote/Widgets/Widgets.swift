import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// 小组件扩展：锁屏 / 主屏的"开始说话"按钮、控制中心按钮、灵动岛
@main
struct VoiceWidgets: WidgetBundle {
    var body: some Widget {
        ListenWidget()
        ListenLiveActivity()
        ListenControl()
    }
}

// MARK: 锁屏 / 主屏小组件：点一下打开 App 开始说话
struct ListenEntry: TimelineEntry { let date: Date }

struct ListenProvider: TimelineProvider {
    func placeholder(in context: Context) -> ListenEntry { ListenEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (ListenEntry) -> Void) { completion(ListenEntry(date: .now)) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ListenEntry>) -> Void) {
        completion(Timeline(entries: [ListenEntry(date: .now)], policy: .never))   // 内容不变，不用刷新
    }
}

struct ListenWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "listen", provider: ListenProvider()) { _ in
            ListenWidgetView()
                .widgetURL(URL(string: "v2t://listen"))
                .containerBackground(for: .widget) { Color.black }
        }
        .configurationDisplayName("开始说话")
        .description("点一下打开语音输入，马上开始听。")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .systemSmall])
    }
}

struct ListenWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "mic.fill").font(.system(size: 22, weight: .bold))
            }
        case .accessoryRectangular:
            HStack(spacing: 6) {
                Image(systemName: "mic.fill").font(.system(size: 18, weight: .bold))
                VStack(alignment: .leading, spacing: 1) {
                    Text("开始说话").font(.headline)
                    Text("字打到电脑上").font(.caption2).opacity(0.8)
                }
            }
        default:
            VStack(spacing: 10) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 64)
                    .background(Circle().fill(Color(red: 0.04, green: 0.52, blue: 1)))
                Text("开始说话").font(.headline).foregroundStyle(.white)
            }
        }
    }
}

// MARK: 控制中心 / 锁屏底部 / 操作按钮里的"开始说话"
struct ListenControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.voice2text.remote.listen") {
            ControlWidgetButton(action: StartListeningIntent()) {
                Label("开始说话", systemImage: "mic.fill")
            }
        }
        .displayName("开始说话")
        .description("打开语音输入，马上开始听。")
    }
}

// MARK: 灵动岛 / 锁屏实时活动：正在听…
struct ListenLiveActivity: Widget {
    private static let red = Color(red: 1, green: 0.27, blue: 0.23)
    private static let green = Color(red: 0.19, green: 0.82, blue: 0.35)

    /// 说了多久：0:12。系统自己每秒走，不费 App 的电
    private func clock(_ from: Date) -> some View {
        Text(timerInterval: from...Date.distantFuture, countsDown: false)
            .multilineTextAlignment(.center)
    }

    /// 停了：说了话就是"已发送"，什么都没说就是"已结束"
    private func endWord(_ s: ListenActivityAttributes.ContentState) -> String {
        s.text.isEmpty ? "已结束" : "已发送"
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ListenActivityAttributes.self) { ctx in
            // 锁屏上
            HStack(spacing: 12) {
                micBadge(ctx.state.listening)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(ctx.state.listening ? "正在听…" : endWord(ctx.state)).font(.headline)
                        if ctx.state.listening { clock(ctx.attributes.start).font(.subheadline.monospacedDigit()).foregroundStyle(Self.red) }
                        Spacer()
                        if !ctx.state.target.isEmpty {
                            Text("→ " + ctx.state.target).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Text(ctx.state.text.isEmpty ? "说话吧，字会打到电脑上" : ctx.state.text)
                        .font(.subheadline)
                        .lineLimit(2)
                        .foregroundStyle(ctx.state.text.isEmpty ? .secondary : .primary)
                }
                if ctx.state.listening { stopButton }
            }
            .padding(14)
            .activityBackgroundTint(Color.black.opacity(0.75))
            .activitySystemActionForegroundColor(.white)
            .widgetURL(URL(string: "v2t://open"))
        } dynamicIsland: { ctx in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    micBadge(ctx.state.listening).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    LevelBars(level: ctx.state.level, color: Self.red).frame(height: 22).padding(.trailing, 6)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 1) {
                        if ctx.state.listening {
                            clock(ctx.attributes.start).font(.headline.monospacedDigit()).foregroundStyle(Self.red)
                        } else {
                            Text(endWord(ctx.state)).font(.headline).foregroundStyle(Self.green)
                        }
                        Text(ctx.state.target.isEmpty ? "说的话打到电脑上" : "→ " + ctx.state.target)
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 10) {
                        Text(ctx.state.text.isEmpty ? "说话吧，字会打到电脑上" : ctx.state.text)
                            .font(.subheadline).lineLimit(2)
                            .foregroundStyle(ctx.state.text.isEmpty ? .secondary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if ctx.state.listening { stopButton }
                    }
                }
            } compactLeading: {
                Image(systemName: "mic.fill").foregroundStyle(Self.red)
            } compactTrailing: {
                if ctx.state.listening {
                    HStack(spacing: 4) {
                        clock(ctx.attributes.start).font(.caption2.monospacedDigit()).foregroundStyle(Self.red)
                            .frame(maxWidth: 34)
                        LevelBars(level: ctx.state.level, color: Self.red).frame(width: 18, height: 14)
                    }
                } else {
                    Image(systemName: "paperplane.fill").foregroundStyle(Self.green)
                }
            } minimal: {
                Image(systemName: "mic.fill").foregroundStyle(Self.red)
            }
            .widgetURL(URL(string: "v2t://open"))
            .keylineTint(Self.red)
        }
    }

    /// 「结束」：不用回到 App 就能停
    private var stopButton: some View {
        Button(intent: StopListeningIntent()) {
            Label("结束", systemImage: "stop.fill")
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 4)
        }
        .tint(Self.red)
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
    }

    private func micBadge(_ on: Bool) -> some View {
        Image(systemName: on ? "mic.fill" : "paperplane.fill")
            .font(.system(size: 18, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(Circle().fill(on ? Self.red : Self.green))
    }
}

/// 几根跟着音量高低的小竖条
struct LevelBars: View {
    var level: Double
    var color: Color
    private let shape: [Double] = [0.5, 0.85, 1, 0.7]

    var body: some View {
        GeometryReader { g in
            HStack(alignment: .center, spacing: 2) {
                ForEach(shape.indices, id: \.self) { i in
                    Capsule()
                        .fill(color)
                        .frame(height: max(3, g.size.height * (0.25 + 0.75 * min(1, level)) * shape[i]))
                }
            }
            .frame(maxHeight: .infinity)
        }
    }
}
