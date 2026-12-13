import SwiftUI
import UIKit

// MARK: - 小组件

/// 石墨色实体键帽：按下去会往下沉一点
struct KeyCap: ButtonStyle {
    var radius: CGFloat = 20

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return configuration.label
            .background(
                shape
                    .fill(LinearGradient(colors: [Palette.keyTop, Palette.keyBottom],
                                         startPoint: .top, endPoint: .bottom))
                    .overlay(shape.strokeBorder(
                        LinearGradient(colors: [Palette.fg.opacity(0.18), Palette.fg.opacity(0.06)],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.45), radius: 0, x: 0, y: pressed ? 0.5 : 1.5)   // 薄薄一条底边
                    .shadow(color: Color.black.opacity(0.2), radius: 6, x: 0, y: pressed ? 2 : 4))
            .overlay(   // 按下时键帽上亮一层淡淡的蓝光，像背光键盘
                shape.fill(Palette.blue.opacity(pressed ? 0.16 : 0))
                    .overlay(shape.strokeBorder(Palette.blue.opacity(pressed ? 0.5 : 0), lineWidth: 1))
                    .allowsHitTesting(false))
            .brightness(pressed ? 0.06 : 0)
            .scaleEffect(pressed ? 0.965 : 1)
            .offset(y: pressed ? 1 : 0)
            .animation(pressed ? .easeOut(duration: 0.06) : .spring(response: 0.28, dampingFraction: 0.55), value: pressed)
            .onChange(of: pressed) { down in   // 手指一碰到就震一下（像真键盘按下去的那一下），不用等松手
                if down { UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.7) }
            }
    }
}

/// 顶栏的小圆按钮：半透明圆底 + 细边，比实体键帽轻，和中间的胶囊一个风格
struct GlassCircle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        return configuration.label
            .background(Circle().fill(Palette.fg.opacity(pressed ? 0.14 : 0.07)))
            .overlay(Circle().strokeBorder(Palette.fg.opacity(0.1), lineWidth: 1))
            .scaleEffect(pressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: pressed)
    }
}

/// 按下时轻轻缩一下
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 说话时的声波：跟着音量跳。
/// 省电：不再每秒刷新 30 次，只在音量变化时（一秒 10 次）动；没在听就完全静止
struct WaveBars: View {
    var meter: LevelMeter?          // 电脑识别时有音量；手机识别时没有，用慢速的起伏代替
    var active: Bool

    var body: some View {
        if let meter {
            MeterBars(meter: meter, active: active)
        } else {
            TimelineView(.periodic(from: .now, by: 0.25)) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                Bars(level: active ? 0.45 + 0.2 * sin(t * 3) : 0, seed: Int(t * 4))
            }
        }
    }
}

private struct MeterBars: View {
    @ObservedObject var meter: LevelMeter
    var active: Bool
    @State private var tick = 0

    var body: some View {
        Bars(level: active ? meter.level : 0, seed: tick)
            .onChange(of: meter.level) { _ in tick &+= 1 }
    }
}

private struct Bars: View {
    var level: Double
    var seed: Int
    private let base: [Double] = [16, 30, 46, 26, 40, 58, 34, 48, 22, 44, 28, 14]

    var body: some View {
        HStack(spacing: 5) {
            ForEach(base.indices, id: \.self) { i in
                // 每根条子按 seed 稍微错开高度，看起来在跳
                let wobble = 0.78 + 0.22 * sin(Double(seed) * 1.7 + Double(i) * 1.3)
                let k = level > 0 ? (0.35 + min(1, level) * 0.75) * wobble : 0.35
                Capsule()
                    .fill(Color.white.opacity(0.95))
                    .frame(width: 5, height: max(6, base[i] * k))
            }
        }
        .frame(height: 62)
        .animation(.easeOut(duration: 0.12), value: seed)
    }
}

/// 输入框：拼音还没选字时不往电脑上发，选好字才同步
struct LiveField: UIViewRepresentable {
    @Binding var text: String
    var onCommit: (String) -> Void
    var onReturn: () -> Void
    var onEnd: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let f = UITextField()
        f.font = .systemFont(ofSize: 17, weight: .semibold)
        f.textColor = .label                 // 深色白字、浅色黑字
        f.tintColor = UIColor(red: 0.04, green: 0.52, blue: 1, alpha: 1)
        f.returnKeyType = .default
        f.keyboardAppearance = .default
        f.delegate = context.coordinator
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        f.text = text
        DispatchQueue.main.async { f.becomeFirstResponder() }
        return f
    }

    func updateUIView(_ f: UITextField, context: Context) {
        context.coordinator.parent = self
        if f.markedTextRange == nil && f.text != text { f.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: LiveField
        init(_ p: LiveField) { parent = p }

        @objc func changed(_ f: UITextField) {
            guard f.markedTextRange == nil else { return }   // 还在拼音，没选字
            let t = f.text ?? ""
            parent.text = t
            parent.onCommit(t)
        }

        func textFieldShouldReturn(_ f: UITextField) -> Bool {
            parent.onReturn()
            f.text = ""
            return false
        }

        func textFieldDidEndEditing(_ f: UITextField) { parent.onEnd() }
    }
}

/// 断线时顶部胶囊轻轻"呼吸"，一眼就知道在重连
struct Breathe: ViewModifier {
    var on: Bool
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var still

    func body(content: Content) -> some View {
        content
            .opacity(on && dim && !still ? 0.55 : 1)
            .onAppear { if on { start() } }
            .onChange(of: on) { v in if v { start() } else { withAnimation(.easeOut(duration: 0.2)) { dim = false } } }
    }

    private func start() {
        dim = false
        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
    }
}
