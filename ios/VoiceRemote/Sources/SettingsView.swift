import SwiftUI
import UIKit

// 设置页：最上面一张电脑卡片，下面按用途分组，每行前面一个彩色小图标（和 iPhone 自带设置一个样子）
extension ContentView {
    /// 一行设置的标题：彩色圆角小方块图标 + 文字（+ 一行小字说明）
    func setRow(_ title: String, _ icon: String, _ color: Color, sub: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.gradient))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let sub {
                    Text(sub).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 最上面的电脑卡片：连着哪台电脑、走的哪条线、两边版本
    var pcCard: some View {
        let on = link.isConnected
        return HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(LinearGradient(colors: on ? [Color(red: 0.18, green: 0.55, blue: 1), Color(red: 0.04, green: 0.36, blue: 0.95)]
                                                    : [Color.gray.opacity(0.6), Color.gray.opacity(0.4)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 54, height: 54)
            VStack(alignment: .leading, spacing: 4) {
                Text(on ? (pcName.isEmpty ? "电脑" : pcName) : "没连上电脑")
                    .font(.headline)
                HStack(spacing: 6) {
                    Circle().fill(on ? Palette.green : Color.orange).frame(width: 7, height: 7)
                    Text(on ? (link.remote ? "在外面 · 通过 Tailscale" : "家里 Wi‑Fi") : (link.reconnecting ? "正在重连…" : "没有连接"))
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                Text("手机 \(Link.appVersion) · 电脑 " + (pcVersion.map { $0 == 0 ? "太旧" : "\($0)" } ?? "—"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
    }

    // MARK: 设置
    /// 设置页：6 组，每行尽量一句话；说明文字都收进「使用帮助」里
    var settingsView: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    // ---- 电脑 ----
                    Section {
                        pcCard
                        Toggle(isOn: Binding(get: { pcAdmin == "on" }, set: { switchAdmin($0) })) {
                            setRow("管理员身份", "lock.shield.fill", .red, sub: adminNote)
                        }
                        .disabled(!link.isConnected || pcAdmin.isEmpty || adminSwitching)
                    }

                    // ---- 识别 ----
                    Section {
                        Picker("识别方式", selection: $engine) {
                            Text("电脑识别").tag("pc")
                            Text("手机识别").tag("phone")
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                        if !usePC {
                            Toggle(isOn: $realtime) { setRow("边说边出字", "text.cursor", .blue) }
                            Toggle(isOn: $onDevice) { setRow("离线识别", "iphone", .indigo) }
                                .disabled(!speech.onDeviceSupported)
                            Picker(selection: $silence) {
                                Text("0.6 秒").tag(0.6)
                                Text("1 秒").tag(1.0)
                                Text("1.5 秒").tag(1.5)
                                Text("2 秒").tag(2.0)
                            } label: { setRow("停顿多久算一句", "timer", .orange) }
                        }
                    } header: {
                        Text("识别")
                    } footer: {
                        Text(usePC ? "电脑识别更准，还会用 AI 纠错。" : "手机识别没有 AI 纠错，电脑不在身边时用。")
                    }

                    // ---- 说话 ----
                    Section("说话") {
                        Toggle(isOn: $bigPad) { setRow("大说话板", "rectangle.portrait", .blue) }
                        Toggle(isOn: $flipPause) { setRow("扣下手机暂停", "iphone.gen3.radiowaves.left.and.right", .green) }
                        Toggle(isOn: $headset) { setRow("捏耳机开始/结束", "airpodspro", .gray, sub: headset ? "比较费电" : nil) }
                    }

                    // ---- 打字 ----
                    Section("打字") {
                        Toggle(isOn: $autoStyle) { setRow("按软件调整标点", "wand.and.stars", .purple) }
                        Toggle(isOn: $clipPreview) { setRow("新复制的字提示一下", "doc.on.clipboard", .teal) }
                    }

                    // ---- 通用 ----
                    Section {
                        Picker(selection: $appearance) {
                            Text("深色").tag("dark")
                            Text("浅色").tag("light")
                            Text("跟随系统").tag("system")
                        } label: { setRow("外观", "circle.lefthalf.filled", .indigo) }
                        Button { showHelp = true } label: {
                            HStack {
                                setRow("使用帮助", "questionmark", .orange)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .foregroundStyle(Palette.fg)
                    }

                    // ---- 记录 ----
                    Section("记录") {
                        Button {
                            showSettings = false   // 关掉设置页才看得到「已复制」提示
                            copy(history.map(\.text).joined(separator: "\n"), "已复制全部记录", preview: false)
                        } label: { setRow("复制全部记录", "doc.on.doc", .blue) }
                        .foregroundStyle(Palette.fg)
                        .disabled(history.isEmpty)
                        Button(role: .destructive) { clearHistory() } label: {
                            setRow("清空记录", "trash", .red)
                        }
                        .disabled(history.isEmpty)
                    }

                    Section {
                        Button(role: .destructive) {
                            showSettings = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { confirmDisconnect = true }
                        } label: {
                            Text("断开并忘掉这台电脑").frame(maxWidth: .infinity)
                        }
                        .disabled(!link.isConnected && !link.reconnecting)
                    }
                    .id("bottom")
                }
                .onAppear {
                    if Demo.on && Demo.shot == "settings-bottom" {   // 截图用：滚到最下面
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showHelp) { helpView }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showSettings = false }
                }
            }
        }
        .presentationDetents([.large])
    }

    /// 管理员那行的小字：只在需要说明的时候出现
    var adminNote: String? {
        if adminSwitching { return "正在切换，几秒后自动连回来" }
        if pcAdmin == "setup" { return "第一次要在电脑上点一下「是」" }
        if pcAdmin.isEmpty && link.isConnected { return "电脑端太旧，更新后才能切" }
        return "管理员窗口里也能打字"
    }

    // MARK: 使用帮助（原来散在设置页各处的说明都在这里）
    var helpView: some View {
        Form {
            Section("说话板") {
                helpLine("hand.point.up.left.fill", "按住说话，松开结束")
                helpLine("hand.tap.fill", "轻点一下一直听，再点一下结束")
                helpLine("arrow.left.arrow.right", "左划撤销，右划换行，上划发送")
                helpLine("hand.raised.fingers.spread.fill", "两根手指划，移动电脑上的光标")
                Button {
                    seenPadTip = false
                    showHelp = false
                    showSettings = false
                } label: { Text("再看一遍演示") }
            }
            Section {
                helpLine("return", "回车 · 发送 · 换行 · 空格 · 退格")
                helpLine("arrow.uturn.backward", "删掉上一句 · 撤销")
                helpLine("doc.on.doc", "全选 · 复制 · 粘贴 · 剪切 · 保存一下")
                helpLine("delete.left", "先说「全选」再说「删除」，删掉选中的字")
                helpLine("scissors", "截屏 · 退出截图")
                helpLine("pencil", "把「明天」改成「后天」：改上一句")
                helpLine("app.badge", "打开浏览器 · 打开记事本 · 说话统计")
            } header: {
                Text("语音命令")
            } footer: {
                Text("整句只说这几个字才算命令。")
            }
            Section("更快开始说话") {
                helpLine("bolt.fill", "快捷指令「开始说话」可以设给操作按钮或轻点背面")
                helpLine("switch.2", "控制中心：添加控制，搜「语音输入」")
                helpLine("lock", "锁屏小组件：长按锁屏 → 自定 → 添加小组件")
                helpLine("applewatch", "Apple Watch 上打开「语音输入」点话筒说")
            }
            Section("小提示") {
                helpLine("keyboard", "点输入框打字，字直接同步到电脑上")
                helpLine("hand.point.up.braille", "上面一排和左边的键，按住 10 秒可以换成别的")
                helpLine("doc.on.clipboard", "总问「允许粘贴」：系统设置 → 语音输入 → 从其他 App 粘贴 → 允许")
                helpLine("textformat.size", "字的大小跟着系统的「文字大小」")
                helpLine("brain", "在手机上改过的词，电脑会记住")
            }
        }
        .navigationTitle("使用帮助")
        .navigationBarTitleDisplayMode(.inline)
    }

    func helpLine(_ icon: String, _ text: String) -> some View {
        Label {
            Text(text).font(.subheadline)
        } icon: {
            Image(systemName: icon).foregroundStyle(Palette.blue)
        }
    }
}
