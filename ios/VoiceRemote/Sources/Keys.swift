import SwiftUI
import UIKit

// 可自定义的按键
extension ContentView {
    // MARK: 按键
    /// 存着的键位（逗号分隔）-> 键；不认识的用默认的补上
    func slots(_ stored: String, _ n: Int, _ def: [KeyAction]) -> [KeyAction] {
        let got = stored.split(separator: ",").compactMap { KeyAction(rawValue: String($0)) }
        return (0..<n).map { $0 < got.count ? got[$0] : def[$0] }
    }

    func setSlot(_ a: KeyAction, _ i: Int, side: Bool) {
        var cur = side ? slots(keysSide, 2, KeyAction.defaultSide) : slots(keysTop, 4, KeyAction.defaultTop)
        cur[i] = a
        let v = cur.map(\.rawValue).joined(separator: ",")
        if side { keysSide = v } else { keysTop = v }
        showToast("换成了「\(a.title)」")
    }

    func run(_ a: KeyAction) {
        switch a {
        case .undo: undo()
        case .snip: toggleSnip()
        case .screen: requestScreen()
        default: pressKey(a.pcKey)
        }
    }

    /// 按住一个键 10 秒才能换成别的键（以前半秒就弹菜单，连点退格时容易误触）
    func remappable<V: View>(_ v: V, slot: Int, side: Bool) -> some View {
        let key = (side ? "side" : "top") + "\(slot)"
        return v
            .simultaneousGesture(LongPressGesture(minimumDuration: 10).onEnded { _ in
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                remapKey = key
            })
            .confirmationDialog("把这个键换成…", isPresented: Binding(
                get: { remapKey == key }, set: { if !$0 { remapKey = nil } }), titleVisibility: .visible) {
                ForEach(KeyAction.allCases, id: \.self) { a in
                    Button(a.title) { setSlot(a, slot, side: side) }
                }
                Button("不换了", role: .cancel) {}
            }
            .accessibilityAction(named: "换成别的键") { remapKey = key }   // 读屏时不用按 10 秒
    }

    /// 上面一排：石墨色实体键帽，图标铺满
    func keyButton(_ a: KeyAction, slot: Int, side: Bool) -> some View {
        let active = a == .snip && snipping
        let title = active ? "退出截屏" : a.title
        return remappable(Button { if remapKey == nil { run(a) } } label: {
            VStack(spacing: 4) {
                Image(systemName: active ? "xmark" : a.icon).font(.system(size: S(24), weight: .semibold))
                Text(title)
                    .font(.system(size: S(12), weight: .medium))
                    .tracking(active ? 0 : 0.8)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(active ? Palette.red : Palette.fg.opacity(0.72))
            }
            .foregroundStyle(active ? Palette.red : Palette.fg)
            .frame(maxWidth: .infinity)
            .frame(height: 68)
        }
        .buttonStyle(KeyCap(radius: 20)), slot: slot, side: side)
        .accessibilityLabel(title)
    }

    /// 说话板左边两个大键
    func sideButton(_ a: KeyAction, slot: Int) -> some View {
        remappable(Button { if remapKey == nil { run(a) } } label: {
            VStack(spacing: 4) {
                Image(systemName: a.icon).font(.system(size: S(27), weight: .semibold))
                    .padding(.bottom, 1)
                Text(a.title)
                    .font(.system(size: S(13), weight: .medium))
                    .tracking(0.5)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(Palette.fg.opacity(0.8))
            }
            .foregroundStyle(Palette.fg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(KeyCap(radius: 24)), slot: slot, side: true)
        .accessibilityLabel(a.title)
    }
}
