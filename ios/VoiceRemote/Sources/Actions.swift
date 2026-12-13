import SwiftUI
import UIKit

// 打字、剪贴板、识别、电脑消息处理、记录保存
extension ContentView {
    // MARK: 打字：实时同步到电脑
    func startTyping() {
        stopMic()
        editingID = nil
        draft = ""
        synced = ""
        typing = true
    }

    /// 改最后一句：电脑上只退格改动的部分
    func beginEdit(_ line: Line) {
        stopMic()
        finishTyping()
        editingID = line.id
        draft = line.text
        synced = line.text
        typing = true
    }

    /// 选好字后（拼音没在拼）：和电脑上的对比，只退格改动的部分再补上新字
    func syncDraft(_ t: String) {
        let old = Array(synced.unicodeScalars), new = Array(t.unicodeScalars)
        var n = 0
        while n < min(old.count, new.count) && old[n] == new[n] { n += 1 }
        link.backspace(old.count - n)
        if n < new.count {
            var rest = String.UnicodeScalarView()
            rest.append(contentsOf: new[n...])
            link.final(String(rest))
        }
        synced = t
    }

    /// 打的这段存进记录
    func commitTyped() {
        let t = synced
        if let id = editingID, let i = history.firstIndex(where: { $0.id == id }) {
            if t.isEmpty {
                history.remove(at: i)
            } else if history[i].text != t {
                link.learn(old: history[i].text, new: t)   // 电脑从你的改动里学词，下次就认对了
                history[i].text = t
                history[i].sid = nil      // 自己改过了，之后电脑的纠错不再覆盖它
            }
            tailIntact = true
        } else if !t.isEmpty {
            appendLine(Line(text: t))
            tailIntact = true
            markSent(t)
        }
        editingID = nil
        draft = ""
        synced = ""
    }

    /// 键盘上的换行：这段存进记录，电脑上按回车，接着打下一段
    func returnPressed() {
        commitTyped()
        link.key("enter")
        tailIntact = false
    }

    func finishTyping() {
        guard typing else { return }
        typing = false
        commitTyped()
    }

    // MARK: 剪贴板
    /// 只有真读到了「打开 App 之后新复制的、不是空的字」才显示剪贴板那一栏；
    /// 没连电脑、App 不在前台、读不到（iOS 没允许）、只有空格换行，都不显示
    func checkClipboard() {
        let pb = UIPasteboard.general
        guard clipPreview, pb.hasStrings, pb.changeCount != clipSeen else {   // 先只看有没有新字（不会弹「允许粘贴」）
            clipAvailable = false
            return
        }
        guard link.isConnected, phase == .active else {
            clipAvailable = false          // 先不读；连上电脑、回到前台再看
            return
        }
        // 每份新内容只读一次（读一次 iOS 可能问一次「允许粘贴」）
        if clipReadCount != pb.changeCount {
            clipReadCount = pb.changeCount
            let t = (pb.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            clipText = t
            if t.isEmpty {                 // 空的、读不到：这份就算看过了，不再提示
                clipSeen = pb.changeCount
            }
        }
        clipAvailable = !clipText.isEmpty
    }

    func dismissClip() {
        clipSeen = UIPasteboard.general.changeCount
        clipAvailable = false
    }

    func pasteClipboard() {
        let s = clipText.isEmpty
            ? (UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : clipText
        dismissClip()
        guard !s.isEmpty else {
            showToast("剪贴板是空的")
            return
        }
        stopMic()
        sendText(s, kind: "clip")
    }

    // MARK: 小工具
    func select(_ line: Line) {
        finishTyping()
        if line.kind == "photo", let im = ContentView.thumb(line.img) {   // 照片：点一下复制图片
            UIPasteboard.general.image = im
            clipSeen = UIPasteboard.general.changeCount
            showToast("已复制图片")
        } else {
            copy(line.text, "已复制")
        }
        selectedID = line.id
        let id = line.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if selectedID == id { selectedID = nil } }
    }

    func sendText(_ text: String, kind: String? = nil) {
        link.final(text)
        appendLine(Line(text: text, kind: kind))
        tailIntact = true
        markSent(text)
    }

    /// 变绿 1.5 秒：已发送
    func markSent(_ text: String) {
        lastSent = text
        showSent = true
        sentToken += 1
        let tk = sentToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if sentToken == tk { showSent = false } }
    }

    /// 截屏键：第一次框选截图，第二次退出截图。电脑截完会告诉手机（S X snipdone）；老版电脑端不说，就 20 秒后自动复原
    func toggleSnip() {
        if snipping {
            pressKey("escape")
        } else {
            pressKey("screenshot")
            snipping = true
            snipToken += 1
            let tk = snipToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { if snipToken == tk { snipping = false } }
        }
    }

