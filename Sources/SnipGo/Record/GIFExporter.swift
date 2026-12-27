import AVFoundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// 把录好的视频转成 GIF。画面没变化的帧合并成一帧并延长停留时间，静态桌面的文件会小很多。
enum GIFExporter {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// - Parameters:
    ///   - unique: 自动命名时使用；遇到同名文件另取文件名，返回实际发布位置
    ///   - range: 只转换这一段；nil 为整段
    ///   - maxWidth: 输出宽度上限（像素），小于它的视频保持原尺寸
    ///   - framesPerSecond: 帧率上限。GIF 的帧间隔以 1/100 秒计，15 帧左右在体积和流畅之间较合适
    @discardableResult
    static func export(_ source: URL, to target: URL, unique: Bool = false, range: CMTimeRange? = nil, maxWidth: Int = 960, framesPerSecond: Int = AppSettings.gifFPS,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let replace = !unique && FileManager.default.fileExists(atPath: target.path)
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure("视频里没有画面。") }
        let (natural, full, transform) = try await track.load(.naturalSize, .timeRange, .preferredTransform)
        let span = range.map { $0.intersection(full) } ?? full
        let display = CGRect(origin: .zero, size: natural).applying(transform).size
        guard display.width > 0, display.height > 0, span.duration.seconds.isFinite, span.duration.seconds > 0 else { throw Failure("视频内容为空。") }
        guard framesPerSecond > 0, maxWidth > 0 else { throw Failure("GIF 的宽度和帧率必须大于零。") }
        let scale = min(1, CGFloat(maxWidth) / display.width)
        guard let width = Int(exactly: max(1, (display.width * scale).rounded())),
              let height = Int(exactly: max(1, (display.height * scale).rounded())),
              width <= 65_535, height <= 65_535 else { throw Failure("画面太大，无法生成 GIF。") }
        let decode = CGSize(width: max(1, (natural.width * scale).rounded()), height: max(1, (natural.height * scale).rounded()))

