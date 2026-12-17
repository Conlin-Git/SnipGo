import AppKit
import ImageIO
import UniformTypeIdentifiers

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

    deinit {
        ImageOutput.encoded.removeObject(forKey: url as NSURL)
        try? FileManager.default.removeItem(at: url)
    }
}

enum ImageOutput {
    static let soundPath = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
    private static let queue = DispatchQueue(label: "snipgo.image-output", qos: .userInitiated)
    private static let pngType = UTType.png.identifier as CFString
    private static let jpegType = UTType.jpeg.identifier as CFString

    private static let sound = NSSound(contentsOfFile: soundPath, byReference: true) ?? NSSound(named: "Pop")
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()
    fileprivate static let encoded: NSCache<NSURL, NSData> = {
        let cache = NSCache<NSURL, NSData>()
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 3
        return cache
    }()
    static func playCaptureSound() {
        guard AppSettings.playSound else { return }
        sound?.stop()
        sound?.play()
    }

    /// 生成不重名的录屏文件 URL。
    static func uniqueURL(ext: String) -> URL {
        let directory = AppSettings.saveDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return uniqueURL(ext: ext, directory: directory, prefix: AppSettings.filePrefix)
    }

    private static func uniqueURL(ext: String, directory: URL, prefix: String) -> URL {
        let base = prefix + stamp.string(from: Date())
        var url = directory.appendingPathComponent("\(base).\(ext)")
        var number = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base)_\(number).\(ext)")
            number += 1
        }
        return url
    }

    static func prepare(_ image: CGImage, pointSize: NSSize) async throws -> CaptureFile {
        try await run {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("SnipGo-\(UUID().uuidString).png")
            do {
                let preview = try makePreview(image)
                let bytes = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(bytes, pngType, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
                try encode(image, pointSize: pointSize, jpg: false, destination: destination)
                try bytes.write(to: url, options: .withoutOverwriting)
                encoded.setObject(bytes, forKey: url as NSURL, cost: bytes.length)
                return CaptureFile(url: url, byteCount: bytes.length, width: image.width, height: image.height, preview: preview)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
    }

    /// 先写同目录临时文件，完成后才公布最终文件名。
    static func save(_ image: CGImage, pointSize: NSSize, prepared: CaptureFile?,
                     directory: URL = AppSettings.saveDirectory,
                     jpg: Bool = AppSettings.imageFormat == "jpg") async throws -> URL {
        let prefix = AppSettings.filePrefix
        return try await run {
            let files = FileManager.default
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let staging = directory.appendingPathComponent(".SnipGo-\(UUID().uuidString).tmp")
            defer { try? files.removeItem(at: staging) }
            if !jpg, let prepared {
                try files.copyItem(at: prepared.url, to: staging)
            } else {
                try write(image, pointSize: pointSize, jpg: jpg, to: staging)
            }
            while true {
                let target = uniqueURL(ext: jpg ? "jpg" : "png", directory: directory, prefix: prefix)
                do {
                    try files.moveItem(at: staging, to: target)
                    return target
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    continue
                }
            }
        }
    }

    @MainActor
    static func copy(_ file: CaptureFile, to pasteboard: NSPasteboard = .general) async throws {
        let data = try await run {
            if let bytes = encoded.object(forKey: file.url as NSURL) { return bytes as Data }
            return try Data(contentsOf: file.url, options: .mappedIfSafe)
        }
        try writeToPasteboard(data, to: pasteboard)
    }

    @MainActor
    static func copy(_ image: CGImage, pointSize: NSSize, prepared: CaptureFile?) async throws {
        if let prepared {
            try await copy(prepared)
            return
        }
        // 临时目录不可写时，仍可直接复制原图。
        let data: Data = try await run {
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(bytes, pngType, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            try encode(image, pointSize: pointSize, jpg: false, destination: destination)
            return bytes as Data
        }
        try writeToPasteboard(data, to: .general)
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

    private static func write(_ image: CGImage, pointSize: NSSize, jpg: Bool, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, jpg ? jpegType : pngType, 1, nil)
        else { throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url]) }
        try encode(image, pointSize: pointSize, jpg: jpg, destination: destination)
    }

    private static func encode(_ image: CGImage, pointSize: NSSize, jpg: Bool,
                               destination: CGImageDestination) throws {
        var properties: [CFString: Any] = [:]
        if pointSize.width > 0, pointSize.height > 0 {
            properties[kCGImagePropertyDPIWidth] = 72 * CGFloat(image.width) / pointSize.width
            properties[kCGImagePropertyDPIHeight] = 72 * CGFloat(image.height) / pointSize.height
        }
        var output = image
        if jpg {
            properties[kCGImageDestinationLossyCompressionQuality] = 0.92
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
    private static func flattened(_ image: CGImage) -> CGImage? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)
        return context.makeImage()
    }
}