    func pressKey(_ name: String) {
        if name != "screenshot" { snipping = false }   // 按了别的键：截图已结束或被退出（按下时键帽已经震过了）
        link.key(name)
        tailIntact = false   // 电脑上光标后面多了别的，不能再退格替换上一句
    }

    /// preview：复制完在剪贴板那一栏显示出来（点一下打到电脑上）；复制全部记录这种长的不显示
    func copy(_ text: String, _ msg: String, preview: Bool = true) {
        UIPasteboard.general.string = text
        let n = UIPasteboard.general.changeCount
        clipReadCount = n                             // 内容就是 text，不用再去读（不会弹「允许粘贴」）
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if preview && clipPreview && !t.isEmpty {
            clipText = t
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                pcClip = ""                               // 手机上刚复制的更新，电脑那一栏让位
                clipAvailable = link.isConnected
            }
        } else {
            clipSeen = n
            clipAvailable = false
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast(msg)
    }

    func showToast(_ msg: String) {
        toast = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if toast == msg { toast = nil } }
    }

    func clearHistory() {
        history.removeAll()
        try? FileManager.default.removeItem(at: ContentView.thumbDir)   // 照片缩略图一起删
        finishTyping()
        tailIntact = false
    }

    // MARK: 常用短语（存在手机里）
    var phrasesBinding: Binding<[String]> {
        Binding(get: {
            (try? JSONDecoder().decode([String].self, from: Data(phrasesData.utf8))) ?? []
        }, set: { v in
            phrasesData = String(decoding: (try? JSONEncoder().encode(v)) ?? Data("[]".utf8), as: UTF8.self)
        })
    }

    func addPhrase(_ t: String) {
        var p = phrasesBinding.wrappedValue
        if !p.contains(t) { p.insert(t, at: 0) }
        phrasesBinding.wrappedValue = p
        showToast("已加入常用短语")
    }

    // MARK: 更快开始说话
    var targetLabel: String {
        targetTitle.isEmpty ? targetApp : targetApp + " · " + targetTitle
    }

    /// 快捷指令 / 小组件 / 控制中心："开始说话"（一直听，再点说话板结束）
    func requestListen() {
        guard !micRunning else { return }
        if link.isConnected {
            startMic()
        } else {
            listenPending = true
            link.resume()
            showToast("正在连电脑，连上马上开始听")
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { listenPending = false }
        }
    }

    // MARK: 免拿手机
    func updateFlip() {
        if flipPause && (micRunning || pausedByFlip) { flip.start() } else { flip.stop() }
    }

    func endFlipPause() {
        guard pausedByFlip else { return }
        pausedByFlip = false
        UIApplication.shared.isIdleTimerDisabled = false
        updateFlip()
    }

    func updateHeadset() {
        let on = headset && link.isConnected
        if on {
            headsetCtl.start()
            if usePC { recorder.standby(true) }
        } else {
            recorder.standby(false)
            headsetCtl.stop()
        }
    }

    // MARK: 两种识别方式
    var usePC: Bool { engine != "phone" }
    var micRunning: Bool { usePC ? recorder.running : speech.running }
    var currentText: String { usePC ? pcCurrent : speech.current }
    var micError: String? { usePC ? (recorder.error ?? serverError) : speech.error }

    func startMic() {
        finishTyping()
        if usePC { recorder.start() } else { speech.start() }
    }

    /// wait：电脑识别时，松开后等电脑把这句最后的结果发回来（最多 3 秒）
    func stopMic(wait: Bool = false) {
        let pending = usePC && recorder.running && !pcCurrent.isEmpty
        recorder.stop()
        speech.stop()
        if wait && pending {
            awaiting = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { awaiting = false }
        }
    }

    /// 按了停止（轻点结束、灵动岛的「结束」、捏耳机、扣下手机）：不管在干什么，马上停。
    /// 没识别完的不要了，电脑也不再打字、不再改字；已经实时打到电脑上的半句留着，也记进历史
    func haltMic() {
        let pc = usePC && recorder.running
        let ph = !usePC && speech.running
        guard pc || ph else { stopMic(); return }
        link.audioHalt()                     // 先让电脑停，再关麦克风（关麦时剩下的一点声音电脑会扔掉）
        let realtime = UserDefaults.standard.object(forKey: "realtime") as? Bool ?? true
        let shown = pc ? pcCurrent : (realtime ? speech.current : "")
        if pc { recorder.stop() } else { speech.halt() }
        pcCurrent = ""
        awaiting = false
        let t = shown.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty {
            appendLine(Line(text: t))
            tailIntact = false               // 半句话，不能当整句撤销
        }
    }

    /// 电脑识别的结果
    func handleServer(_ m: Link.ServerMessage) {
        switch m {
        case .partial(let t):
            pcCurrent = t
            serverError = nil
        case .final(let id, let t):
            pcCurrent = ""
            awaiting = false
            serverError = nil
            if !t.isEmpty {
                appendLine(Line(text: t, sid: id))
                tailIntact = true
                markSent(t)
            }
        case .corrected(let id, let t):
            guard let i = history.lastIndex(where: { $0.sid == id }), history[i].text != t else { return }
            if history[i].orig == nil { history[i].orig = history[i].text }
            history[i].text = t
            history[i].fixed = true
            let uid = history[i].id
            if editingID == uid && synced != t {
                // 正在改这句：电脑上已经换成纠错后的，跟着换
                synced = t
                draft = t
            }
            flashIDs.insert(uid)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { flashIDs.remove(uid) }
        case .error(let e):
            serverError = e
            awaiting = false
            recorder.stop()
        case .windowAdmin(let a):
            targetAdmin = a
        case .adminState(let st):
            pcAdmin = st
            adminSwitching = false
        case .tip(let t):
            showToast(t)
        case .pcVersion(let v):
            pcVersion = v
        case .phoneLatest(let v):
            withAnimation(.easeInOut(duration: 0.25)) { phoneLatest = v }
        case .pcClip(let t):
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { pcClip = t }
        case .screen(let d):
            shotLoading = false
            if let img = UIImage(data: d) {
                screenImage = img
                screenTime = Date()
                snipping = false
                showScreen = true
            }
        case .target(let app, let title, let style):
            if app != targetApp && !targetApp.isEmpty {
                UISelectionFeedbackGenerator().selectionChanged()   // 换了软件：轻轻震一下
            }
            targetApp = app
            targetTitle = title
            targetStyle = style
        case .command("snipdone", _):
            // 电脑说框选截图结束了（截完 / Esc / 点了别处）
            snipToken += 1
            snipping = false
        case .command(let name, let spoken):
            dropSpoken(spoken)
            switch name {
            case "undo": undo()
            case "screenshot":
                snipping = true
                snipToken += 1
                let tk = snipToken
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { if snipToken == tk { snipping = false } }
            default:
                snipping = false
                tailIntact = false
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showToast("语音命令：" + (Self.commandNames[name] ?? name))
        case .replaced(let old, let new, let spoken):
            dropSpoken(spoken)
            if let i = history.lastIndex(where: { $0.text == old }) {
                history[i].text = new
                history[i].sid = nil
                let uid = history[i].id
                flashIDs.insert(uid)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { flashIDs.remove(uid) }
            }
            tailIntact = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            showToast("已改好")
        case .learned(let w):
            showToast("记住了：" + w)
        }
    }

    static let commandNames = ["enter": "回车", "newline": "换行", "space": "空格", "backspace": "退格",
                                       "tab": "Tab", "undo": "删掉上一句", "selectall": "全选", "copy": "复制",
                                       "paste": "粘贴", "cut": "剪切", "save": "保存", "screenshot": "截屏",
                                       "escape": "Esc"]

    /// 语音命令 / 语音改字那句话本身不算记录：手机识别时它已经进了记录，删掉；电脑识别时清掉正在说的
    func dropSpoken(_ spoken: String) {
        pcCurrent = ""
        awaiting = false
        if !usePC, let last = history.last, last.text == spoken { history.removeLast() }
    }

    /// 正在说的那句没说完：整句撤掉；否则删掉上一句打出去的字
    func undo() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if !currentText.isEmpty {
            if usePC {
                pcCurrent = ""            // 电脑丢掉这句并删掉已打的字
            } else {
                speech.dropSentence()
            }
            link.cancelSentence()
        } else if let last = history.last {
            // 合并过的（×2）：电脑上打了好几遍，撤销一遍
            if let n = last.count, n > 1 {
                history[history.count - 1].count = n - 1 > 1 ? n - 1 : nil
            } else {
                history.removeLast()
            }
            link.backspace(last.text.unicodeScalars.count)
            showSent = false
        }
    }

    /// 加一句记录：和上一句一模一样、一分钟内说的，合并成一条显示 ×2
    func appendLine(_ l: Line) {
        if let last = history.last, last.text == l.text,
           let t0 = last.t, let t1 = l.t, t1 - t0 < 60 {
            history[history.count - 1].count = (last.count ?? 1) + 1
            history[history.count - 1].t = t1
            return
        }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) { history.append(l) }
    }

    // MARK: 记录存在手机里，下次打开还在（最多留 300 句）
    static let historyKey = "history"

    static func loadHistory() -> [Line] {
        guard let d = UserDefaults.standard.data(forKey: historyKey),
              let h = try? JSONDecoder().decode([Line].self, from: d) else { return [] }
        return h
    }

    static func saveHistory(_ h: [Line]) {
        if let d = try? JSONEncoder().encode(Array(h.suffix(300))) {
            UserDefaults.standard.set(d, forKey: historyKey)
        }
    }
}
