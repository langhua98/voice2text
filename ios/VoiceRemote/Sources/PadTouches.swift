import SwiftUI
import UIKit

/// 说话板的触摸：一根手指按住说话 / 轻点 / 快速划；两根手指上下左右划移动电脑上的光标。
/// SwiftUI 的手势分不清几根手指，所以用 UIKit 自己数。
struct PadTouches: UIViewRepresentable {
    var onDown: (CGPoint) -> Void             // 一根手指按下（按在哪儿，波纹从这里漾开）
    var onUp: (CGSize) -> Void                // 一根手指松开（带移动距离，用来判断划）
    var onTwoFingers: () -> Void              // 第二根手指放上来：进入移光标
    var onTwoFingersEnd: () -> Void           // 两指都松开
    var onCursor: (String) -> Void            // left / right / up / down

    func makeUIView(context: Context) -> TouchView {
        let v = TouchView()
        v.isMultipleTouchEnabled = true
        v.backgroundColor = .clear
        v.pad = self
        return v
    }

    func updateUIView(_ v: TouchView, context: Context) { v.pad = self }

    final class TouchView: UIView {
        var pad: PadTouches?
        private var tracking = false          // 一根手指在按着
        private var twoMode = false           // 正在两指移光标
        private var start = CGPoint.zero
        private var last = CGPoint.zero       // 两指中心上一次的位置
        private var acc = CGPoint.zero        // 攒着还没变成按键的移动
        private let step: CGFloat = 16        // 移动这么多点按一次方向键

        private func live(_ e: UIEvent?) -> [UITouch] {
            (e?.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
        }

        private func center(_ ts: [UITouch]) -> CGPoint {
            let ps = ts.map { $0.location(in: self) }
            let n = CGFloat(max(1, ps.count))
            return CGPoint(x: ps.map(\.x).reduce(0, +) / n, y: ps.map(\.y).reduce(0, +) / n)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            let ts = live(event)
            if ts.count >= 2 {
                if !twoMode {
                    twoMode = true
                    last = center(ts)
                    acc = .zero
                    pad?.onTwoFingers()
                }
            } else if let t = touches.first, !tracking, !twoMode {
                tracking = true
                start = t.location(in: self)
                pad?.onDown(start)
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard twoMode else { return }
            let ts = live(event)
            guard ts.count >= 2 else { return }
            let c = center(ts)
            acc.x += c.x - last.x
            acc.y += c.y - last.y
            last = c
            // 上下为主就按上下键，左右为主就按左右键
            while abs(acc.y) >= step && abs(acc.y) >= abs(acc.x) {
                pad?.onCursor(acc.y < 0 ? "up" : "down")
                acc.y += acc.y < 0 ? step : -step
                acc.x = 0
                UISelectionFeedbackGenerator().selectionChanged()
            }
            while abs(acc.x) >= step && abs(acc.x) > abs(acc.y) {
                pad?.onCursor(acc.x < 0 ? "left" : "right")
                acc.x += acc.x < 0 ? step : -step
                acc.y = 0
                UISelectionFeedbackGenerator().selectionChanged()
            }
        }

        private func finish(_ touches: Set<UITouch>, _ event: UIEvent?) {
            guard live(event).isEmpty else { return }   // 还有手指在上面
            if twoMode {
                twoMode = false
                tracking = false
                pad?.onTwoFingersEnd()
            } else if tracking {
                tracking = false
                let p = touches.first?.location(in: self) ?? start
                pad?.onUp(CGSize(width: p.x - start.x, height: p.y - start.y))
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, event) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, event) }
    }
}
