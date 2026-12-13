import SwiftUI
import UIKit

/// 跟着系统"字体大小"放大缩小。最多放大到 1.35 倍，免得按键里放不下
func S(_ size: CGFloat) -> CGFloat {
    min(UIFontMetrics.default.scaledValue(for: size), size * 1.35)
}

/// 可以放到按键上的动作（长按按键换）
enum KeyAction: String, CaseIterable {
    case undo, snip, backspace, enter, newline, space, tab, escape
    case copy, paste, cut, selectall, save, pcundo, redo, delete, home, end
    case screen     // 看电脑屏幕：截整个屏幕发到手机

    static let defaultTop: [KeyAction] = [.undo, .snip, .backspace, .enter]
    static let defaultSide: [KeyAction] = [.copy, .paste]

    var title: String {
        switch self {
        case .undo: return "撤销"
        case .snip: return "截屏"
        case .backspace: return "退格"
        case .enter: return "回车"
        case .newline: return "换行"
        case .space: return "空格"
        case .tab: return "Tab"
        case .escape: return "Esc"
        case .copy: return "复制"
        case .paste: return "粘贴"
        case .cut: return "剪切"
        case .selectall: return "全选"
        case .save: return "保存"
        case .pcundo: return "撤回"
        case .redo: return "重做"
        case .delete: return "删除"
        case .home: return "行首"
        case .end: return "行尾"
        case .screen: return "看屏幕"
        }
    }

    var icon: String {
        switch self {
        case .undo: return "arrow.uturn.backward"
        case .snip: return "camera.viewfinder"           // 框选截图（剪刀留给「剪切」）
        case .backspace: return "delete.backward"
        case .enter: return "return"
        case .newline: return "paragraphsign"            // ¶ 另起一段
        case .space: return "space"
        case .tab: return "arrow.right.to.line.compact"
        case .escape: return "escape"
        case .copy: return "doc.on.doc"
        case .paste: return "doc.on.clipboard"
        case .cut: return "scissors"
        case .selectall: return "selection.pin.in.out"
        case .save: return "square.and.arrow.down"
        case .pcundo: return "arrow.counterclockwise"     // Ctrl+Z
        case .redo: return "arrow.clockwise"
        case .delete: return "delete.forward"
        case .home: return "arrow.left.to.line"
        case .end: return "arrow.right.to.line"
        case .screen: return "display"
        }
    }

    /// 发给电脑的键名（undo、snip 由手机自己处理）
    var pcKey: String {
        switch self {
        case .snip: return "screenshot"
        default: return rawValue
        }
    }
}

/// 一直在听：说话板边上一圈慢慢明暗的光
struct BreathingBorder: View {
    var radius: CGFloat
    @State private var on = false

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(Color.white, lineWidth: 3)
            .opacity(on ? 0.85 : 0.15)
            .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: on)
            .onAppear { on = true }
            .allowsHitTesting(false)
    }
}

/// 第一次用：在说话板上演示三种用法，每种 1.4 秒，点一下或看完就不再出现
struct PadTip: View {
    var done: () -> Void
    @State private var step = 0
    private let steps: [(String, String, String)] = [
        ("hand.point.up.left.fill", "按住说话", "松开就结束"),
        ("hand.tap.fill", "轻点一下", "一直听，再点一下结束"),
        ("hand.draw.fill", "快速划", "← 撤销　→ 换行　↑ 发送"),
        ("hand.raised.fingers.spread.fill", "两根手指划", "移动电脑上的光标"),
    ]

    var body: some View {
        let s = steps[step]
        ZStack {
            RoundedRectangle(cornerRadius: 30, style: .continuous).fill(Color.black.opacity(0.55))
            VStack(spacing: 8) {
                Image(systemName: s.0)
                    .font(.system(size: 34, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .id(step)
                    .transition(.scale.combined(with: .opacity))
                Text(s.1).font(.system(size: S(20), weight: .bold))
                Text(s.2).font(.system(size: S(13), weight: .medium)).opacity(0.85)
                HStack(spacing: 5) {
                    ForEach(steps.indices, id: \.self) { i in
                        Circle().fill(Color.white.opacity(i == step ? 0.95 : 0.3)).frame(width: 6, height: 6)
                    }
                }
                .padding(.top, 4)
                Text("点一下关掉").font(.system(size: S(11))).opacity(0.6)
            }
            .foregroundStyle(.white)
        }
        .contentShape(Rectangle())
        .onTapGesture { done() }
        .onAppear(perform: next)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func next() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            if step + 1 < steps.count {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { step += 1 }
                next()
            } else {
                done()
            }
        }
    }
}

/// 常用短语：点一下打到电脑上；可以加、改、删、排序
struct PhrasesSheet: View {
    @Binding var phrases: [String]
    var send: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var newText = ""
    @State private var editing: Int?
    @State private var editText = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        TextField("加一句常用的话", text: $newText, axis: .vertical)
                            .lineLimit(1...4)
                        let empty = newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        Button { add() } label: {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 26))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, empty ? Color.gray.opacity(0.4) : Palette.blue)
                        }
                        .buttonStyle(.plain)
                        .disabled(empty)
                        .accessibilityLabel("添加")
                    }
                } footer: {
                    Text("比如地址、邮箱、常用回复。点一下就打到电脑上；记录里长按一句话也能加进来。")
                }
                Section {
                    if phrases.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 30, weight: .regular))
                                .foregroundStyle(.secondary)
                            Text("还没有常用短语")
                                .font(.headline)
                            Text("加进来的话，以后点一下就能打到电脑上")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 22)
                        .listRowBackground(Color.clear)
                        .accessibilityElement(children: .combine)
                    }
                    ForEach(Array(phrases.enumerated()), id: \.offset) { i, p in
                        Button {
                            send(p)
                            dismiss()
                        } label: {
                            Text(p).foregroundStyle(.primary).lineLimit(3)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { phrases.remove(at: i) } label: { Label("删掉", systemImage: "trash") }
                            Button { editing = i; editText = p } label: { Label("改", systemImage: "pencil") }.tint(.orange)
                        }
                    }
                    .onMove { phrases.move(fromOffsets: $0, toOffset: $1) }
                }
            }
            .navigationTitle("常用短语")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { EditButton() }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .alert("改短语", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
                TextField("短语", text: $editText)
                Button("保存") {
                    let t = editText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let i = editing, i < phrases.count, !t.isEmpty { phrases[i] = t }
                    editing = nil
                }
                Button("取消", role: .cancel) { editing = nil }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func add() {
        let t = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if !phrases.contains(t) { phrases.insert(t, at: 0) }
        newText = ""
    }
}

