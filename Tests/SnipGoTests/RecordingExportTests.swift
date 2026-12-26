import AppKit
import AVFoundation
import ImageIO
import XCTest
@testable import SnipGo

final class RecordingExportTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func decode(_ url: URL) throws -> [(image: CGImage, delay: Double)] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try (0..<CGImageSourceGetCount(source)).map { i in
            let info = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let gif = try XCTUnwrap(info?[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            return (try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, i, nil)), try XCTUnwrap(gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double))
        }
    }

    func testGIFRoundTripIsLossless() throws {
        let w = 331, h = 217   // 奇数尺寸，像素足够多，字典会重置好几次
        var seed: UInt64 = 3
        func next() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 40) }
        let colors: [[UInt8]] = (0..<200).map { (n: Int) -> [UInt8] in
            let r = n % 6 * 51, g = n / 6 % 6 * 51, b = n / 36 * 42
            return [UInt8(r), UInt8(g), UInt8(b)]
        }
        var frame = [UInt8](repeating: 255, count: w * h * 4)
        for p in 0..<(w * h) { let c = colors[next() % 200]; for i in 0..<3 { frame[p * 4 + i] = c[i] } }
        var second = frame
        for y in 40..<60 { for x in 100..<150 { for i in 0..<3 { second[(y * w + x) * 4 + i] = colors[5][i] } } }
        let url = folder.appending(path: "a.gif")
        let encoder = try GIFEncoder(url: url, width: w, height: h)
        try encoder.add(frame, from: 0, to: 0.0667)
        try encoder.add(second, from: 0.0667, to: 2)
        try encoder.finish()
        let frames = try decode(url)
        XCTAssertEqual(frames.map { Int(($0.delay * 100).rounded()) }, [7, 193], "累计时长不漂移")
        for (decoded, expected) in zip(frames, [frame, second]) {
            XCTAssertEqual([decoded.image.width, decoded.image.height], [w, h])
            var data = [UInt8](repeating: 0, count: w * h * 4)
            CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: decoded.image.colorSpace!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
                .draw(decoded.image, in: CGRect(x: 0, y: 0, width: w, height: h))
            var wrong = 0
            for i in 0..<data.count where i % 4 != 3 && abs(Int(data[i]) - Int(expected[i])) > 1 { wrong += 1 }
            XCTAssertEqual(wrong, 0)
        }
    }

    /// 2 秒视频：左侧色块每半秒移动一次，其余时间静止，但每 1/30 秒都有一帧
    private func makeVideo(audio: Bool = false) async throws -> URL {
        let url = folder.appending(path: audio ? "sound.mp4" : "source.mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 360])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for n in 0..<60 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            let pixels = buffer!
            CVPixelBufferLockBaseAddress(pixels, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
            ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1)); ctx.fill(CGRect(x: 40 + n / 15 * 120, y: 120, width: 100, height: 100))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 30)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    func testVideoToGIFMergesStillFrames() async throws {
        let video = try await makeVideo()
        let gif = folder.appending(path: "b.gif")
        try await GIFExporter.export(video, to: gif, maxWidth: 320)
        let frames = try decode(gif)
        XCTAssertEqual([frames[0].image.width, frames[0].image.height], [320, 180])
        XCTAssertLessThan(frames.count, 12, "静止画面合并成一帧")
        XCTAssertGreaterThanOrEqual(frames.count, 4)
        XCTAssertEqual(frames.reduce(0) { $0 + $1.delay }, 2, accuracy: 0.05)
        try await GIFExporter.export(video, to: gif, maxWidth: 320, framesPerSecond: 30)
        XCTAssertEqual(try decode(gif).reduce(0) { $0 + $1.delay }, 2, accuracy: 0.05, "换帧率不改变时长")
        try await GIFExporter.export(video, to: gif, range: CMTimeRange(start: CMTime(value: 1, timescale: 2), duration: CMTime(value: 1, timescale: 1)))
        XCTAssertEqual(try decode(gif).reduce(0) { $0 + $1.delay }, 1, accuracy: 0.06)
    }

    /// 按给定的时刻放方块；第 n 格的左边缘在 20 + 40n
    private func makeSteps(_ steps: [(time: Double, cell: Int)], length: Double) async throws -> URL {
        let url = folder.appending(path: "\(UUID().uuidString).mp4"), writer = try RecordingWriter(url: url, width: 640, height: 360, fps: 60, color: .rec709, pointer: nil, systemAudio: false, microphone: false) { XCTFail("\($0)") }
        for (time, cell) in steps {
            let frame = RecordingLayersTests.buffer(640, 360) { ctx in
                ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
                ctx.setFillColor(CGColor(srgbRed: 0.8, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 20 + cell * 40, y: 100, width: 40, height: 100))
            }
            writer.queue.sync { writer.appendScreen(frame, at: CMTime(seconds: 100 + time, preferredTimescale: 60_000)) }
            try await Task.sleep(for: .milliseconds(12))
        }
        try await writer.finish(at: CMTime(seconds: 100 + length, preferredTimescale: 60_000))
        return url
    }

    private func cells(_ gif: URL) throws -> [(cell: Int, delay: Double)] {
        try decode(gif).map { frame in
            let pixels = SmartPixels(frame.image), left = (0..<640).first { pixels.green(at: $0, 210) < 110 } ?? -1
            return (Int((Double(left - 20) / 40).rounded()), frame.delay)
        }
    }

    func testGIFStopsOnTheLastPicture() async throws {
        let gif = folder.appending(path: "s.gif")
        // 一次操作带来两帧变化：先到第 5 格，1/60 秒后到第 12 格，然后静止
        try await GIFExporter.export(try await makeSteps([(0, 0), (1, 5), (1 + 1.0 / 60, 12), (3, 2)], length: 4), to: gif, framesPerSecond: 15)
        let found = try cells(gif)
        XCTAssertEqual(found.map(\.cell), [0, 5, 12, 2])
        for (delay, expected) in zip(found.map(\.delay), [1, 0.07, 1.93, 1]) { XCTAssertEqual(delay, expected, accuracy: 0.03, "\(found)") }
        // 停到结尾也一样
        try await GIFExporter.export(try await makeSteps([(0, 0), (1, 5), (1 + 1.0 / 60, 12)], length: 1.5), to: gif, framesPerSecond: 15)
        XCTAssertEqual(try cells(gif).map(\.cell), [0, 5, 12])
        // 又变回原样时不多写一帧
        try await GIFExporter.export(try await makeSteps([(0, 0), (1, 5), (1 + 1.0 / 60, 5), (3, 2)], length: 4), to: gif, framesPerSecond: 15)
        XCTAssertEqual(try cells(gif).map(\.cell), [0, 5, 2])
    }

    func testGIFOfSteadyMotionIsUnchanged() async throws {
        let gif = folder.appending(path: "m.gif")
        for source in [60, 30, 24] {
            let video = try await makeSteps((0..<source).map { (Double($0) / Double(source), $0 % 15) }, length: 1)
            for rate in [10, 15, 20] {
                try await GIFExporter.export(video, to: gif, framesPerSecond: rate)
                let found = try cells(gif), step = Double(source) / Double(rate)
                // 每隔若干帧取一帧，与以前相同
                var expected: [Int] = [], last = -1.0
                for n in 0..<source where last < 0 || (Double(n) - last) >= step * 0.95 { expected.append(n % 15); last = Double(n) }
                XCTAssertEqual(found.count, expected.count, accuracy: 1, "\(source) 帧转 \(rate) 帧")
                XCTAssertEqual(Array(found.map(\.cell).prefix(expected.count - 1)), Array(expected.dropLast()))
                XCTAssertEqual(found.reduce(0) { $0 + $1.delay }, 1, accuracy: 1 / Double(rate))
            }
        }
    }

    /// 所有窗口都能建起来并关掉；设置了 SNIPGO_SNAPSHOTS 时存一份界面图
    @MainActor
    func testWindowsOpenAndClose() async throws {
        QuietWindows.install()
        let video = try await makeVideo()
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        let package = try await makePackage(RecordingInfo(clicks: [RecordedClick(time: 1, point: CGPoint(x: 0.5, y: 0.5))], density: 1))
        RecordingEditor.open(package, url: video)
        PreferencesWindowController.shared.show()
        let thumbnail = RecentThumbnailPanel(image: NSImage(size: NSSize(width: 60, height: 40)), screen: try XCTUnwrap(NSScreen.main),
                                             export: { nil }, actions: [:], open: {})
        thumbnail.present()
        let keys = KeystrokeOverlay(region: CGRect(x: 0, y: 0, width: 600, height: 400))
        try await Task.sleep(for: .milliseconds(900))
        let opened = NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) && $0.isVisible }
        XCTAssertGreaterThanOrEqual(opened.count, 4)
        if let folder = ProcessInfo.processInfo.environment["SNIPGO_SNAPSHOTS"] {
            for (i, window) in opened.enumerated() {
                guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/window-\(i).png"))
            }
        }
        keys.close()
        opened.forEach { $0.close() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path), "关掉剪辑窗口不影响文件")
    }

    func testCancelledGIFLeavesNothingBehind() async throws {
        let video = try await makeVideo()
        let gif = folder.appending(path: "c.gif")
        let task = Task { try await GIFExporter.export(video, to: gif) }
        task.cancel()
        do { _ = try await task.value; XCTFail("应当取消") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: gif.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path), "原视频保留")
    }

    /// 把录像放进临时工程目录
    private func makePackage(_ info: RecordingInfo = RecordingInfo()) async throws -> RecordingPackage {
        let old = RecordingStore.directory
        RecordingStore.directory = folder.appending(path: "Projects")
        addTeardownBlock { RecordingStore.directory = old }
        return try await RecordingStore.create(from: try await makeVideo(), info: info)
    }

    private func frame(_ video: URL, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    func testTrimKeepsOnlySelectedRange() async throws {
        let package = try await makePackage()
        var project = package.project
        project.trimClip(project.clips[0].id, start: 1.1, end: 1.7)
        project.muted = true
        let result = try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4"))
        let seconds = try await AVURLAsset(url: result).load(.duration).seconds
        XCTAssertEqual(seconds, 0.6, accuracy: 0.05)
        let row = SmartPixels(try await frame(result, at: 0))
        XCTAssertGreaterThan(row.red(at: 330, 180), 180)   // 1.1 秒时色块在第三个位置
        XCTAssertLessThan(row.green(at: 330, 180), 90)
        XCTAssertGreaterThan(row.green(at: 90, 180), 220, "剪掉的开头画面不应出现")
    }

    func testReorderedClipsPlayInNewOrder() async throws {
        let package = try await makePackage()
        var project = package.project
        XCTAssertTrue(project.split(at: 1))
        project.moveClip(project.clips[1].id, to: 0)
        project.clips[0].speed = 2
        let result = try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4"))
        let seconds = try await AVURLAsset(url: result).load(.duration).seconds
        XCTAssertEqual(seconds, 1.5, accuracy: 0.06, "后半段两倍速，前半段原速")
        let first = SmartPixels(try await frame(result, at: 0.02)), later = SmartPixels(try await frame(result, at: 0.55))
        XCTAssertGreaterThan(first.green(at: 90, 180), 220, "开头放的是后半段")
        XCTAssertGreaterThan(first.red(at: 330, 180), 180)
        XCTAssertGreaterThan(later.red(at: 90, 180), 180, "然后才是原来的开头")
        XCTAssertLessThan(later.green(at: 90, 180), 90)
    }

    func testAutoZoomFollowsClicksAndStaysInside() {
        let clicks = [RecordedClick(time: 3, point: CGPoint(x: 0.95, y: 0.05)), RecordedClick(time: 2, point: CGPoint(x: 0.2, y: 0.5)),
                      RecordedClick(time: 12, point: CGPoint(x: 0.5, y: 0.5))]
        let zooms = AutoZoom.zooms(for: clicks, length: 20)
        XCTAssertEqual(zooms.count, 2, "相邻点击连成一段")
        let zoom = ZoomTrack(zooms: zooms, clicks: clicks.sorted { $0.time < $1.time })
        XCTAssertEqual(zoom.state(at: 0).scale, 1)
        XCTAssertEqual(zoom.state(at: 8).scale, 1, "停顿后回到全景")
        XCTAssertEqual(zoom.state(at: 2.1).scale, AutoZoom.scale, accuracy: 0.001)
        XCTAssertEqual(zoom.state(at: 2.1).center.x, 0.5 / AutoZoom.scale, accuracy: 0.001, "靠边的点击不能露出画面外")
        XCTAssertGreaterThan(zoom.state(at: 3.2).center.x, 0.7)
        var last = zoom.state(at: 0)
        for i in 1...1500 {
            let now = zoom.state(at: Double(i) / 100)
            XCTAssertLessThan(abs(now.scale - last.scale), 0.03, "缩放连续，不能跳变")
            XCTAssertLessThan(hypot(now.center.x - last.center.x, now.center.y - last.center.y) * (last.scale - 1), 0.03)
            let half = 0.5 / now.scale - 0.0001
            XCTAssertTrue(now.center.x >= half && now.center.x <= 1 - half && now.center.y >= half && now.center.y <= 1 - half)
            last = now
        }
        XCTAssertTrue(AutoZoom.zooms(for: [], length: 5).isEmpty)
    }

    func testOutputSizeSuitsEncoder() {
        for size in [CGSize(width: 641, height: 361), CGSize(width: 3840, height: 2160), CGSize(width: 5120, height: 2880), CGSize(width: 300, height: 2000)] {
            for backdrop in [nil, Backdrop(padding: 48), Backdrop(padding: 33, ratio: .tall)] {
                let (render, content) = RecordingCompositor.layout(for: size, backdrop: backdrop, density: 2)
                XCTAssertEqual(render.width.truncatingRemainder(dividingBy: 2), 0)
                XCTAssertEqual(render.height.truncatingRemainder(dividingBy: 2), 0)
                XCTAssertLessThanOrEqual(max(render.width, render.height), 3840)
                XCTAssertTrue(CGRect(origin: .zero, size: render).insetBy(dx: -1.5, dy: -1.5).contains(content), "\(render) \(content)")
                XCTAssertEqual(content.width / content.height, size.width / size.height, accuracy: 0.02)
            }
        }
    }

    func testEffectsAreBakedIntoExport() async throws {
        // 0.8 秒时点在红块中心：第二个位置 x=160...260，y=120...220
        let package = try await makePackage(RecordingInfo(clicks: [RecordedClick(time: 0.8, point: CGPoint(x: 210.0 / 640, y: 190.0 / 360))], density: 1))
        var project = package.project
        project.muted = true
        project.zooms = AutoZoom.zooms(for: package.info.clicks, length: project.length)
        project.backdrop = Backdrop(preset: 8, padding: 40, radius: 12, shadow: false)
        project.clips[0].speed = 2
        project.captions = [.init(start: 1.2, end: 1.8, text: "这里是字幕")]
        let result = try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4"))
        let seconds = try await AVURLAsset(url: result).load(.duration).seconds
        XCTAssertEqual(seconds, 1, accuracy: 0.06, "两倍速")
        let image = try await frame(result, at: 0.45)   // 原录像 0.9 秒，已推近
        XCTAssertEqual([image.width, image.height], [720, 440])
        let pixels = SmartPixels(image)
        func redWidth(_ y: Int) -> Int { (0..<image.width).filter { pixels.red(at: $0, y) > 180 && pixels.green(at: $0, y) < 110 }.count }
        XCTAssertGreaterThan(pixels.green(at: 5, 5), 240, "背景露在四周")
        XCTAssertEqual(Double(redWidth(220)), 180, accuracy: 14, "100 像素的红块放大 1.8 倍")
        func dark(_ p: SmartPixels) -> Int { (0..<720).filter { x in p.red(at: x, 406) < 130 && p.green(at: x, 406) < 130 }.count }
        XCTAssertEqual(dark(pixels), 0, "还没到字幕的时间")
        let titled = SmartPixels(try await frame(result, at: 0.75))
        XCTAssertGreaterThan(dark(titled), 40, "底部有字幕底框")
    }

    /// 录像里没有指针，合成时按大小画在正确位置，也可以完全隐藏
    func testCursorIsDrawnAfterRecording() async throws {
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: solid(.init(red: 0, green: 0, blue: 1, alpha: 1), 40)).representation(using: .png, properties: [:]))
        let track = CursorTrack(samples: [.init(time: 0, x: 0.75, y: 0.25, image: 0), .init(time: 2, x: 0.75, y: 0.25, image: 0)],
                                images: [.init(png: png, width: 10, height: 10, hotX: 0, hotY: 0)])
        let package = try await makePackage(RecordingInfo(density: 1, cursor: track))
        XCTAssertNil(package.rendered, "还没合成过鼠标")
        func blueWidth(_ project: RecordingProject) async throws -> Int {
            let image = try await frame(try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4")), at: 1)
            let pixels = SmartPixels(image)
            // 热点在左上角：指针从 (480, 270) 向右下展开
            return (0..<640).filter { pixels.blue(at: $0, 273) > 180 && pixels.red(at: $0, 273) < 90 }.count
        }
        var project = package.project
        let normal = try await blueWidth(project)
        XCTAssertEqual(Double(normal), 10, accuracy: 3)
        project.cursor.size = 3
        let big = try await blueWidth(project)
        XCTAssertEqual(Double(big), 30, accuracy: 4)
        project.cursor.hidden = true
        let none = try await blueWidth(project)
        XCTAssertEqual(none, 0)
    }

    private func solid(_ color: CGColor, _ side: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return ctx.makeImage()!
    }

    func testProjectSurvivesSavingAndRenaming() async throws {
        var package = try await makePackage(RecordingInfo(clicks: [RecordedClick(time: 1, point: .zero)], density: 2))
        let video = folder.appending(path: "成片.mp4")
        try FileManager.default.copyItem(at: package.source, to: video)
        RecordingStore.link(video, to: package.id)
        package.project.split(at: 0.5)
        try RecordingStore.save(package)
        let renamed = folder.appending(path: "改了名.mp4")
        try FileManager.default.moveItem(at: video, to: renamed)
        let loaded = try XCTUnwrap(RecordingStore.package(for: renamed))
        XCTAssertEqual(loaded.project, package.project)
        XCTAssertEqual(loaded.info, package.info)
        XCTAssertNotEqual(loaded.rendered, loaded.project, "方案改过但还没存进视频，重新打开后仍能存储")
        // 清理只留最近的，正在编辑的不动
        let other = try await RecordingStore.create(from: renamed, info: RecordingInfo())
        RecordingStore.cleanUp(keeping: 0, except: [package.id])
        XCTAssertNotNil(RecordingStore.load(package.id))
        XCTAssertNil(RecordingStore.load(other.id))
    }

    private struct SmartPixels {
        let width: Int, data: [UInt8]
        init(_ image: CGImage) {
            width = image.width
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            data = bytes
        }
        func red(at x: Int, _ y: Int) -> UInt8 { data[(y * width + x) * 4] }
        func green(at x: Int, _ y: Int) -> UInt8 { data[(y * width + x) * 4 + 1] }
        func blue(at x: Int, _ y: Int) -> UInt8 { data[(y * width + x) * 4 + 2] }
    }

    @MainActor
    func testKeystrokesNeverShowTyping() throws {
        func key(_ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> String? {
            KeystrokeOverlay.text(for: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                                                      context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code))))
        }
        XCTAssertNil(try key(0, "a"))
        XCTAssertNil(try key(0, "A", .shift))
        XCTAssertNil(try key(0, "å", .option))
        XCTAssertNil(try key(49, " "))
        XCTAssertEqual(try key(1, "s", .command), "⌘S")
        XCTAssertEqual(try key(1, "s", [.command, .shift]), "⇧⌘S")
        XCTAssertEqual(try key(36, "\r"), "↩")
    }
}
