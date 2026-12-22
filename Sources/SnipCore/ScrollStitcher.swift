import CoreGraphics
import CoreVideo
import Foundation

/// 一帧 BGRA 图像的抽象，便于用 CVPixelBuffer（实际采集）和 CGImage（单测）两种来源。
public protocol StitchFrame {
    var width: Int { get }
    var height: Int { get }
    /// 以 BGRA 8bit 形式访问像素，第 0 行为图像顶部。
    func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R
    /// 生成该帧的 CGImage（仅在帧被接受时调用）。
    func makeCGImage() -> CGImage?
    func makeCGImage(in rect: CGRect) -> CGImage?
}

public extension StitchFrame {
    func makeCGImage(in rect: CGRect) -> CGImage? {
        makeCGImage()?.cropping(to: rect)?.copyPixels()
    }
}

/// 滚动长图拼接器。非线程安全：所有调用须在同一串行队列上。
public final class ScrollStitcher: @unchecked Sendable {
    public enum Result: Equatable {
        case first          // 第一帧
        case unchanged      // 未滚动
        case appended(Int)  // 追加了 n 行
        case rejected       // 无法匹配（滚动过快 / 向上滚 / 动态内容）
        case limitReached   // 达到高度上限
    }

    struct Features {
        static let blocks = 32
        let rows: Int
        var values: [Float]     // rows * blocks，每个列块的平均亮度
        var detail: [Bool]      // 该行是否“有内容”
    }

    public let maxHeight: Int
    private let pixelBudget: Int
    public private(set) var heightLimit = 0
    public private(set) var frameWidth = 0
    public private(set) var frameHeight = 0
    public private(set) var fixedTop = 0
    public private(set) var fixedBottom = 0

    private var head: CGImage?
    private var strips: [CGImage] = []
    private var footer: CGImage?
    private var last: Features?
    private var stripRows = 0
    private var looseStrips = 0
    private var rejected = 0
    private var initialFooter = 0

    /// 行匹配阈值：各列块平均亮度差的均值
    private let rowThreshold: Float = 1.5
    /// 行“有内容”阈值：相邻采样点亮度差均值
    private let detailThreshold: Float = 1.2

    public init(maxHeight: Int = 50_000, pixelBudget: Int? = nil) {
        self.maxHeight = max(1, maxHeight)
        // 4K/5K 选区仅首帧和合成画布就可能占满原来的 128 MiB。
        // 默认按物理内存的 1/32 估算，最多使用 512 MiB，显式预算仍为硬上限。
        let automaticBudget = min(512 * 1_024 * 1_024, Int(ProcessInfo.processInfo.physicalMemory / 32))
        self.pixelBudget = max(1, pixelBudget ?? automaticBudget)
    }

    /// 当前拼接结果的总高度（像素）。
    public var totalHeight: Int {
        guard let head else { return 0 }
        return head.height - initialFooter + stripRows + fixedBottom
    }

    public var isEmpty: Bool { head == nil }

    // MARK: - 处理一帧

