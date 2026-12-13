import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// 发照片、文件给电脑（电脑存到「下载\手机发来的」，再粘贴到当前窗口）；
// 电脑上复制的文字显示在剪贴板那一栏，点一下复制到手机
extension ContentView {
    // MARK: 输入框里的「+」
    var attachButton: some View {
        Menu {
            Button { finishTyping(); showPhotoPicker = true } label: { Label("照片", systemImage: "photo.on.rectangle") }
            Button { finishTyping(); showFileImporter = true } label: { Label("文件", systemImage: "folder") }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: S(19), weight: .semibold))
                .foregroundStyle(Palette.fg)
                .frame(width: 40, height: 40)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LinearGradient(colors: [Palette.keyTop, Palette.keyBottom], startPoint: .top, endPoint: .bottom)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.fg.opacity(0.12), lineWidth: 1))
        }
        .disabled(!link.isConnected || upload != nil)
        .accessibilityLabel("发照片或文件到电脑")
    }

    /// 选照片、选文件的弹窗（挂在说话页上）
    func attachSheets<V: View>(_ v: V) -> some View {
        v.photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 9, matching: .images)
            .onChange(of: photoItems) { items in
                guard !items.isEmpty else { return }
                photoItems = []
                Task { await sendPhotos(items) }
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
                if case let .success(urls) = r { Task { await sendFiles(urls) } }
            }
    }

    // MARK: 发送
    /// 照片转成 JPEG（iPhone 拍的是 HEIC，电脑上很多软件贴不进去），一张一张发
    func sendPhotos(_ items: [PhotosPickerItem]) async {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd_HHmmss"
        let base = "照片_" + stamp.string(from: Date())
        for (i, item) in items.enumerated() {
            guard let raw = try? await item.loadTransferable(type: Data.self) else {
                showToast("这张照片读不出来")
                continue
            }
            let ui = UIImage(data: raw)
            let data = ui?.jpegData(compressionQuality: 0.9) ?? raw
            let name = base + (items.count > 1 ? "_\(i + 1)" : "") + ".jpg"
            await sendOne(name: name, data: data, kind: "photo", img: ui.flatMap(ContentView.saveThumb))
        }
    }

    func sendFiles(_ urls: [URL]) async {
        for url in urls {
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                showToast("读不了：" + url.lastPathComponent)
                continue
            }
            await sendOne(name: url.lastPathComponent, data: data, kind: "file")
        }
    }

    /// 发一个，等它发完再发下一个（进度条显示在输入框上面）
    @MainActor
    func sendOne(name: String, data: Data, kind: String, img: String? = nil) async {
        guard data.count <= 200 * 1024 * 1024 else { showToast("文件太大了（最大 200MB）"); return }
        upload = (name, 0)
        let done: Bool = await withCheckedContinuation { cont in
            var finished = false
            let ok = link.sendFile(name: name, data: data) { p in
                if upload?.name == name { upload = (name, p) }
                if p >= 1, !finished { finished = true; cont.resume(returning: true) }
            }
            if !ok { finished = true; cont.resume(returning: false) }
        }
        upload = nil
        if done {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            appendLine(Line(text: name, kind: kind, img: img))
        } else {
            showToast("电脑没连上，没发出去")
        }
    }

    /// 正在发：文件名 + 进度条
    var uploadChip: some View {
        let u = upload ?? ("", 0)
        return HStack(spacing: 10) {
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: S(18)))
                .foregroundStyle(Palette.blue)
            VStack(alignment: .leading, spacing: 5) {
                Text("正在发到电脑 · " + u.name)
                    .font(.system(size: S(12), weight: .semibold))
                    .foregroundStyle(Palette.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: u.progress)
                    .tint(Palette.blue)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.fg.opacity(0.06)))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    // MARK: 照片缩略图（聊天记录里显示）
    static var thumbDir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sent")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// 缩到最长边 720 存成 JPEG，返回文件名
    static func saveThumb(_ im: UIImage) -> String? {
        let side: CGFloat = 720
        let k = min(1, side / max(im.size.width, im.size.height))
        let size = CGSize(width: im.size.width * k, height: im.size.height * k)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in im.draw(in: CGRect(origin: .zero, size: size)) }
        guard let d = small.jpegData(compressionQuality: 0.8) else { return nil }
        let name = UUID().uuidString + ".jpg"
        return (try? d.write(to: thumbDir.appendingPathComponent(name))) != nil ? name : nil
    }

    private static let thumbCache = NSCache<NSString, UIImage>()
    static func thumb(_ name: String?) -> UIImage? {
        guard let name else { return nil }
        if let im = thumbCache.object(forKey: name as NSString) { return im }
        guard let im = UIImage(contentsOfFile: thumbDir.appendingPathComponent(name).path) else { return nil }
        thumbCache.setObject(im, forKey: name as NSString)
        return im
    }

    // MARK: 电脑上复制的文字
    var pcClipChip: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: S(13), weight: .semibold))
                    .foregroundStyle(Palette.blue)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.blue.opacity(0.14)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("电脑上复制的 · 点一下复制到手机")
                        .font(.system(size: S(10), weight: .semibold))
                        .foregroundStyle(Palette.sec)
                    Text(pcClip)
                        .font(.system(size: S(14), weight: .medium))
                        .foregroundStyle(Palette.fg)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { takePcClip() }

            Button { withAnimation { pcClip = "" } } label: {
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
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.blue.opacity(0.07)))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Palette.blue.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    /// 电脑上复制的字放进手机剪贴板，记进历史
    func takePcClip() {
        let t = pcClip
        guard !t.isEmpty else { return }
        UIPasteboard.general.string = t
        clipSeen = UIPasteboard.general.changeCount   // 自己放进去的，不用再提示"发到电脑"
        clipAvailable = false
        withAnimation { pcClip = "" }
        appendLine(Line(text: t, kind: "pcclip"))
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        showToast("已复制到手机")
    }
}
