import SwiftUI

// 说话板和输入框的动效：颜色流动、按下的波纹、跟着音量的光晕、字一个个淡入。
// 打开了"减弱动态效果"（辅助功能）就都不动。

/// 说话板的底色：两团亮一点、暗一点的光在板子里慢慢飘，看起来颜色在流动
struct PadFill: View {
    var colors: [Color]          // 亮、中、暗三个颜色
    var radius: CGFloat
    @State private var drift = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack {
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                blob(colors[0], size: w * 0.95)
                    .offset(x: drift ? w * 0.28 : -w * 0.28, y: drift ? -h * 0.22 : h * 0.18)
                blob(colors[2], size: w * 0.8)
                    .offset(x: drift ? -w * 0.3 : w * 0.3, y: drift ? h * 0.24 : -h * 0.16)
            }
            .frame(width: w, height: h)
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .onAppear {
            guard !still else { return }
            withAnimation(.easeInOut(duration: 6).repeatForever(autoreverses: true)) { drift = true }
        }
    }

    private func blob(_ c: Color, size: CGFloat) -> some View {
        Circle()
            .fill(RadialGradient(colors: [c.opacity(0.85), c.opacity(0)], center: .center,
                                 startRadius: 0, endRadius: size / 2))
            .frame(width: size, height: size)
    }
}

/// 手指按下的地方漾开一圈白色波纹。每按一次换一个 id，重新播一遍
struct PadRipple: View {
    var point: CGPoint?
    var radius: CGFloat
    @State private var go = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        GeometryReader { g in
            if let p = point, !still {
                Circle()
                    .fill(Color.white.opacity(0.32))
                    .frame(width: 40, height: 40)
                    .scaleEffect(go ? max(g.size.width, g.size.height) / 16 : 0.2)
                    .opacity(go ? 0 : 1)
                    .position(p)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .allowsHitTesting(false)
        .onAppear { withAnimation(.easeOut(duration: 0.65)) { go = true } }
    }
}

/// 说话板下面的光晕：在听的时候跟着音量一亮一暗、一大一小
struct PadGlow: View {
    @ObservedObject var meter: LevelMeter
    var color: Color
    var live: Bool
    var radius: CGFloat

    var body: some View {
        let lv = live ? min(1, meter.level) : 0
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(color)
            .scaleEffect(x: 0.92 + 0.08 * lv, y: 0.9 + 0.1 * lv)
            .offset(y: 12)
            .blur(radius: 16 + 14 * lv)
            .opacity(0.5 + 0.4 * lv)
            .animation(.easeOut(duration: 0.15), value: lv)
            .allowsHitTesting(false)
    }
}

/// 识别中的字：新出来的字先淡一些，随即亮起来，像一个个浮出来
struct FadeText: View {
    var text: String
    var color: Color
    @State private var lit = 0          // 前面多少个字已经亮了
    @State private var shown = ""

    var body: some View {
        let chars = Array(text)
        let n = min(lit, chars.count)
        (Text(String(chars[..<n])).foregroundColor(color)
         + Text(String(chars[n...])).foregroundColor(color.opacity(0.3)))
            .contentTransition(.interpolate)
            .onAppear { lit = chars.count; shown = text }
            .onChange(of: text) { t in
                // 识别结果往回改了几个字：只保留没变的那段是亮的
                if !t.hasPrefix(shown) {
                    lit = zip(t, shown).prefix { $0 == $1 }.count
                }
                shown = t
                let target = t.count
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: 0.35)) { lit = target }
                }
            }
    }
}
