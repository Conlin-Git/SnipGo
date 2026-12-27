import AVFoundation

/// 找出没有声音、画面也不动的片段
enum IdleFinder {
    enum Mode: String, CaseIterable {
        case idle, silence

        var title: String { self == .idle ? "没声音且画面不动" : "没声音" }
    }

    static let step = 0.05
    /// 短于这个长度的停顿是正常的说话间隙
    static let shortest = 1.2
    /// 两边各留一点，剪完不显得突兀
    static let margin = 0.25

    static func find(in video: URL, info: RecordingInfo, length: Double, mode: Mode, camera: (asset: AVAsset, offset: Double)? = nil,
                     project: RecordingProject? = nil, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> [ClosedRange<Double>] {
        guard length > 0 else { return [] }
        let asset = AVURLAsset(url: video)
        // 先与实际素材核对，再按时间分配数组，避免损坏的工程声明过长的录像。
        guard let count = Int(exactly: (length / step).rounded(.up)), length <= (try await asset.load(.duration)).seconds + step else {
            throw CaptionMaker.Failure("剪辑工程与原录像的时长不符。")
        }
        var active = [Bool](repeating: false, count: count)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        if mode == .silence, tracks.isEmpty { throw CaptionMaker.Failure("这段录屏没有声音，请改用「\(Mode.idle.title)」。") }
        for track in tracks {
            for (i, loud) in try await loudness(asset, track, count: count).enumerated() where loud { active[i] = true }
        }
        progress(mode == .idle ? 0.2 : 0.9)
        if mode == .idle {
            let screenWeight = camera == nil ? 0.8 : 0.4
            for (i, moving) in try await motion(asset, count: count, length: length, cameraOffset: nil, progress: { progress(0.2 + screenWeight * $0) }).enumerated() where moving { active[i] = true }
            // 单独录下的摄像头也会在成片中播放。按实际起点对齐，隐藏时由调用方略过。
            if let camera {
                let changes = try await motion(camera.asset, count: count, length: length, cameraOffset: camera.offset, progress: { progress(0.6 + 0.4 * $0) })
                for i in changes.indices where changes[i] { active[i] = true }
            }
            // 后加的文字、字幕和缩放不在原始录像中。保留完整展示时间，隐藏的字幕和空文本不占时长。
            if let project {
                for title in project.titles where !title.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    markActive(from: title.start, to: title.end, in: &active)
                }
                if project.showsCaptions {
                    for caption in project.captions where !caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        markActive(from: caption.start, to: caption.end, in: &active)
                    }
                }
                for zoom in project.zooms where zoom.scale > 1 { markActive(from: zoom.start, to: zoom.end, in: &active) }
            }
            func mark(_ time: Double) {
                guard time >= 0, time < length else { return }
                let i = Int(time / step)
                for n in max(0, i - 2)...(i + 2) where n < count { active[n] = true }
            }
            for click in info.clicks { mark(click.time) }
            // 鼠标单独记录时不在画面里，要另外看有没有移动
            if let samples = info.cursor?.samples {
                for (a, b) in zip(samples, samples.dropFirst()) where hypot(b.x - a.x, b.y - a.y) > 0.002 { mark(b.time) }
            }
        }
        return gaps(active, length: length)
    }

    private static func markActive(from start: Double, to end: Double, in active: inout [Bool]) {
        guard start < end else { return }
        let first = Int(min(Double(active.count), max(0, start / step)))
        let limit = Int(min(Double(active.count), max(0, (end / step).rounded(.up))))
        for i in first..<limit { active[i] = true }
    }

    /// 连续没有动静的范围，去掉两边的余量
    static func gaps(_ active: [Bool], length: Double) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = [], start: Int?
        for i in 0...active.count {
            let quiet = i < active.count && !active[i]
            if quiet { start = start ?? i; continue }
            guard let from = start else { continue }
            start = nil
            let a = Double(from) * step, b = min(Double(i) * step, length)
            guard b - a >= shortest else { continue }
            // 开头和结尾的空白可以整段去掉
            let low = from == 0 ? 0 : a + margin, high = i >= active.count ? length : b - margin
            if high - low > 0.1 { result.append(low...high) }
        }
        return result
    }

    /// 每一格有没有声音。阈值跟着底噪走：安静的房间和有风扇声的房间都能分清。
    private static func loudness(_ asset: AVAsset, _ track: AVAssetTrack, count: Int) async throws -> [Bool] {
        let rate = 16_000.0, size = Int(rate * step)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: rate,
        ])
        let reader = try AVAssetReader(asset: asset)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CaptionMaker.Failure("无法读取声音。") }
        defer { reader.cancelReading() }
        var energy = [Float](repeating: 0, count: count)
        while try autoreleasepool(invoking: {
            guard let sample = output.copyNextSampleBuffer() else { return false }
            try Task.checkCancellation()
            guard let block = sample.dataBuffer else { return true }
            let first = Int((sample.presentationTimeStamp.seconds * rate).rounded())
            try block.withUnsafeMutableBytes { raw in
                for (i, value) in raw.bindMemory(to: Float.self).enumerated() {
                    let slot = (first + i) / size
                    if slot >= 0, slot < count { energy[slot] += value * value }
                }
            }
            return true
        }) {}
        if reader.status == .failed { throw reader.error ?? CaptionMaker.Failure("无法读取声音。") }
        let level = energy.map { 10 * log10(max($0 / Float(size), 1e-9)) }
        let floor = level.sorted()[count / 10], threshold = min(max(floor + 12, -50), -34)
        return level.map { $0 > threshold }
    }

    /// 每一格画面有没有变化。缩小后按小块比较，光标闪烁这类很小的变化不算。
    private static func motion(_ asset: AVAsset, count: Int, length: Double, cameraOffset: Double?, progress: @escaping (Double) -> Void) async throws -> [Bool] {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let size = try await track.load(.naturalSize), w = 160, h = max(16, Int((160 * size.height / max(size.width, 1)).rounded()))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        output.alwaysCopiesSampleData = false
        let reader = try AVAssetReader(asset: asset)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CaptionMaker.Failure("无法读取画面。") }
        defer { reader.cancelReading() }
        var moving = [Bool](repeating: false, count: count), last: [Float]?, reported = 0.0
        if let cameraOffset {
            // 摄像头画面本身静止时，进入、离开画布也会改变成片。按实际轨道范围对齐。
            let range = try await track.load(.timeRange)
            let start = range.start.seconds + cameraOffset, end = range.end.seconds + cameraOffset
            if start > 0, start < length { markActive(from: start, to: min(end, start + margin), in: &moving) }
            if end > 0, end < length { markActive(from: max(start, end - margin), to: end, in: &moving) }
        }
        let block = 16, columns = (w + block - 1) / block, rows = (h + block - 1) / block
        while try autoreleasepool(invoking: {
            guard let sample = output.copyNextSampleBuffer() else { return false }
            try Task.checkCancellation()
            guard let buffer = sample.imageBuffer else { return true }
            let time = sample.presentationTimeStamp.seconds + (cameraOffset ?? 0)
            guard time >= 0, time < length else { return true }
            var sums = [Float](repeating: 0, count: columns * rows)
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
                let stride = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<min(h, CVPixelBufferGetHeight(buffer)) { for x in 0..<min(w, CVPixelBufferGetWidth(buffer)) {
                    let p = base + y * stride + x * 4
                    sums[y / block * columns + x / block] += Float(p[0]) + Float(p[1]) * 2 + Float(p[2])
                } }
            }
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            if let last, zip(last, sums).contains(where: { abs($0 - $1) / Float(4 * block * block) > 1.5 }) {
                let slot = Int(time / step)
                for i in max(0, slot - 1)...max(0, slot + 1) where i < count { moving[i] = true }
            }
            last = sums
            if time / length - reported > 0.02 { reported = time / length; progress(min(reported, 1)) }
            return true
        }) {}
        if reader.status == .failed { throw reader.error ?? CaptionMaker.Failure("无法读取画面。") }
        return moving
    }
}
