import AppKit

/// 单独记录的鼠标轨迹。录像里不含指针，剪辑时再画上去，才能调整大小、平滑移动或隐藏。
struct CursorTrack: Codable, Equatable, Sendable {
    struct Sample: Codable, Equatable, Sendable {
        var time: Double
        /// 按画面比例，左下角为原点；可能在画面外
        var x: Double
        var y: Double
        /// images 的下标；-1 表示当时不在录制的窗口上，不画
        var image: Int
    }

    struct Picture: Codable, Equatable, Sendable {
        var png: Data
        /// pt
        var width: Double
        var height: Double
        /// 热点，左上角为原点
        var hotX: Double
        var hotY: Double
    }

    var samples: [Sample] = []
    var images: [Picture] = []

    /// 改以视频零点计时；零点之前只留最后一个位置
    func starting(at origin: Double) -> CursorTrack {
        var result = self
        let moved = samples.map { Sample(time: $0.time - origin, x: $0.x, y: $0.y, image: $0.image) }
        result.samples = moved.filter { $0.time > 0 }
        if var first = moved.last(where: { $0.time <= 0 }) { first.time = 0; result.samples.insert(first, at: 0) }
        return result
    }
}

/// 预先算好的鼠标路径；平滑时去掉手抖，但点击那一刻仍落在真实位置
struct CursorPath: Sendable {
    private static let rate = 120.0
    private let points: [CGPoint]
    private let track: CursorTrack

    init(_ track: CursorTrack, smooth: Bool, clicks: [RecordedClick]) {
        self.track = track
        guard let last = track.samples.last else { points = []; return }
        let count = Int(last.time * Self.rate) + 1
        var raw: [CGPoint] = []
        raw.reserveCapacity(count)
        var i = 0
        for n in 0..<count {
            let t = Double(n) / Self.rate
            while i + 1 < track.samples.count, track.samples[i + 1].time <= t { i += 1 }
            let a = track.samples[i], b = track.samples[min(i + 1, track.samples.count - 1)]
            let k = b.time > a.time ? min(1, max(0, (t - a.time) / (b.time - a.time))) : 0
            raw.append(CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k))
        }
        guard smooth, raw.count > 4 else { points = raw; return }
        let sigma = 0.08 * Self.rate, reach = Int(sigma * 2.5)
        let weights = (-reach...reach).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        var result = raw
        for n in raw.indices {
            var x = 0.0, y = 0.0, total = 0.0
            for (j, w) in weights.enumerated() {
                let p = raw[min(max(n + j - reach, 0), raw.count - 1)]
                x += p.x * w; y += p.y * w; total += w
            }
            result[n] = CGPoint(x: x / total, y: y / total)
        }
        for click in clicks {
            let center = Int(click.time * Self.rate), span = Int(0.25 * Self.rate)
            guard raw.indices.contains(center) else { continue }
            for n in max(0, center - span)...min(raw.count - 1, center + span) {
                let d = Double(n - center) / Double(span), k = pow(1 - d * d, 2)
                result[n] = CGPoint(x: result[n].x + (raw[n].x - result[n].x) * k, y: result[n].y + (raw[n].y - result[n].y) * k)
            }
        }
        points = result
    }

    func position(at time: Double) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let f = min(max(time * Self.rate, 0), Double(points.count - 1)), i = Int(f), j = min(i + 1, points.count - 1), k = f - Double(i)
        return CGPoint(x: points[i].x + (points[j].x - points[i].x) * k, y: points[i].y + (points[j].y - points[i].y) * k)
    }

    /// 当时指针的样子（images 的下标）
    func image(at time: Double) -> Int? {
        var low = 0, high = track.samples.count
        while low < high { let mid = (low + high) / 2; if track.samples[mid].time <= time { low = mid + 1 } else { high = mid } }
        return track.samples.isEmpty ? nil : track.samples[max(0, low - 1)].image
    }
}

/// 录制时每秒 60 次记下鼠标位置和样子
@MainActor
final class CursorRecorder {
    private(set) var track = CursorTrack()
    private let region: () -> CGRect
    private let isOver: (CGPoint) -> Bool
    private let clock: () -> Double?
    private let place: (CGPoint) -> CGPoint
    private var timer: Timer?
    private var known: [Data: Int] = [:]
    private var ticks = 0

    /// - Parameters:
    ///   - region: 录制范围（全局坐标），录窗口时会移动
    ///   - isOver: 鼠标是否真的在录制的内容上（窗口可能被挡住）
    ///   - place: 录制范围内的位置换成画面中的位置，录窗口时四周可能有留白
    ///   - clock: 当前的录像时间，暂停或还没开始时为 nil
    init(region: @escaping () -> CGRect, isOver: @escaping (CGPoint) -> Bool = { _ in true }, place: @escaping (CGPoint) -> CGPoint = { $0 }, clock: @escaping () -> Double?) {
        self.region = region
        self.isOver = isOver
        self.place = place
        self.clock = clock
        sampleImage()
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private var image = 0
    private var over = true

    private func tick() {
        guard let time = clock() else { return }
        ticks += 1
        let p = NSEvent.mouseLocation, region = region()
        if ticks % 3 == 1 {
            sampleImage()
            over = isOver(p)
        }
        let at = place(CGPoint(x: (p.x - region.minX) / region.width, y: (p.y - region.minY) / region.height))
        let sample = CursorTrack.Sample(time: time, x: at.x, y: at.y, image: over ? image : -1)
        // 鼠标不动时只留首尾两点
        if track.samples.count > 1, let last = track.samples.last {
            let before = track.samples[track.samples.count - 2]
            if last.x == sample.x, last.y == sample.y, last.image == sample.image, before.x == sample.x, before.y == sample.y, before.image == sample.image {
                track.samples[track.samples.count - 1] = sample
                return
            }
        }
        track.samples.append(sample)
    }

    private func sampleImage() {
        guard let cursor = NSCursor.currentSystem ?? Optional(NSCursor.arrow), let key = cursor.image.tiffRepresentation else { return }
        if let index = known[key] { image = index; return }
        guard track.images.count < 200, let best = cursor.image.representations.max(by: { $0.pixelsWide < $1.pixelsWide }) else { return }
        // 按 4 倍渲染，放大后仍清楚
        let size = cursor.image.size, w = max(1, Int(size.width * 4)), h = max(1, Int(size.height * 4))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.current?.imageInterpolation = .high
        best.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage(), let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
        track.images.append(.init(png: png, width: size.width, height: size.height, hotX: cursor.hotSpot.x, hotY: cursor.hotSpot.y))
        image = track.images.count - 1
        known[key] = image
    }
}
