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
        let request = textRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])

        let w = Double(source.width), h = Double(source.height)   // 坐标按原图给出，不受放大影响
        let fragments: [TextFragment] = (request.results ?? []).compactMap { obs in
            guard let text = obs.topCandidates(1).first?.string else { return nil }
            let b = obs.boundingBox   // 归一化坐标，左下角为原点
            return TextFragment(text: text,
                                minX: Double(b.minX) * w, minY: (1 - Double(b.maxY)) * h,
                                maxX: Double(b.maxX) * w, maxY: (1 - Double(b.minY)) * h)
        }
        return fragments
    }

    enum Redaction { case sensitive, faces, people, allText }

    /// 需要打码的区域（像素，左上角为原点），以及命中的类别名称
    static func redactions(in image: CGImage, _ target: Redaction) async throws -> (rects: [CGRect], kinds: [String]) {
        try await Task.detached(priority: .userInitiated) {
            var rects: [CGRect] = [], kinds: [String] = []
            let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            for tile in tiles(height: image.height) {
                try autoreleasepool {
                    let area = CGRect(x: 0, y: tile.lowerBound, width: image.width, height: tile.count)
                    guard let part = image.cropping(to: area) else { throw CocoaError(.fileReadUnknown) }
                    let found = target == .faces ? try faces(in: part) : target == .people ? try people(in: part) : try textRects(in: part, sensitiveOnly: target == .sensitive, kinds: &kinds)
                    for var rect in found {
                        rect = rect.offsetBy(dx: 0, dy: area.minY).insetBy(dx: -rect.height * 0.12, dy: -rect.height * 0.1).integral.intersection(full)
                        // 分段的重叠区会识别两次
                        if !rect.isEmpty, !rects.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(rect) }) { rects.append(rect) }
                    }
                }
            }
            return (rects, kinds)
        }.value
    }

    private static func faces(in image: CGImage) throws -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).map { pixels($0.boundingBox, in: image).insetBy(dx: -CGFloat(image.width) * $0.boundingBox.width * 0.08, dy: -CGFloat(image.height) * $0.boundingBox.height * 0.12) }
    }

    /// 整个人，看不到脸的也算；坐着或只露上半身时系统可能只给出上半身
    private static func people(in image: CGImage) throws -> [CGRect] {
        let whole = VNDetectHumanRectanglesRequest(), upper = VNDetectHumanRectanglesRequest()
        whole.upperBodyOnly = false
        upper.upperBodyOnly = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([whole, upper])
        let bodies = (whole.results ?? []).map(\.boundingBox)
        // 只在全身没有覆盖到的地方补上半身
        let extra = (upper.results ?? []).map(\.boundingBox).filter { box in !bodies.contains { let r = $0.intersection(box); return !r.isNull && r.width * r.height > box.width * box.height * 0.6 } }
        return (bodies + extra).map { pixels($0, in: image) }
    }

    private static func textRects(in source: CGImage, sensitiveOnly: Bool, kinds: inout [String]) throws -> [CGRect] {
        let image = source.height < 64 ? (upscaled(source, factor: 2) ?? source) : source
        let request = textRequest()
        request.usesLanguageCorrection = false   // 号码和密钥不是词语，纠正反而会改错
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let items = (request.results ?? []).compactMap { o in o.topCandidates(1).first.map { (o.boundingBox, $0) } }
        guard sensitiveOnly else { return items.map { pixels($0.0, in: source) } }
        let fragments = items.map { box, text -> TextFragment in
            let r = pixels(box, in: source)
            return TextFragment(text: text.string, minX: r.minX, minY: r.minY, maxX: r.maxX, maxY: r.maxY)
        }
        var rects: [CGRect] = []
        for hit in SensitiveText.hits(in: fragments) {
            if !kinds.contains(hit.kind.title) { kinds.append(hit.kind.title) }
            for piece in hit.pieces {
                let (box, text) = items[piece.fragment]
                let start = text.string.index(text.string.startIndex, offsetBy: piece.characters.lowerBound)
                let end = text.string.index(text.string.startIndex, offsetBy: piece.characters.upperBound)
                // Vision 按词给出位置，再与按字宽估算的范围取并集，宁多勿漏；汉字按两个半角宽计
                let whole = pixels(box, in: source)
                func width(_ part: Substring) -> CGFloat { CGFloat(TextLayout.visualLength(String(part))) }
                let unit = whole.width / max(width(text.string[...]), 1)
                let guess = CGRect(x: whole.minX + unit * width(text.string[..<start]), y: whole.minY,
                                   width: unit * width(text.string[start..<end]), height: whole.height)
                let exact = (try? text.boundingBox(for: start..<end)).flatMap { $0 }.map { pixels($0.boundingBox, in: source) }
                rects.append(exact.map { $0.union(guess).intersection(whole) } ?? guess)
            }
        }
        return rects
    }

    /// Vision 的归一化坐标（左下角为原点）→ 像素（左上角为原点）
    private static func pixels(_ box: CGRect, in image: CGImage) -> CGRect {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        return CGRect(x: box.minX * w, y: (1 - box.maxY) * h, width: box.width * w, height: box.height * h)
    }

    private static func textRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        let languages = preferredLanguages.filter { supported.contains($0) }
        if !languages.isEmpty { request.recognitionLanguages = languages }
        return request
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
