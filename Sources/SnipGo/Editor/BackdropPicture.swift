import AppKit
import CryptoKit
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

/// 用作背景的图片：当前壁纸的快照或用户自己的图片，存在本机。按内容命名，同一张只存一份。
enum BackdropPicture {
    static let maximum = 12
    static var directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SnipGo/Backdrops", isDirectory: true)
    }()
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 4
        return cache
    }()

    /// 选择格里的小图；拖滑杆时界面会反复刷新，不能每次都解码
    private static let thumbnails = NSCache<NSString, CGImage>()
    /// 卡片预览用的中等大小；每拖一下都从 3840 像素缩下来会跟不上手
    private static let drafts: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 4
        return cache
    }()

    private static func file(_ id: String) -> URL? {
        guard id.count == 32, id.allSatisfy(\.isHexDigit) else { return nil }
        return directory.appendingPathComponent(id + ".jpg")
    }

    /// 最近添加的在前
    static func all() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        return files.filter { $0.pathExtension == "jpg" }.sorted { date($0) > date($1) }.map { $0.deletingPathExtension().lastPathComponent }
    }

    static func exists(_ id: String) -> Bool { file(id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    static func image(_ id: String) -> CGImage? {
        if let cached = cache.object(forKey: id as NSString) { return cached }
        guard let url = file(id), let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        cache.setObject(image, forKey: id as NSString)
        return image
    }

    static func thumbnail(_ id: String) -> CGImage? { small(id, 120, thumbnails) }
    static func draft(_ id: String) -> CGImage? { small(id, 1280, drafts) }

    private static func small(_ id: String, _ side: Int, _ cache: NSCache<NSString, CGImage>) -> CGImage? {
        if let cached = cache.object(forKey: id as NSString) { return cached }
        guard let url = file(id), let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary)
        if let small { cache.setObject(small, forKey: id as NSString) }
        return small
    }

    /// 存一份并返回编号；超过数量时去掉最早的
    static func add(_ image: CGImage) throws -> String {
        guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { throw CocoaError(.fileWriteUnknown) }
        let id = SHA256.hash(data: jpeg).prefix(16).map { String(format: "%02x", $0) }.joined()
        guard let url = file(id) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try jpeg.write(to: url, options: .atomic)
        for old in all().dropFirst(maximum) { remove(old) }
        return id
    }

    static func add(_ url: URL) throws -> String {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                         kCGImageSourceThumbnailMaxPixelSize: 3840] as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "无法读取这张图片。"])
        }
        return try add(image)
    }

    static func remove(_ id: String) {
        for cache in [cache, thumbnails, drafts] { cache.removeObject(forKey: id as NSString) }
        if let url = file(id) { try? FileManager.default.removeItem(at: url) }
    }

    /// 桌面图标以下的画面，包括第三方动态壁纸；拿不到时读系统设置里的壁纸文件
    @MainActor
    static func wallpaper(of screen: NSScreen) async throws -> CGImage {
        if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
           let display = content.displays.first(where: { $0.displayID == ScreenSnapshotter.displayID(of: screen) }) {
            let icons = Int(CGWindowLevelForKey(.desktopIconWindow)), me = ProcessInfo.processInfo.processIdentifier
            let layers = content.windows.filter { $0.windowLayer < icons && $0.owningApplication.map { $0.processID != me } ?? false && $0.frame.intersects(display.frame) }
            if !layers.isEmpty {
                let config = SCStreamConfiguration(), scale = min(screen.backingScaleFactor, 3840 / max(screen.frame.width, screen.frame.height))
                config.width = Int(screen.frame.width * scale)
                config.height = Int(screen.frame.height * scale)
                config.showsCursor = false
                config.captureResolution = .best
                if let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, including: layers), configuration: config) { return image }
            }
        }
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen), let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "读不到当前壁纸。"]) }
        return image
    }
}

/// 背景的选择格：预设颜色、当前壁纸、自己的图片
struct BackdropSwatches: View {
    @Binding var value: Backdrop
    @State private var pictures: [String] = []
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 34, maximum: 34), spacing: 11)], alignment: .leading, spacing: 8) {
                ForEach(Backdrop.presets.indices, id: \.self) { i in
                    swatch(Backdrop.presets[i].name, isOn: value.picture == nil && value.preset == i) {
                        LinearGradient(colors: Backdrop(preset: i).colors.map(Color.init(nsColor:)), startPoint: .topLeading, endPoint: .bottomTrailing)
                    } action: { value.preset = i; value.picture = nil }
                }
                ForEach(pictures, id: \.self) { id in
                    swatch("图片背景", isOn: value.picture == id) {
                        if let image = BackdropPicture.thumbnail(id) { Image(decorative: image, scale: 1).resizable().scaledToFill() } else { Color.gray }
                    } action: { value.picture = id }
                    .contextMenu { Button("删除") { remove(id) } }
                }
                swatch("使用当前壁纸", isOn: false) { icon("menubar.dock.rectangle") } action: { useWallpaper() }
                swatch("选择图片…", isOn: false) { icon("plus") } action: { choose() }
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
        }
        .task { await reload() }
    }

    /// 列目录和做小图都在后台，做好了再显示
    private func reload() async {
        pictures = await Task.detached(priority: .userInitiated) {
            let ids = BackdropPicture.all()
            for id in ids { _ = BackdropPicture.thumbnail(id) }
            return ids
        }.value
    }

    private func icon(_ name: String) -> some View {
        Color.primary.opacity(0.08).overlay(Image(systemName: name).font(.system(size: 12)).foregroundStyle(.secondary))
    }

    private func swatch(_ title: String, isOn: Bool, @ViewBuilder _ content: () -> some View, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            content()
                .frame(width: 34, height: 26)
                .clipShape(.rect(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor, lineWidth: isOn ? 2 : 0).padding(-3))
                .contentShape(.rect)
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title)
    }


    private func useWallpaper() {
        let before = (value.preset, value.picture)
        Task { @MainActor in
            let mouse = NSEvent.mouseLocation
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
            do {
                let image = try await BackdropPicture.wallpaper(of: screen)
                let id = try await Task.detached(priority: .userInitiated) { try BackdropPicture.add(image) }.value
                if before == (value.preset, value.picture) { value.picture = id }   // 等待时又选了别的，以后选的为准
                problem = nil
                await reload()
            } catch { problem = error.localizedDescription }
        }
    }

    private func choose() {
        let window = NSApp.keyWindow, panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "选择用作背景的图片"
        if let level = window?.level { panel.level = NSWindow.Level(rawValue: level.rawValue + 1) }   // 盖在截图遮罩上面
        if panel.runModal() == .OK, let url = panel.url {
            // 当场做完：晚一步生效的话，紧接着按复制会导出旧背景，关掉卡片后又会冒出来
            do {
                value.picture = try BackdropPicture.add(url)
                problem = nil
            } catch { problem = error.localizedDescription }
            Task { await reload() }
        }
        window?.makeKeyAndOrderFront(nil)
    }

    private func remove(_ id: String) {
        BackdropPicture.remove(id)
        if value.picture == id { value.picture = nil }
        pictures.removeAll { $0 == id }
    }
}
