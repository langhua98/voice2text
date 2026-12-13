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

    /// 长按任何一个键：换成别的
    func keyMenu(slot: Int, side: Bool) -> some View {
        ForEach(KeyAction.allCases, id: \.self) { a in
            Button { setSlot(a, slot, side: side) } label: { Label(a.title, systemImage: a.icon) }
        }
    }

    /// 上面一排：石墨色实体键帽，图标铺满
    func keyButton(_ a: KeyAction, slot: Int, side: Bool) -> some View {
        let active = a == .snip && snipping
        let title = active ? "退出截屏" : a.title
        return Button { run(a) } label: {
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
        .buttonStyle(KeyCap(radius: 18))
        .contextMenu {
            Text("把这个键换成…")
            keyMenu(slot: slot, side: side)
        }
        .accessibilityLabel(title)
        .accessibilityHint("长按可以换成别的键")
    }

    /// 说话板左边两个大键
    func sideButton(_ a: KeyAction, slot: Int) -> some View {
        Button { run(a) } label: {
            VStack(spacing: 4) {
                Image(systemName: a.icon).font(.system(size: S(27), weight: .semibold))
                    .padding(.bottom, 1)
                Text(a.title)
                    .font(.system(size: S(13), weight: .medium))
                    .tracking(0.5)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(Palette.fg.opacity(0.8))
                if !a.hint.isEmpty {
                    Text(a.hint)
                        .font(.system(size: S(10), weight: .medium))
                        .foregroundStyle(Palette.fg.opacity(0.38))
                }
            }
            .foregroundStyle(Palette.fg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(KeyCap(radius: 24))
        .contextMenu {
            Text("把这个键换成…")
            keyMenu(slot: slot, side: true)
        }
        .accessibilityLabel(a.title)
        .accessibilityHint("长按可以换成别的键")
    }
}