        let cancelled = Flag()
        // 先写隐藏文件，完成后再改名：中途退出不会留下打不开的 GIF
        let draft = target.deletingLastPathComponent().appendingPathComponent(".snipgo-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: draft) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    done.resume(with: Result { try convert(asset, track: track, span: span, rate: Double(framesPerSecond), width: width, height: height,
                                                           decode: decode, transform: transform, to: draft, cancelled: cancelled, progress: progress) })
                }
            }
        } onCancel: { cancelled.set() }
        try Task.checkCancellation()
        if replace {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: draft)
            return target
        }
        return try RecordingExporter.publish(draft, to: target)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    private static func convert(_ asset: AVAsset, track: AVAssetTrack, span: CMTimeRange, rate: Double, width: Int, height: Int,
                                decode: CGSize, transform: CGAffineTransform, to target: URL, cancelled: Flag, progress: (Double) -> Void) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(decode.width), kCVPixelBufferHeightKey as String: Int(decode.height),
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure("无法读取视频画面。") }
        reader.add(output)
        reader.timeRange = span
        guard reader.startReading() else { throw reader.error ?? Failure("无法读取视频画面。") }

        let encoder = try GIFEncoder(url: target, width: width, height: height)
        // AVAssetReader 输出原始像素，未应用影片里的旋转和镜像。只对有方向信息的素材做额外变换。
        let context = transform.isIdentity ? nil : CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        func pixels(_ buffer: CVPixelBuffer) -> [UInt8] {
            guard let context else { return copy(buffer, width: width, height: height) }
            // 从视频的左上原点换成 Core Image 的左下原点，再把变换后的包围盒对齐输出画布。
            let orientation = CGAffineTransform(a: transform.a, b: -transform.b, c: -transform.c, d: transform.d, tx: 0, ty: 0)
            let rotated = CIImage(cvPixelBuffer: buffer).transformed(by: orientation)
            let bounds = rotated.extent
            let fit = CGAffineTransform(scaleX: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
                .translatedBy(x: -bounds.minX, y: -bounds.minY)
            var frame = [UInt8](repeating: 0, count: width * height * 4)
            context.render(rotated.transformed(by: fit), toBitmap: &frame, rowBytes: width * 4,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .BGRA8, colorSpace: nil)
            return frame
        }
        var held: (frame: [UInt8], start: Double)?
        var skipped: CVPixelBuffer?   // 离上一帧太近、暂时没写的最新画面。多数最后用不上，用到时才复制像素
        let step = 1 / rate, length = span.duration.seconds
        /// 画面在跳过的那一帧停了下来，而且空得出一帧的时间：补上它，免得一直停在倒数第二个样子
        func settle(until time: Double) throws {
            defer { skipped = nil }
            guard let skipped, let current = held, time - current.start >= 2 * step * 0.95 else { return }
            let frame = pixels(skipped)
            guard !same(current.frame, frame, width: width, height: height) else { return }
            try encoder.add(current.frame, from: current.start, to: current.start + step)
            held = (frame, current.start + step)
        }
        while let sample = output.copyNextSampleBuffer() {
            if cancelled.isSet { reader.cancelReading(); throw CancellationError() }
            try autoreleasepool {
                guard let buffer = sample.imageBuffer else { return }
                let time = max(0, (sample.presentationTimeStamp - span.start).seconds)
                if let held, time - held.start < step * 0.95 { skipped = buffer; return }
                try settle(until: time)
                let frame = pixels(buffer)
                if let current = held {
                    if same(current.frame, frame, width: width, height: height) { return }
                    try encoder.add(current.frame, from: current.start, to: time)
                }
                held = (frame, held == nil ? 0 : time)
                progress(min(0.99, time / length))
            }
        }
        if reader.status == .failed { throw reader.error ?? Failure("读取视频时中断。") }
        try settle(until: length)
        guard let held else { throw Failure("这一段没有画面。") }
        try encoder.add(held.frame, from: held.start, to: max(length, held.start + step))
        try encoder.finish()
        progress(1)
    }

    /// 紧凑排列的 BGRA
    private static func copy(_ buffer: CVPixelBuffer, width: Int, height: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return out }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let w = min(width, CVPixelBufferGetWidth(buffer)), h = min(height, CVPixelBufferGetHeight(buffer))
        out.withUnsafeMutableBytes { raw in
            for y in 0..<h { memcpy(raw.baseAddress! + y * width * 4, base + y * rowBytes, w * 4) }
        }
        return out
    }

    /// 压缩会带来轻微噪点。相同的整行直接跳过，有差异时检查每个像素，避免漏掉一像素的插入符。
    private static func same(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> Bool {
        a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in
            for y in 0..<height {
                var i = y * width * 4
                if memcmp(a.baseAddress! + i, b.baseAddress! + i, width * 4) == 0 { continue }
                let end = i + width * 4
                while i < end {
                    if abs(Int(a[i]) - Int(b[i])) > 10 || abs(Int(a[i + 1]) - Int(b[i + 1])) > 10 || abs(Int(a[i + 2]) - Int(b[i + 2])) > 10 { return false }
                    i += 4
                }
            }
            return true
        } }
    }
}

/// 逐帧写盘的 GIF 编码器。ImageIO 要到最后才写文件，会把所有帧留在内存里，录屏稍长就吃掉几个 GB。
final class GIFEncoder {
    private let handle: FileHandle
    private let width: Int, height: Int
    private var previous: [UInt8]?
    private var clock = 0   // 已写出的时长（1/100 秒），按累计时间取整避免越播越快

    init(url: URL, width: Int, height: Int) throws {
        guard width <= 65_535, height <= 65_535 else { throw GIFExporter.Failure("画面太大，无法生成 GIF。") }
        self.width = width
        self.height = height
        try Data().write(to: url)
        handle = try FileHandle(forWritingTo: url)
        var header = Data("GIF89a".utf8)
        header.append(contentsOf: Self.word(width) + Self.word(height) + [0, 0, 0])
        header.append(contentsOf: [0x21, 0xFF, 11] + Array("NETSCAPE2.0".utf8) + [3, 1, 0, 0, 0])   // 无限循环
        try handle.write(contentsOf: header)
    }

