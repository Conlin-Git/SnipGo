import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 把图片压到指定大小以内：先降画质，还不够再缩小尺寸。输出 JPG，哪里都能上传。
enum ImageCompressor {
    static let limits: [(title: String, bytes: Int)] = [("2 MB 以内", 2_000_000), ("1 MB 以内", 1_000_000), ("500 KB 以内", 500_000), ("200 KB 以内", 200_000)]

    struct Result {
        let data: Data
        let width: Int
        let height: Int
    }

    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    /// 压不到时返回 nil（限制小得不合理）
    static func fit(_ source: CGImage, within limit: Int) -> Result? {
        guard var image = ImageOutput.flattened(source) else { return nil }
        for _ in 0..<8 {
            // 画质低于 0.45 时文字开始糊，宁可缩小
            guard let best = jpeg(image, quality: 0.92), let worst = jpeg(image, quality: 0.45) else { return nil }
            if best.count <= limit { return Result(data: best, width: image.width, height: image.height) }
            if worst.count <= limit {
                var low = 0.45, high = 0.92, found = worst
                for _ in 0..<6 {
                    let middle = (low + high) / 2
                    guard let data = jpeg(image, quality: middle) else { break }
                    if data.count <= limit { found = data; low = middle } else { high = middle }
                }
                return Result(data: found, width: image.width, height: image.height)
            }
            // 按超出的比例估算要缩多少，留一点余量
            let scale = max(0.4, min(0.9, sqrt(Double(limit) / Double(worst.count)) * 0.98))
            guard image.width > 40, image.height > 40, let smaller = AnnotationRenderer.resized(image, scale: scale) else { return nil }
            image = smaller
        }
        return nil
    }
}
