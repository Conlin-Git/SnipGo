import AVFoundation
import CoreImage
import ScreenCaptureKit
import XCTest
@testable import SnipGo

/// 用合成帧模拟窗口在暂停期间的变化。只向写入器注入回调，不启动屏幕采集。
final class RecordingResumeTests: XCTestCase {
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    private let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)

    override func tearDown() { try? FileManager.default.removeItem(at: url) }

    private var width = 320, height = 160

    private func makeWriter(pointer: RecordingPointer? = nil) throws -> RecordingWriter {
        try RecordingWriter(url: url, width: width, height: height, fps: 60, color: .rec709,
                            pointer: pointer, systemAudio: false, microphone: false, fillsCorners: true) { XCTFail($0.localizedDescription) }
    }

    private func stamp(_ t: Double) -> CMTime { CMTime(seconds: t, preferredTimescale: 60_000) }

    private func send(_ writer: RecordingWriter, at time: Double, _ status: SCFrameStatus, gray: CGFloat = 0, width: CGFloat? = nil) throws {
        let width = width ?? CGFloat(self.width)
        let buffer = RecordingLayersTests.buffer(self.width, height) { ctx in
            ctx.setFillColor(CGColor(gray: gray, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: CGFloat(height)))
        }
        let sample = try CMSampleBuffer(imageBuffer: buffer, formatDescription: CMVideoFormatDescription(imageBuffer: buffer),
                                        sampleTiming: .init(duration: .invalid, presentationTimeStamp: stamp(time), decodeTimeStamp: .invalid))
        let list = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)) as NSArray
        let info = try XCTUnwrap(list.firstObject as? NSMutableDictionary)
        info[SCStreamFrameInfo.status.rawValue] = status.rawValue
        info[SCStreamFrameInfo.contentRect.rawValue] = CGRect(x: 0, y: 0, width: width, height: CGFloat(height)).dictionaryRepresentation
        info[SCStreamFrameInfo.scaleFactor.rawValue] = 1
        info[SCStreamFrameInfo.contentScale.rawValue] = 1
        writer.queue.sync { writer.stream(stream, didOutputSampleBuffer: sample, of: .screen) }
    }

    /// 每帧读取左上角与点击位置的红色分量。
    private func frames(clickX: Int = 20) async throws -> [(time: Double, corner: Int, click: Int)] {
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first),
                                              outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var result: [(Double, Int, Int)] = []
        while let sample = output.copyNextSampleBuffer() {
            let buffer = try XCTUnwrap(sample.imageBuffer)
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let p = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            result.append((sample.presentationTimeStamp.seconds, Int(p[2]), Int(p[80 * CVPixelBufferGetBytesPerRow(buffer) + 4 * clickX + 2])))
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertGreaterThanOrEqual(result.count, 2)
        return result
    }

    func testPauseOnlyFrameMustNotAppearAfterCaptureSuspendedDuringPause() async throws {
        let writer = try makeWriter()
        try send(writer, at: 100, .complete, gray: 1)
        writer.pause(true, at: stamp(101))
        try send(writer, at: 102, .complete, gray: 0.5)
        try send(writer, at: 102.5, .suspended)
        writer.pause(false, at: stamp(103))
        try send(writer, at: 104, .suspended)
        try send(writer, at: 109, .complete)
        try await writer.finish(at: stamp(112))
        let colors = try await frames()
        XCTAssertGreaterThan(try XCTUnwrap(colors.first).corner, 235)
        XCTAssertLessThan(try XCTUnwrap(colors.last).corner, 15)
        XCTAssertFalse(colors.contains { (40...220).contains($0.corner) }, "暂停里的灰色帧不应在挂起后写进输出。帧序列 \(colors)")
    }

    func testLatePausedFrameCannotReviveContentAfterSuspension() async throws {
        let writer = try makeWriter()
        try send(writer, at: 100, .complete, gray: 1)
        writer.pause(true, at: stamp(101))
        try send(writer, at: 102, .blank)
        writer.pause(false, at: stamp(103))
        try send(writer, at: 102.8, .suspended)
        try send(writer, at: 102.6, .complete, gray: 0.5)
        try send(writer, at: 102.8, .complete, gray: 0.5)
        try await writer.finish(at: stamp(107))
        let colors = try await frames()
        XCTAssertTrue(colors.dropFirst().allSatisfy { $0.corner < 15 }, "挂起时及之前的灰屏不能覆盖黑屏。帧序列 \(colors)")
    }

    /// 恢复点前采集的挂起通知可能比鼠标、标注甚至下一次暂停更晚送到。
    private func checkDelayedSuspension(_ edit: (RecordingWriter, Double) async throws -> Void) async throws {
        let pointer = RecordingPointer(region: CGRect(x: 0, y: 0, width: 320, height: 160))
        let writer = try makeWriter(pointer: pointer)
        let t = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        try send(writer, at: t - 4, .complete, gray: 1)
        writer.pause(true, at: stamp(t - 3))
        try send(writer, at: t - 2, .complete, gray: 0.5)
        writer.pause(false, at: stamp(t - 0.03))
        try await edit(writer, t)
        try await writer.finish(at: stamp(t + 4))
        let colors = try await frames()
        XCTAssertGreaterThan(try XCTUnwrap(colors.first).corner, 235)
        XCTAssertTrue(colors.dropFirst().allSatisfy { $0.corner < 15 }, "迟到挂起或黑屏时不能写入灰色底图。帧序列 \(colors)")
    }

    func testMixedEditsBeforeLateSuspensionDoNotPublishPausedScreen() async throws {
        try await checkDelayedSuspension { writer, t in
            writer.click(at: CGPoint(x: 20, y: 80), released: false)
            writer.setOverlay(nil)
            try send(writer, at: t - 0.05, .suspended)
        }
    }

    func testEditsOnSeparateFramesWaitForLateSuspension() async throws {
        try await checkDelayedSuspension { writer, t in
            writer.setOverlay(CIImage(color: .white).cropped(to: CGRect(x: 20, y: 20, width: 10, height: 10)))
            try await Task.sleep(for: .milliseconds(25))
            writer.setOverlay(nil)
            try send(writer, at: t - 0.05, .suspended)
        }
    }

    func testDrawingOnResumedStaticWindowKeepsScreenAndLastStroke() async throws {
        let writer = try makeWriter()
        let t = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        try send(writer, at: t - 4, .complete, gray: 1)
        writer.pause(true, at: stamp(t - 3))
        try send(writer, at: t - 2, .complete, gray: 0.55)
        writer.pause(false, at: stamp(t - 1))
        try send(writer, at: t - 0.1, .idle)
        for i in 0..<10 {
            writer.setOverlay(CIImage(color: .white).cropped(to: CGRect(x: 10, y: 60, width: 10 + 4 * i, height: 40)))
            try await Task.sleep(for: .milliseconds(35))
        }
        try send(writer, at: t + 0.4, .idle)
        try await writer.finish(at: stamp(t + 3))
        let colors = try await frames(clickX: 40)
        XCTAssertTrue(colors.dropFirst().allSatisfy { (90...200).contains($0.corner) }, "\(colors)")
        XCTAssertGreaterThan(try XCTUnwrap(colors.last).click, 230)
    }

    func testRepeatedPausesPreserveEachStaticScreen() async throws {
        let writer = try makeWriter()
        try send(writer, at: 100, .complete, gray: 1)
        for i in 0..<4 {
            let start = 101 + Double(i) * 5
            writer.pause(true, at: stamp(start))
            try send(writer, at: start + 1, .complete, gray: 0.3 + CGFloat(i) * 0.15)
            writer.pause(false, at: stamp(start + 2))
            try send(writer, at: start + 3, .idle)
        }
        try await writer.finish(at: stamp(122))
        let colors = try await frames()
        var previous = 0
        for i in 0..<4 {
            let pixel = try XCTUnwrap(colors.first { abs($0.time - Double(1 + i * 3)) < 0.001 }, "\(colors)")
            XCTAssertGreaterThan(pixel.corner, previous + 15)
            previous = pixel.corner
        }
    }

    func testFirstLiveFrameAfterReplayingStaticScreens() async throws {
        let writer = try makeWriter()
        try send(writer, at: 100, .complete, gray: 1)
        for i in 0..<8 {
            let start = 101 + Double(i) * 5
            writer.pause(true, at: stamp(start))
            try send(writer, at: start + 1, .complete, gray: 0.55)
            writer.pause(false, at: stamp(start + 2))
            try send(writer, at: start + 3, .idle)
        }
        try send(writer, at: 141, .complete, gray: 0)
        try await writer.finish(at: stamp(149))
        let colors = try await frames()
        let live = try XCTUnwrap(colors.first { abs($0.time - 25) < 0.001 }, "\(colors)")
        XCTAssertLessThan(live.corner, 15)
    }

    func testManyEditsCannotPublishAnUnconfirmedScreen() async throws {
        try await checkDelayedSuspension { writer, t in
            try send(writer, at: t, .idle)
            for _ in 0..<11 {
                writer.setOverlay(CIImage(color: .white).cropped(to: CGRect(x: 20, y: 20, width: 10, height: 10)))
                try await Task.sleep(for: .milliseconds(22))
            }
            try send(writer, at: t - 0.05, .suspended)
        }
    }

    func testDelayedSuspensionReplacesArchivedScreen() async throws {
        let writer = try makeWriter()
        try send(writer, at: 100, .complete, gray: 1)
        for i in 0..<5 {
            let start = 101 + Double(i) * 5
            writer.pause(true, at: stamp(start))
            try send(writer, at: start + 1, .complete, gray: i == 0 ? 0.5 : 1)
            writer.pause(false, at: stamp(start + 2))
            try send(writer, at: start + 3, .idle)
        }
        try send(writer, at: 102.9, .suspended)
        try await writer.finish(at: stamp(127))
        let colors = try await frames()
        XCTAssertLessThan(try XCTUnwrap(colors.first { abs($0.time - 1) < 0.001 }).corner, 15)
        XCTAssertGreaterThan(try XCTUnwrap(colors.last).corner, 235)
        XCTAssertFalse(colors.contains { (40...220).contains($0.corner) }, "\(colors)")
    }

    func testRepeatedDrawingAndClearingRetainsResumedScreen() async throws {
        let writer = try makeWriter()
        let t = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        try send(writer, at: t - 4, .complete, gray: 1)
        writer.pause(true, at: stamp(t - 3))
        try send(writer, at: t - 2, .complete, gray: 0.55)
        writer.pause(false, at: stamp(t - 1))
        let mark = CIImage(color: .white).cropped(to: CGRect(x: 10, y: 60, width: 60, height: 40))
        for i in 0..<12 {
            writer.setOverlay(i.isMultiple(of: 2) ? mark : nil)
            try await Task.sleep(for: .milliseconds(25))
        }
        try await writer.finish(at: stamp(t + 2))
        let colors = try await frames(clickX: 40)
        XCTAssertTrue(colors.dropFirst().allSatisfy { (90...200).contains($0.corner) }, "\(colors)")
        XCTAssertTrue(colors.dropFirst().contains { $0.click > 230 })
        XCTAssertTrue((90...200).contains(try XCTUnwrap(colors.last).click))
    }

    func testSeparateDrawingsSurviveClearAfterResume() async throws {
        try await checkLargeDrawings(suspended: false)
    }

    func testLargeDrawingsStillAllowLateSuspension() async throws {
        try await checkLargeDrawings(suspended: true)
    }

    private func checkLargeDrawings(suspended: Bool) async throws {
        (width, height) = (3840, 2160)
        let writer = try makeWriter()
        let t = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        try send(writer, at: t - 4, .complete)
        writer.pause(true, at: stamp(t - 3))
        try send(writer, at: t - 2, .complete, gray: 0.1)
        writer.pause(false, at: stamp(t - 1))
        try send(writer, at: t - 0.5, .idle)
        // 只画矩形边框，每帧实际不透明的像素很少，画板外接框接近 4K。
        for gray: CGFloat in [1, 0.5, 0.7] {
            let color = CIImage(color: CIColor(red: gray, green: gray, blue: gray))
            let frame = CGRect(x: 30, y: 20, width: 3800, height: 2100)
            var drawing = CIImage(color: .clear).cropped(to: frame)
            for edge in [CGRectEdge.minXEdge, .maxXEdge, .minYEdge, .maxYEdge] {
                let strip = frame.divided(atDistance: 24, from: edge).slice
                drawing = color.cropped(to: strip).composited(over: drawing)
            }
            writer.setOverlay(drawing)
            try await Task.sleep(for: .milliseconds(350))
            writer.setOverlay(nil)
            try await Task.sleep(for: .milliseconds(180))
        }
        if suspended { try send(writer, at: t - 1.1, .suspended) }
        try await writer.finish(at: CMClockGetTime(CMClockGetHostTimeClock()))
        let values = try await frames(clickX: 40)
        XCTAssertTrue(values.dropFirst().allSatisfy { suspended ? $0.corner < 10 : (20...45).contains($0.corner) })
        XCTAssertTrue(values.contains { $0.click > 220 }, "第一笔白框完全消失，实测为 \(values)")
        XCTAssertTrue(values.contains { (100...155).contains($0.click) })
        XCTAssertTrue(values.contains { (165...205).contains($0.click) })
        XCTAssertLessThan(try XCTUnwrap(values.last).click, 50)
    }

    func testManyEditsKeepClickReleaseOnUnchangedScreen() async throws {
        let writer = try makeWriter(pointer: RecordingPointer(region: CGRect(x: 0, y: 0, width: 320, height: 160)))
        let t = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        try send(writer, at: t - 4, .complete, gray: 1)
        writer.pause(true, at: stamp(t - 3))
        writer.pause(false, at: stamp(t - 0.5))
        writer.click(at: CGPoint(x: 20, y: 80), released: false)
        writer.click(at: CGPoint(x: 20, y: 80), released: true)
        try await Task.sleep(for: .milliseconds(210))
        for _ in 0..<10 {
            writer.setOverlay(nil)
            try await Task.sleep(for: .milliseconds(22))
        }
        try await writer.finish(at: stamp(t + 3))
        let colors = try await frames()
        XCTAssertTrue(colors.contains { $0.click < 220 }, "点击圆环应出现。帧序列 \(colors)")
        XCTAssertGreaterThan(try XCTUnwrap(colors.last).click, 235, "鼠标松开后圆环应消失。帧序列 \(colors)")
    }

    func testRapidPauseWaitsForEarlierSuspension() async throws {
        try await checkDelayedSuspension { writer, t in
            writer.pause(true, at: stamp(t + 0.01))
            try send(writer, at: t - 0.05, .suspended)
            writer.pause(false, at: stamp(t + 1))
        }
    }

    func testSecondPauseFrameDoesNotHideFirstPauseSuspension() async throws {
        try await checkDelayedSuspension { writer, t in
            writer.pause(true, at: stamp(t + 0.01))
            try send(writer, at: t + 0.5, .complete)
            writer.pause(false, at: stamp(t + 1))
            try send(writer, at: t - 0.05, .suspended)
        }
    }

    func testRapidPauseKeepsConfirmedStaticFramesAtTheirOriginalTimes() async throws {
        let writer = try makeWriter()
        try send(writer, at: 100, .complete, gray: 1)
        writer.pause(true, at: stamp(101))
        try send(writer, at: 102, .complete, gray: 0.5)
        writer.pause(false, at: stamp(103))
        writer.pause(true, at: stamp(104))
        try send(writer, at: 105, .complete)
        writer.pause(false, at: stamp(106))
        try await writer.finish(at: stamp(109))
        let colors = try await frames()
        let gray = try XCTUnwrap(colors.first { (40...220).contains($0.corner) })
        let black = try XCTUnwrap(colors.first { $0.corner < 15 })
        XCTAssertEqual(gray.time, 1, accuracy: 0.001)
        XCTAssertEqual(black.time, 2, accuracy: 0.001)
    }

    func testBlankWinsOverFrameWithSameTimestamp() async throws {
        try await checkDelayedSuspension { writer, t in
            try send(writer, at: t - 0.05, .blank)
            try send(writer, at: t - 0.05, .complete, gray: 0.5)
        }
    }

    func testNewerFrameAfterSuspensionRemainsValid() async throws {
        let writer = try makeWriter()
        try send(writer, at: 100, .complete, gray: 1)
        writer.pause(true, at: stamp(101))
        try send(writer, at: 102, .suspended)
        writer.pause(false, at: stamp(103))
        try send(writer, at: 102.9, .started, gray: 0.5)
        try send(writer, at: 102.8, .stopped)
        try await writer.finish(at: stamp(107))
        let colors = try await frames()
        XCTAssertTrue(colors.dropFirst().allSatisfy { (40...220).contains($0.corner) }, "较新的有效画面应恢复显示。帧序列 \(colors)")
    }

    func testPlacementUpdatesAtResumeBeforeNextScreenFrame() async throws {
        let writer = try makeWriter()
        var placement: WindowPlacement?
        writer.onPlacement = { placement = $0 }
        let point = CGPoint(x: 0.9, y: 0.5)
        func x() -> CGFloat { writer.queue.sync { (placement?.place(point) ?? point).x } }
        try send(writer, at: 100, .complete)
        writer.pause(true, at: stamp(101))
        try send(writer, at: 102, .complete, width: 160)
        writer.pause(false, at: stamp(103))
        try send(writer, at: 111, .idle)
        XCTAssertEqual(x(), 0.45, accuracy: 0.001, "恢复录制后记录鼠标应该使用最新窗口留白")
        try send(writer, at: 102.9, .complete, width: 240)
        try send(writer, at: 102.8, .suspended)
        try send(writer, at: 102.7, .complete, width: 160)
        XCTAssertEqual(x(), 0.675, accuracy: 0.001, "迟到的回调只按采集时间更新窗口留白")
        try await writer.finish(at: stamp(112))
    }

    func testClickBeforeWindowMovedAfterResumeKeepsItsOriginalPosition() async throws {
        try await checkClickBeforeMove(newWidth: 320)
    }

    func testDeferredClickUsesWindowSizeAtClickTime() async throws {
        try await checkClickBeforeMove(newWidth: 160)
    }

    func testHeldClickUsesNewWindowSizeOnLiveFrames() async throws {
        let pointer = RecordingPointer(region: CGRect(x: 0, y: 0, width: 320, height: 160))
        let writer = try makeWriter(pointer: pointer)
        let t = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        try send(writer, at: t - 1, .complete, gray: 1)
        writer.click(at: CGPoint(x: 100, y: 80), released: false)
        writer.move(to: CGRect(x: 0, y: 0, width: 160, height: 160))
        try send(writer, at: t + 0.1, .complete, gray: 1, width: 160)
        try await writer.finish(at: stamp(t + 1))
        let colors = try await frames(clickX: 100)
        let resized = try XCTUnwrap(colors.first { $0.time > 1.05 })
        XCTAssertLessThan(resized.click, 220, "窗口缩放后，圆环应该仍在窗口内的 x=100 处")
    }

    private func checkClickBeforeMove(newWidth: CGFloat) async throws {
        let pointer = RecordingPointer(region: CGRect(x: 0, y: 0, width: 320, height: 160))
        let writer = try makeWriter(pointer: pointer)
        let t = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        try send(writer, at: t - 4, .complete, gray: 1)
        writer.pause(true, at: stamp(t - 3))
        try send(writer, at: t - 2, .complete, gray: 0.5)
        writer.pause(false, at: stamp(t - 1))
        writer.click(at: CGPoint(x: 20, y: 80), released: false)
        writer.move(to: CGRect(x: 500, y: 0, width: newWidth, height: 160))
        writer.click(at: CGPoint(x: 520, y: 80), released: true)
        try await Task.sleep(for: .milliseconds(240))
        try await writer.finish(at: stamp(t + 8))
        let colors = try await frames()
        XCTAssertTrue(colors.contains { abs($0.click - $0.corner) >= 8 }, "窗口移动后，恢复时第一次点击的圆环消失。帧序列 \(colors)")
    }
}
