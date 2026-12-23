import AppKit
import AVFoundation
import ScreenCaptureKit
import XCTest
@testable import SnipGo

/// 剪辑窗口的刷新和写盘、摄像头录制、录制时画标注。素材全部现场生成，不使用摄像头和麦克风，不播放声音。
@MainActor
final class RecordingFixTests: XCTestCase {
    private var folder: URL!
    private var oldProjects: URL!, oldRecent: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-fix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        (oldProjects, oldRecent) = (RecordingStore.directory, RecentRecordings.file)
        RecordingStore.directory = folder.appending(path: "Projects")
        RecentRecordings.file = folder.appending(path: "recordings.json")
    }

    override func tearDown() async throws {
        (RecordingStore.directory, RecentRecordings.file) = (oldProjects, oldRecent)
        try? FileManager.default.removeItem(at: folder)
    }

    /// 30 帧、颜色慢慢变化的视频，带一条声音
    private func makeVideo(_ seconds: Double) async throws -> URL {
        let url = folder.appending(path: "\(UUID().uuidString).mp4"), writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        for input in [video, audio] { input.expectsMediaDataInRealTime = true; writer.add(input) }
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        for n in 0..<Int(seconds * 30) {
            let time = CMTime(value: CMTimeValue(n), timescale: 30)
            while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            let shade = CGFloat(n) / CGFloat(seconds * 30)
            XCTAssertTrue(adaptor.append(RecordingLayersTests.buffer(640, 360) { $0.setFillColor(CGColor(srgbRed: shade, green: 0.5, blue: 0.5, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 640, height: 360)) }, withPresentationTime: time))
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
            pcm.frameLength = 1600
            for i in 0..<1600 { pcm.floatChannelData![0][i] = 0.3 * sin(Float(n * 1600 + i) * 0.05) }
            var block: CMBlockBuffer?, sample: CMSampleBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 6400, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 6400, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            CMBlockBufferReplaceDataBytes(with: pcm.floatChannelData![0], blockBuffer: block!, offsetIntoDestination: 0, dataLength: 6400)
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format.formatDescription, sampleCount: 1600,
                                                                 presentationTimeStamp: CMTime(value: CMTimeValue(n * 1600), timescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
            while !audio.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(audio.append(try XCTUnwrap(sample)))
        }
        for input in [video, audio] { input.markAsFinished() }
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func makeModel(_ seconds: Double = 3, _ edit: (inout RecordingProject) -> Void = { _ in }) async throws -> RecordingEditorModel {
        let package = try await RecordingStore.create(from: try await makeVideo(seconds), info: RecordingInfo(density: 1), edit: edit)
        return RecordingEditorModel(package: package, url: folder.appending(path: "成片.mp4"))
    }

    private func wait(_ seconds: Double = 8, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func saved(_ model: RecordingEditorModel) -> RecordingProject? { RecordingStore.load(model.package.id)?.project }

    // MARK: 写盘

    /// 拖滑杆时攒着写，但最后一次改动在任何情况下都不能丢
    func testLastEditIsAlwaysWritten() async throws {
        let model = try await makeModel()
        func slide(_ value: Double) { for i in 0...40 { model.edit("size") { $0.cursor.size = value + Double(i) / 100 } } }
        slide(1)
        XCTAssertNotEqual(saved(model), model.project, "连续改动不逐次写盘")
        await wait(2) { saved(model) == model.project }
        XCTAssertEqual(saved(model), model.project, "停下来后自己写")
        slide(2)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(saved(model), model.project, "退出应用前写完")
        slide(1.5)
        model.undo()
        model.close()
        XCTAssertEqual(saved(model), model.project, "关窗口时写完")
        XCTAssertEqual(model.project.cursor.size, 1, accuracy: 0.001, "一秒内的连续改动合成一步撤销")
    }

    /// 开始存储前也要落盘；中途取消不留下隐藏的临时文件
    func testCancelledSaveLeavesNoDraft() async throws {
        let model = try await makeModel(1)
        defer { model.close() }
        model.edit { $0.muted = true }
        model.edit { $0.muted = false }
        for delay in [0, 1, 2, 4, 8, 16, 30, 60] {
            model.edit("size") { $0.cursor.size = 1 + Double(delay) / 100 + 0.01 }
            model.save()
            XCTAssertEqual(saved(model), model.project, "存储前先写方案")
            try await Task.sleep(for: .milliseconds(delay))
            model.cancelJob()
            await wait { !model.isBusy }
            let hidden = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".snipgo-") }
            XCTAssertEqual(hidden, [], "\(delay) 毫秒后取消")
            try? FileManager.default.removeItem(at: folder.appending(path: "成片.mp4"))   // 来得及存完的删掉，免得下一次把它移到废纸篓
        }
    }

    // MARK: 预览

    func testVolumeDoesNotRebuildThePicture() async throws {
        let model = try await makeModel { $0.backdrop = Backdrop() }
        defer { model.close() }
        await wait { model.player.currentItem?.videoComposition != nil && !model.isSeeking }
        let item = try XCTUnwrap(model.player.currentItem), before = try XCTUnwrap(item.videoComposition)
        XCTAssertNil(item.audioMix)
        XCTAssertTrue(item.videoComposition === before, "取两次是同一个对象，下面才能据此判断")
        model.edit("volume-0") { $0.setVolume(0.4, track: 0) }
        await wait { item.audioMix != nil }
        XCTAssertNotNil(item.audioMix)
        XCTAssertTrue(model.player.currentItem === item && item.videoComposition === before, "只改音量不重做画面")
        XCTAssertFalse(model.isSeeking)
        // 音量和画面接连改动时两样都要生效
        model.edit("volume-0") { $0.setVolume(1, track: 0) }
        model.edit("padding") { $0.backdrop?.padding = 90 }
        let size = RecordingCompositor.layout(for: CGSize(width: 640, height: 360), backdrop: model.project.backdrop, density: 1).render
        await wait { item.videoComposition?.renderSize == size && item.audioMix == nil }
        XCTAssertEqual(item.videoComposition?.renderSize, size)
        XCTAssertNil(item.audioMix)
    }

    /// 连续拖动时预览一直跟着变，停下后正好是最后的样子；导出用的方案也总是最新的
    func testPreviewFollowsTheSlider() async throws {
        let model = try await makeModel { $0.backdrop = Backdrop() }
        defer { model.close() }
        await wait { model.player.currentItem?.videoComposition != nil }
        var seen = Set<String>()
        for i in 1...90 {
            model.edit("padding") { $0.backdrop?.padding = CGFloat(i) }
            XCTAssertEqual(model.package.project, model.project)
            try await Task.sleep(for: .milliseconds(8))
            if let size = model.player.currentItem?.videoComposition?.renderSize { seen.insert("\(size)") }
        }
        XCTAssertGreaterThan(seen.count, 3, "拖动途中也在更新")
        let last = RecordingCompositor.layout(for: CGSize(width: 640, height: 360), backdrop: model.project.backdrop, density: 1).render
        await wait { model.player.currentItem?.videoComposition?.renderSize == last && !model.isSeeking }
        XCTAssertEqual(model.player.currentItem?.videoComposition?.renderSize, last)
        XCTAssertFalse(model.isSeeking)
    }

    /// 复用上一次的背景和路径，画出来要和重新做的一样；换了背景就不能再用旧的
    func testCachedPartsLookTheSame() throws {
        var info = RecordingInfo(density: 1)
        info.cursor = CursorTrack(samples: (0..<60).map { .init(time: Double($0) / 30, x: Double($0) / 60, y: 0.5, image: 0) }, images: [
            .init(png: try XCTUnwrap(NSBitmapImageRep(cgImage: SmartEditTests.page(CGSize(width: 48, height: 48), background: .red) {}).representation(using: .png, properties: [:])), width: 24, height: 24, hotX: 4, hotY: 4)])
        let size = CGSize(width: 640, height: 360), cache = RenderingCache(), context = CIContext()
        let source = CIImage(color: CIColor(red: 0.2, green: 0.4, blue: 0.6)).cropped(to: CGRect(origin: .zero, size: size))
        func pixels(_ project: RecordingProject, _ cache: RenderingCache?) -> (CGSize, [UInt8]) {
            let renderer = RecordingRenderer(project: project, info: info, size: size, cache: cache), w = Int(renderer.render.width), h = Int(renderer.render.height)
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            context.render(renderer.draw(source, at: 1), toBitmap: &bytes, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            return (renderer.render, bytes)
        }
        var project = RecordingProject(length: 2)
        let steps: [(inout RecordingProject) -> Void] = [{ $0.backdrop = Backdrop() }, { $0.cursor.size = 2 }, { $0.backdrop?.padding = 20 }, { $0.backdrop?.preset = 3 }, { $0.cursor.smooth = false }, { $0.backdrop = nil }, { $0.backdrop = Backdrop(preset: 5) }]
        for (i, step) in steps.enumerated() {
            step(&project)
            let fresh = pixels(project, nil), reused = pixels(project, cache)
            XCTAssertEqual(fresh.0, reused.0)
            XCTAssertTrue(fresh.1 == reused.1, "第 \(i) 步")
        }
    }

    /// 定位途中剪短片段会挪动播放头，之后不能再也不更新
    func testSeekingAlwaysEnds() async throws {
        let model = try await makeModel()
        defer { model.close() }
        await wait { model.player.currentItem != nil && !model.isSeeking }
        model.seek(to: 2.9)
        XCTAssertTrue(model.isSeeking)
        model.edit { $0.trimClip($0.clips[0].id, end: 1) }
        XCTAssertEqual(model.playhead, 1, accuracy: 0.01)
        await wait { !model.isSeeking && model.player.currentItem?.duration.seconds ?? 9 < 1.1 }
        XCTAssertFalse(model.isSeeking)
        // 连续拖动播放头：停在最后的位置
        for i in 0...30 { model.seek(to: Double(i) / 40); try await Task.sleep(for: .milliseconds(6)) }
        await wait { !model.isSeeking }
        XCTAssertFalse(model.isSeeking)
        XCTAssertEqual(model.playhead, 0.75, accuracy: 0.001)
        XCTAssertEqual(model.player.currentTime().seconds, 0.75, accuracy: 0.01)
    }

    func testPreviewFailureMessageGoesAway() async throws {
        let model = try await makeModel()
        defer { model.close() }
        await wait { model.player.currentItem != nil }
        model.edit { $0.clips = [.init(start: 100, end: 101)] }   // 录像里没有这一段
        await wait { model.status != nil }
        XCTAssertTrue(model.status?.hasPrefix("预览失败") == true, "\(model.status ?? "")")
        model.undo()
        await wait { model.status == nil }
        XCTAssertNil(model.status, "恢复后不再显示上一次的失败")
        await wait { model.player.currentItem?.duration.seconds ?? 0 > 2.9 }
        XCTAssertEqual(model.player.currentItem?.duration.seconds ?? 0, 3, accuracy: 0.05)
    }

    /// 播放头移动时不重画整条时间线，位置仍然跟着走；放大后也对得上
    func testPlayheadMovesWithoutRedrawingTheTimeline() async throws {
        QuietWindows.install()
        let model = try await makeModel()
        defer { model.close() }
        let view = TimelineView(model: model), window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: TimelineView.height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        window.contentView?.addSubview(view)
        window.orderFrontRegardless()
        defer { window.close() }
        await wait { !model.thumbnails.isEmpty && model.player.currentItem != nil && !model.isSeeking }
        try await Task.sleep(for: .milliseconds(200))
        // 数一数画了几次
        let method = try XCTUnwrap(class_getInstanceMethod(TimelineView.self, #selector(NSView.draw(_:)))), old = method_getImplementation(method)
        typealias Draw = @convention(c) (NSView, Selector, NSRect) -> Void
        var draws = 0
        let count: @convention(block) (NSView, NSRect) -> Void = { view, rect in draws += 1; unsafeBitCast(old, to: Draw.self)(view, #selector(NSView.draw(_:)), rect) }
        method_setImplementation(method, imp_implementationWithBlock(count))
        defer { method_setImplementation(method, old) }
        func marker() -> CGFloat { view.subviews[0].frame.midX }
        for i in 1...20 { model.seek(to: Double(i) / 10); view.displayIfNeeded(); try await Task.sleep(for: .milliseconds(15)) }
        await wait(2) { abs(marker() - view.x(at: 2)) < 0.6 }
        XCTAssertEqual(marker(), view.x(at: 2), accuracy: 0.6)
        XCTAssertLessThan(draws, 5, "只挪动播放头")
        // 白色竖线画在播放头的位置
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        if let folder = ProcessInfo.processInfo.environment["SNIPGO_SNAPSHOTS"] { try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/timeline.png")) }
        let k = Double(image.pixelsWide) / view.bounds.width, color = try XCTUnwrap(image.colorAt(x: Int(marker() * k), y: Int(120 * k))?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(color.redComponent, 0.9)
        // 改动内容照常重画
        draws = 0
        model.edit { _ = $0.addTitle(at: 1) }
        await wait(2) { view.displayIfNeeded(); return draws > 0 }
        XCTAssertGreaterThan(draws, 0)
    }

    // MARK: 摄像头

    private func solid(_ red: CGFloat, _ green: CGFloat, _ width: Int = 320, _ height: Int = 160) -> CVPixelBuffer {
        RecordingLayersTests.buffer(width, height) { $0.setFillColor(CGColor(srgbRed: red, green: green, blue: 0.1, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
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

    /// 暂停时采到、继续之后才送来的画面不写进去
    func testCameraIgnoresFramesFromThePause() async throws {
        let recorder = CameraRecorder(url: folder.appending(path: "camera.mp4"))
        func time(_ s: Double) -> CMTime { CMTime(seconds: 500 + s, preferredTimescale: 60_000) }
        for n in 0..<15 { recorder.append(solid(0.1, 0.8), at: time(Double(n) / 30)); try await Task.sleep(for: .milliseconds(20)) }
        recorder.pause(true, at: time(0.5))
        recorder.pause(false, at: time(2))
        recorder.append(solid(1, 0.1), at: time(1.99))
        for n in 0..<15 { recorder.append(solid(0.1, 0.8), at: time(2 + Double(n) / 30)); try await Task.sleep(for: .milliseconds(20)) }
        let finished = await recorder.finish(), first = try XCTUnwrap(finished)
        XCTAssertEqual(first.seconds, 500, accuracy: 0.001)
        let found = try await frames(recorder.url)
        XCTAssertGreaterThan(found.count, 20)
        XCTAssertTrue(found.allSatisfy { $0.red < 90 }, "\(found)")
        XCTAssertEqual(found.last?.time ?? 0, 0.5 + 14.0 / 30, accuracy: 0.05, "暂停的一秒半不算")
    }

    private final class FakeFeed: CameraFeed {
        let layer = CALayer()
        var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
        func start() {}
        func stop() {}
    }

    /// 倒计时里只预览，不写文件
    func testCameraIsWrittenOnlyOnceRecordingStarts() async throws {
        QuietWindows.install()
        let feed = FakeFeed(), old = CameraOverlay.makeFeed, file = folder.appending(path: "face.mp4")
        CameraOverlay.makeFeed = { _ in feed }
        defer { CameraOverlay.makeFeed = old }
        let overlay = try XCTUnwrap(CameraOverlay(region: CGRect(x: 0, y: 0, width: 600, height: 400), separateFile: file))
        func send(_ from: Double) async throws { for n in 0..<10 { feed.onFrame?(solid(0.1, 0.8), CMTime(seconds: from + Double(n) / 30, preferredTimescale: 60_000)); try await Task.sleep(for: .milliseconds(20)) } }
        try await send(100)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        overlay.startRecording()
        try await send(103)
        overlay.close()
        XCTAssertNil(feed.onFrame)
        let recorder = try XCTUnwrap(overlay.recorder), finished = await recorder.finish(), first = try XCTUnwrap(finished)
        XCTAssertEqual(first.seconds, 103, accuracy: 0.001)
    }

    // MARK: 画标注

    /// 第一笔还没画完就擦掉，视频里也不能留下
    func testClearingTheFirstStrokeReachesTheVideo() throws {
        QuietWindows.install()
        var layers: [CIImage?] = []
        let doodle = RecordingDoodle(region: CGRect(x: -3000, y: -3000, width: 400, height: 300), scale: 2) { layers.append($0) }
        defer { doodle.close() }
        doodle.start()
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        doodle.surface.mouseDown(with: try event(.leftMouseDown, 50, 50))
        Thread.sleep(forTimeInterval: 0.05)
        doodle.surface.mouseDragged(with: try event(.leftMouseDragged, 200, 150))
        XCTAssertNotNil(try XCTUnwrap(layers.last), "画的过程中已经送进视频")
        let wide = try XCTUnwrap(try XCTUnwrap(layers.last)).extent
        (doodle.surface as? DoodleView)?.clear()
        XCTAssertNil(try XCTUnwrap(layers.last), "擦掉后马上撤下")
        let count = layers.count
        (doodle.surface as? DoodleView)?.clear()
        XCTAssertEqual(layers.count, count, "本来就没有内容时不用通知")
        // 换成实际输出的倍率
        doodle.scale = 1
        doodle.surface.mouseDown(with: try event(.leftMouseDown, 50, 50))
        Thread.sleep(forTimeInterval: 0.05)
        doodle.surface.mouseDragged(with: try event(.leftMouseDragged, 200, 150))
        XCTAssertEqual(try XCTUnwrap(try XCTUnwrap(layers.last)).extent.width, wide.width / 2, accuracy: 3)
    }

    // MARK: 屏幕画面

    /// 暂停时已经记下一个画面，继续之后又送来暂停末尾采到的：后来的更新，之后画面静止也要停在它上面
    func testNewestScreenFromThePauseWins() async throws {
        let url = folder.appending(path: "late.mp4"), stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let recorder = try RecordingWriter(url: url, width: 320, height: 160, fps: 60, color: .rec709, pointer: nil, systemAudio: false, microphone: false) { XCTFail($0.localizedDescription) }
        func send(_ red: CGFloat, at seconds: Double) throws {
            let buffer = solid(red, 0.5), sample = try CMSampleBuffer(imageBuffer: buffer, formatDescription: CMVideoFormatDescription(imageBuffer: buffer),
                                                                      sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 60_000), decodeTimeStamp: .invalid))
            let list = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)) as NSArray
            try XCTUnwrap(list.firstObject as? NSMutableDictionary)[SCStreamFrameInfo.status.rawValue] = SCFrameStatus.complete.rawValue
            recorder.queue.sync { recorder.stream(stream, didOutputSampleBuffer: sample, of: .screen) }
        }
        try send(0.2, at: 100)
        recorder.pause(true, at: CMTime(value: 102, timescale: 1))
        try send(0.6, at: 103)
        recorder.pause(false, at: CMTime(value: 104, timescale: 1))
        try send(1, at: 103.99)
        try await recorder.finish(at: CMTime(value: 107, timescale: 1))
        let found = try await frames(url), length = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertEqual(length, 5, accuracy: 0.01)
        XCTAssertGreaterThan(found.last?.red ?? 0, 240, "\(found)")
        XCTAssertTrue(found.filter { $0.time < 1.99 }.allSatisfy { $0.red < 70 }, "\(found)")
    }
}
