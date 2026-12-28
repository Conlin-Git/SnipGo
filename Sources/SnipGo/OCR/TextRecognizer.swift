import AppKit
import SnipCore
import Vision

/// 基于 Vision 的离线文字识别
enum TextRecognizer {
    /// 希望支持的识别语言（按优先级）；实际使用时与系统支持的取交集
    static let preferredLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]

    /// 识别图片中的文字，返回排好版的文本（没有文字时返回空字符串）。
    /// 给截图建索引时传 .background，途中有手动识别就抛出 Interrupted，由调用方稍后重来。
    static func recognize(_ image: CGImage, priority: TaskPriority = .userInitiated) async throws -> [TextFragment] {
        let job = Job(quiet: priority == .background)
        return try await run(job, priority: priority) {
            let tiles = tiles(height: image.height)
            guard tiles.count > 1 else { return try recognizeRow(image, job: job) }
            var result: [TextFragment] = []
            for (i, tile) in tiles.enumerated() {
                try autoreleasepool {
                    guard let part = image.cropping(to: CGRect(x: 0, y: tile.lowerBound, width: image.width, height: tile.count))
                    else { throw CocoaError(.fileReadUnknown) }
                    // 重叠区以中线为界，两边各取完整的文字，避免切口处的半行字
                    let top = i == 0 ? 0 : Double(tile.lowerBound + tiles[i - 1].upperBound) / 2
                    let bottom = i == tiles.count - 1 ? .infinity : Double(tiles[i + 1].lowerBound + tile.upperBound) / 2
                    append(try recognizeRow(part, job: job), offset: Double(tile.lowerBound), keeping: top..<bottom, to: &result)
                }
            }
            return result
        }
    }

    /// Vision 会一直占着调用它的线程，自己内部又要用 Swift 并发的线程。放在 Task 里跑时，同时识别的张数一到核数，
    /// 两边就互相等死，之后所有后台任务（包括复制和保存）都不再执行，所以单独排队，不占并发的线程。
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "snipgo.recognize"
        queue.maxConcurrentOperationCount = 8
        return queue
    }()

    /// 在后台识别。调用方的任务取消时（比如关掉了卡片）停下正在跑的请求，剩下的分段也不再识别
    private static func run<T: Sendable>(_ job: Job, priority: TaskPriority = .userInitiated, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                let operation = BlockOperation {
                    if !job.quiet { gate.enter() }
                    let result = Result { try job.check(); return try work() }
                    if !job.quiet { gate.leave() }   // 先让出再交回结果，调用方紧接着开始的后台识别才不会被挡住
                    done.resume(with: result)
                }
                operation.qualityOfService = priority == .background ? .background : .userInitiated
                queue.addOperation(operation)
            }
        } onCancel: { job.cancel() }
    }

    private final class Job: @unchecked Sendable {
        let quiet: Bool
        private let lock = NSLock()
        private var current: VNRequest?
        private var cancelled = false

        init(quiet: Bool) { self.quiet = quiet }

        /// 识别不在 Task 里执行，取消与否要自己记
        func check() throws { if lock.withLock({ cancelled }) { throw CancellationError() } }

        func perform(_ request: VNRequest, with handler: VNImageRequestHandler) throws {
            try lock.withLock {
                if cancelled { throw CancellationError() }
                current = request
            }
            defer { lock.withLock { current = nil } }
            do { if quiet { try gate.perform(request, with: handler) } else { try handler.perform([request]) } } catch {
                try check()   // 取消时系统报的是它自己的错误，统一成 CancellationError
                throw error
            }
            try check()
        }

        func cancel() { lock.withLock { cancelled = true; return current }?.cancel() }
    }

    struct Interrupted: Error {}

    /// 系统一次只识别一张图的文字，后台的索引会把手动识别堵在后面。手动识别开始时取消索引，结束前也不让它开始。
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        /// 正在跑的后台识别，以及有没有被要求让开。清空历史后重新建索引时，新旧两个会短暂同时在
        private var quiet: [ObjectIdentifier: (request: VNRequest, stopped: Bool)] = [:]

        func enter() {
            let running = lock.withLock {
                active += 1
                for id in quiet.keys { quiet[id]?.stopped = true }
                return quiet.values.map { $0.request }
            }
            for request in running {
                request.cancel()
                // 正好还没开始执行时取消不起作用，稍后再补几次
                for delay in [0.05, 0.3, 1] { DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak request] in request?.cancel() } }
            }
        }

        func leave() { lock.withLock { active -= 1 } }

        /// 后台识别；没有轮到或中途被取消时抛出 Interrupted
        func perform(_ request: VNRequest, with handler: VNImageRequestHandler) throws {
            let id = ObjectIdentifier(request)
            // Vision 内部会串行等待。只让一张后台图进入，重叠的索引沿用 Interrupted 重试。
            try lock.withLock {
                guard active == 0, quiet.isEmpty else { throw Interrupted() }
                quiet[id] = (request, false)
            }
            let result = Result { try handler.perform([request]) }
            guard lock.withLock({ quiet.removeValue(forKey: id)?.stopped == false }) else { throw Interrupted() }
            try result.get()
        }
    }
    private static let gate = Gate()

    /// Vision 会缩小过高的图片：约 4000 像素起开始漏行，一万多像素时整张都识别不出来，所以长截图分段识别
    private static let tileHeight = 2200, tileOverlap = 200

    static func tiles(height: Int) -> [Range<Int>] {
        guard height > 3000 else { return [0..<height] }
        return split(height, size: tileHeight, overlap: tileOverlap)
    }

    /// 太宽也一样：约 8000 像素起开始漏字，一万多像素时整张都识别不出来。单块 5K、两块 4K 并排仍按整张识别。
    /// 每栏不超过 2800 像素时小字最准；重叠留得比最长的词（如网址）还宽，两边总有一边能看到完整的词。
    static func columns(width: Int) -> [Range<Int>] {
        guard width > 7680 else { return [0..<width] }
        return split(width, size: 2800, overlap: 1200)
    }

    private static func split(_ length: Int, size: Int, overlap: Int) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = 0
        while start + size < length {
            result.append(start..<(start + size))
            start += size - overlap
        }
        result.append(max(0, length - size)..<length)
        return result
    }

    /// 识别一段；太宽时分栏，横跨交界的行按词归到两边，排版时再接成一行
    private static func recognizeRow(_ image: CGImage, job: Job) throws -> [TextFragment] {
        let columns = columns(width: image.width)
        guard columns.count > 1 else { return try recognizeSync(image, job: job).map(\.fragment) }
        var result: [TextFragment] = []
        for (i, column) in columns.enumerated() {
            try autoreleasepool {
                guard let part = image.cropping(to: CGRect(x: column.lowerBound, y: 0, width: column.count, height: image.height)) else { throw CocoaError(.fileReadUnknown) }
                let start = Double(column.lowerBound), end = i == columns.count - 1 ? .infinity : Double(columns[i + 1].lowerBound + column.upperBound) / 2
                let found = try recognizeSync(part, job: job)
                result += found.compactMap { fragment, text in
                    // 系统偶尔把一行认出两次，后一次只是其中一截
                    guard !found.contains(where: { sameRow($0.fragment, fragment) && $0.fragment.minX <= fragment.minX && $0.fragment.maxX >= fragment.maxX && $0.fragment.maxX - $0.fragment.minX > fragment.maxX - fragment.minX }) else { return nil }
                    var moved = fragment
                    moved.minX += start
                    moved.maxX += start
                    guard moved.minX < end else { return nil }   // 留给右边一栏
                    // 碰到这一栏右缘的行可能被切断，只取到交界；其余的整行都在这里取完
                    let stop = moved.maxX > Double(column.upperBound) - 60 ? end : .infinity
                    // 同一行左边已经取到哪里，就从那里接着取：不重复，也不漏
                    let taken = result.filter { $0.maxX > start && sameRow($0, moved) }.map(\.maxX).max() ?? -.infinity
                    return clip(moved, text, offset: start, width: Double(column.count), from: taken, to: stop)
                }
            }
        }
        return result
    }

    private static func sameRow(_ a: TextFragment, _ b: TextFragment) -> Bool {
        min(a.maxY, b.maxY) - max(a.minY, b.minY) > 0.5 * min(a.maxY - a.minY, b.maxY - b.minY)
    }

    /// 只留中心在范围内的词；整段都在范围内时原样返回
    private static func clip(_ fragment: TextFragment, _ text: VNRecognizedText, offset: Double, width: Double, from start: Double, to end: Double) -> TextFragment? {
        if fragment.minX >= start, fragment.maxX <= end { return fragment }
        guard fragment.maxX > start, fragment.minX < end else { return nil }
        var kept: (range: Range<String.Index>, minX: Double, maxX: Double)?
        for word in words(text.string) {
            guard let box = (try? text.boundingBox(for: word)).flatMap({ $0?.boundingBox }) else { continue }
            let low = Double(box.minX) * width + offset, high = Double(box.maxX) * width + offset
            guard (low + high) / 2 >= start, (low + high) / 2 < end else { continue }
            kept = kept.map { ($0.range.lowerBound..<word.upperBound, min($0.minX, low), max($0.maxX, high)) } ?? (word, low, high)
        }
        return kept.map { TextFragment(text: String(text.string[$0.range]), minX: $0.minX, minY: fragment.minY, maxX: $0.maxX, maxY: fragment.maxY) }
    }

    /// 可以断开的最小单位：空格隔开的词；中文、日文逐字断开，和字母连写时不断
    static func words(_ text: String) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = [], last: Character?
        for i in text.indices {
            let c = text[i], next = text.index(after: i)
            defer { last = c }
            if c.isWhitespace { continue }
            func wide(_ c: Character) -> Bool { TextLayout.visualLength(String(c)) == 2 }
            if let last, !last.isWhitespace, !(wide(last) && wide(c)) { result[result.count - 1] = result[result.count - 1].lowerBound..<next } else { result.append(i..<next) }
        }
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
            // 按行高判断是不是同一行：小字的相邻两行只隔十来个像素，用固定距离会误删
            let duplicate = near.contains { sameRow($0, fragment) && min($0.maxX, fragment.maxX) > max($0.minX, fragment.minX) }
            if !duplicate { result.append(fragment) }
        }
    }

    private static func recognizeSync(_ source: CGImage, job: Job) throws -> [(fragment: TextFragment, text: VNRecognizedText)] {
        // 小字：先放大 2 倍再识别
        let image = source.height < 64 ? (upscaled(source, factor: 2) ?? source) : source
        let request = textRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try job.perform(request, with: handler)

        let w = Double(source.width), h = Double(source.height)   // 坐标按原图给出，不受放大影响
        return (request.results ?? []).compactMap { obs in
            guard let text = obs.topCandidates(1).first else { return nil }
            let b = obs.boundingBox   // 归一化坐标，左下角为原点
            return (TextFragment(text: text.string,
                                 minX: Double(b.minX) * w, minY: (1 - Double(b.maxY)) * h,
                                 maxX: Double(b.maxX) * w, maxY: (1 - Double(b.minY)) * h), text)
        }
    }

    enum Redaction { case sensitive, faces, people, allText }

    /// 需要打码的区域（像素，左上角为原点），以及命中的类别名称
    static func redactions(in image: CGImage, _ target: Redaction) async throws -> (rects: [CGRect], kinds: [String]) {
        let job = Job(quiet: false)
        return try await run(job) {
            var rects: [CGRect] = [], kinds: [String] = []
            let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let columns = target == .faces || target == .people ? [0..<image.width] : columns(width: image.width)
            for tile in tiles(height: image.height) { for column in columns {
                try autoreleasepool {
                    try job.check()
                    let area = CGRect(x: column.lowerBound, y: tile.lowerBound, width: column.count, height: tile.count)
                    guard let part = image.cropping(to: area) else { throw CocoaError(.fileReadUnknown) }
                    let found = target == .faces ? try faces(in: part) : target == .people ? try people(in: part) : try textRects(in: part, sensitiveOnly: target == .sensitive, kinds: &kinds)
                    for var rect in found {
                        rect = rect.offsetBy(dx: area.minX, dy: area.minY).insetBy(dx: -rect.height * 0.12, dy: -rect.height * 0.1).integral.intersection(full)
                        // 分段的重叠区会识别两次
                        guard !rect.isEmpty, !rects.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(rect) }) else { continue }
                        // 横跨两栏的一行各认出一截，合成一处
                        if columns.count > 1, let i = rects.firstIndex(where: { let both = $0.intersection(rect); return !both.isNull && both.height > 0.6 * max($0.height, rect.height) }) { rects[i] = rects[i].union(rect) }
                        else { rects.append(rect) }
                    }
                }
            } }
            return (rects, kinds)
        }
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
        // 识别条码不占用识字，不必让后台索引让路
        let found = try? await run(Job(quiet: true)) { () -> [String] in
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr, .microQR, .aztec, .dataMatrix, .pdf417, .ean13, .ean8, .code128, .code39]
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            var seen = Set<String>()
            return (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
                .compactMap(\.payloadStringValue).filter { !$0.isEmpty && seen.insert($0).inserted }
        }
        return found ?? []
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
        gate.enter()
        defer { gate.leave() }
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