    private static func word(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255)] }

    /// frame 为紧凑排列的 BGRA，start / end 为秒
    func add(_ frame: [UInt8], from start: Double, to end: Double) throws {
        let until = max(Int((end * 100).rounded()), clock + 2)
        // GIF 停留时间只有 16 位，超长静帧拆成多次相同绘制，避免最后只剩 1 个百分之一秒。
        // 只写和上一帧不同的矩形
        let box = previous.map { changed($0, frame) } ?? (0, 0, width, height)
        previous = frame
        let palette = Self.palette(of: frame, width: width, box: box)
        let indices = Self.map(frame, width: width, box: box, palette: palette)
        var data = Data([0x21, 0xF9, 4, 1 << 2, 0, 0, 0, 0, 0x2C])
        data.append(contentsOf: Self.word(box.0) + Self.word(box.1) + Self.word(box.2) + Self.word(box.3) + [0x80 | 7])
        for i in 0..<256 {
            let c = i < palette.count ? palette[i] : 0
            data.append(contentsOf: [UInt8(c >> 16 & 255), UInt8(c >> 8 & 255), UInt8(c & 255)])
        }
        data.append(8)
        data.append(Self.compress(indices))
        data.append(0)
        while clock < until {
            let remaining = until - clock
            let part = remaining == 65_536 ? 65_534 : min(remaining, 65_535)
            data.replaceSubrange(4..<6, with: Self.word(part))
            try handle.write(contentsOf: data)
            clock += part
        }
    }

    func finish() throws {
        try handle.write(contentsOf: Data([0x3B]))
        try handle.close()
    }

    private func changed(_ a: [UInt8], _ b: [UInt8]) -> (Int, Int, Int, Int) {
        var x0 = width, x1 = -1, y0 = height, y1 = -1
        a.withUnsafeBytes { a in b.withUnsafeBytes { b in
            let p = a.bindMemory(to: UInt32.self), q = b.bindMemory(to: UInt32.self)
            for y in 0..<height {
                let row = y * width
                if memcmp(p.baseAddress! + row, q.baseAddress! + row, width * 4) == 0 { continue }
                y0 = min(y0, y); y1 = y
                var l = 0
                while l < x0, p[row + l] == q[row + l] { l += 1 }
                x0 = min(x0, l)
                var r = width - 1
                while r > x1, p[row + r] == q[row + r] { r -= 1 }
                x1 = max(x1, r)
            }
        } }
        return x1 < 0 ? (0, 0, 1, 1) : (x0, y0, x1 - x0 + 1, y1 - y0 + 1)
    }

    // MARK: 调色板

    /// 中位切分：反复把颜色最多、跨度最大的一组一分为二。颜色先归到每通道 5 位。
    static func palette(of frame: [UInt8], width: Int, box: (Int, Int, Int, Int)) -> [UInt32] {
        var counts = [Int32](repeating: 0, count: 32_768)
        var sums = [SIMD3<Int64>](repeating: .zero, count: 32_768)
        frame.withUnsafeBytes { raw in
            // 细线可能全在奇数行或列，不能隔行取色。桌面常有大片纯色，连续同色像素合并计数。
            let pixels = raw.bindMemory(to: UInt32.self)
            for y in box.1..<(box.1 + box.3) {
                var i = y * width + box.0
                let end = i + box.2
                while i < end {
                    let color = pixels[i], start = i
                    repeat { i += 1 } while i < end && pixels[i] == color
                    let n = i - start
                    let b = color & 255, g = color >> 8 & 255, r = color >> 16 & 255
                    let key = Int(r >> 3) << 10 | Int(g >> 3) << 5 | Int(b >> 3)
                    counts[key] += Int32(n)
                    sums[key] &+= SIMD3(Int64(r), Int64(g), Int64(b)) &* Int64(n)
                }
            }
        }
        struct Bucket { var keys: [Int]; var total: Int; var axis: Int; var spread: Int }
        func channel(_ key: Int, _ axis: Int) -> Int { key >> (10 - 5 * axis) & 31 }
        func bucket(_ keys: [Int]) -> Bucket {
            var axis = 0, spread = -1, total = 0
            for a in 0..<3 {
                var lo = 31, hi = 0
                for k in keys { let v = channel(k, a); lo = min(lo, v); hi = max(hi, v) }
                if hi - lo > spread { spread = hi - lo; axis = a }
            }
            for k in keys { total += Int(counts[k]) }
            return Bucket(keys: keys, total: total, axis: axis, spread: spread)
        }
        var buckets = [bucket(counts.indices.filter { counts[$0] > 0 })]
        while buckets.count < 256 {
            // 面积大的颜色和差异大的颜色都要照顾到
            guard let i = buckets.indices.filter({ buckets[$0].keys.count > 1 })
                .max(by: { Double(buckets[$0].total).squareRoot() * Double(buckets[$0].spread) < Double(buckets[$1].total).squareRoot() * Double(buckets[$1].spread) })
            else { break }
            let old = buckets[i], keys = old.keys.sorted { channel($0, old.axis) < channel($1, old.axis) }
            var seen = 0, cut = 1
            for (n, k) in keys.enumerated() {
                seen += Int(counts[k])
                if seen * 2 >= old.total { cut = min(max(n + (n == 0 ? 1 : 0), 1), keys.count - 1); break }
            }
            buckets[i] = bucket(Array(keys[..<cut]))
            buckets.append(bucket(Array(keys[cut...])))
        }
        return buckets.map { b in
            let n = Int64(max(b.total, 1))
            let s = b.keys.reduce(SIMD3<Int64>.zero) { $0 &+ sums[$1] }
            return UInt32(s.x / n) << 16 | UInt32(s.y / n) << 8 | UInt32(s.z / n)
        }
    }

    /// 每个颜色找调色板里最接近的一项；结果按颜色缓存
    static func map(_ frame: [UInt8], width: Int, box: (Int, Int, Int, Int), palette: [UInt32]) -> [UInt8] {
        var cache = [Int16](repeating: -1, count: 32_768)
        let colors = palette.map { (Int($0 >> 16 & 255), Int($0 >> 8 & 255), Int($0 & 255)) }
        var out = [UInt8](repeating: 0, count: box.2 * box.3)
        frame.withUnsafeBufferPointer { f in
            var o = 0
            for y in box.1..<(box.1 + box.3) {
                for x in box.0..<(box.0 + box.2) {
                    let i = (y * width + x) * 4
                    let b = f[i], g = f[i + 1], r = f[i + 2]
                    let key = Int(r >> 3) << 10 | Int(g >> 3) << 5 | Int(b >> 3)
                    if cache[key] < 0 {
                        let cr = Int(r), cg = Int(g), cb = Int(b)
                        var best = Int.max, pick = 0
                        for (n, c) in colors.enumerated() {
                            let dr = c.0 - cr, dg = c.1 - cg, db = c.2 - cb
                            let d = 3 * dr * dr + 6 * dg * dg + db * db
                            if d < best { best = d; pick = n }
                        }
                        cache[key] = Int16(pick)
                    }
                    out[o] = UInt8(cache[key])
                    o += 1
                }
            }
        }
        return out
    }

    // MARK: LZW

    /// GIF 的变长 LZW，输出已切成最长 255 字节的子块
    static func compress(_ indices: [UInt8]) -> Data {
        var result = Data(capacity: indices.count / 2)
        var block = [UInt8]()
        block.reserveCapacity(255)
        var bits: UInt32 = 0, count: UInt32 = 0
        func flush() {
            guard !block.isEmpty else { return }
            result.append(UInt8(block.count))
            result.append(contentsOf: block)
            block.removeAll(keepingCapacity: true)
        }
        func write(_ code: Int, _ size: Int) {
            bits |= UInt32(code) << count
            count += UInt32(size)
            while count >= 8 {
                block.append(UInt8(bits & 255))
                bits >>= 8
                count -= 8
                if block.count == 255 { flush() }
            }
        }
        let clear = 256, stop = 257
        // 开放寻址散列表：键是「前缀码 << 8 | 像素」
        let slots = 1 << 14
        var keys = [Int32](repeating: -1, count: slots), values = [Int16](repeating: 0, count: slots)
        var next = 258, size = 9
        write(clear, size)
        guard var prefix = indices.first.map(Int.init) else { write(stop, size); if count > 0 { block.append(UInt8(bits & 255)) }; flush(); return result }
        for pixel in indices.dropFirst() {
            let key = Int32(prefix << 8 | Int(pixel))
            var slot = Int(truncatingIfNeeded: (UInt32(bitPattern: key) &* 2_654_435_761) >> 18)
            while keys[slot] != -1, keys[slot] != key { slot = (slot + 1) & (slots - 1) }
            if keys[slot] == key { prefix = Int(values[slot]); continue }
            write(prefix, size)
            if next < 4096 {
                keys[slot] = key
                values[slot] = Int16(next)
                if next == 1 << size, size < 12 { size += 1 }
                next += 1
            } else {
                write(clear, size)
                for i in 0..<slots { keys[i] = -1 }
                next = 258
                size = 9
            }
            prefix = Int(pixel)
        }
        write(prefix, size)
        // 解码端读完这个码后可能已经加宽
        if next == 1 << size, size < 12 { size += 1 }
        write(stop, size)
        if count > 0 { block.append(UInt8(bits & 255)) }
        flush()
        return result
    }
}
