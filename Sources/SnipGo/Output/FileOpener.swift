import AppKit
import UniformTypeIdentifiers

/// 打开磁盘上已有的图片来标注，或打开录屏来剪辑
enum FileOpener {
    static let types: [UTType] = [.image, .mpeg4Movie, .quickTimeMovie]

    @MainActor
    static func choose() {
        guard !CaptureCoordinator.shared.isActive else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        panel.directoryURL = AppSettings.saveDirectory
        panel.message = "选择图片来标注，或选择录屏来剪辑"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    @MainActor
    static func open(_ url: URL) {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .movie) == true { RecordingEditor.show(url) }
        else { CaptureCoordinator.shared.edit(imageAt: url) }
    }

    /// 读出图片并按拍摄方向摆正；size 为按 DPI 换算的 pt 尺寸
    static func load(_ url: URL) -> (image: CGImage, size: CGSize)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
        let turned = (info[kCGImagePropertyOrientation] as? Int ?? 1) != 1
        let image: CGImage?
        if turned {
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                   kCGImageSourceThumbnailMaxPixelSize: max(width, height)] as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        guard let image else { return nil }
        // Retina 截图标的是 144 DPI，按 2 倍显示；其他图片一个像素对应 1 pt
        let dpi = info[kCGImagePropertyDPIWidth] as? Double ?? 72, scale = dpi > 100 && dpi < 500 && url.pathExtension.lowercased() == "png" ? dpi / 72 : 1
        return (image, CGSize(width: Double(image.width) / scale, height: Double(image.height) / scale))
    }
}
