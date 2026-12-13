import SwiftUI
import UIKit

// 说话页上半部分：连接页、顶栏、各种提示条
extension ContentView {
    // MARK: 连接页（扫码）
    var connectView: some View {
        VStack(spacing: 20) {
            Spacer()
            ScanIllustration()
                .padding(.bottom, 6)
            Text("在电脑的「语音转文字」窗口点右上角手机图标，会显示一个二维码")
                .font(.callout)
                .foregroundStyle(Palette.sec)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button { showScanner = true } label: {
                Label("扫码连接", systemImage: "qrcode.viewfinder")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .background(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(LinearGradient(colors: [Color(red: 0.18, green: 0.55, blue: 1), Color(red: 0.04, green: 0.42, blue: 1)],
                                                 startPoint: .top, endPoint: .bottom)))
            }
            .buttonStyle(PressScale())
            .padding(.horizontal, 32)

            Text("也可以直接用 iPhone 相机扫电脑上的二维码")
                .font(.footnote)
                .foregroundStyle(Palette.sec)

            if case .connecting = link.state {
                HStack { ProgressView(); Text("正在连接…") }
                    .foregroundStyle(Palette.sec)
            }
            if case let .failed(why) = link.state {
                Text(why)
                    .foregroundStyle(Palette.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            Spacer()
            Spacer()
        }
        .sheet(isPresented: $showScanner) {
            ScannerSheet { url in link.connect(url: url) }
        }
    }

    // MARK: 说话页
    var talkView: some View {
        attachSheets(VStack(spacing: 0) {
            topBar
            historyList
            controls
                .opacity(link.isConnected ? 1 : 0.5)
                .saturation(link.isConnected ? 1 : 0.2)
                .animation(.easeInOut(duration: 0.3), value: link.isConnected)
        })
    }

    /// 顶部：设置 · 实时状态（像微信的「对方正在输入…」）· 断开
    var topBar: some View {
        HStack {
            Button { finishTyping(); showSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: S(18), weight: .medium))
                    .foregroundStyle(Palette.fg)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(KeyCap(radius: 13))
            .accessibilityLabel("设置")

            Spacer()
            VStack(spacing: 4) {
                titlePill
                    .modifier(Breathe(on: !link.isConnected))
                if link.isConnected && !targetApp.isEmpty {
                    targetLine
                }
                if link.isConnected && targetAdmin { adminChip }
                if link.isConnected && snipping { snipChip }
                if link.isConnected, let v = phoneLatest, v > Link.appVersion, v != dismissedUpdate {
                    updateChip(v)   // 有新的手机安装包：轻轻提一句，可以点掉（不装也照样能用）
                } else if !link.isConnected, let why = offlineReason {
                    Text(why)
                        .font(.system(size: S(11.5), weight: .medium))
                        .foregroundStyle(Color.orange.opacity(0.95))
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .lineLimit(1)
            Spacer()

            // 原来的"断开"挪进设置里了（太红、离手指太近，容易误点）；这里放常用短语
            Button { finishTyping(); showPhrases = true } label: {
                Image(systemName: "text.bubble")
                    .font(.system(size: S(17), weight: .semibold))
                    .foregroundStyle(Palette.fg)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(KeyCap(radius: 13))
            .accessibilityLabel("常用短语")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .frame(height: 56)
    }

    /// 顶部胶囊：信号点 · 电脑名字（或正在听…）· 走的哪条线（家里 Wi‑Fi / 在外面）
    var titlePill: some View {
        HStack(spacing: 7) {
            if justLinked {
                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: S(12), weight: .bold))
                    .foregroundStyle(Palette.green)
                    .transition(.scale.combined(with: .opacity))
            } else if link.isConnected {
                signalDot
            } else {
                ProgressView().tint(.orange).scaleEffect(0.7).frame(width: 14, height: 14)
            }
            Text(titleText)
                .font(.system(size: S(16), weight: .semibold))
                .foregroundStyle(justLinked ? Palette.green : link.isConnected ? Palette.fg : .orange)
                .contentTransition(.interpolate)
            if link.isConnected {
                routeTag
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, link.isConnected ? 5 : 12)
        .frame(height: 34)
        .background(Capsule().fill(pillTint.opacity(pillTint == Palette.fg ? 0.07 : 0.16)))
        .overlay(Capsule().strokeBorder(pillTint.opacity(pillTint == Palette.fg ? 0.1 : 0.45), lineWidth: 1))
        .shadow(color: justLinked ? Palette.green.opacity(0.55) : .clear, radius: 10)
        .scaleEffect(justLinked ? 1.06 : 1)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: titleText)
        .animation(.spring(response: 0.4, dampingFraction: 0.6), value: justLinked)
        .animation(.easeInOut(duration: 0.25), value: link.isConnected)
    }

    /// 胶囊的颜色：断了 = 橙色，刚连回来 = 绿色，平时 = 默认
    var pillTint: Color {
        if !link.isConnected { return .orange }
        if justLinked { return Palette.green }
        return Palette.fg
    }

    /// 走的哪条线：家里 = Wi‑Fi 图标；在外面 = 地球图标（蓝色，通过 Tailscale）
    var routeTag: some View {
        let out = link.remote
        let c = out ? Palette.blue : Palette.sec
        return HStack(spacing: 3) {
            Image(systemName: out ? "globe.asia.australia.fill" : "wifi")
                .font(.system(size: S(10), weight: .bold))
            Text(out ? "在外面" : "Wi‑Fi")
                .font(.system(size: S(10.5), weight: .semibold))
        }
        .foregroundStyle(c)
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(Capsule().fill(c.opacity(0.14)))
        .accessibilityLabel(out ? "在外面，通过 Tailscale 连着电脑" : "在家里的 Wi‑Fi 上连着电脑")
    }

    /// 信号点：绿 = 很快，黄 = 有点慢，红 = 很慢（来回一趟的时间）
    var signalDot: some View {
        let r = link.rtt ?? 0
        let c = r < 0.15 ? Palette.green : r < 0.5 ? Palette.yellow : Palette.red
        let word = r < 0.15 ? "连接很好" : r < 0.5 ? "连接有点慢" : "连接很慢"
        return Circle()
            .fill(c)
            .frame(width: 8, height: 8)
            .shadow(color: c.opacity(0.7), radius: 3)
            .accessibilityLabel(word)
    }

    /// 断开时说清楚为什么
    var offlineReason: String? {
        if case let .failed(why) = link.state {
            if why == Link.unreachable { return "电脑没开，或者手机和电脑不在同一个 WiFi" }
            if why == Link.unreachableOut { return "在外面：打开手机上的 Tailscale 才能连电脑" }
            if why.contains("正在重连") { return nil }   // 胶囊上已经写着「正在重连…」
            return why
        }
        return nil
    }

    /// 字会打到哪儿：电脑上当前的软件和窗口
    var targetLine: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: S(9), weight: .bold))
            Text(targetTitle.isEmpty ? targetApp : targetApp + " · " + targetTitle)
                .truncationMode(.tail)
            if autoStyle && targetStyle != "normal" {
                Text(targetStyle == "chat" ? "聊天" : targetStyle == "doc" ? "文档" : "代码")
                    .font(.system(size: S(9.5), weight: .bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Palette.fg.opacity(0.14)))
            }
        }
        .font(.system(size: S(11.5), weight: .medium))
        .foregroundStyle(Palette.sec)
        .frame(maxWidth: 230)
        .id(targetApp + targetTitle)
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.2), value: targetApp + targetTitle)
        .accessibilityLabel("字会打到 \(targetApp) \(targetTitle)")
    }

    /// 前台是管理员窗口：一键让电脑切到管理员身份
    var adminChip: some View {
        Button { switchAdmin(true) } label: {
            HStack(spacing: 4) {
                Image(systemName: adminSwitching ? "hourglass" : "lock.shield.fill")
                Text(adminSwitching ? "电脑正在切换…" : "管理员窗口打不进去 · 点这里切到管理员")
            }
            .font(.system(size: S(11.5), weight: .semibold))
            .foregroundStyle(Color.orange)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.orange.opacity(0.15)))
        }
        .buttonStyle(.plain)
        .disabled(adminSwitching)
        .accessibilityLabel("这个窗口是管理员权限，打不进去。点一下让电脑切到管理员身份")
    }

    /// 正在框选截图：人不在电脑前的话，直接截整个屏幕发到手机看
    var snipChip: some View {
        Button { requestScreen() } label: {
            HStack(spacing: 4) {
                Image(systemName: shotLoading ? "hourglass" : "iphone.and.arrow.forward")
                Text(shotLoading ? "正在截电脑屏幕…" : "不在电脑前？截整个屏幕发到手机")
            }
            .font(.system(size: S(11.5), weight: .semibold))
            .foregroundStyle(Palette.fg)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Palette.fg.opacity(0.14)))
        }
        .buttonStyle(.plain)
        .disabled(shotLoading)
    }

    /// 看电脑屏幕：电脑截整个屏幕（正在框选截图的先退出）发过来
    func requestScreen() {
        guard link.isConnected, !shotLoading else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        shotLoading = true
        link.requestScreen()
        if !showScreen { showToast("正在截电脑屏幕…") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            if shotLoading { shotLoading = false; showToast("电脑没发截图过来") }
        }
    }

    /// 有新的手机安装包：点文字说怎么装，点 × 不再提示这个版本
    func updateChip(_ v: Int) -> some View {
        HStack(spacing: 4) {
            Button {
                showToast("在电脑上下载最新安装包，用 Sideloadly 签名装到手机")
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                    Text("有新安装包（\(v)）· 装了才有新功能")
                }
            }
            .buttonStyle(.plain)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { dismissedUpdate = v }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: S(9), weight: .bold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("不再提示这个版本")
        }
        .font(.system(size: S(11.5), weight: .semibold))
        .foregroundStyle(Palette.blue)
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(Capsule().fill(Palette.blue.opacity(0.14)))
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    func switchAdmin(_ on: Bool) {
        guard link.isConnected else { showToast("电脑还没连上"); return }
        adminSwitching = true
        link.setAdmin(on)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { adminSwitching = false }
    }

    var titleText: String {
        if !link.isConnected { return everConnected ? "正在重连…" : "连接中…" }
        if justLinked { return "已连上" }
        if micRunning { return "正在听…" }
        if awaiting { return "识别中…" }
        if showSent { return "已发送" }
        return pcName.isEmpty ? "电脑" : pcName
    }
}
