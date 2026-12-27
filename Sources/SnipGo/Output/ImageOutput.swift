import AppKit
import ImageIO
import SnipCore
import UniformTypeIdentifiers
import os

/// 供剪贴板、另存和拖出共享的原尺寸 PNG。由历史记录和在途操作管理生命周期。
final class CaptureFile: Sendable {
    let url: URL
    let byteCount: Int
    let width: Int
    let height: Int
    let preview: CGImage

    init(url: URL, byteCount: Int, width: Int, height: Int, preview: CGImage) {
        self.url = url
        self.byteCount = byteCount
        self.width = width
        self.height = height
        self.preview = preview
    }

    /// 读取上次运行留下的文件，损坏时返回 nil
    static func load(_ url: URL) -> CaptureFile? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 224] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return CaptureFile(url: url, byteCount: bytes, width: width, height: height, preview: preview)
    }

    /// 未标注的底图和标注记录，与图片放在一起、同名区分；没有标注过的截图没有这两个文件
    var editBase: URL { sidecar("png") }
    var editRecord: URL { sidecar("json") }
    /// 图中的文字，供历史搜索
    var textIndex: URL { sidecar("txt") }
    private func sidecar(_ type: String) -> URL {
        let id = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: ImageOutput.storePrefix, with: "")
        return url.deletingLastPathComponent().appendingPathComponent("\(ImageOutput.editPrefix)\(id).\(type)")
    }

    fileprivate var storedURLs: [URL] { [url, editBase, editRecord, textIndex] }

    deinit {
        ImageOutput.encoded.removeObject(forKey: url as NSURL)
        // 清空历史时一次要删几百个文件，不在主线程上等；退出前由 finishCleanup 等它删完
        let files = storedURLs
        ImageOutput.cleanup.async { ImageOutput.removeStoredFiles(files) }
    }
}

enum ImageOutput {
    static let soundPath = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
    private static let queue = DispatchQueue(label: "snipgo.image-output", qos: .userInitiated)
    fileprivate static let cleanup = DispatchQueue(label: "snipgo.capture-cleanup", qos: .utility)
    /// 等移出历史的截图真正从磁盘上删掉
    static func finishCleanup() { cleanup.sync {} }
    /// 历史只管理单个文件。即使有同名目录也不会递归删除其中的内容。
    fileprivate static func removeStoredFiles(_ urls: [URL]) {
        for url in urls { unlink(url.path) }
    }
    /// 主动清空不等拖放、识别等消费者释放引用。与写入串行，避免退出后留下底图。
    static func discard(_ files: [CaptureFile]) {
        discardURLs(files.flatMap(\.storedURLs))
    }

