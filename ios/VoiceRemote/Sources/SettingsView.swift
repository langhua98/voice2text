import SwiftUI
import UIKit

// 设置页
extension ContentView {
    // MARK: 设置
    var settingsView: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("识别方式", selection: $engine) {
                        Text("电脑识别").tag("pc")
                        Text("手机识别").tag("phone")
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("识别方式")
                } footer: {
                    Text(usePC
                         ? "推荐。手机只负责收音，电脑识别并用 AI 纠错，字总是实时打到电脑上。"
                         : "备用。用苹果的语音识别，在手机上出字再发给电脑，没有 AI 纠错。")
                }
                if !usePC {
                Section {
                    Toggle("实时上屏", isOn: $realtime)
                } footer: {
                    Text("开：边说边在电脑上出字，会随识别结果改动。关：一句话说完才打到电脑上。")
                }
                Section {
                    Toggle("离线识别", isOn: $onDevice)
                        .disabled(!speech.onDeviceSupported)
                } footer: {
                    Text(speech.onDeviceSupported
                         ? "在手机上识别，不用联网、更快、没有次数限制；关掉用苹果服务器识别，可能更准。"
                         : "这台手机不支持中文离线识别，会用苹果服务器识别（要联网）。")
                }
                Section {
                    Picker("停顿多久算一句", selection: $silence) {
                        Text("0.6 秒").tag(0.6)
                        Text("1 秒").tag(1.0)
                        Text("1.5 秒").tag(1.5)
                        Text("2 秒").tag(2.0)
                    }
                } footer: {
                    Text("说话中间停顿超过这个时间，就把这句话定下来，接着听下一句。")
                }
                }
                Section {
                    Toggle("按电脑上的软件调整标点", isOn: $autoStyle)
                } header: {
                    Text("智能")
                } footer: {
                    Text("微信、QQ 等聊天软件：句尾不加句号，说“换行”是 Shift+回车。写代码和命令行：用英文标点。Word、记事本、邮件：停顿 6 秒以上再说，自动另起一段。顶部会显示字会打到哪个软件。\n在手机上改过的词，电脑会记住，下次就认对了。")
                }
                Section {
                    Toggle("大说话板（收起按键）", isOn: $bigPad)
                } footer: {
                    Text("按键都收起来，整块屏幕是说话板，不看屏幕也不会按错。撤销、换行、发送、移光标用手势；回车、全选、截屏等用语音命令。")
                }
                Section {
                    Text("• 快捷指令 App 里有「开始说话」：可以设给操作按钮（15 Pro 以后机身侧面那个键），或 设置 → 辅助功能 → 触控 → 轻点背面。\n• 控制中心、锁屏底部的按钮：长按控制中心空白处 → 添加控制 → 搜「语音输入」。\n• 锁屏小组件：长按锁屏 → 自定 → 添加小组件 → 语音输入。\n• 说话时灵动岛和锁屏会显示「正在听…」和这句话。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("更快开始说话")
                }
                Section {
                    Toggle("扣下手机暂停，拿起来接着听", isOn: $flipPause)
                    Toggle("捏一下耳机开始/结束说话", isOn: $headset)
                } header: {
                    Text("不用拿手机")
                } footer: {
                    Text("扣下暂停：只在“轻点一直听”时起作用。\n耳机：AirPods 捏一下耳机柄（有线耳机按播放键）开始说话，再捏一下结束；打开后 App 放后台、手机放口袋里也能用，会用耳机的麦克风。麦克风会一直开着待命，比较费电，不用时请关掉。这是实验功能。\nApple Watch：手表上打开“语音输入”，点话筒说一句，字就打到电脑上。")
                }
                Section {
                    DisclosureGroup("语音命令（整句只说这几个字才算）") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("回车 · 发送 · 换行 · 空格 · 退格")
                            Text("删掉上一句 · 撤销")
                            Text("全选（全部选中）· 复制 · 粘贴 · 剪切 · 保存一下")
                            Text("截屏 · 退出截图")
                            Text("把「明天」改成「后天」：改上一句")
                            Text("说话板：左划撤销，右划换行，上划发送；两根手指上下左右划移动光标")
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Toggle("新复制的字提示一下", isOn: $clipPreview)
                } footer: {
                    Text("手机上新复制了文字，下面会显示前两行，点一下打到电脑上。iOS 会问「允许粘贴」：到 设置 → 语音输入 → 从其他 App 粘贴，选「允许」就不再问。")
                }
                Section {
                    Picker("外观", selection: $appearance) {
                        Text("深色").tag("dark")
                        Text("浅色").tag("light")
                        Text("跟随系统").tag("system")
                    }
                    Button("再看一遍说话板用法") {
                        seenPadTip = false
                        showSettings = false
                    }
                } header: {
                    Text("外观")
                } footer: {
                    Text("字的大小跟着 设置 → 显示与亮度 → 文字大小。上面一排和说话板左边的键，长按可以换成别的。")
                }
                Section("记录") {
                    Button {
                        showSettings = false   // 关掉设置页才看得到「已复制」提示
                        copy(history.map(\.text).joined(separator: "\n"), "已复制全部记录")
                    } label: {
                        Label("复制全部记录", systemImage: "doc.on.doc")
                    }
                    .disabled(history.isEmpty)
                    Button(role: .destructive) { clearHistory() } label: {
                        Label("清空记录", systemImage: "trash")
                    }
                    .disabled(history.isEmpty)
                }
                Section {
                    Toggle(isOn: Binding(get: { pcAdmin == "on" }, set: { switchAdmin($0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("电脑用管理员身份运行")
                            if adminSwitching { Text("电脑正在切换，几秒后自动连回来").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .disabled(!link.isConnected || pcAdmin.isEmpty || adminSwitching)
                } header: {
                    Text("电脑权限")
                } footer: {
                    Text(pcAdmin == "setup"
                         ? "管理员窗口（比如「管理员: PowerShell」）里要打字、粘贴、截屏，电脑得用管理员身份。第一次打开时电脑上会弹 Windows 确认框，要在电脑上点「是」；以后手机上直接切，不会再弹。"
                         : pcAdmin.isEmpty ? "电脑端版本太旧，更新后才能在手机上切。"
                         : "管理员窗口（比如「管理员: PowerShell」）里要打字、粘贴、截屏，电脑得用管理员身份。切换时电脑端会重开，几秒后自动连回来。")
                }
                Section {
                    LabeledContent("手机 App 版本", value: "\(Link.appVersion)")
                    LabeledContent("电脑端版本", value: pcVersion.map { $0 == 0 ? "太旧，没有版本号" : "\($0)" } ?? "没连上")
                    if let v = pcVersion, v != Link.appVersion {
                        if Link.appVersion < v {
                            SwiftUI.Link("下载最新手机安装包（在电脑上签名安装）",
                                  destination: URL(string: "https://github.com/langhua98/voice2text/releases/latest")!)
                        }
                    }
                } header: {
                    Text("版本")
                } footer: {
                    Text(pcVersion.map { v in
                        v == Link.appVersion ? "两边版本一样。"
                        : Link.appVersion < v ? "手机 App 比电脑端旧，新功能可能用不了。在电脑上下载最新安装包，签名后装到手机上。"
                        : "电脑端比手机 App 旧，新功能可能用不了。在电脑上重新打包电脑端。"
                    } ?? "连上电脑后会比一比两边的版本。")
                }
                Section {
                    Button(role: .destructive) {
                        showSettings = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { confirmDisconnect = true }
                    } label: {
                        Label("断开并忘掉这台电脑", systemImage: "power")
                    }
                    .disabled(!link.isConnected && !link.reconnecting)
                } footer: {
                    Text("断开后要重新扫电脑上的二维码才能连上。")
                }
                Section {
                    Text("撤销：删掉刚打到电脑上的一句。截屏按的是电脑上的 Win+Shift+S（框选截图），再点一次是 Esc 退出截图；复制、粘贴是 Ctrl+C、Ctrl+V。点输入框可以打字，打的字直接同步到电脑上。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
}
