import AppKit

/// 把剪贴板里的图片或文字钉在桌面上
@MainActor
enum ClipboardPin {
    static func pin(from pasteboard: NSPasteboard = .general) {
        let mouse = NSEvent.mouseLocation, urls = files(on: pasteboard)
        guard !urls.isEmpty else { place(contents(of: pasteboard), at: mouse); return }
        // 几张大照片要解码好一会儿，不在主线程上等
        Task { place(await Task.detached(priority: .userInitiated) { load(urls) }.value, at: mouse) }
    }

    private static func place(_ contents: [(image: CGImage, size: NSSize)], at mouse: NSPoint) {
        guard !contents.isEmpty else {
            NSSound.beep()
            CopyToast.show("剪贴板里没有图片或文字", success: false, near: mouse)
            return
        }
        for (i, content) in contents.enumerated() {
            // 多张图片依次错开，都能点到
            let size = content.size, shift = CGFloat(i) * 28
            PinManager.pin(content.image, frame: NSRect(x: mouse.x - size.width / 2 + shift, y: mouse.y - size.height / 2 - shift, width: size.width, height: size.height),
                           pointSize: size, lossless: true, remember: false)
        }
    }

    /// 一次最多钉住的图片文件数
    nonisolated static let fileLimit = 10
    /// 便签最多排这么多行；满是换行的文字能排出十几万像素高的图
    static let lineLimit = 300

    private static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// 复制文件时剪贴板还带有文件图标，不能当成图片；不是图片文件就不钉
    private nonisolated static func load(_ urls: [URL]) -> [(image: CGImage, size: NSSize)] {
        Array(urls.lazy.compactMap { NSImage(contentsOf: $0) }.compactMap(bitmap).prefix(fileLimit))
    }

    /// 优先取图片文件，其次图片数据，最后把文字排成一张便签
    static func contents(of pasteboard: NSPasteboard) -> [(image: CGImage, size: NSSize)] {
        let urls = files(on: pasteboard)
        guard urls.isEmpty else { return load(urls) }
        if let image = NSImage(pasteboard: pasteboard), let result = bitmap(image) { return [result] }
        guard let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .newlines),
              !text.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return note(text).map { [$0] } ?? []
    }

    private nonisolated static func bitmap(_ image: NSImage) -> (image: CGImage, size: NSSize)? {
        guard image.size.width >= 1, image.size.height >= 1 else { return nil }
        // 位图直接取原始像素；PDF 等矢量内容按 2 倍渲染
        if let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).max(by: { $0.pixelsWide < $1.pixelsWide }),
           let cg = rep.cgImage { return (cg, image.size) }
        return render(image.size) { image.draw(in: NSRect(origin: .zero, size: image.size)) }
    }

    private static func note(_ raw: String) -> (image: CGImage, size: NSSize)? {
        let limit = 4000, lines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var text = lines.prefix(lineLimit).joined(separator: "\n")
        if text.count > limit || lines.count > lineLimit { text = text.prefix(limit) + "…" }
        let string = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor(white: 0.12, alpha: 1),
        ])
        let drawing: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let bounds = string.boundingRect(with: NSSize(width: 460, height: CGFloat.greatestFiniteMagnitude), options: drawing)
        let inset: CGFloat = 14
        let size = NSSize(width: ceil(bounds.width) + 2 * inset, height: ceil(bounds.height) + 2 * inset)
        return render(size) {
            NSColor(srgbRed: 1, green: 0.98, blue: 0.9, alpha: 1).setFill()
            NSRect(origin: .zero, size: size).fill()
            string.draw(with: NSRect(x: inset, y: inset, width: ceil(bounds.width), height: ceil(bounds.height)), options: drawing)
        }
    }

    private nonisolated static func render(_ size: NSSize, _ draw: () -> Void) -> (image: CGImage, size: NSSize)? {
        let scale: CGFloat = 2
        guard let ctx = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage().map { ($0, size) }
    }
}