    @discardableResult
    public func process(_ frame: StitchFrame) -> Result {
        guard frame.width > 0, frame.height > 0 else { return .rejected }
        if head != nil, totalHeight >= heightLimit { return .limitReached }
        guard head == nil || (frame.width == frameWidth && frame.height == frameHeight) else { return .rejected }

        let feats = Self.extract(frame, detailThreshold: detailThreshold)
        guard let prev = last, head != nil else {
            // 预算计入条带与完整合成画布，以及首帧里与吸底条带重复的行。
            let rowBytes = ((frame.width * 4 + 63) / 64) * 64
            let duplicateRows = min(frame.height, maxHeight) / 3
            let height = min(maxHeight, max(1, (pixelBudget / rowBytes - duplicateRows) / 2))
            let firstRows = min(frame.height, height)
            let region = CGRect(x: 0, y: 0, width: frame.width, height: firstRows)
            guard let first = frame.makeCGImage(in: region) else { return .rejected }
            head = first
            frameWidth = frame.width
            frameHeight = frame.height
            heightLimit = height
            last = feats
            return firstRows == height ? .limitReached : .first
        }

        let H = frameHeight
        var top = fixedTop, bottom = fixedBottom
        if stripRows == 0 {
            // 完全相同 → 没滚动
            var same = true
            for i in 0..<H where rowDiff(prev, i, feats, i) >= rowThreshold { same = false; break }
            if same { return .unchanged }
            (top, bottom) = detectFixed(prev, feats)
        }

        if rejected >= 2 && stripRows > 0 {
            let candidate = detectFixed(prev, feats)
            top = candidate.0
            bottom = candidate.1
        }
        let offset = findOffset(prev, feats, top: top, bottom: bottom)
            ?? contentOffset(prev, feats, top: top, bottom: bottom)
        guard let dy = offset else {
            rejected += 1
            return .rejected
        }
        if dy == 0 { return .unchanged }

        let end = H - bottom
        let previousFooter = stripRows == 0 ? bottom : fixedBottom
        let newRows = dy + previousFooter - bottom
        let add = min(newRows, heightLimit - totalHeight + previousFooter - bottom)
        guard add > 0, end >= newRows else {
            rejected += 1
            return .rejected
        }
        // 截到上限时只取新内容的开头，保持与上一段连续。
        let stripRect = CGRect(x: 0, y: end - newRows, width: frameWidth, height: add)
        guard let strip = frame.makeCGImage(in: stripRect) else { return .rejected }
        if bottom > 0 {
            guard let nextFooter = frame.makeCGImage(in: CGRect(x: 0, y: end, width: frameWidth, height: bottom))
            else { return .rejected }
            footer = nextFooter
        } else { footer = nil }
        rejected = 0
        if stripRows == 0 { initialFooter = bottom }
        fixedTop = top
        fixedBottom = bottom
        strips.append(strip)
        stripRows += add
        looseStrips += 1
        if looseStrips == 24 {
            compactTail()
            looseStrips = 0
        }
        last = feats
        return totalHeight == heightLimit ? .limitReached : .appended(add)
    }

