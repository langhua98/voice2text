import SwiftUI
import UIKit

// 历史记录列表
extension ContentView {
    // MARK: 历史记录：最新一句最亮，越往上越淡；隔了 5 分钟以上插一个时间；点一下选中并复制
    /// 第 i 句前面要不要插时间（和上一句隔了 5 分钟以上，或者是第一句）
    func divider(at i: Int) -> String? {
        guard let t = history[i].t else { return nil }
        if i > 0, let p = history[i - 1].t, t - p < 300 { return nil }
        let d = Date(timeIntervalSince1970: t)
        let cal = Calendar.current
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        if cal.isDateInToday(d) { f.dateFormat = "HH:mm" }
        else if cal.isDateInYesterday(d) { f.dateFormat = "昨天 HH:mm" }
        else { f.dateFormat = "M月d日 HH:mm" }
        return f.string(from: d)
    }

    func timeDivider(_ s: String) -> some View {
        Text(s)
            .font(.system(size: S(11), weight: .medium))
            .foregroundStyle(Palette.sec)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(Palette.fg.opacity(0.06)))
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .accessibilityLabel("时间 " + s)
    }

    var historyList: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if history.isEmpty {
                            // 还没说过话：一个小图标 + 怎么用，比一行灰字好认
                            VStack(spacing: 10) {
                                Image(systemName: "waveform")
                                    .font(.system(size: S(26), weight: .semibold))
                                    .foregroundStyle(Palette.blue)
                                    .frame(width: 58, height: 58)
                                    .background(Circle().fill(Palette.blue.opacity(0.12)))
                                Text("说句话试试")
                                    .font(.system(size: S(17), weight: .semibold))
                                    .foregroundStyle(Palette.fg)
                                Text("按住下面的蓝色板说话，松开就打到电脑上")
                                    .font(.system(size: S(13.5)))
                                    .foregroundStyle(Palette.sec)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 36)
                            .accessibilityElement(children: .combine)
                        }
                        ForEach(Array(history.enumerated()), id: \.element.id) { i, line in
                            if let d = divider(at: i) { timeDivider(d) }
                            historyRow(line, age: history.count - 1 - i)
                                // 说完的这句从下面的输入框飞上来
                                .transition(.asymmetric(
                                    insertion: .offset(y: 70).combined(with: .opacity)
                                        .combined(with: .scale(scale: 0.94, anchor: .bottomLeading)),
                                    removal: .opacity))
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 40)
                    .padding(.bottom, 10)
                    .frame(minHeight: geo.size.height, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onTapGesture { finishTyping() }   // 点空白处收起键盘
                }
                .scrollDismissesKeyboard(.interactively)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0),
                                             .init(color: .black, location: 0.3)],
                                     startPoint: .top, endPoint: .bottom))
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: history.count) { _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: typing) { _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { proxy.scrollTo("end", anchor: .bottom) }
                }
                // 下面多了 / 少了剪贴板那一栏：记录跟着滚到底，最后一句不被压住
                .onChange(of: pcClip.isEmpty) { _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                .onChange(of: clipAvailable) { _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                .onChange(of: geo.size.height) { _ in proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }

    /// 不是说的话：前面一个小标签说明从哪儿来的
    func kindTag(_ k: String) -> some View {
        let (icon, word, c): (String, String, Color) = {
            switch k {
            case "photo": return ("photo", "照片", Palette.green)
            case "file": return ("doc", "文件", Palette.green)
            case "pcclip": return ("desktopcomputer", "电脑复制", Palette.blue)
            default: return ("doc.on.clipboard", "剪贴板", Palette.sec)
            }
        }()
        return HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: S(9.5), weight: .bold))
            Text(word).font(.system(size: S(10.5), weight: .semibold))
        }
        .foregroundStyle(c)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(c.opacity(0.14)))
        .fixedSize()
        .accessibilityLabel(word)
    }

    /// age：倒数第几句（0 = 最新）。最新一句亮白，越旧越淡，但再旧也看得清
    func historyRow(_ line: Line, age: Int) -> some View {
        let sel = selectedID == line.id
        let flashing = flashIDs.contains(line.id)
        let isLast = age == 0
        let open = openFixIDs.contains(line.id)
        let fade = max(0.68, 1.0 - Double(age) * 0.07)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if line.kind == "photo", let im = ContentView.thumb(line.img) {
                    // 发出去的照片：直接显示图片
                    Image(uiImage: im)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 220, maxHeight: 240, alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.fg.opacity(0.1), lineWidth: 1))
                        .opacity(sel ? 1 : max(0.7, fade))
                        .accessibilityLabel("发到电脑的照片")
                } else {
                    if let k = line.kind { kindTag(k) }
                    Text(line.text)
                        .font(.system(size: S(isLast ? 16 : 15), weight: isLast ? .medium : .regular))
                        .foregroundStyle(Palette.fg.opacity(sel ? 1 : fade * (isLast ? 1 : 0.88)))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let n = line.count, n > 1 {
                    Text("×\(n)")
                        .font(.system(size: S(11), weight: .bold))
                        .foregroundStyle(Palette.sec)
                        .padding(.horizontal, 5)
                        .background(Capsule().fill(Palette.fg.opacity(0.1)))
                        .fixedSize()
                        .accessibilityLabel("说了 \(n) 遍")
                }
                if line.fixed == true {
                    // 纠正过：小图标，点一下看改了哪里
                    Button {
                        if open { openFixIDs.remove(line.id) } else { openFixIDs.insert(line.id) }
                    } label: {
                        Image(systemName: open ? "sparkles" : "sparkle")
                            .font(.system(size: S(11), weight: .bold))
                            .foregroundStyle(Palette.yellow)
                            .frame(width: 22, height: 18)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(open ? "收起纠正前的样子" : "AI 纠正过，看纠正前的样子")
                }
                Spacer(minLength: 0)
                if sel {
                    Label("已复制", systemImage: "checkmark")
                        .font(.system(size: S(11.5), weight: .semibold))
                        .foregroundStyle(Palette.blue)
                        .fixedSize()
                }
            }
            if open, let o = line.orig, o != line.text {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("原来")
                        .font(.system(size: S(10), weight: .bold))
                        .foregroundStyle(Palette.yellow)
                    Text(o)
                        .font(.system(size: S(13)))
                        .strikethrough(true, color: Palette.sec)
                        .foregroundStyle(Palette.sec)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(sel ? Palette.blue.opacity(0.2) : flashing ? Palette.yellow.opacity(0.12) : Color.clear))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(sel ? Palette.blue.opacity(0.55) : Color.clear, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { select(line) }
        .contextMenu {
            Button { select(line) } label: { Label("复制", systemImage: "doc.on.doc") }
            if isLast && tailIntact {
                Button { beginEdit(line) } label: { Label("修改（电脑上跟着改）", systemImage: "pencil") }
            }
            if line.kind != "photo" && line.kind != "file" {
                Button { sendText(line.text) } label: { Label("再发一次到电脑", systemImage: "arrow.up.circle") }
                Button { addPhrase(line.text) } label: { Label("加入常用短语", systemImage: "text.bubble") }
            }
            Button(role: .destructive) { history.removeAll { $0.id == line.id } } label: {
                Label("从记录里删掉", systemImage: "trash")
            }
        }
        .animation(.easeInOut(duration: 0.2), value: sel)
        .animation(.easeInOut(duration: 0.3), value: flashing)
        .animation(.easeInOut(duration: 0.2), value: open)
    }
}
