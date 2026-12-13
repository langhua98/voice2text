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
    var settingsView: some View {
        NavigationStack {
            Form {
                Section { pcCard }

                // ---- 识别 ----
                Section {
                    Picker("识别方式", selection: $engine) {
                        Text("电脑识别").tag("pc")
                        Text("手机识别").tag("phone")
                    }
                    .pickerStyle(.segmented)
                    if !usePC {
                        Toggle(isOn: $realtime) { setRow("实时上屏", "text.cursor", .blue, sub: "边说边出字；关掉就一句说完再打") }
                        Toggle(isOn: $onDevice) {
                            setRow("离线识别", "iphone", .indigo,
                                   sub: speech.onDeviceSupported ? "不联网、更快；关掉用苹果服务器，可能更准" : "这台手机不支持中文离线识别")
                        }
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
                    Text(usePC
                         ? "电脑识别（推荐）：手机只收音，电脑识别并用 AI 纠错。"
                         : "手机识别（备用）：用苹果的语音识别，没有 AI 纠错。")
                }

                // ---- 打字 ----
                Section {
                    Toggle(isOn: $autoStyle) { setRow("按软件调整标点", "wand.and.stars", .purple, sub: "聊天不加句号，代码用英文标点，文档自动分段") }
                    Toggle(isOn: $clipPreview) { setRow("新复制的字提示一下", "doc.on.clipboard", .teal, sub: "点一下就打到电脑上") }
                } header: {
                    Text("打字")
                } footer: {
                    Text("在手机上改过的词，电脑会记住。iOS 总问「允许粘贴」的话：设置 → 语音输入 → 从其他 App 粘贴 → 允许。")
                }

                // ---- 说话方式 ----
                Section {
                    Toggle(isOn: $bigPad) { setRow("大说话板", "rectangle.portrait", .blue, sub: "收起按键，整块屏幕都是说话板") }
                    Toggle(isOn: $flipPause) { setRow("扣下手机暂停", "iphone.gen3.radiowaves.left.and.right", .green, sub: "只在「轻点一直听」时起作用") }
                    Toggle(isOn: $headset) { setRow("捏耳机开始/结束", "airpodspro", .gray, sub: "实验功能，麦克风一直待命比较费电") }
                } header: {
                    Text("说话方式")
                }

                // ---- 外观 ----
                Section {
                    Picker(selection: $appearance) {
                        Text("深色").tag("dark")
                        Text("浅色").tag("light")
                        Text("跟随系统").tag("system")
                    } label: { setRow("外观", "circle.lefthalf.filled", .indigo) }
                    Button {
                        seenPadTip = false
                        showSettings = false
                    } label: { setRow("再看一遍说话板用法", "hand.tap", .pink) }
                    .foregroundStyle(Palette.fg)
                } header: {
                    Text("外观")
                } footer: {
                    Text("字的大小跟着 设置 → 显示与亮度 → 文字大小。上面一排和说话板左边的键，按住 10 秒可以换成别的。")
                }

                // ---- 帮助 ----
                Section {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("回车 · 发送 · 换行 · 空格 · 退格")
                            Text("删掉上一句 · 撤销")
                            Text("全选（全部选中）· 复制 · 粘贴 · 剪切 · 保存一下")
                            Text("删除 · 删掉：先说「全选」再说「删除」，删掉选中的字")
                            Text("截屏 · 退出截图")
                            Text("把「明天」改成「后天」：改上一句")
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    } label: { setRow("语音命令", "command", .orange, sub: "整句只说这几个字才算") }
                    DisclosureGroup {
                        Text("左划撤销，右划换行，上划发送；两根手指上下左右划移动光标。撤销是删掉刚打到电脑上的一句。截屏 = 电脑上的 Win+Shift+S，再点一次退出。点输入框可以打字，直接同步到电脑上。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } label: { setRow("说话板手势", "hand.draw", .blue) }
                    DisclosureGroup {
                        Text("• 快捷指令「开始说话」：可以设给操作按钮，或 辅助功能 → 触控 → 轻点背面。\n• 控制中心：长按空白处 → 添加控制 → 搜「语音输入」。\n• 锁屏小组件：长按锁屏 → 自定 → 添加小组件。\n• 说话时灵动岛和锁屏会显示「正在听…」。\n• Apple Watch：手表上打开「语音输入」点话筒说。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } label: { setRow("更快开始说话", "bolt.fill", .yellow) }
                } header: {
                    Text("帮助")
                }

                // ---- 电脑 ----
                Section {
                    Toggle(isOn: Binding(get: { pcAdmin == "on" }, set: { switchAdmin($0) })) {
                        setRow("电脑用管理员身份", "lock.shield.fill", .red,
                               sub: adminSwitching ? "电脑正在切换，几秒后自动连回来" : "管理员窗口里也能打字、粘贴、截屏")
                    }
                    .disabled(!link.isConnected || pcAdmin.isEmpty || adminSwitching)
                } header: {
                    Text("电脑")
                } footer: {
                    Text(pcAdmin == "setup"
                         ? "第一次切管理员时电脑上会弹 Windows 确认框，要在电脑上点「是」；以后手机上直接切。"
                         : pcAdmin.isEmpty ? "电脑端版本太旧，更新后才能在手机上切。"
                         : versionNote)
                }

                // ---- 记录 ----
                Section {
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
                } header: {
                    Text("记录")
                }

                Section {
                    Button(role: .destructive) {
                        showSettings = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { confirmDisconnect = true }
                    } label: {
                        setRow("断开并忘掉这台电脑", "power", .red)
                    }
                    .disabled(!link.isConnected && !link.reconnecting)
                } footer: {
                    VStack(spacing: 18) {
                        Text("断开后要重新扫电脑上的二维码才能连上。")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        // 最下面：App 名字和版本，像系统设置里的"关于"
                        VStack(spacing: 6) {
                            Image(systemName: "waveform")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(LinearGradient(colors: [Color(red: 0.18, green: 0.55, blue: 1), Color(red: 0.29, green: 0.29, blue: 1)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing)))
                            Text("语音输入 · 第 \(Link.appVersion) 版")
                                .font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showSettings = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// 电脑权限那组下面的说明（版本号不一样不提示：两边各管各的，照样能用）
    var versionNote: String {
        "切换时电脑端会重开，几秒后自动连回来。手机和电脑版本号不一样也能用；手机有新安装包时，顶部会提一句。"
    }
}