    private func compactTail() {
        let tail = strips.suffix(looseStrips)
        var y = tail.reduce(0) { $0 + $1.height }
        guard let space = head?.colorSpace, y * frameWidth < 16_000_000,
              let ctx = CGContext(data: nil, width: frameWidth, height: y, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        for image in tail {
            y -= image.height
            ctx.draw(image, in: CGRect(x: 0, y: y, width: frameWidth, height: image.height))
        }
        if let image = ctx.makeImage() { strips.replaceSubrange(tail.indices, with: [image]) }
    }

    // MARK: - 合成

    /// 合成完整长图；scale < 1 时生成缩略预览。
    public func compose(scale: CGFloat = 1) -> CGImage? {
        guard let head else { return nil }
        let total = totalHeight
        let outW = max(1, Int((CGFloat(frameWidth) * scale).rounded()))
        let outH = max(1, Int((CGFloat(total) * scale).rounded()))
        let space = head.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            ?? CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = scale < 1 ? .medium : .none

        // 从顶部累计源图行数，共享取整后的目标边界，避免相邻条带各自覆盖半个像素。
        var sourceEnd = 0
        var targetEnd = 0
        func draw(_ img: CGImage) {
            sourceEnd += img.height
            let start = targetEnd
            targetEnd = (sourceEnd * outH + total / 2) / total
            guard targetEnd > start else { return }
            ctx.draw(img, in: CGRect(x: 0, y: outH - targetEnd, width: outW, height: targetEnd - start))
        }
        if stripRows == 0 {
            draw(head)
        } else {
            let headRows = frameHeight - initialFooter
            if let top = head.cropping(to: CGRect(x: 0, y: 0, width: frameWidth, height: headRows)) {
                draw(top)
            }
            strips.forEach(draw)
            if let footer { draw(footer) }
        }
        return ctx.makeImage()
    }

    // MARK: - 特征与匹配

    static func extract(_ frame: StitchFrame, detailThreshold: Float) -> Features {
        let W = frame.width, H = frame.height
        let B = Features.blocks
        var values = [Float](repeating: 0, count: H * B)
        var detail = [Bool](repeating: false, count: H)
        let step = W > 800 ? 3 : 2
        let samplesPerRow = (W + step - 1) / step
        let columns = (0..<samplesPerRow).map { $0 * step * B / W }
        var counts = [Float](repeating: 0, count: B)
        for column in columns { counts[column] += 1 }
        frame.withBGRA { base, bpr in
            for y in 0..<H {
                let row = base + y * bpr
                var prevL: Int = -1
                var edge = 0
                var samples = 0
                var x = 0
                while x < W {
                    let p = row + x * 4
                    let l = (Int(p[2]) * 77 + Int(p[1]) * 150 + Int(p[0]) * 29) >> 8
                    values[y * B + columns[samples]] += Float(l)
                    if prevL >= 0 { edge += abs(l - prevL) }
                    prevL = l
                    samples += 1
                    x += step
                }
                for b in 0..<B {
                    if counts[b] > 0 { values[y * B + b] /= counts[b] }
                }
                detail[y] = samples > 1 && Float(edge) / Float(samples - 1) > detailThreshold
            }
        }
        return Features(rows: H, values: values, detail: detail)
    }

    @inline(__always)
    func rowDiff(_ a: Features, _ ia: Int, _ b: Features, _ ib: Int) -> Float {
        let B = Features.blocks
        var sum = SIMD8<Float>.zero
        a.values.withUnsafeBytes { av in
            b.values.withUnsafeBytes { bv in
                for k in stride(from: 0, to: B, by: 8) {
                    let x = av.loadUnaligned(fromByteOffset: (ia * B + k) * 4, as: SIMD8<Float>.self)
                    let y = bv.loadUnaligned(fromByteOffset: (ib * B + k) * 4, as: SIMD8<Float>.self)
                    let d = x - y
                    sum += d.replacing(with: -d, where: d .< .zero)
                }
            }
        }
        return sum.sum() / Float(B)
    }

    /// 首尾连续相同且含内容的行 → 吸顶 / 吸底区域
    func detectFixed(_ a: Features, _ b: Features) -> (Int, Int) {
        let H = a.rows
        let cap = H / 3
        var top = 0, topInfo = false
        while top < cap, rowDiff(a, top, b, top) < rowThreshold {
            if a.detail[top] { topInfo = true }
            top += 1
        }
        var bottom = 0, bottomInfo = false
        while bottom < cap, rowDiff(a, H - 1 - bottom, b, H - 1 - bottom) < rowThreshold {
            if a.detail[H - 1 - bottom] { bottomInfo = true }
            bottom += 1
        }
        return (topInfo ? top : 0, bottomInfo ? bottom : 0)
    }

    /// 在中间带内寻找位移 dy：当前帧第 i 行 ↔ 上一帧第 i+dy 行
    func findOffset(_ prev: Features, _ cur: Features, top: Int, bottom: Int) -> Int? {
        let start = top, end = prev.rows - bottom
        let band = end - start
        guard band >= 24 else { return nil }
        let minOverlap = max(8, band / 8)
        // 选择不匹配行最少的位移；相同时取匹配到的“有内容行”最多者
        var best: (dy: Int, mis: Int, score: Int)? = nil
        var ambiguous: [Int] = []

        for dy in 0...(band - minOverlap) {
            let overlap = band - dy
            var allowed = max(2, overlap / 50)
            if let b = best, b.mis < allowed { allowed = b.mis }
            var mismatched = 0, score = 0
            // Sample every fourth row first. Discard a candidate only when its full
            // mismatch budget is exhausted, preserving exact offsets for fine text.
            for phase in 0..<4 {
                var i = start + phase
                while i < end - dy {
                    let j = i + dy
                    if rowDiff(prev, j, cur, i) < rowThreshold {
                        if prev.detail[j] { score += 1 }
                    } else {
                        mismatched += 1
                        if mismatched > allowed { break }
                    }
                    i += 4
                }
                if mismatched > allowed { break }
            }
            guard mismatched <= allowed else { continue }
            if score == 0 {
                if mismatched == 0 { ambiguous.append(dy) }
            } else if score >= 3 {
                if let b = best, (mismatched > b.mis || (mismatched == b.mis && score <= b.score)) { continue }
                if dy > 0, conflicts(prev, cur, dy: dy, from: start, to: end - dy) { continue }
                best = (dy, mismatched, score)
            }
        }

        if let best { return best.dy }
        // 重叠区全是空白：若当前帧带有新内容，取最小可行位移（压缩空白）
        if let dmin = ambiguous.first(where: { $0 > 0 }) {
            var curHasContent = false
            for i in start..<end where cur.detail[i] { curHasContent = true; break }
            if curHasContent { return dmin }
        }
        if ambiguous.first == 0 { return 0 }
        return nil
    }

    /// 表格各行往往只差编号、金额几个字，整行平均后看不出来。逐块再看一遍：对不上、又不是停在原处不动的内容，
    /// 超过一成半的行都有就不是同一段。正确的位移上几乎没有这样的行。
    private func conflicts(_ prev: Features, _ cur: Features, dy: Int, from start: Int, to end: Int) -> Bool {
        let blocks = Features.blocks
        let a = prev.values, b = cur.values
        var rows = 0, strange = 0
        for i in start..<end where cur.detail[i] || prev.detail[i + dy] {
            rows += 1
            // 略去最外侧列块，避免滚动条影响判断
            for x in 1..<(blocks - 1) {
                let value = b[i * blocks + x]
                if abs(value - a[(i + dy) * blocks + x]) > 6, abs(value - a[i * blocks + x]) > 6 { strange += 1; break }
            }
        }
        return strange > 6 && strange * 100 > rows * 15
    }

    /// 选区内含固定侧栏、悬浮控件或滚动条时，整行不一定能对齐。
    /// 只用在原位置发生变化、且上下有亮度细节的列块独立核对位移。
    private func contentOffset(_ prev: Features, _ cur: Features, top: Int, bottom: Int) -> Int? {
        let blocks = Features.blocks
        let end = cur.rows - bottom
        let band = end - top
        guard band >= 24 else { return nil }
        let a = prev.values, b = cur.values
        let radius = 2 * blocks
        var changed = [Int]()
        for y in (top + 2)..<(end - 2) {
            // 略去最外侧列块，避免滚动条本身提供位移。
            for x in 1..<(blocks - 1) {
                let i = y * blocks + x
                guard abs(b[i] - a[i]) >= 4,
                      max(abs(b[i] - b[i - radius]), abs(b[i] - b[i + radius])) >= 4 else { continue }
                changed.append(i)
            }
        }
        guard changed.count >= 12 else { return nil }
        // 分段取样限制大选区的搜索成本。段内错开位置，避免等距采样总落在同一列。
        let count = min(192, changed.count)
        let probes = (0..<count).map { k in
            let start = k * changed.count / count
            let end = (k + 1) * changed.count / count
            return changed[start + k % (end - start)]
        }
        // 反向也参与比较，防止回滚时拼上重复内容。
        let maxShift = band - max(8, band / 8)
        var bestShift = 0, bestCount = 0
        var rates = [(dy: Int, matches: Int, available: Int)]()
        /// 能取到样本的范围
        func span(_ dy: Int) -> (lo: Int, hi: Int) { ((top + 2 + max(0, -dy)) * blocks, (end - 2 - max(0, dy)) * blocks) }
        func agrees(_ i: Int, _ dy: Int) -> Bool {
            let j = i + dy * blocks
            return abs(b[i] - a[j]) <= 2 && abs(b[i - radius] - a[j - radius]) <= 2 && abs(b[i + radius] - a[j + radius]) <= 2
        }
        for dy in -maxShift...maxShift where dy != 0 {
            let (lo, hi) = span(dy)
            var available = 0, matches = 0, columns: UInt32 = 0
            var first = end, last = top
            for i in probes {
                if i < lo { continue }
                if i >= hi { break }
                available += 1
                guard agrees(i, dy) else { continue }
                matches += 1
                columns |= 1 << (i % blocks)
                first = min(first, i / blocks)
                last = i / blocks
            }
            if available >= 12 { rates.append((dy, matches, available)) }
            // 至少六成样本同向移动，且分布在多列、跨越重叠画面的 1/5。
            // 按整帧计算跨度，避免局部动画两端的静止背景被误当成吸顶和吸底栏。
            guard matches > bestCount, matches >= 12, matches * 5 >= available * 3,
                  columns.nonzeroBitCount >= 3, last - first >= (cur.rows - abs(dy)) / 5 else { continue }
            bestShift = dy
            bestCount = matches
        }
        guard bestShift > 0, let best = rates.first(where: { $0.dy == bestShift }) else { return nil }
        // 表格里每行都有相同的字，错开整数行也有六到九成对得上，要再看几样，都不满足就不拼，由用户滚回去重接：
        // 几乎全对得上；明显好过别的位移；或者对不上的集中在一处（动画、视频），别处连着一大片都对得上。
        // 重叠很少、样本不够时，要好过别的位移更多才算。界限取自文章、表格、日志配上侧栏、滚动条、动画的合成页面。
        let rate = Double(best.matches) / Double(best.available)
        let other = rates.filter { abs($0.dy - bestShift) > 3 && $0.available * 3 >= best.available }.map { Double($0.matches) / Double($0.available) }.max() ?? 0
        if other >= 0.95, rate < other { return nil }
        if rate >= 0.94 || rate - other >= (best.available < 64 ? 0.4 : 0.12) { return bestShift }
        let (lo, hi) = span(bestShift)
        var run = 0, longest = 0
        for i in probes where i >= lo && i < hi {
            run = agrees(i, bestShift) ? run + 1 : 0
            longest = max(longest, run)
        }
        return longest >= 24 && longest * 5 >= best.available ? bestShift : nil
    }
}

// MARK: - 帧来源实现

/// 实际采集：ScreenCaptureKit 输出的 BGRA CVPixelBuffer
public struct PixelBufferFrame: StitchFrame {
    public let buffer: CVPixelBuffer
    let makeImage: (CVPixelBuffer) -> CGImage?

