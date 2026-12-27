import AVFoundation
import CoreImage
import ImageIO
import ScreenCaptureKit
import XCTest
@testable import SnipGo

/// 暂停与恢复、工程归属、空闲检测和剪辑边界。SCStream 只用于注入回调，永不启动采集。
final class RecordReviewTests: XCTestCase {
    private var folder: URL!
    private var originalProjects: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-review-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        originalProjects = RecordingStore.directory
        RecordingStore.directory = folder.appending(path: "projects")
    }

    override func tearDown() {
        RecordingStore.directory = originalProjects
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func image(_ gray: CGFloat) -> CVPixelBuffer {
        RecordingLayersTests.buffer(320, 160) { ctx in
            ctx.setFillColor(CGColor(gray: gray, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 160))
        }
    }

    private func makeWriter(_ url: URL, audio: Bool = false) throws -> RecordingWriter {
        try RecordingWriter(url: url, width: 320, height: 160, fps: 60, color: .rec709, pointer: nil,
                            systemAudio: audio, microphone: false) { XCTFail($0.localizedDescription) }
    }

    private func stamp(_ time: Double) -> CMTime { CMTime(seconds: time, preferredTimescale: 60_000) }

    private func send(_ gray: CGFloat, at time: Double, _ state: SCFrameStatus, to writer: RecordingWriter, stream: SCStream) throws {
        let buffer = image(gray)
        let sample = try CMSampleBuffer(imageBuffer: buffer, formatDescription: CMVideoFormatDescription(imageBuffer: buffer),
                                        sampleTiming: .init(duration: .invalid, presentationTimeStamp: stamp(time), decodeTimeStamp: .invalid))
        let list = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)) as NSArray
        try XCTUnwrap(list.firstObject as? NSMutableDictionary)[SCStreamFrameInfo.status.rawValue] = state.rawValue
        writer.queue.sync { writer.stream(stream, didOutputSampleBuffer: sample, of: .screen) }
    }

    private func red(_ url: URL, at time: Double) async throws -> Int {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame = try await generator.image(at: stamp(time)).image
        return await Int(SmartEditTests.rgba(frame).bytes[0])
    }

    // 控制组。暂停时最后的状态为黑屏，恢复后不应继续显示原来的白屏。
    func testBlankAlone() async throws { try await checkBlank(suspended: false) }
    func testBlankThenSuspended() async throws { try await checkBlank(suspended: true) }

    private func checkBlank(suspended: Bool) async throws {
        let url = folder.appending(path: "blank.mp4"), writer = try makeWriter(url)
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        try send(1, at: 100, .complete, to: writer, stream: stream)
        writer.pause(true, at: stamp(101))
        try send(0, at: 102, .blank, to: writer, stream: stream)
        if suspended { try send(0, at: 102.5, .suspended, to: writer, stream: stream) }
        writer.pause(false, at: stamp(103))
        try send(0, at: 104, .idle, to: writer, stream: stream)
        try await writer.finish(at: stamp(106))
        let value = try await red(url, at: 3)
        XCTAssertLessThan(value, 10, "恢复后应为黑屏，实测红色通道为 \(value)")
    }

    // 两次回调均在暂停期间采集，第二次回调在恢复后才到达。
    func testBlankThenLateCompleteDoesNotFlashInGIF() async throws {
        try await checkResumeGIF(second: 102.99)
    }

    func testCompleteExactlyAtResumeWinsOverEarlierBlank() async throws {
        try await checkResumeGIF(second: 103)
    }

    func testIdleBeforeLateCompleteDoesNotFlashInGIF() async throws {
        try await checkResumeGIF(second: 102.99, notification: .idle)
    }

    func testSuspendedBeforeLateCompleteDoesNotFlashInGIF() async throws {
        try await checkResumeGIF(second: 102.99, notification: .suspended)
    }

    func testTwoQuickEditsBeforeLateCompleteDoNotFlashInGIF() async throws {
        try await checkResumeGIF(second: 102.99, edits: true)
    }

    private func checkResumeGIF(second: Double, notification: SCFrameStatus? = nil, edits: Bool = false) async throws {
        let url = folder.appending(path: "late.mp4"), writer = try makeWriter(url)
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let offset = edits ? CMClockGetTime(CMClockGetHostTimeClock()).seconds - 103 : 0
        try send(1, at: offset + 100, .complete, to: writer, stream: stream)
        writer.pause(true, at: stamp(offset + 101))
        try send(0, at: offset + 102, .blank, to: writer, stream: stream)
        writer.pause(false, at: stamp(offset + 103))
        if let notification { try send(0, at: offset + 103.01, notification, to: writer, stream: stream) }
        if edits {
            writer.setOverlay(CIImage(color: .white).cropped(to: CGRect(x: 20, y: 20, width: 10, height: 10)))
            writer.setOverlay(nil)
        }
        try send(0.5, at: offset + second, .complete, to: writer, stream: stream)
        try send(0, at: offset + 104, .idle, to: writer, stream: stream)
        try await writer.finish(at: stamp(offset + 106))
        let gif = try await GIFExporter.export(url, to: folder.appending(path: "late.gif"), framesPerSecond: 10)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
        var values: [(Int, Double)] = []
        for i in 0..<CGImageSourceGetCount(source) {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, i, nil))
            let value = await SmartEditTests.rgba(frame).bytes[0]
            let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let delay = (props?[kCGImagePropertyGIFDictionary] as? [CFString: Any])?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
            values.append((Int(value), delay ?? -1))
        }
        XCTAssertTrue(values.count == 2 && values[0].0 > 235 && (100...155).contains(values[1].0),
                      "预期白屏直接切到灰屏。实际各帧与秒数为 \(values)")
    }

    func testOverlayClearsAfterBlankResume() async throws {
        try await checkOverlay(suspended: false)
    }

    func testOverlayClearsOnBlankEvenWhenStreamSuspendsAfterResume() async throws {
        try await checkOverlay(suspended: true)
    }

    private func checkOverlay(suspended: Bool) async throws {
        let url = folder.appending(path: "clear.mp4"), writer = try makeWriter(url)
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        writer.setOverlay(CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 160)))
        try send(0, at: now - 4, .complete, to: writer, stream: stream)
        writer.pause(true, at: stamp(now - 3))
        try send(0, at: now - 2, .blank, to: writer, stream: stream)
        writer.pause(false, at: stamp(now - 1))
        if suspended { try send(0, at: now - 0.5, .suspended, to: writer, stream: stream) }
        writer.setOverlay(nil) // 成片约 2 秒时擦除。此后仅有 idle 回调。
        try send(0, at: now + 1, .idle, to: writer, stream: stream)
        try await writer.finish(at: stamp(now + 2))
        let value = try await red(url, at: 3)
        XCTAssertLessThan(value, 10, "已擦除的白色标注仍然可见")
    }

    func testFinalResumeUsesNewestSampleTimeWithoutAnotherScreenCallback() async throws {
        let url = folder.appending(path: "ordered.mp4"), writer = try makeWriter(url)
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        try send(1, at: 100, .complete, to: writer, stream: stream)
        writer.pause(true, at: stamp(101))
        try send(0.5, at: 102, .complete, to: writer, stream: stream)
        writer.pause(false, at: stamp(103))
        try send(0, at: 102.99, .blank, to: writer, stream: stream)
        try send(1, at: 102.98, .complete, to: writer, stream: stream)
        try await writer.finish(at: stamp(106))
        let first = try await red(url, at: 1), tail = try await red(url, at: 3)
        XCTAssertLessThan(first, 10)
        XCTAssertLessThan(tail, 10)
    }

    private func silentAudio(at time: Double) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        pcm.frameLength = 4800
        for channel in 0..<2 { pcm.floatChannelData?[channel].update(repeating: 0, count: 4800) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateWithPacketDescriptions(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: format.formatDescription, sampleCount: 4800, presentationTimeStamp: stamp(time),
            packetDescriptions: nil, sampleBufferOut: &sample)
        let audio = try XCTUnwrap(sample)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(audio, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                       flags: 0, bufferList: pcm.audioBufferList), noErr)
        return audio
    }

    func testAudioCannotRepeatOldScreenWhileWaitingForResume() async throws {
        let url = folder.appending(path: "audio.mp4"), writer = try makeWriter(url, audio: true)
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        try send(1, at: 100, .complete, to: writer, stream: stream)
        writer.pause(true, at: stamp(159))
        try send(0, at: 160, .blank, to: writer, stream: stream)
        writer.pause(false, at: stamp(161))
        // 音频先到，此时距上次落盘已超过一分钟，但距恢复只有 1.25 秒。
        let audio = try silentAudio(at: 162.25)
        writer.queue.sync { writer.appendAudio(audio, type: .audio) }
        try send(0, at: 163, .idle, to: writer, stream: stream)
        try await writer.finish(at: stamp(165))
        let resumed = try await red(url, at: 59.5)
        XCTAssertLessThan(resumed, 10)
    }

    func testOverlayBeforeLateBlank() async throws {
        let url = folder.appending(path: "lateBlack.mp4"), writer = try makeWriter(url)
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        writer.setOverlay(CIImage(color: .white).cropped(to: CGRect(x: 10, y: 10, width: 10, height: 10)))
        try send(1, at: now - 4, .complete, to: writer, stream: stream)
        writer.pause(true, at: stamp(now - 3))
        try send(1, at: now - 2, .complete, to: writer, stream: stream)
        writer.pause(false, at: stamp(now - 0.02))
        writer.setOverlay(nil)
        try send(0, at: now - 0.03, .blank, to: writer, stream: stream)
        try send(0, at: now + 0.2, .idle, to: writer, stream: stream)
        try await writer.finish(at: stamp(now + 2))
        let pixel = try await red(url, at: 2)
        XCTAssertLessThan(pixel, 10, "迟到黑屏必须生效")
    }

    func testFirstAudioBeforeDelayedComplete() async throws {
        let url = folder.appending(path: "lateFirst.mp4"), writer = try makeWriter(url, audio: true)
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        writer.pause(true, at: stamp(159))
        writer.pause(false, at: stamp(161))
        let audio = try silentAudio(at: 161.01)
        writer.queue.sync { writer.stream(stream, didOutputSampleBuffer: audio, of: .audio) }
        try send(0.5, at: 160.99, .complete, to: writer, stream: stream)
        try send(0, at: 161.05, .idle, to: writer, stream: stream)
        try await writer.finish(at: stamp(164))
        let pixel = try await red(url, at: 2)
        XCTAssertTrue((100...160).contains(pixel))
        let audioTracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1)
    }

    func testLatePausedSamplesCannotReplaceLiveScreen() async throws {
        let url = folder.appending(path: "live.mp4"), writer = try makeWriter(url)
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        try send(1, at: 100, .complete, to: writer, stream: stream)
        writer.pause(true, at: stamp(101))
        writer.pause(false, at: stamp(103))
        try send(0.5, at: 103.01, .complete, to: writer, stream: stream)
        try send(1, at: 102.98, .complete, to: writer, stream: stream)
        try send(0, at: 102.99, .blank, to: writer, stream: stream)
        try send(0, at: 104, .idle, to: writer, stream: stream)
        try await writer.finish(at: stamp(106))
        let pixel = try await red(url, at: 2)
        XCTAssertTrue((100...160).contains(pixel), "恢复后的灰屏被旧帧覆盖")
    }

    func testDeferredEraseKeepsItsOriginalTimeOnStaticScreen() async throws {
        try await checkDeferredErase(after: 1)
    }

    func testEraseInFirstResumedFrameIsWrittenBeforeClosing() async throws {
        try await checkDeferredErase(after: 0.005)
    }

    private func checkDeferredErase(after delay: Double) async throws {
        let url = folder.appending(path: "timedErase.mp4"), writer = try makeWriter(url)
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        writer.setOverlay(CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 160)))
        try send(1, at: now - 4, .complete, to: writer, stream: stream)
        writer.pause(true, at: stamp(now - 3))
        let erase = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        writer.pause(false, at: stamp(erase - delay))
        writer.setOverlay(nil)
        try send(0, at: erase - delay - 0.005, .blank, to: writer, stream: stream)
        try await writer.finish(at: stamp(erase + 2))
        let middle = try await red(url, at: 1.5), after = try await red(url, at: 2.5)
        if delay > 0.5 { XCTAssertGreaterThan(middle, 240, "不能把恢复后发生的擦除回填到恢复点") }
        else { XCTAssertLessThan(middle, 10, "不到一帧就擦除时，应在下一帧写入，不能等到片尾") }
        XCTAssertLessThan(after, 10, "静止桌面收尾时也要写入擦除")
    }

    @discardableResult
    private func video(_ name: String, frames: [CGFloat]) async throws -> URL {
        let url = folder.appending(path: name)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 160
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for (i, gray) in frames.enumerated() {
            let timeout = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData, writer.status == .writing, Date() < timeout {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard input.isReadyForMoreMediaData, adaptor.append(image(gray), withPresentationTime: stamp(Double(i))) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: stamp(Double(frames.count)))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    // 验证工程关联及覆盖前的归属判定。不会触发实际替换或移入废纸篓。
    func testInPlaceReplacementDoesNotInheritDraft() async throws {
        let first = try await video("first.mp4", frames: [1, 1, 0])
        let second = try await video("second.mp4", frames: [0, 0, 1, 0, 1])
        var package = try await RecordingStore.forEditing(first, info: .init())
        package.project.captions = [.init(start: 0, end: 2, text: "合成测试的旧草稿")]
        try RecordingStore.save(package)
        try XCTSkipUnless(RecordingStore.owns(first, project: package.id), "此文件系统不支持工程归属标记")
        let handle = try FileHandle(forWritingTo: first)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(contentsOf: second))
        try handle.close()
        let duration = try await AVURLAsset(url: first).load(.duration).seconds
        let oldOwner = RecordingStore.owns(first, project: package.id)
        let captions = RecordingStore.captions(for: first)
        let reopened = try await RecordingStore.forEditing(first, info: .init())
        XCTAssertTrue(!oldOwner && captions.isEmpty && reopened.id != package.id && reopened.project.length == duration,
                      "磁盘视频 \(duration) 秒，工程 \(reopened.project.length) 秒，仍允许覆盖 \(oldOwner)，带出旧字幕 \(!captions.isEmpty)")
    }

    @MainActor func testFastIdleProtectsCamera() async throws {
        var package = RecordingPackage(id: UUID(), folder: folder, info: .init(camera: 3), project: .init(length: 8))
        package.project.clips[0].speed = 8
        try await video("source.mp4", frames: [1, 0, 0, 0, 0, 0, 0, 0])
        try await video("camera.mp4", frames: [1, 1, 1, 1, 1])
        let model = RecordingEditorModel(package: package, url: package.source)
        defer { model.close() }
        model.removeIdle(.idle)
        let deadline = Date().addingTimeInterval(6)
        while model.isBusy && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isBusy)
        XCTAssertLessThan(model.project.duration, package.project.duration)
        XCTAssertFalse(model.project.places(from: 3, to: 8).isEmpty, "最终片段 \(model.project.clips)")
        let timeline = try await RecordingCompositor.timeline(AVURLAsset(url: package.source), camera: package.cameraAsset, project: model.project)
        let tracks = try await timeline.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 2)
        XCTAssertTrue(tracks.last?.segments.contains { !$0.isEmpty } == true)
    }

    func testFastIdleKeepsShortTitlesAndCaptionsInsideTrimmedClip() async throws {
        let video = try await video("source.mp4", frames: [1, 0, 0, 0, 0, 0, 0, 0])
        var project = RecordingProject(length: 8)
        project.clips = [.init(start: 0.1, end: 6.1, speed: 8)]
        project.titles = [.init(start: 3, end: 3.2)]
        project.captions = [.init(start: 5.9, end: 6.1, text: "片尾")]
        let ranges = try await IdleFinder.find(in: video, info: .init(), length: 8, mode: .idle, project: project)
        XCTAssertGreaterThan(project.remove(ranges), 0)
        for (a, b) in [(3.0, 3.2), (5.9, 6.1)] {
            let shown = project.places(from: a, to: b).reduce(0) { $0 + $1.end - $1.start }
            XCTAssertEqual(shown, (b - a) / 8, accuracy: 0.000_001)
        }
        XCTAssertTrue(project.clips.allSatisfy { $0.start >= 0.1 && $0.end <= 6.1 && $0.duration >= 0.099_999 })
    }

    // 仅模型层。空闲边界跨过用户切点时，不能把同一片段内的内容重复加入，也不能合并用户的剪辑。
    func testPaddingShortPartsRespectsClipOrderAndIdentity() {
        var project = RecordingProject(length: 8)
        project.clips = [.init(start: 5, end: 6, speed: 8), .init(start: 1, end: 1.4, speed: 8)]
        let original = project.clips
        XCTAssertEqual(project.remove([1.2...1.4, 5.2...5.8]), 0)
        XCTAssertEqual(project.clips, original)
    }

    @MainActor func testVisibleCameraStartSurvivesIdleRemoval() async throws {
        try await checkIdle(camera: true)
    }

    @MainActor func testVisibleTitleSurvivesIdleRemoval() async throws {
        try await checkIdle(camera: false)
    }

    // 合成视频和真实空闲分析，仅检查剪辑结果，不输出最终视频。
    @MainActor private func checkIdle(camera: Bool) async throws {
        var package = RecordingPackage(id: UUID(), folder: folder, info: .init(camera: camera ? 3 : nil), project: .init(length: 8))
        try await video("source.mp4", frames: [1, 0, 0, 0, 0, 0, 0, 0])
        if camera { try await video("camera.mp4", frames: [1, 1, 1, 1, 1]) }
        else { package.project.addTitle(at: 3) }
        let model = RecordingEditorModel(package: package, url: package.source)
        defer { model.close() }
        model.removeIdle(.idle)
        let deadline = Date().addingTimeInterval(8)
        while model.isBusy && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.project.places(from: 3, to: camera ? 8 : 6).isEmpty, "仅保留了 \(model.project.clips)")
        let shown = model.project.places(from: 3, to: camera ? 8 : 6).reduce(0) { $0 + $1.end - $1.start }
        XCTAssertGreaterThanOrEqual(shown, camera ? 0.45 : 2.99)
    }

    func testHiddenCaptionDoesNotPreventIdleRemovalButVisibleEffectsDo() async throws {
        let url = try await video("source.mp4", frames: [1, 0, 0, 0, 0, 0, 0, 0])
        var project = RecordingProject(length: 8)
        project.captions = [.init(start: 3, end: 4, text: "文字")]
        project.zooms = [.init(start: 5, end: 6)]
        for visible in [true, false] {
            project.showsCaptions = visible
            let gaps = try await IdleFinder.find(in: url, info: .init(), length: 8, mode: .idle, project: project)
            XCTAssertEqual(gaps.contains { $0.contains(3.5) }, !visible)
            XCTAssertFalse(gaps.contains { $0.contains(5.5) })
        }
    }

    // 仅模型层。等价于在已裁剪的成片最后一刻按 T。
    func testTitleAtTrimmedEndIsVisible() throws {
        var project = RecordingProject(length: 8)
        project.trimClip(project.clips[0].id, end: 4)
        project.addTitle(at: project.locate(project.duration).source)
        let title = try XCTUnwrap(project.titles.first)
        XCTAssertFalse(project.places(from: title.start, to: title.end).isEmpty, "文字区间 \(title.start)...\(title.end) 落在已裁剪的范围之外")
    }

    func testTitleFitsShortReorderedTail() throws {
        var project = RecordingProject(length: 8)
        project.clips = [.init(start: 3, end: 8), .init(start: 2, end: 2.2)]
        let position = project.locate(project.duration)
        project.addTitle(at: position.source, in: position.index)
        let title = try XCTUnwrap(project.titles.first)
        XCTAssertEqual(title.start, 2)
        XCTAssertEqual(title.end, 2.2)
    }

    func testProjectSpeedAndDurationBounds() throws {
        var project = RecordingProject(length: 8)
        for speed in RecordingProject.speeds + [1.1] {
            project.clips[0].speed = speed
            XCTAssertEqual(try JSONDecoder().decode(RecordingProject.self, from: JSONEncoder().encode(project)), project)
        }
        for speed in [0.49, 8.01, 1e-14] {
            project.clips[0].speed = speed
            XCTAssertThrowsError(try JSONDecoder().decode(RecordingProject.self, from: JSONEncoder().encode(project)))
        }
        var tooLong = RecordingProject(length: Double(Int32.max))
        tooLong.clips[0].speed = 0.5
        XCTAssertThrowsError(try JSONDecoder().decode(RecordingProject.self, from: JSONEncoder().encode(tooLong)))
    }

    // 仅模型层。验证损坏工程是否会通过解码，不实际调用可能卡死的绘图循环。
    func testDamagedSpeedCannotGenerateTrillionsOfTicks() throws {
        var project = RecordingProject(length: 8)
        project.clips[0].speed = 1e-14
        let data = try JSONEncoder().encode(project)
        guard let restored = try? JSONDecoder().decode(RecordingProject.self, from: data) else { return }
        XCTAssertLessThan(restored.duration / 600, 1e12, "解码后时长 \(restored.duration) 秒，时间尺将绘制超过一万亿个刻度")
    }
}