    private static func discardURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        cleanup.async {
            queue.sync { removeStoredFiles(urls) }
        }
    }

    /// 钉图会先显示、再异步编码。清空时连尚未交给主线程的文件也要清理，
    /// 并且清空之后才开始执行的旧任务不能再写盘。
    final class PendingPins: Sendable {
        private let urls = OSAllocatedUnfairLock<Set<URL>?>(initialState: [])

        fileprivate func begin(_ url: URL) throws {
            guard urls.withLock({ $0?.insert(url).inserted == true }) else { throw CancellationError() }
        }

        @discardableResult
        func finish(_ url: URL) -> Bool { urls.withLock { $0?.remove(url) != nil } }

        func invalidate() {
            let pending = urls.withLock { value in
                defer { value = nil }
                return value ?? []
            }
            ImageOutput.discardURLs(Array(pending))
        }
    }
    private static let pngType = UTType.png.identifier as CFString
    private static let jpegType = UTType.jpeg.identifier as CFString
    private static let heicType = UTType.heic.identifier as CFString

    private static let sound = NSSound(contentsOfFile: soundPath, byReference: true) ?? NSSound(named: "Pop")
    /// 文件名里的时间；主线程和后台都会用
    static func stamp(_ date: Date = Date()) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02d_%02d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
    fileprivate static let encoded: NSCache<NSURL, NSData> = {
        let cache = NSCache<NSURL, NSData>()
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 3
        return cache
    }()
    /// 最近截图的存放目录。应用启动时改到「应用支持」下，退出后仍保留。
    static var storeDirectory = FileManager.default.temporaryDirectory
    static let storePrefix = "SnipGo-", editPrefix = "SnipGoEdit-"

    static func useApplicationSupport() {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let url = support.appendingPathComponent("SnipGo/Recent", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            storeDirectory = url
        } catch { NSLog("SnipGo: 无法创建最近截图目录：%@", error.localizedDescription) }
    }

    /// 上次运行留下的截图，新的在前。只看 date 之前的文件，不碰本次运行正在写的；超出 limit 或损坏的一并删除。
    static func storedFiles(before date: Date, limit: Int) async -> [(file: CaptureFile, time: Date)] {
        let directory = storeDirectory
        // 无法创建专用目录时仍可临时保存本次截图，但不扫描和清理共享临时目录。
        guard directory != FileManager.default.temporaryDirectory else { return [] }
        return (try? await run { try scan(directory, before: date, limit: limit) }) ?? []
    }

    /// 清空时启动恢复可能尚未回到主线程。直接安排清理，确保紧接着退出也会等到旧文件删除。
    static func discardStoredFiles(before date: Date) {
        let directory = storeDirectory
        guard directory != FileManager.default.temporaryDirectory else { return }
        cleanup.async { queue.sync { _ = try? scan(directory, before: date, limit: 0) } }
    }

    private static func scan(_ directory: URL, before date: Date, limit: Int) throws -> [(file: CaptureFile, time: Date)] {
        let files = FileManager.default
        let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey, .isRegularFileKey])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        let found = entries.filter { $0.lastPathComponent.hasPrefix(storePrefix) && $0.pathExtension == "png" }
            .compactMap { url in (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate).map { (url, $0) } }
            .filter { $0.1 < date }
            .sorted { $0.1 > $1.1 }
        var kept: [(file: CaptureFile, time: Date)] = []
        for (url, time) in found {
            if kept.count < limit, let file = CaptureFile.load(url) { kept.append((file, time)) }
            else { removeStoredFiles([url]) }
        }
        // 清掉没有对应截图的编辑记录
        let used = Set(kept.flatMap { [$0.file.editBase, $0.file.editRecord, $0.file.textIndex].map(\.lastPathComponent) })
        for url in entries where url.lastPathComponent.hasPrefix(editPrefix) && ["png", "json", "txt"].contains(url.pathExtension) && !used.contains(url.lastPathComponent) {
            if let time = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate, time < date { removeStoredFiles([url]) }
        }
        return kept
    }

    /// 存下底图和标注，供「继续编辑」使用。记录最后写，存在就说明底图完整。
    static func attach(_ edit: EditSource, to file: CaptureFile) async {
        do {
            try await run {
                guard FileManager.default.fileExists(atPath: file.url.path) else { return }
                try write(edit.base, pointSize: edit.record.size, format: .png, to: file.editBase)
                try JSONEncoder().encode(edit.record).write(to: file.editRecord, options: .atomic)
            }
        } catch { NSLog("SnipGo: 无法保存编辑记录：%@", error.localizedDescription) }
    }

    /// 识别图中文字并存下来；已经识别过的直接读取。途中让给了手动识别时返回 nil，稍后再来。
    static func indexText(of file: CaptureFile) async -> String? {
        if let saved = try? String(contentsOf: file.textIndex, encoding: .utf8) { return saved }
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return "" }
        do {
            let text = TextLayout.compose(try await TextRecognizer.recognize(image, priority: .background))
            try? await run {
                guard FileManager.default.fileExists(atPath: file.url.path) else { return }
                try text.write(to: file.textIndex, atomically: true, encoding: .utf8)
            }
            return text
        } catch { return error is TextRecognizer.Interrupted || error is CancellationError ? nil : "" }
    }

    /// 读出已解码的图片，以及按 DPI 换算的 pt 尺寸
    private static func image(_ url: URL) throws -> (image: CGImage, size: CGSize) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let dpi = (info?[kCGImagePropertyDPIWidth] as? Double).flatMap { $0 > 0 ? $0 : nil } ?? 72
        return (image, CGSize(width: Double(image.width) * 72 / dpi, height: Double(image.height) * 72 / dpi))
    }

    /// 大图拼接期间仍可交付下一张截图。持有文件引用，解码和绘制均在独立任务中进行。
    static func join(_ files: [CaptureFile], vertical: Bool) async throws -> (image: CGImage, size: CGSize)? {
        try await Task.detached(priority: .userInitiated) { () throws -> (CGImage, CGSize)? in
            var density: CGFloat = 0
            let joined = try ImageCompose.join(sizes: files.map { ($0.width, $0.height) }, vertical: vertical) { i in
                let (part, size) = try image(files[i].url)
                density = max(density, CGFloat(part.width) / max(size.width, 1))
                return part
            }
            guard let joined, density > 0 else { return nil }
            return (joined, CGSize(width: CGFloat(joined.width) / density, height: CGFloat(joined.height) / density))
        }.value
    }

    /// 在后台读出历史里的一张
    static func load(_ file: CaptureFile) async throws -> (image: CGImage, size: CGSize) { try await run { try image(file.url) } }

    /// 原样另存到用户选的位置，覆盖已有文件
    static func export(_ file: CaptureFile, to url: URL) async throws {
        try await run { try Data(contentsOf: file.url, options: .mappedIfSafe).write(to: url, options: .atomic) }
    }

    /// 读回可以继续编辑的底图和标注；没有记录时直接编辑成图
    static func editable(_ file: CaptureFile) async -> EditSource? {
        try? await run {
            if let data = try? Data(contentsOf: file.editRecord), let record = try? JSONDecoder().decode(EditRecord.self, from: data),
               let base = try? image(file.editBase) { return EditSource(base: base.image, record: record) }
            let (flat, size) = try image(file.url)
            return EditSource(base: flat, record: EditRecord(size: size, annotations: [], backdrop: nil))
        }
    }

    static func playCaptureSound() {
        guard AppSettings.playSound else { return }
        sound?.stop()
        sound?.play()
    }

    /// 生成不重名的录屏文件 URL。
    static func uniqueURL(ext: String) -> URL {
        let directory = AppSettings.outputDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return uniqueURL(ext: ext, directory: directory, prefix: AppSettings.filePrefix)
    }

    private static func uniqueURL(ext: String, directory: URL, prefix: String) -> URL {
        let base = prefix + stamp()
        var url = directory.appendingPathComponent("\(base).\(ext)")
        var number = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base)_\(number).\(ext)")
            number += 1
        }
        return url
    }

    static func prepare(_ image: CGImage, pointSize: NSSize, pendingPins: PendingPins? = nil) async throws -> CaptureFile {
        let directory = storeDirectory
        return try await run {
            let url = directory.appendingPathComponent("\(storePrefix)\(UUID().uuidString).png")
            try pendingPins?.begin(url)
            do {
                let preview = try makePreview(image)
                let bytes = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(bytes, pngType, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
                try encode(image, pointSize: pointSize, format: .png, destination: destination)
                try bytes.write(to: url, options: .withoutOverwriting)
                encoded.setObject(bytes, forKey: url as NSURL, cost: bytes.length)
                return CaptureFile(url: url, byteCount: bytes.length, width: image.width, height: image.height, preview: preview)
            } catch {
                pendingPins?.finish(url)
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
    }

    /// 先写同目录临时文件，完成后才公布最终文件名。
    static func save(_ image: CGImage, pointSize: NSSize, prepared: CaptureFile?,
                     directory: URL = AppSettings.outputDirectory,
                     format: ImageFormat = AppSettings.imageFormat, prefix: String = AppSettings.filePrefix) async throws -> URL {
        try await run {
            let files = FileManager.default
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let staging = directory.appendingPathComponent(".SnipGo-\(UUID().uuidString).tmp")
            defer { try? files.removeItem(at: staging) }
            if format == .png, let prepared, files.fileExists(atPath: prepared.url.path) {
                try files.copyItem(at: prepared.url, to: staging)
            } else {
                try write(image, pointSize: pointSize, format: format, to: staging)
            }
            while true {
                let target = uniqueURL(ext: format.rawValue, directory: directory, prefix: prefix)
                do {
                    try files.moveItem(at: staging, to: target)
                    return target
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    continue
                }
            }
        }
    }

    /// 截图放进的剪贴板；只在主线程使用，测试时替换
    nonisolated(unsafe) static var pasteboard = NSPasteboard.general

    @MainActor
    static func copy(_ file: CaptureFile, to pasteboard: NSPasteboard = pasteboard) async throws {
        let data = try await run {
            if let bytes = encoded.object(forKey: file.url as NSURL) { return bytes as Data }
            return try Data(contentsOf: file.url, options: .mappedIfSafe)
        }
        try writeToPasteboard(data, to: pasteboard)
    }

    @MainActor
    static func copy(_ image: CGImage, pointSize: NSSize, prepared: CaptureFile?) async throws {
        if let prepared {
            do { try await copy(prepared); return }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // 清空历史可能已经移除了缓存，仍可用钉图里的像素复制。
            }
        }
        // 临时目录不可写时，仍可直接复制原图。
        let data: Data = try await run {
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(bytes, pngType, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            try encode(image, pointSize: pointSize, format: .png, destination: destination)
            return bytes as Data
        }
        try writeToPasteboard(data, to: pasteboard)
    }

    @MainActor
    private static func writeToPasteboard(_ data: Data, to pasteboard: NSPasteboard) throws {
        pasteboard.clearContents()
        guard pasteboard.setData(data, forType: .png) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try autoreleasepool(invoking: work) })
            }
        }
    }

    private static func write(_ image: CGImage, pointSize: NSSize, format: ImageFormat, to url: URL) throws {
        let type = switch format { case .png: pngType; case .jpg: jpegType; case .heic: heicType; case .avif: "public.avif" as CFString }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil)
        else { throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url]) }
        try encode(image, pointSize: pointSize, format: format, destination: destination)
    }

    private static func encode(_ image: CGImage, pointSize: NSSize, format: ImageFormat,
                               destination: CGImageDestination) throws {
        var properties: [CFString: Any] = [:]
        if pointSize.width > 0, pointSize.height > 0 {
            properties[kCGImagePropertyDPIWidth] = 72 * CGFloat(image.width) / pointSize.width
            properties[kCGImagePropertyDPIHeight] = 72 * CGFloat(image.height) / pointSize.height
        }
        var output = image
        if format != .png { properties[kCGImageDestinationLossyCompressionQuality] = AppSettings.imageQuality }
        if format == .jpg {
            guard let opaque = flattened(image) else { throw CocoaError(.fileWriteUnknown) }
            output = opaque
        }
        CGImageDestinationAddImage(destination, output, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func makePreview(_ image: CGImage) throws -> CGImage {
        let scale = min(1, 224 / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let preview = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return preview
    }

    /// JPG 不支持透明：铺白底。
    static func flattened(_ image: CGImage) -> CGImage? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        func canvas(_ space: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        }
        // 扩展范围（HDR）的色彩空间建不了 8 位画布，换成相近的普通色域
        guard let context = canvas(space) ?? CGColorSpace(name: space.isWideGamutRGB ? CGColorSpace.displayP3 : CGColorSpace.sRGB).flatMap(canvas) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)
        return context.makeImage()
    }
}