    public init(buffer: CVPixelBuffer, makeImage: @escaping (CVPixelBuffer) -> CGImage?) {
        self.buffer = buffer
        self.makeImage = makeImage
    }

    public var width: Int { CVPixelBufferGetWidth(buffer) }
    public var height: Int { CVPixelBufferGetHeight(buffer) }

    public func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        return body(UnsafePointer(base), CVPixelBufferGetBytesPerRow(buffer))
    }

    public func makeCGImage() -> CGImage? { makeImage(buffer) }

    public func makeCGImage(in rect: CGRect) -> CGImage? {
        guard rect == rect.integral, !rect.isEmpty,
              CGRect(x: 0, y: 0, width: width, height: height).contains(rect),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        let w = Int(rect.width), h = Int(rect.height)
        let space = CVImageBufferGetColorSpace(buffer)?.takeUnretainedValue() ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: info), let dest = ctx.data else { return nil }
        withBGRA { src, stride in
            for row in 0..<h {
                let source = src + (Int(rect.minY) + row) * stride + Int(rect.minX) * 4
                memcpy(dest + row * ctx.bytesPerRow, source, w * 4)
            }
        }
        return ctx.makeImage()
    }
}

/// 沿对角线翻转的帧：左右滚动变成上下滚动，可以用同一套拼接
public struct TransposedFrame: StitchFrame {
    public let width: Int
    public let height: Int
    private let pixels: [UInt32]
    private let space: CGColorSpace

