import AppKit
import SnipCore
import Vision

/// 基于 Vision 的离线文字识别
enum TextRecognizer {
    /// 希望支持的识别语言（按优先级）；实际使用时与系统支持的取交集
    static let preferredLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]

    /// 识别图片中的文字，返回排好版的文本（没有文字时返回空字符串）
    static func recognize(_ image: CGImage) async throws -> [TextFragment] {
        try await Task.detached(priority: .userInitiated) {
            let tiles = tiles(height: image.height)
            guard tiles.count > 1 else { return try recognizeSync(image) }
            var result: [TextFragment] = []
            for (i, tile) in tiles.enumerated() {
                try autoreleasepool {
                    guard let part = image.cropping(to: CGRect(x: 0, y: tile.lowerBound, width: image.width, height: tile.count))
                    else { throw CocoaError(.fileReadUnknown) }
                    // 重叠区以中线为界，两边各取完整的文字，避免切口处的半行字
                    let top = i == 0 ? 0 : Double(tile.lowerBound + tiles[i - 1].upperBound) / 2
                    let bottom = i == tiles.count - 1 ? .infinity : Double(tiles[i + 1].lowerBound + tile.upperBound) / 2
                    append(try recognizeSync(part), offset: Double(tile.lowerBound), keeping: top..<bottom, to: &result)
                }
            }
            return result
        }.value
    }

    /// Vision 会缩小过高的图片：约 4000 像素起开始漏行，一万多像素时整张都识别不出来，所以长截图分段识别
    private static let tileHeight = 2200, tileOverlap = 200

    static func tiles(height: Int) -> [Range<Int>] {
        guard height > 3000 else { return [0..<height] }
        var result: [Range<Int>] = []
        var y = 0
        while y + tileHeight < height {
            result.append(y..<(y + tileHeight))
            y += tileHeight - tileOverlap
        }
        result.append(max(0, height - tileHeight)..<height)
        return result
    }

    /// 同一行在两段里的位置可能差一两个像素，界线两侧各放宽一点，再去掉重复的
    static func append(_ fragments: [TextFragment], offset: Double, keeping range: Range<Double>, to result: inout [TextFragment]) {
        let slack = 6.0
        let near = result.filter { $0.maxY > range.lowerBound - 2 * slack }
        for var fragment in fragments {
            fragment.minY += offset
            fragment.maxY += offset
            let middle = (fragment.minY + fragment.maxY) / 2
            guard middle >= range.lowerBound - slack, middle < range.upperBound + slack else { continue }
            let duplicate = near.contains { other in
                abs((other.minY + other.maxY) / 2 - middle) < 2 * slack
                    && min(other.maxX, fragment.maxX) > max(other.minX, fragment.minX)
            }
            if !duplicate { result.append(fragment) }
        }
    }

    private static func recognizeSync(_ source: CGImage) throws -> [TextFragment] {
        // 小字：先放大 2 倍再识别
        let image = source.height < 64 ? (upscaled(source, factor: 2) ?? source) : source
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        let languages = preferredLanguages.filter { supported.contains($0) }
        if !languages.isEmpty { request.recognitionLanguages = languages }

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])

        let w = Double(image.width), h = Double(image.height)
        let fragments: [TextFragment] = (request.results ?? []).compactMap { obs in
            guard let text = obs.topCandidates(1).first?.string else { return nil }
            let b = obs.boundingBox   // 归一化坐标，左下角为原点
            return TextFragment(text: text,
                                minX: Double(b.minX) * w, minY: (1 - Double(b.maxY)) * h,
                                maxX: Double(b.maxX) * w, maxY: (1 - Double(b.minY)) * h)
        }
        return fragments
    }

    /// 图中的二维码和条形码内容，按从上到下的顺序去重
    static func codes(in image: CGImage) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr, .microQR, .aztec, .dataMatrix, .pdf417, .ean13, .ean8, .code128, .code39]
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            var seen = Set<String>()
            return (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
                .compactMap(\.payloadStringValue).filter { !$0.isEmpty && seen.insert($0).inserted }
        }.value
    }

    /// 只有普通网址可以直接打开，其他内容只提供复制
    static func link(in code: String) -> URL? {
        guard let url = URL(string: code.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host()?.isEmpty == false else { return nil }
        return url
    }

    /// 新版 Vision 可直接返回单元格结构。仅在用户查看表格时运行。
    static func documentTable(_ image: CGImage) async -> [[String]]? {
        #if compiler(>=6.2)
        if #available(macOS 26, *),
           let documents = try? await RecognizeDocumentsRequest().perform(on: image) {
            let tables = documents.flatMap { $0.document.tables }
            // 多个独立表格仍使用整张选区的位置数据，避免漏掉其他表。
            if tables.count == 1, let table = tables.first, !table.rows.isEmpty, !table.columns.isEmpty {
                return table.rows.indices.map { row in
                    table.columns.indices.map { col in
                        guard let cell = table.cell(row: row, col: col),
                              cell.rowRange.lowerBound == row, cell.columnRange.lowerBound == col else { return "" }
                        return cell.content.text.transcript
                    }
                }
            }
        }
        #endif
        return nil
    }

    private static func upscaled(_ image: CGImage, factor: Int) -> CGImage? {
        let w = image.width * factor, h = image.height * factor
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
