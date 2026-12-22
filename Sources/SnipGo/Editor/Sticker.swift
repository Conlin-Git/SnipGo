import AppKit
import UniformTypeIdentifiers

/// 图片贴纸；标注里只持有引用，写进历史记录时存 PNG
final class StickerImage: Equatable, @unchecked Sendable {
    let id: String
    let png: Data
    let image: CGImage

    init?(id: String = UUID().uuidString, png: Data) {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        self.id = id
        self.png = png
        self.image = image
    }

    static func == (a: StickerImage, b: StickerImage) -> Bool { a === b || a.id == b.id }

    var aspect: CGFloat { CGFloat(image.width) / CGFloat(max(image.height, 1)) }
}

/// 下一个要贴的内容：一个表情或一张自己的图片
enum StampChoice: Equatable {
    case emoji(String)
    case picture(StickerImage)

    static let common = AnnotationTool.stamp.variants.map(\.symbol)
}

/// 用户添加的图片贴纸，存在本机
enum StickerStore {
    static let maximum = 60
    static var directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SnipGo/Stickers", isDirectory: true)
    }()

    /// 最近添加的在前
    static func all() -> [StickerImage] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "png" }
            .sorted { created($0) > created($1) }
            .compactMap(load)
    }

    private static func created(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
    private static func load(_ url: URL) -> StickerImage? {
        (try? Data(contentsOf: url)).flatMap { StickerImage(id: url.deletingPathExtension().lastPathComponent, png: $0) }
    }

    static func picture(_ id: String) -> StickerImage? {
        guard UUID(uuidString: id) != nil else { return nil }
        return load(directory.appendingPathComponent(id + ".png"))
    }

    /// 添加一张图片，长边超过 1000 像素时缩小
    @discardableResult
    static func add(_ url: URL) throws -> StickerImage {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1000]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]), let sticker = StickerImage(png: png) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "无法读取这张图片。"])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try png.write(to: directory.appendingPathComponent(sticker.id + ".png"), options: .atomic)
        return sticker
    }

    /// 已经贴在历史截图里的不受影响
    static func remove(_ sticker: StickerImage) {
        guard UUID(uuidString: sticker.id) != nil else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(sticker.id + ".png"))
    }
}

/// 系统支持的全部表情，按类别列出
enum EmojiCatalog {
    static let groups: [(title: String, items: [String])] = {
        let ranges: [(String, [ClosedRange<UInt32>])] = [
            ("表情", [0x1F600...0x1F64F, 0x1F910...0x1F917, 0x1F920...0x1F92F, 0x1F970...0x1F97A, 0x1FAE0...0x1FAEF, 0x1F47B...0x1F480, 0x1F4A9...0x1F4A9]),
            ("手势与人物", [0x1F442...0x1F47A, 0x1F481...0x1F487, 0x1F4AA...0x1F4AA, 0x1F90C...0x1F90F, 0x1F918...0x1F91F, 0x1F930...0x1F93A, 0x1F9B4...0x1F9BB, 0x1F9CD...0x1F9DF, 0x1FAC0...0x1FACF, 0x1FAF0...0x1FAFF, 0x1F574...0x1F57A, 0x1F590...0x1F596]),
            ("动物与食物", [0x1F32D...0x1F37F, 0x1F400...0x1F441, 0x1F950...0x1F96F, 0x1F980...0x1F9B3, 0x1F9C0...0x1F9CC, 0x1FAB0...0x1FABF, 0x1FAD0...0x1FADF]),
            ("活动与出行", [0x1F380...0x1F3FA, 0x1F93C...0x1F94F, 0x1F680...0x1F6FF, 0x1F300...0x1F32C]),
            ("物品", [0x1F488...0x1F5FF, 0x1F9E0...0x1F9FF, 0x1FA70...0x1FAAF, 0x231A...0x23FF]),
            ("符号", [0x2190...0x21FF, 0x25A0...0x27BF, 0x2900...0x2BFF, 0x203C...0x2139, 0x3030...0x3299, 0x1F170...0x1F251, 0x1F7E0...0x1F7F0]),
        ]
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 20, nil)
        var used = Set<String>()
        // 同一个表情可能带或不带变体标记，与常用贴纸的写法保持一致
        let common = Dictionary(uniqueKeysWithValues: StampChoice.common.map { ($0.unicodeScalars.first!.value, $0) })
        return ranges.map { title, list in
            (title, list.flatMap { $0 }.compactMap { value -> String? in
                guard let scalar = Unicode.Scalar(value), scalar.properties.isEmoji, !scalar.properties.isEmojiModifier else { return nil }
                let text = common[value] ?? (scalar.properties.isEmojiPresentation ? String(scalar) : String(scalar) + "\u{FE0F}")
                // 旧系统的字体可能还没有较新的表情
                var characters = Array(String(scalar).utf16), glyphs = [CGGlyph](repeating: 0, count: characters.count)
                guard CTFontGetGlyphsForCharacters(font, &characters, &glyphs, characters.count), used.insert(text).inserted else { return nil }
                return text
            })
        }
    }()
}