    public init(_ frame: StitchFrame, colorSpace: CGColorSpace? = nil) {
        let w = frame.width, h = frame.height
        width = h
        height = w
        space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        pixels = frame.withBGRA { source, stride in Self.transpose(UnsafeRawPointer(source), stride: stride, width: w, height: h) }
    }

    /// 分块处理，避免逐列跳读内存
    static func transpose(_ source: UnsafeRawPointer, stride: Int, width w: Int, height h: Int) -> [UInt32] {
        [UInt32](unsafeUninitializedCapacity: w * h) { out, count in
            let target = out.baseAddress!, block = 32
            for top in Swift.stride(from: 0, to: h, by: block) {
                for left in Swift.stride(from: 0, to: w, by: block) {
                    for y in top..<min(top + block, h) {
                        let row = (source + y * stride).assumingMemoryBound(to: UInt32.self)
                        for x in left..<min(left + block, w) { target[x * h + y] = row[x] }
                    }
                }
            }
            count = w * h
        }
    }

    public func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R {
        pixels.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress!, width * 4) }
    }

    public func makeCGImage() -> CGImage? { makeCGImage(in: CGRect(x: 0, y: 0, width: width, height: height)) }

    public func makeCGImage(in rect: CGRect) -> CGImage? {
        guard rect == rect.integral, !rect.isEmpty, CGRect(x: 0, y: 0, width: width, height: height).contains(rect) else { return nil }
        let w = Int(rect.width), h = Int(rect.height)
        guard let ctx = CGImage.bitmap(w, h, space), let dest = ctx.data else { return nil }
        pixels.withUnsafeBytes { source in
            for row in 0..<h { memcpy(dest + row * ctx.bytesPerRow, source.baseAddress! + ((Int(rect.minY) + row) * width + Int(rect.minX)) * 4, w * 4) }
        }
        return ctx.makeImage()
    }
}

