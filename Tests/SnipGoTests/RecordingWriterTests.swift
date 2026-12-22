import AVFoundation
import ScreenCaptureKit
import XCTest
@testable import SnipGo

final class RecordingWriterTests: XCTestCase {
    func testPauseExcludesWallTime() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = try RecordingWriter(url: url, width: 320, height: 160, fps: 30, color: .rec709,
                                           pointer: nil, systemAudio: false, microphone: false) { XCTFail($0.localizedDescription) }
        var image: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 160, kCVPixelFormatType_32BGRA, nil, &image), kCVReturnSuccess)
        let buffer = try XCTUnwrap(image)
        func time(_ seconds: Int64) -> CMTime { CMTime(value: seconds, timescale: 1) }
        recorder.queue.sync { recorder.appendScreen(buffer, at: time(1)) }
        recorder.pause(true, at: time(2))
        recorder.queue.sync { recorder.appendScreen(buffer, at: time(4)) }
        recorder.pause(false, at: time(6))
        recorder.queue.sync { recorder.appendScreen(buffer, at: time(7)) }
        try await recorder.finish(at: time(8))
        let duration = try await AVURLAsset(url: url).load(.duration)
        XCTAssertEqual(duration.seconds, 3, accuracy: 0.005)
    }

    func testResolutionFitsLandscapeAndPortraitWithoutUpscaling() {
        let landscape = CGSize(width: 5120, height: 2880)
        let portrait = CGSize(width: 2880, height: 5120)
        for (preset, width, height) in [(RecordingResolution.original, 5120, 2880), (.p2160, 3840, 2160),
                                        (.p1440, 2560, 1440), (.p1080, 1920, 1080), (.p720, 1280, 720)] {
            XCTAssertEqual(preset.outputSize(for: landscape), CGSize(width: width, height: height))
            XCTAssertEqual(preset.outputSize(for: portrait), CGSize(width: height, height: width))
            XCTAssertEqual(preset.outputSize(for: CGSize(width: 601, height: 301)), CGSize(width: 600, height: 300))
        }
        XCTAssertEqual(RecordingResolution.p1080.outputSize(for: CGSize(width: 3406, height: 2070)),
                       CGSize(width: 1778, height: 1080))
        XCTAssertEqual(RecordingResolution.p720.outputSize(for: CGSize(width: 1440, height: 1440)),
                       CGSize(width: 720, height: 720))
    }

    func testRecordingPreservesVariableFrameTimesAndStaticTail() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = try RecordingWriter(url: url, width: 320, height: 160, fps: 60, color: .rec709,
                                           pointer: nil, systemAudio: false, microphone: false) { XCTFail($0.localizedDescription) }
        var image: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 160, kCVPixelFormatType_32BGRA, nil, &image), kCVReturnSuccess)
        let buffer = try XCTUnwrap(image)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let start = CMClockGetTime(CMClockGetHostTimeClock())
        let ticks: [Int64] = [0, 10, 25, 45]
        recorder.queue.sync {
            for tick in ticks {
                recorder.appendScreen(buffer, at: start + CMTime(value: tick, timescale: 600))
            }
        }
        try await recorder.finish(at: start + CMTime(value: 2, timescale: 1))

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let (size, range) = try await track.load(.naturalSize, .timeRange)
        XCTAssertEqual(size, CGSize(width: 320, height: 160))
        XCTAssertEqual(range.duration.seconds, 2, accuracy: 0.002)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var times: [Int64] = []
        while let frame = output.copyNextSampleBuffer() {
            guard frame.numSamples > 0 else { continue }
            times.append(frame.presentationTimeStamp.convertScale(600, method: .roundHalfAwayFromZero).value)
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(Array(times.prefix(ticks.count)), ticks)
    }

    // MARK: 模拟系统送来的画面

    private let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)

    private func solid(_ red: CGFloat, _ width: Int = 320, _ height: Int = 160) -> CVPixelBuffer {
        RecordingLayersTests.buffer(width, height) { $0.setFillColor(CGColor(srgbRed: red, green: 0.5, blue: 0.5, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
    }

    private func send(_ buffer: CVPixelBuffer, at seconds: Double, status: SCFrameStatus = .complete, extra: [SCStreamFrameInfo: Any] = [:], to recorder: RecordingWriter) throws {
        let time = CMTime(seconds: seconds, preferredTimescale: 60_000)
        let sample = try CMSampleBuffer(imageBuffer: buffer, formatDescription: CMVideoFormatDescription(imageBuffer: buffer), sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid))
        let list = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)) as NSArray, info = try XCTUnwrap(list.firstObject as? NSMutableDictionary)
        info[SCStreamFrameInfo.status.rawValue] = status.rawValue
        for (key, value) in extra { info[key.rawValue] = value }
        recorder.queue.sync { recorder.stream(stream, didOutputSampleBuffer: sample, of: .screen) }
    }

    /// 每一帧的时间和左上角的红色
    private func frames(_ url: URL) async throws -> [(time: Double, red: Int)] {
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .video)[0], outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var result: [(time: Double, red: Int)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            result.append((sample.presentationTimeStamp.seconds, Int(CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)[2])))
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        return result
    }

    private func makeRecorder(_ url: URL, fps: Int = 60, audio: Bool = false) throws -> RecordingWriter {
        try RecordingWriter(url: url, width: 320, height: 160, fps: fps, color: .rec709, pointer: nil, systemAudio: audio, microphone: false) { XCTFail($0.localizedDescription) }
    }

    func testScreenChangedWhilePausedShowsAfterResuming() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = try makeRecorder(url)
        func pause(_ paused: Bool, _ time: Double) { recorder.pause(paused, at: CMTime(seconds: time, preferredTimescale: 60_000)) }
        try send(solid(0.2), at: 100, status: .started, to: recorder)
        pause(true, 102)
        try send(solid(1), at: 102.5, to: recorder)     // 中间路过的画面
        try send(solid(0.6), at: 103, to: recorder)     // 翻到新的一页，之后一直静止
        pause(false, 104)
        try await recorder.finish(at: CMTime(value: 110, timescale: 1))
        let found = try await frames(url), length = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertEqual(length, 8, accuracy: 0.01, "暂停的 2 秒不算")
        XCTAssertEqual(found.first?.red ?? 0, 51, accuracy: 6)
        let resumed = try XCTUnwrap(found.first { $0.red > 100 })
        XCTAssertEqual(resumed.time, 2, accuracy: 0.01, "继续的那一刻就换成新画面")
        for frame in found { XCTAssertEqual(frame.red, frame.time < 1.99 ? 51 : 153, accuracy: 6, "暂停途中的画面不写进视频：\(found)") }
    }

    func testScreenDeliveredJustAfterResumingIsKept() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = try makeRecorder(url)
        try send(solid(0.2), at: 100, to: recorder)
        recorder.pause(true, at: CMTime(value: 102, timescale: 1))
        recorder.pause(false, at: CMTime(value: 104, timescale: 1))
        try send(solid(0.6), at: 103.99, to: recorder)   // 继续之前采到，之后才送来
        try await recorder.finish(at: CMTime(value: 106, timescale: 1))
        let found = try await frames(url)
        XCTAssertEqual(found.last?.red ?? 0, 153, accuracy: 6)
        XCTAssertEqual(found.first { $0.red > 100 }?.time ?? 0, 2, accuracy: 0.01)
    }

    func testStoppingWhilePausedKeepsTheOldScreen() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = try makeRecorder(url)
        try send(solid(0.2), at: 100, to: recorder)
        recorder.pause(true, at: CMTime(value: 102, timescale: 1))
        try send(solid(1), at: 103, to: recorder)
        try await recorder.finish(at: CMTime(value: 105, timescale: 1))
        let found = try await frames(url), length = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertEqual(length, 2, accuracy: 0.01)
        XCTAssertTrue(found.allSatisfy { $0.red < 70 }, "暂停后没有继续，暂停时的画面不能出现：\(found)")
    }

    func testPausingBeforeTheFirstFrameStillRecords() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = try makeRecorder(url)
        recorder.pause(true, at: CMTime(value: 100, timescale: 1))
        try send(solid(0.6), at: 100.5, to: recorder)   // 开始录就暂停，画面只送来这一次
        recorder.pause(false, at: CMTime(value: 102, timescale: 1))
        try await recorder.finish(at: CMTime(value: 105, timescale: 1))
        let length = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertEqual(length, 3, accuracy: 0.01)
    }

    // MARK: 录窗口时改变窗口比例

    /// 系统附带的信息：contentRect 以 pt 计，左上角为原点。数值与实测一致（窗口 200×150 pt、2 倍屏、输出 400×300）
    private func content(_ width: Double, _ height: Double, shrink: Double = 1, factor: Double = 2) -> [SCStreamFrameInfo: Any] {
        [.contentRect: CGRect(x: 0, y: 0, width: width, height: height).dictionaryRepresentation, .contentScale: shrink, .scaleFactor: factor]
    }

    func testPlacementOnlyExistsWhenThereIsBlankSpace() throws {
        let output = CGSize(width: 800, height: 600)
        for info in [content(400, 300), content(400.00001060962677, 299.25187826156616, shrink: 0.9975), content(200, 150, factor: 4), [:]] {
            XCTAssertNil(WindowPlacement(info, output: output), "占满画面时不参与换算：\(info)")
        }
        let narrow = try XCTUnwrap(WindowPlacement(content(250, 300), output: output)), wide = try XCTUnwrap(WindowPlacement(content(400, 200, shrink: 2.0 / 3), output: output))
        XCTAssertEqual(narrow.rect, CGRect(x: 0, y: 0, width: 500, height: 600))
        XCTAssertEqual(narrow.place(CGPoint(x: 1, y: 0.5)), CGPoint(x: 0.625, y: 0.5))
        XCTAssertEqual(wide.rect, CGRect(x: 0, y: 0, width: 800, height: 400))
        XCTAssertEqual(wide.place(CGPoint(x: 0, y: 0)).y, 1.0 / 3, accuracy: 0.001, "画面贴着上边，留白在下面")
        XCTAssertEqual(wide.scale, 4.0 / 3, accuracy: 0.001)
    }

    func testCornersAreFilledInsideTheWindowOnly() {
        let window = RecordingLayersTests.buffer(400, 300) { _ in }
        CVPixelBufferLockBaseAddress(window, [])
        let base = CVPixelBufferGetBaseAddress(window)!, stride = CVPixelBufferGetBytesPerRow(window)
        func row(_ y: Int) -> UnsafeMutablePointer<UInt32> { (base + y * stride).assumingMemoryBound(to: UInt32.self) }
        // 窗口占左边 300 像素，四角各有 20 像素的斜角透明
        for y in 0..<300 { let cut = max(0, 20 - min(y, 299 - y)); for x in 0..<400 { row(y)[x] = x >= cut && x < 300 - cut ? 0xFF3366CC : 0 } }
        CornerFill.fill(window, in: CGRect(x: 0, y: 0, width: 300, height: 300))
        for (x, y) in [(0, 0), (299, 0), (0, 299), (299, 299), (150, 150)] { XCTAssertEqual(row(y)[x], 0xFF3366CC, "(\(x), \(y))") }
        for y in [0, 100, 150, 299] { XCTAssertEqual(row(y)[320], 0, "留白不涂色") }
        CVPixelBufferUnlockBaseAddress(window, [])
    }

    /// 录一小段并取最后一帧
    private func record(window: CGRect, info: [SCStreamFrameInfo: Any], click: CGPoint?, overlay: CGRect?) async throws -> (pixel: (Int, Int) -> [Int], bytes: [UInt8]) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let pointer = RecordingPointer(region: CGRect(x: 1000, y: 500, width: 200, height: 150))
        let recorder = try RecordingWriter(url: url, width: 400, height: 300, fps: 60, color: .rec709, pointer: pointer, systemAudio: false, microphone: false, fillsCorners: true, overlayScale: 2) { XCTFail($0.localizedDescription) }
        let white = RecordingLayersTests.buffer(400, 300) { $0.setFillColor(CGColor(gray: 1, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 400, height: 300)) }
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        recorder.move(to: window)
        // 标注按开始时的比例（每 pt 两像素）给出，左下角为原点
        if let overlay { recorder.setOverlay(CIImage(color: .red).cropped(to: overlay.applying(CGAffineTransform(scaleX: 2, y: 2)))) }
        if let click { recorder.click(at: click, released: false) }
        try send(white, at: now, extra: info, to: recorder)
        try await recorder.finish(at: CMTime(seconds: now + 0.5, preferredTimescale: 60_000))
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (width, bytes) = await SmartEditTests.rgba(try await generator.image(at: CMTime(value: 1, timescale: 10)).image)
        return ({ x, y in bytes[(y * width + x) * 4..<(y * width + x) * 4 + 3].map(Int.init) }, bytes)
    }

    func testClickRingFollowsTheResizedWindow() async throws {
        // 窗口从 200×150 变成 100×150：画面占左半边。点在窗口正中
        let narrow = try await record(window: CGRect(x: 1000, y: 500, width: 100, height: 150), info: content(100, 150), click: CGPoint(x: 1050, y: 575), overlay: nil).pixel
        XCTAssertLessThan(narrow(100, 150)[0], 220, "圆环在窗口正中：\(narrow(100, 150))")
        XCTAssertGreaterThan(narrow(200, 150)[0], 240, "不在整个画面的正中")
        // 圆环仍是圆的：左右和上下一样宽
        XCTAssertEqual((100..<200).prefix { narrow($0, 150)[0] < 235 || narrow($0, 150)[2] < 200 }.count, (150..<250).prefix { narrow(100, $0)[0] < 235 || narrow(100, $0)[2] < 200 }.count, accuracy: 2)
        // 变矮：画面贴着上边
        let short = try await record(window: CGRect(x: 1000, y: 500, width: 200, height: 90), info: content(200, 90), click: CGPoint(x: 1100, y: 545), overlay: nil).pixel
        XCTAssertLessThan(short(200, 90)[0], 220)
        XCTAssertGreaterThan(short(200, 150)[0], 240)
    }

    func testDoodleFollowsTheResizedWindow() async throws {
        // 标注画在窗口左下角往上 40...60 pt、往右 40...60 pt
        let mark = CGRect(x: 40, y: 40, width: 20, height: 20)
        let short = try await record(window: CGRect(x: 1000, y: 500, width: 200, height: 90), info: content(200, 90), click: nil, overlay: mark).pixel
        XCTAssertLessThan(short(100, 80)[1], 90, "窗口底边在 y=180，标注中心在它上面 100 像素")
        XCTAssertGreaterThan(short(100, 200)[1], 240)
        // 窗口变宽后整体缩小到三分之二
        let wide = try await record(window: CGRect(x: 1000, y: 500, width: 300, height: 150), info: content(200, 100, shrink: 2.0 / 3), click: nil, overlay: mark).pixel
        XCTAssertLessThan(wide(67, 133)[1], 90)
        XCTAssertGreaterThan(wide(100, 200)[1], 240)
    }

    func testWindowThatFillsThePictureIsUnchanged() async throws {
        let window = CGRect(x: 1000, y: 500, width: 200, height: 150), click = CGPoint(x: 1050, y: 560), mark = CGRect(x: 120, y: 40, width: 30, height: 20)
        let plain = try await record(window: window, info: [:], click: click, overlay: mark), full = try await record(window: window, info: content(200, 150), click: click, overlay: mark)
        XCTAssertEqual(plain.bytes, full.bytes, "没有留白时逐像素相同")
        XCTAssertLessThan(plain.pixel(100, 180)[0], 220)
        XCTAssertLessThan(plain.pixel(270, 200)[1], 90)
    }
}