/// 扫码页上的示意图：电脑窗口右上角的手机图标 → 二维码
struct ScanIllustration: View {
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 18) {
            // 电脑窗口
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Text("语音转文字").font(.system(size: 9, weight: .semibold)).foregroundStyle(Palette.sec)
                    Spacer()
                    Image(systemName: "iphone")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Palette.blue)
                        .padding(4)
                        .background(Circle().fill(Palette.blue.opacity(pulse ? 0.35 : 0.1)))
                        .overlay(Circle().strokeBorder(Palette.blue.opacity(pulse ? 0.9 : 0.3), lineWidth: 1.5))
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(Palette.fg.opacity(0.08))
                VStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 2).fill(Palette.fg.opacity(0.12))
                            .frame(width: [70, 54, 62][i], height: 5)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: 120, height: 86)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.fg.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.fg.opacity(0.2)))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Image(systemName: "arrow.right")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Palette.sec)

            Image(systemName: "qrcode")
                .font(.system(size: 54, weight: .regular))
                .foregroundStyle(Palette.fg)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("在电脑上的语音转文字窗口，点右上角的手机图标，会出来一个二维码")
    }
}


// MARK: - 看电脑屏幕（截整个屏幕发到手机）
struct ScreenViewer: View {
    let image: UIImage
    let time: Date
    let loading: Bool
    var onRefresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var saved = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            ZoomImage(image: image).ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Text("电脑屏幕 · " + time.formatted(date: .omitted, time: .standard))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(.black.opacity(0.55)))
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 40, height: 40).background(Circle().fill(.black.opacity(0.55)))
                    }
                    .accessibilityLabel("关闭")
                }
                .padding(.horizontal, 14)
                Spacer()
                HStack(spacing: 12) {
                    bar(loading ? "截图中…" : "再截一张", "arrow.clockwise") { onRefresh() }
                        .disabled(loading)
                    bar(saved ? "已存好" : "存到相册", saved ? "checkmark" : "square.and.arrow.down") {
                        UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
                        saved = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                    ShareLink(item: Image(uiImage: image), preview: SharePreview("电脑屏幕", image: Image(uiImage: image))) {
                        label("转发", "square.and.arrow.up")
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .onChange(of: time) { _ in saved = false }
    }

    private func bar(_ t: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { label(t, icon) }
    }

    private func label(_ t: String, _ icon: String) -> some View {
        Label(t, systemImage: icon)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(Capsule().fill(.black.opacity(0.6)))
            .overlay(Capsule().stroke(.white.opacity(0.18)))
    }
}

/// 能两指放大、双击放大的图片
struct ZoomImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let sv = UIScrollView()
        sv.delegate = context.coordinator
        sv.maximumZoomScale = 6
        sv.minimumZoomScale = 1
        sv.showsVerticalScrollIndicator = false
        sv.showsHorizontalScrollIndicator = false
        sv.backgroundColor = .black
        sv.contentInsetAdjustmentBehavior = .never
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = true
        sv.addSubview(iv)
        context.coordinator.iv = iv
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        tap.numberOfTapsRequired = 2
        sv.addGestureRecognizer(tap)
        return sv
    }

    func updateUIView(_ sv: UIScrollView, context: Context) {
        guard let iv = context.coordinator.iv else { return }
        if iv.image !== image { iv.image = image; sv.zoomScale = 1 }
        DispatchQueue.main.async { context.coordinator.layout(sv) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var iv: UIImageView?

        func layout(_ sv: UIScrollView) {
            guard let iv, sv.zoomScale == 1, sv.bounds.width > 0 else { return }
            iv.frame = sv.bounds
            sv.contentSize = sv.bounds.size
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { iv }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let sv = g.view as? UIScrollView else { return }
            if sv.zoomScale > 1 {
                sv.setZoomScale(1, animated: true)
            } else {
                let p = g.location(in: iv)
                let s: CGFloat = 3
                let w = sv.bounds.width / s, h = sv.bounds.height / s
                sv.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
            }
        }
    }
}
