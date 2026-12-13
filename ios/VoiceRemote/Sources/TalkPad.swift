import SwiftUI
import UIKit

// 下方操作区：输入框、说话板和手势
extension ContentView {
    // MARK: 下方操作区
    var controls: some View {
        VStack(spacing: 0) {
            if let e = micError {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.red)
                    .padding(.bottom, 8)
                    .padding(.horizontal, 16)
            }
            if clipAvailable && !typing && link.isConnected { clipChip }
            inputBox
            if !typing && bigPad {
                // 大说话板：整块都是说话板，盲操作也不会按错
                talkPad
                    .frame(height: 340)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 8)
            } else if !typing {
                // 撤销 · 截屏 · 退格 · 回车
                HStack(spacing: 10) {
                    ForEach(Array(slots(keysTop, 4, KeyAction.defaultTop).enumerated()), id: \.offset) { i, a in
                        keyButton(a, slot: i, side: false)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 14)

                // 左边复制 / 粘贴，右边说话板
                HStack(spacing: 10) {
                    VStack(spacing: 10) {
                        ForEach(Array(slots(keysSide, 2, KeyAction.defaultSide).enumerated()), id: \.offset) { i, a in
                            sideButton(a, slot: i)
                        }
                    }
                    .frame(width: 86)
                    talkPad
                }
                .frame(height: 196)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            } else {
                Color.clear.frame(height: 8)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: clipAvailable)
    }