/// 单测 / 通用：CGImage 帧
public struct CGImageFrame: StitchFrame {
    public let image: CGImage
    private let bytes: [UInt8]
    private let bpr: Int

    public init(_ image: CGImage) {
        self.image = image
        let w = image.width, h = image.height
        bpr = w * 4
        var data = [UInt8](repeating: 0, count: bpr * h)
        data.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        bytes = data
    }

    public var width: Int { image.width }
    public var height: Int { image.height }

    public func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R {
        bytes.withUnsafeBufferPointer { body($0.baseAddress!, bpr) }
    }

    public func makeCGImage() -> CGImage? { image }
}

extension CGImage {
    static func bitmap(_ width: Int, _ height: Int, _ space: CGColorSpace) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    /// 沿对角线翻转，把横向拼好的长图转回来
    public func transposed() -> CGImage? {
        let space = colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let input = Self.bitmap(width, height, space), let source = input.data, let output = Self.bitmap(height, width, space), let dest = output.data else { return nil }
        input.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = TransposedFrame.transpose(source, stride: input.bytesPerRow, width: width, height: height)
        pixels.withUnsafeBytes { raw in
            for row in 0..<width { memcpy(dest + row * output.bytesPerRow, raw.baseAddress! + row * height * 4, height * 4) }
        }
        return output.makeImage()
    }

    /// 深拷贝像素，释放对原始整帧缓冲的引用。
    func copyPixels() -> CGImage? {
        let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: info)
            ?? CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)
        else { return nil }
        ctx.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}
