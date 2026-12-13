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
            if upload != nil { uploadChip }
            if !pcClip.isEmpty && !typing && link.isConnected { pcClipChip }   // 电脑上刚复制的，比手机剪贴板新
            else if clipAvailable && !typing && link.isConnected { clipChip }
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
                Text(clipText)                                // 只显示内容：剪贴板图标已经说明了
                    .font(.system(size: S(15), weight: .medium))
                    .foregroundStyle(Palette.fg)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { pasteClipboard() }
            .accessibilityLabel("手机剪贴板：\(clipText)，点一下打到电脑上")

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

    /// 输入框：左边「+」发照片文件，中间是正在说的这句，右边键盘按钮；状态只看框的颜色
    var inputBox: some View {
        let st = boxState
        let color = st == .listening ? Palette.red : st == .sent ? Palette.green : Palette.blue
        // 不写"待识别 / 识别中"：只看框的颜色（灰 等你说，红 正在识别，绿 已发送）
        return HStack(spacing: 0) {
            attachButton
                .padding(.leading, 7)

            Group {
                if typing {
                    LiveField(text: $draft,
                              onCommit: { t in syncDraft(t) },
                              onReturn: { returnPressed() },
                              onEnd: { finishTyping() })
                        .frame(height: 24)
                } else if st == .ready {
                    // 平时：淡淡一行提示，点一下打字
                    Text("点这里打字")
                        .font(.system(size: S(15)))
                        .foregroundStyle(Palette.sec.opacity(0.75))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityHidden(true)
                } else {
                    FadeText(text: boxText, color: Palette.fg)
                        .font(.system(size: S(17), weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.head)   // 太长时显示最后说的部分
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: typing ? .leading : .center)
            .contentShape(Rectangle())
            .onTapGesture { if !typing { startTyping() } }

            Button { typing ? finishTyping() : startTyping() } label: {
                Image(systemName: typing ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: S(16), weight: .regular))
                    .foregroundStyle(Palette.fg.opacity(0.85))
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Palette.fg.opacity(0.08)))
            }
            .buttonStyle(PressScale())
            .accessibilityLabel(typing ? "收起键盘" : "打字")
            .padding(.trailing, 7)
        }
        .frame(height: st == .ready && !typing ? 52 : 60)
        .background(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(Palette.fg.opacity(0.06)))
        .overlay(   // 平时一圈淡灰边；说话时变红、发出去变绿
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(st == .ready ? Palette.fg.opacity(0.12) : color.opacity(0.9), lineWidth: st == .ready ? 1 : 1.5))
        .background(
            RoundedRectangle(cornerRadius: 29, style: .continuous)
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
        if micRunning { return .listening }
        return .ready
    }

    var boxText: String {
        switch talkState {
        case .listening: return currentText.isEmpty ? "…" : currentText
        case .sent, .ready: return ""
        }
    }

    /// 现在用的识别方式的音量
    var liveMeter: LevelMeter { usePC ? recorder.meter : speech.meter }

    /// 说话板：蓝 平时（颜色慢慢流动）/ 红 在听（光晕跟着音量一亮一暗）。说完直接回到蓝色
    var talkPad: some View {
        let st = talkState
        let colors: [Color] = {
            switch st {
            case .ready, .sent: return [Color(red: 0.18, green: 0.55, blue: 1), Color(red: 0.04, green: 0.42, blue: 1), Color(red: 0.29, green: 0.29, blue: 1)]
            case .listening: return [Color(red: 1, green: 0.38, blue: 0.35), Color(red: 1, green: 0.23, blue: 0.19), Color(red: 1, green: 0.18, blue: 0.44)]
            }
        }()
        let glow = st == .listening ? Palette.red : Palette.blue
        let holding = pressStart != nil && !pressWasRunning
        let big: String
        let small: String
        switch st {
        case .ready, .sent: big = "按住说话"; small = ""
        case .listening:
            big = holding ? "正在听…" : "一直在听"; small = holding ? "松开结束" : "轻点结束 · 扣下手机暂停"
        }
        return ZStack {
            PadFill(colors: colors, radius: 30)
            PadRipple(point: rippleAt, radius: 30).id(rippleID)
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(LinearGradient(stops: [.init(color: Color.white.opacity(0.22), location: 0),
                                             .init(color: Color.white.opacity(0), location: 0.45)],
                                     startPoint: .top, endPoint: .bottom))
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            VStack(spacing: 6) {
                Group {
                    switch st {
                    case .ready, .sent:
                        badge("mic.fill")
                    case .listening:
                        WaveBars(meter: liveMeter, active: micRunning)
                    }
                }
                .frame(height: 62)
                .padding(.bottom, 6)
                Text(big)
                    .font(.system(size: S(22), weight: .bold))
                    .tracking(1)
                if !small.isEmpty {
                    Text(small)
                        .font(.system(size: S(12.5), weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.82))
                }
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
        .background(PadGlow(meter: liveMeter, color: glow, live: micRunning, radius: 30))
        .scaleEffect(pressStart != nil ? 0.97 : 1)
        .animation(.easeOut(duration: 0.12), value: pressStart != nil)
        .animation(.easeInOut(duration: 0.25), value: st)
        .contentShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(
            PadTouches(onDown: { p in rippleAt = p; rippleID += 1; padDown() },
                       onUp: { m in padUp(m) },
                       onTwoFingers: { cursorBegin() },
                       onTwoFingersEnd: { cursorEnd() },
                       onCursor: { k in link.key(k) }))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(micRunning ? "结束说话" : "开始说话")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { micRunning ? haltMic() : startMic() }
        // 读屏时划不了：上下划选这几个动作代替手势
        .accessibilityAction(named: "撤销上一句") { undo() }
        .accessibilityAction(named: "换行") { pressKey("newline") }
        .accessibilityAction(named: "发送（回车）") { pressKey("enter") }
    }

    /// 说话板中间的话筒：放在一圈半透明的白色圆里，一看就是"按这里"
    func badge(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: S(28), weight: .semibold))
            .frame(width: 62, height: 62)
            .background(Circle().fill(Color.white.opacity(0.2)))
            .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.12), radius: 6, y: 3)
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
            haltMic()                         // 一直听的时候轻点：马上停
        } else if held >= 0.35 {
            stopMic()                         // 按住说话：松开马上停（说话板立刻变回蓝色，最后几个字电脑照样打出来）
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