    /// 手机剪贴板有新内容：点一下直接打到电脑上
    var clipChip: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: S(14), weight: .semibold))
                    .foregroundStyle(Palette.fg)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.fg.opacity(0.1)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("剪贴板 · 点一下打到电脑上")
                        .font(.system(size: S(10), weight: .semibold))
                        .foregroundStyle(Palette.sec)
                    Text(clipText)
                        .font(.system(size: S(14), weight: .medium))
                        .foregroundStyle(Palette.fg)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { pasteClipboard() }

            Button { dismissClip() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: S(13), weight: .bold))
                    .foregroundStyle(Palette.fg.opacity(0.5))
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("不用了")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(minHeight: 44)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.fg.opacity(0.06)))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Palette.fg.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    /// 输入框：左上角状态小字 + 这句话；键盘按钮在框里靠右
    var inputBox: some View {
        let st = boxState
        let color = st == .listening ? Palette.red : st == .sent ? Palette.green : Palette.blue
        let label = st == .listening ? "识别中" : st == .sent ? "已发送" : "待识别"
        return ZStack(alignment: .trailing) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: 7, height: 7)
                    Text(label)
                        .font(.system(size: S(10), weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(color)
                    if st == .ready && !typing {
                        Text("点这里打字")
                            .font(.system(size: S(12)))
                            .foregroundStyle(Palette.sec)
                    }
                }
                if typing {
                    LiveField(text: $draft,
                              onCommit: { t in syncDraft(t) },
                              onReturn: { returnPressed() },
                              onEnd: { finishTyping() })
                        .frame(height: 24)
                } else if st == .ready {
                    EmptyView()    // 平时只占一行，说话时才展开显示这句话
                } else {
                    Text(boxText)
                        .font(.system(size: S(17), weight: .semibold))
                        .foregroundStyle(Palette.fg)
                        .lineLimit(1)
                        .truncationMode(.head)   // 太长时显示最后说的部分
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 58)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { if !typing { startTyping() } }

            Button { typing ? finishTyping() : startTyping() } label: {
                Image(systemName: typing ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: S(18), weight: .medium))
                    .foregroundStyle(Palette.fg)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(KeyCap(radius: 12))
            .padding(.trailing, 8)
            .accessibilityLabel(typing ? "收起键盘" : "打字")
        }
        .frame(height: st == .ready && !typing ? 44 : 58)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(LinearGradient(colors: [Palette.fg.opacity(0.07), Palette.fg.opacity(0.03)],
                                     startPoint: .top, endPoint: .bottom)))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(color.opacity(st == .ready ? 0.35 : 0.5), lineWidth: 1))
        .background(
            RoundedRectangle(cornerRadius: 21, style: .continuous)
                .stroke(color.opacity(st == .ready ? 0 : 0.12), lineWidth: 3)
                .padding(-2))
        .padding(.horizontal, 16)
        .animation(.easeInOut(duration: 0.2), value: st)
    }

    /// 输入框的状态：打字时已同步到电脑就是「已发送」
    var boxState: TalkState {
        if typing { return synced.isEmpty ? .ready : .sent }
        return talkState
    }

    var talkState: TalkState {
        if micRunning || awaiting { return .listening }
        if showSent { return .sent }
        return .ready
    }

    var boxText: String {
        switch talkState {
        case .listening: return currentText.isEmpty ? "…" : currentText
        case .sent: return lastSent
        case .ready: return ""
        }
    }

    /// 说话板：蓝 平时 / 红 在听 / 绿 识别完成
    var talkPad: some View {
        let st = talkState
        let colors: [Color] = {
            switch st {
            case .ready: return [Color(red: 0.18, green: 0.55, blue: 1), Color(red: 0.04, green: 0.42, blue: 1), Color(red: 0.29, green: 0.29, blue: 1)]
            case .listening: return [Color(red: 1, green: 0.38, blue: 0.35), Color(red: 1, green: 0.23, blue: 0.19), Color(red: 1, green: 0.18, blue: 0.44)]
            case .sent: return [Color(red: 0.3, green: 0.88, blue: 0.48), Color(red: 0.19, green: 0.82, blue: 0.35), Color(red: 0.12, green: 0.71, blue: 0.31)]
            }
        }()
        let glow = st == .listening ? Palette.red : st == .sent ? Palette.green : Palette.blue
        let holding = pressStart != nil && !pressWasRunning
        let big: String
        let small: String
        switch st {
        case .ready: big = "按住说话"; small = "←撤销 →换行 ↑发送 · 两指移光标"
        case .listening:
            if awaiting && !micRunning { big = "识别中…"; small = "马上就好" }
            else { big = holding ? "正在听…" : "一直在听"; small = holding ? "松开结束" : "轻点结束 · 扣下手机暂停" }
        case .sent: big = "识别完成"; small = "已打到电脑上"
        }
        return ZStack {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(LinearGradient(stops: [.init(color: Color.white.opacity(0.22), location: 0),
                                             .init(color: Color.white.opacity(0), location: 0.45)],
                                     startPoint: .top, endPoint: .bottom))
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            VStack(spacing: 6) {
                Group {
                    switch st {
                    case .ready:
                        badge("mic.fill")
                    case .listening:
                        WaveBars(meter: usePC ? recorder.meter : nil, active: micRunning)
                    case .sent:
                        badge("checkmark")
                    }
                }
                .frame(height: 62)
                .padding(.bottom, 6)
                Text(big)
                    .font(.system(size: S(22), weight: .bold))
                    .tracking(1)
                Text(small)
                    .font(.system(size: S(12.5), weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.82))
            }
            .foregroundStyle(.white)
        }
        .overlay {
            // 一直在听（轻点开的）：边上一圈呼吸灯，免得忘了关
            if micRunning && pressStart == nil {
                BreathingBorder(radius: 30)
            }
        }
        .overlay {
            if !seenPadTip && st == .ready { PadTip { seenPadTip = true } }
        }
        .shadow(color: glow.opacity(0.55), radius: 16, y: 12)
        .scaleEffect(pressStart != nil ? 0.97 : 1)
        .animation(.easeOut(duration: 0.12), value: pressStart != nil)
        .animation(.easeInOut(duration: 0.25), value: st)
        .contentShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(
            PadTouches(onDown: { padDown() },
                       onUp: { m in padUp(m) },
                       onTwoFingers: { cursorBegin() },
                       onTwoFingersEnd: { cursorEnd() },
                       onCursor: { k in link.key(k) }))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(micRunning ? "结束说话" : "开始说话")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { micRunning ? stopMic(wait: true) : startMic() }
        // 读屏时划不了：上下划选这几个动作代替手势
        .accessibilityAction(named: "撤销上一句") { undo() }
        .accessibilityAction(named: "换行") { pressKey("newline") }
        .accessibilityAction(named: "发送（回车）") { pressKey("enter") }
    }

    func badge(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: S(26), weight: .bold))
            .frame(width: 62, height: 62)
            .background(Circle().fill(Color.white.opacity(0.2)))
            .overlay(Circle().strokeBorder(Color.white.opacity(0.25)))
    }

    func padDown() {
        guard pressStart == nil else { return }
        pressStart = Date()
        pressWasRunning = micRunning
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if !micRunning { startMic() }
    }

    func padUp(_ move: CGSize = .zero) {
        let held = Date().timeIntervalSince(pressStart ?? Date())
        pressStart = nil
        // 快速划（不当说话）：左划撤销、右划换行、上划发送
        let horiz = abs(move.width) > 70 && abs(move.width) > abs(move.height) * 1.5
        let up = move.height < -70 && abs(move.height) > abs(move.width) * 1.5
        if held < 0.8, horiz || up {
            if !pressWasRunning { stopMic() }
            if up {
                pressKey("enter")
                showToast("发送")
            } else if move.width < 0 {
                undo()
                showToast("撤销")
            } else {
                pressKey("newline")   // 聊天软件里是 Shift+回车（换行不发送），别的软件就是回车
                showToast("换行")
            }
            return
        }
        if pressWasRunning {
            stopMic(wait: true)               // 一直听的时候轻点：结束
        } else if held >= 0.35 {
            stopMic(wait: true)               // 按住说话：松开结束
        }                                     // 轻点：一直听
        if pressWasRunning || held >= 0.35 {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    /// 两根手指放上来：不说话了，改成移动光标
    func cursorBegin() {
        if !pressWasRunning { stopMic() }
        pressStart = nil
        tailIntact = false   // 光标动了，不能再退格替换上一句
        snipping = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func cursorEnd() {
        pressStart = nil
    }
}
