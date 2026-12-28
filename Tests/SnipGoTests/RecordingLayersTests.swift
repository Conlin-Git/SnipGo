import AppKit
import AVFoundation
import XCTest
@testable import SnipGo

/// 文字、去空闲、分轨音量和摄像头轨道。素材全部现场生成，不使用摄像头和麦克风。
final class RecordingLayersTests: XCTestCase {
    private var folder: URL!
    private var oldDirectory: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-layers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        oldDirectory = RecordingStore.directory
        RecordingStore.directory = folder.appending(path: "Projects")
    }

    override func tearDown() {
        RecordingStore.directory = oldDirectory
        try? FileManager.default.removeItem(at: folder)
    }

    static func buffer(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer!), width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer!),
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        draw(ctx)
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        return buffer!
    }

    /// 成片还是两条音轨（混音失败过）时，没有改动也能按 ⌘S 混成一条；混好以后再按就不重新导出
    @MainActor
    func testSaveShortcutMixesSeparateTracks() async throws {
        QuietWindows.install()
        let oldRecent = RecentRecordings.file
        RecentRecordings.file = folder.appendingPathComponent("recordings.json")
        defer { RecentRecordings.file = oldRecent }
        let url = try await makeVideo(1, sounds: [{ _ in 0.2 }, { _ in 0.1 }]) { ctx, _ in ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) }
        RecordingEditor.open(try await RecordingStore.forEditing(url, info: RecordingInfo()), url: url)
        let window = try XCTUnwrap(NSApp.windows.first { $0.representedURL == url })
        defer { window.close() }
        let save = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
        func tracks() async -> Int { (try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio))?.count ?? 0 }
        let before = await tracks()
        XCTAssertEqual(before, 2)
        var left = 100
        while await tracks() != 1, left > 0 { XCTAssertTrue(window.performKeyEquivalent(with: save)); try await Task.sleep(for: .milliseconds(100)); left -= 1 }
        let after = await tracks()
        XCTAssertEqual(after, 1)
        try await Task.sleep(for: .milliseconds(500))
        let mixed = ControlFileIdentity(url.path)
        XCTAssertTrue(window.performKeyEquivalent(with: save))
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(ControlFileIdentity(url.path), mixed)
    }

    /// 30 帧的视频，声音由各条音轨的波形函数给出
    private func makeVideo(_ seconds: Double, sounds: [@Sendable (Double) -> Float] = [], _ draw: (CGContext, Double) -> Void) async throws -> URL {
        let url = folder.appending(path: "\(UUID().uuidString).mp4"), writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)
        let inputs = sounds.map { _ in AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000]) }
        inputs.forEach(writer.add)
        if !inputs.isEmpty { (inputs + [video]).forEach { $0.expectsMediaDataInRealTime = true } }   // 否则各条轨道会互相等着交错，写不下去
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        for n in 0..<Int(seconds * 30) {
            let t = Double(n) / 30
            while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(adaptor.append(Self.buffer(640, 360) { draw($0, t) }, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 30)))
            for (input, wave) in zip(inputs, sounds) {
                let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
                pcm.frameLength = 1600
                for i in 0..<1600 { pcm.floatChannelData![0][i] = wave(Double(n * 1600 + i) / 48_000) }
                var sample: CMSampleBuffer?
                CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: try block(pcm), formatDescription: format.formatDescription, sampleCount: 1600,
                                                                     presentationTimeStamp: CMTime(value: CMTimeValue(n * 1600), timescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
                while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
                XCTAssertTrue(input.append(try XCTUnwrap(sample)))
            }
        }
        video.markAsFinished()
        inputs.forEach { $0.markAsFinished() }
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func block(_ pcm: AVAudioPCMBuffer) throws -> CMBlockBuffer {
        let size = Int(pcm.frameLength) * 4
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        CMBlockBufferReplaceDataBytes(with: pcm.floatChannelData![0], blockBuffer: block!, offsetIntoDestination: 0, dataLength: size)
        return try XCTUnwrap(block)
    }

    private func pixel(_ video: URL, _ time: Double, _ x: Int, _ y: Int) async throws -> [Int] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        let (width, bytes) = await SmartEditTests.rgba(image)
        return bytes[(y * width + x) * 4..<(y * width + x) * 4 + 3].map(Int.init)
    }

    private static func fill(_ ctx: CGContext, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ rect: CGRect? = nil) {
        ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
        ctx.fill(rect ?? CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
    }

    /// 某个频率在声音里的强度
    private func strength(_ video: URL, _ frequency: Double) async throws -> Double {
        let asset = AVURLAsset(url: video), track = try await asset.loadTracks(withMediaType: .audio)[0], reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
                                                                             AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: 48_000])
        reader.add(output)
        reader.startReading()
        var re = 0.0, im = 0.0, n = 0
        while let sample = output.copyNextSampleBuffer() {
            try sample.dataBuffer?.withUnsafeMutableBytes { raw in
                for v in raw.bindMemory(to: Float.self) { let a = 2 * .pi * frequency * Double(n) / 48_000; re += Double(v) * cos(a); im += Double(v) * sin(a); n += 1 }
            }
        }
        return 2 * hypot(re, im) / Double(max(n, 1))
    }

    func testProjectsFromTheLastVersionStillOpen() throws {
        let id = UUID().uuidString
        let old = #"{"length":8,"clips":[{"id":"\#(id)","start":1,"end":5,"speed":2}],"zooms":[],"captions":[],"showsCaptions":true,"captionSize":2,"cursor":{"size":1.5,"smooth":false,"hidden":false,"showsClicks":true},"muted":false}"#
        let project = try JSONDecoder().decode(RecordingProject.self, from: Data(old.utf8))
        XCTAssertEqual(project.duration, 2)
        XCTAssertEqual(project.captionSize, 2)
        XCTAssertEqual(project.cursor.size, 1.5)
        XCTAssertTrue(project.titles.isEmpty)
        XCTAssertEqual(project.volume(3), 1)
        XCTAssertEqual(try JSONDecoder().decode(RecordingProject.self, from: JSONEncoder().encode(project)), project)
        XCTAssertNil(try JSONDecoder().decode(RecordingInfo.self, from: Data(#"{"clicks":[],"density":2}"#.utf8)).camera)
    }

    func testRemovingRangesKeepsOrderAndSpeed() {
        var project = RecordingProject(length: 10)
        project.split(at: 5)
        project.moveClip(project.clips[1].id, to: 0)      // 5–10、0–5
        project.clips[0].speed = 2
        XCTAssertEqual(project.remove([2...3, 6...8]), 2, accuracy: 0.0001, "两倍速的那段只省一半")
        XCTAssertEqual(project.clips.map(\.start), [5, 8, 0, 3])
        XCTAssertEqual(project.clips.map(\.end), [6, 10, 2, 5])
        XCTAssertEqual(project.clips.map(\.speed), [2, 2, 1, 1])
        XCTAssertEqual(Set(project.clips.map(\.id)).count, 4)
        let before = project
        XCTAssertEqual(project.remove([0...10]), 0, "不会把整段都去光")
        XCTAssertEqual(project, before)
    }

    func testIdlePartsAreFound() async throws {
        // 画面 0–2、6–7 秒在动，声音 0–3、8–8.4 秒
        let video = try await makeVideo(10, sounds: [{ t in t < 3 || (8..<8.4).contains(t) ? Float(sin(t * 2 * .pi * 300) * 0.3) : Float(sin(t * 9_000) * 0.001) }]) { ctx, t in
            Self.fill(ctx, 1, 1, 1)
            let moving = t < 2 ? t : t < 6 ? 2 : t < 7 ? t - 4 : 3
            Self.fill(ctx, 0.2, 0.3, 0.8, CGRect(x: 40 + moving * 150, y: 120, width: 80, height: 80))
        }
        let idle = try await IdleFinder.find(in: video, info: RecordingInfo(), length: 10, mode: .idle)
        XCTAssertEqual(idle.count, 2, "\(idle)")
        XCTAssertEqual(idle[0].lowerBound, 3.25, accuracy: 0.12)
        XCTAssertEqual(idle[0].upperBound, 5.75, accuracy: 0.12)
        XCTAssertEqual(idle[1].lowerBound, 8.65, accuracy: 0.12)
        XCTAssertEqual(idle[1].upperBound, 10, accuracy: 0.001, "结尾整段去掉")
        let silence = try await IdleFinder.find(in: video, info: RecordingInfo(), length: 10, mode: .silence)
        XCTAssertEqual(silence[0].upperBound, 7.75, accuracy: 0.12, "只看声音时，画面在动也去掉")
        // 鼠标单独记录时，移动鼠标也算有动静
        var info = RecordingInfo()
        info.cursor = CursorTrack(samples: (0..<120).map { .init(time: 3 + Double($0) / 40, x: Double($0) / 120, y: 0.5, image: 0) })
        let withCursor = try await IdleFinder.find(in: video, info: info, length: 10, mode: .idle)
        XCTAssertEqual(withCursor.count, 1)
    }

    func testTitlesAppearInPlaceAndTime() async throws {
        let video = try await makeVideo(2) { ctx, _ in Self.fill(ctx, 1, 1, 1) }, package = try await RecordingStore.create(from: video, info: RecordingInfo(density: 1))
        var project = package.project
        project.titles = [.init(start: 0.5, end: 1.5, text: "██", x: 0.25, y: 0.75, size: 0.12, color: "#0A84FF", filled: true)]
        XCTAssertFalse(project.isUntouched)
        let result = try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4"))
        // 底色块盖住 (160, 90) 附近
        let shown = try await pixel(result, 1, 160 - 45, 90), before = try await pixel(result, 0.2, 160 - 45, 90), elsewhere = try await pixel(result, 1, 480, 270)
        XCTAssertGreaterThan(shown[2] - shown[0], 120, "\(shown)")
        XCTAssertGreaterThan(before[0], 240)
        XCTAssertGreaterThan(elsewhere[0], 240)
    }

    func testTracksKeepTheirOwnVolume() async throws {
        let video = try await makeVideo(2, sounds: [{ Float(sin($0 * 2 * .pi * 440) * 0.2) }, { Float(sin($0 * 2 * .pi * 1500) * 0.2) }]) { ctx, _ in Self.fill(ctx, 1, 1, 1) }
        var info = RecordingInfo(density: 1)
        info.sounds = [.system, .microphone]
        let package = try await RecordingStore.create(from: video, info: info)
        XCTAssertTrue(package.project.isUntouched)
        func export(_ volumes: [Double]) async throws -> URL {
            var project = package.project
            project.volumes = volumes
            return try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4"))
        }
        let plain = try await export([]), tracks = try await AVURLAsset(url: plain).loadTracks(withMediaType: .audio).count
        XCTAssertEqual(tracks, 1, "没改动也要混成一条，否则播放器只放第一条")
        let low = try await strength(plain, 440), high = try await strength(plain, 1500)
        XCTAssertEqual(low, 0.2, accuracy: 0.03)
        XCTAssertEqual(high, 0.2, accuracy: 0.03)
        let changed = try await export([0.25, 2]), quiet = try await strength(changed, 440), loud = try await strength(changed, 1500)
        XCTAssertEqual(quiet, 0.05, accuracy: 0.015)
        XCTAssertEqual(loud, 0.4, accuracy: 0.06, "可以放大到两倍")
        let off = try await export([0, 1]), silent = try await strength(off, 440)
        XCTAssertLessThan(silent, 0.005)
    }

    func testCameraTrackIsPlacedAndSynchronized() async throws {
        // 摄像头比录像晚 0.5 秒开始，途中暂停过 1 秒；录像时间 1.5 秒时从绿变蓝，左半边始终是红色
        let recorder = CameraRecorder(url: folder.appending(path: "camera.mp4")), base = 1000.0
        func time(_ s: Double) -> CMTime { CMTime(seconds: base + s, preferredTimescale: 60_000) }
        func frame(_ t: Double) -> CVPixelBuffer {
            Self.buffer(640, 480) { ctx in
                if t < 1.5 { Self.fill(ctx, 0, 0.8, 0) } else { Self.fill(ctx, 0, 0, 1) }
                Self.fill(ctx, 1, 0, 0, CGRect(x: 0, y: 0, width: 200, height: 480))
            }
        }
        // 按接近真实的速度送画面：来不及编码时录制器会丢帧，一次塞进去测的就不是对齐了
        for n in 15..<30 { recorder.append(frame(Double(n) / 30), at: time(Double(n) / 30)); try await Task.sleep(for: .milliseconds(25)) }
        recorder.pause(true, at: time(1))
        recorder.append(frame(0), at: time(1.4))          // 暂停时的画面不要
        recorder.pause(false, at: time(2))
        for n in 30..<90 { recorder.append(frame(Double(n) / 30), at: time(Double(n) / 30 + 1)); try await Task.sleep(for: .milliseconds(25)) }
        let finished = await recorder.finish(), first = try XCTUnwrap(finished)
        XCTAssertEqual(first.seconds - base, 0.5, accuracy: 0.001)
        let length = try await AVURLAsset(url: recorder.url).load(.duration).seconds
        XCTAssertEqual(length, 2.5, accuracy: 0.1, "不含暂停")

        let screen = try await makeVideo(3) { ctx, _ in Self.fill(ctx, 1, 1, 1) }
        var info = RecordingInfo(density: 1)
        info.camera = first.seconds - base
        let package = try await RecordingStore.create(from: screen, camera: recorder.url, info: info) { $0.camera = .init(x: 0.5, y: 0.5, size: 0.5) }
        XCTAssertNil(package.rendered, "合成过才能直接看")
        var project = package.project
        func export() async throws -> URL { try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4")) }
        // 外框 180×180，中心 (320, 180)
        let normal = try await export()
        let early = try await pixel(normal, 0.2, 320, 180), green = try await pixel(normal, 1.2, 320, 180), blue = try await pixel(normal, 1.8, 320, 180)
        XCTAssertGreaterThan(early.min()!, 235, "摄像头还没开始时不画：\(early)")
        XCTAssertTrue(green[1] > 150 && green[2] < 90, "\(green)")
        XCTAssertTrue(blue[2] > 200 && blue[1] < 90, "和录像时间对齐：\(blue)")
        let right = try await pixel(normal, 1.2, 392, 180), corner = try await pixel(normal, 1.2, 234, 94), outside = try await pixel(normal, 1.2, 100, 180)
        XCTAssertTrue(right[0] > 200 && right[1] < 80, "默认左右翻转，左边的红色在右边：\(right)")
        XCTAssertGreaterThan(corner.min()!, 235, "圆形外面露出录像")
        XCTAssertGreaterThan(outside.min()!, 245, "录像本身的颜色不变：\(outside)")
        project.camera.shape = .square
        project.camera.mirrored = false
        project.clips = [.init(start: 1, end: 3, speed: 2)]
        let square = try await export(), left = try await pixel(square, 0.1, 248, 180), filled = try await pixel(square, 0.1, 238, 100), later = try await pixel(square, 0.5, 320, 180)
        XCTAssertTrue(left[0] > 200 && left[1] < 80, "\(left)")
        XCTAssertTrue(filled[0] > 200 && filled[1] < 80, "方形盖到角上：\(filled)")
        XCTAssertTrue(later[2] > 200, "剪切和变速后仍然对齐：\(later)")
        project.camera.hidden = true
        let hidden = try await export(), gone = try await pixel(hidden, 0.5, 320, 180)
        XCTAssertGreaterThan(gone.min()!, 245)
    }

    /// 切口落在任意小数位置时，合成轨道里不能有缝：缝里取不到画面，会闪黑或导出失败
    func testCutsLeaveNoGapsBetweenClips() async throws {
        let video = try await makeVideo(6) { ctx, t in Self.fill(ctx, 0.9, CGFloat(t / 12), 0.2) }, asset = AVURLAsset(url: video), length = try await asset.load(.duration).seconds
        let camera = AVURLAsset(url: try await makeVideo(6.5) { ctx, _ in Self.fill(ctx, 0, 0, 1) })   // 比录像早开始、晚结束
        var seed: UInt64 = 7
        func random(_ range: ClosedRange<Double>) -> Double {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return range.lowerBound + (range.upperBound - range.lowerBound) * Double(seed % 1_000_003) / 1_000_003
        }
        for run in 0..<60 {
            var project = RecordingProject(length: length), x = 0.0, cuts: [ClosedRange<Double>] = []
            while x < 5.5 { let end = x + random(0.05...0.15); cuts.append(x...end); x = end + random(0.12...0.3) }
            project.remove(cuts)
            if run % 3 == 1 { for i in project.clips.indices where i % 2 == 0 { project.clips[i].speed = [0.75, 1.25, 1.5, 3][i / 2 % 4] } }
            if run % 3 == 2 { project.moveClip(project.clips.last!.id, to: 0) }   // 录像的结尾放到中间
            let timeline = try await RecordingCompositor.timeline(asset, camera: (camera, -0.0123), project: project)
            for (n, track) in timeline.tracks(withMediaType: .video).enumerated() {
                XCTAssertTrue(track.segments.allSatisfy { !$0.isEmpty }, "第 \(run) 次，轨道 \(n)")
                XCTAssertEqual(track.segments.count, project.clips.count, "没有多出来的碎片")
                XCTAssertEqual(track.timeRange.duration.seconds, project.duration, accuracy: 0.001)
                for (segment, (clip, start)) in zip(track.segments, zip(project.clips, project.starts)) {
                    XCTAssertEqual(segment.timeMapping.target.start.seconds, start, accuracy: 0.0001, "切口位置不变")
                    XCTAssertEqual(segment.timeMapping.source.start.seconds, clip.start + (n == 1 ? 0.0123 : 0), accuracy: 0.0001)
                    XCTAssertEqual(segment.timeMapping.source.end.seconds, n == 1 ? clip.end + 0.0123 : min(clip.end, length), accuracy: 0.0001)
                }
            }
        }
    }

    func testManyCutsExportWithCamera() async throws {
        let video = try await makeVideo(6) { ctx, _ in Self.fill(ctx, 1, 1, 1) }
        var info = RecordingInfo(density: 1)
        info.camera = 0
        let package = try await RecordingStore.create(from: video, camera: video, info: info)
        var project = package.project
        // 以前第二段前面会留出 1/60000 秒的缝，正好落在取样时刻
        project.clips = Self.gapped
        let result = try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4"))
        let seconds = try await AVURLAsset(url: result).load(.duration).seconds
        XCTAssertEqual(seconds, project.duration, accuracy: 0.05)
        project.camera.hidden = true
        project.titles = [.init(start: 0, end: 0.4)]
        var plain = package
        plain.info.camera = nil
        let titled = try await RecordingExporter.export(plain, project: project, nextTo: folder.appending(path: "a.mp4"))
        let asset = AVURLAsset(url: titled), reader = try AVAssetReader(asset: asset), track = try await asset.loadTracks(withMediaType: .video)[0]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            XCTAssertGreaterThan(CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)[4], 200, "第 \(count) 帧是黑的")
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            count += 1
        }
        XCTAssertGreaterThan(count, 40)
    }

    private static let gapped = [(0.12300758011402287, 0.32211546276533876), (0.37673988663345404, 0.527906033051512), (0.6567504223151909, 0.8274267539274092),
                                 (0.9725455374335302, 1.248080274608234), (1.3938953279291837, 1.5629359764461832), (1.666070724821519, 1.8258932914147359),
                                 (1.938833350265373, 2.1968481989519435), (2.272409009493126, 2.4773281943460264)].map { RecordingProject.Clip(start: $0.0, end: $0.1) }

    /// 每 3 秒动 1 秒的录像：平均帧率远低于录制帧率
    private func makeBursts(rate: Int, _ width: Int = 640, _ height: Int = 360) async throws -> URL {
        let url = folder.appending(path: "\(UUID().uuidString).mp4"), writer = try RecordingWriter(url: url, width: width, height: height, fps: rate, color: .rec709, pointer: nil, systemAudio: false, microphone: false) { XCTFail("\($0)") }
        let frames = (0..<2).map { i in Self.buffer(width, height) { Self.fill($0, i == 0 ? 0.9 : 0.4, 0.5, 0.5) } }
        for second in [0, 3] { for n in 0..<rate {
            writer.queue.sync { writer.appendScreen(frames[n % 2], at: CMTime(value: CMTimeValue((100 + second) * rate + n), timescale: CMTimeScale(rate))) }
            try await Task.sleep(for: .milliseconds(8))
        } }
        try await writer.finish(at: CMTime(value: 106, timescale: 1))
        return url
    }

    private func frameCount(_ url: URL, before end: Double) async throws -> Int {
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .video)[0], outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var count = 0
        while let sample = output.copyNextSampleBuffer() { if sample.numSamples > 0, sample.presentationTimeStamp.seconds < end { count += 1 } }
        return count
    }

    func testSavedVideoKeepsTheRecordedFrameRate() async throws {
        for rate in [60, 120] {
            let video = try await makeBursts(rate: rate)
            var info = RecordingInfo(density: 1), project = RecordingProject(length: try await AVURLAsset(url: video).load(.duration).seconds)
            project.titles = [.init(start: 0, end: 2)]
            let timeline = try await RecordingCompositor.timeline(AVURLAsset(url: video), project: project)
            func preview() async throws -> CMTime? { try await RecordingCompositor.effects(for: timeline, project: project, info: info)?.frameDuration }
            func saved() async throws -> Double {
                let package = try await RecordingStore.create(from: video, info: info)
                return Double(try await frameCount(try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4")), before: 1))
            }
            let unknown = try await preview(), old = Double(try XCTUnwrap(unknown).timescale), before = try await saved()
            XCTAssertLessThanOrEqual(old, Double(rate) / 2, "平均帧率被静止画面拉低")
            XCTAssertEqual(before, old, accuracy: 2, "旧工程没有记帧率，和以前一样")
            info.rate = rate
            let known = try await preview(), after = try await saved()
            XCTAssertEqual(after, Double(rate), accuracy: 4, "\(rate) 帧录的，存完仍是 \(rate) 帧")
            XCTAssertEqual(known, unknown, "预览和 GIF 不变")
        }
        XCTAssertNil(try JSONDecoder().decode(RecordingInfo.self, from: Data(#"{"clicks":[],"density":2}"#.utf8)).rate)
        XCTAssertEqual(try JSONDecoder().decode(RecordingInfo.self, from: JSONEncoder().encode(RecordingInfo(rate: 60))).rate, 60)
    }

    /// 实测系统的 H.264 预设每秒最多 983040 个宏块，超过就把帧率减半
    func testHEVCIsUsedOnlyWhereH264DropsFrames() {
        func hevc(_ width: CGFloat, _ height: CGFloat, _ rate: Int?, average: Float = 20, _ edit: (inout RecordingProject) -> Void = { $0.titles = [.init(start: 0, end: 1)] }) -> Bool {
            var project = RecordingProject(length: 2)
            edit(&project)
            return RecordingCompositor.output(size: CGSize(width: width, height: height), average: average, project: project, info: RecordingInfo(rate: rate)).hevc
        }
        for (width, height, rate) in [(1920, 1080, 120), (2560, 1440, 60), (2560, 1632, 60), (2720, 1536, 60), (3024, 1964, 30), (3456, 2234, 30), (3840, 2160, 30), (3840, 2176, 30)] {
            XCTAssertFalse(hevc(CGFloat(width), CGFloat(height), rate), "\(width)x\(height) \(rate) 帧仍用 H.264")
        }
        for (width, height, rate) in [(2064, 1024, 120), (2560, 1440, 120), (2560, 1648, 60), (3024, 1964, 60), (3456, 2234, 60), (3840, 2160, 60), (3840, 2160, 120)] {
            XCTAssertTrue(hevc(CGFloat(width), CGFloat(height), rate), "\(width)x\(height) \(rate) 帧用 H.264 会减半")
            XCTAssertFalse(hevc(CGFloat(width), CGFloat(height), nil), "旧工程没有记帧率，按原来的办法")
        }
        XCTAssertTrue(hevc(3456, 2234, 30) { $0.backdrop = Backdrop(padding: 48) }, "加背景后画布变大，30 帧也会减半")
        // 只剪切：平均帧率低时系统原样搬运，不用换编码
        XCTAssertFalse(hevc(3024, 1964, 60, average: 20) { $0.clips[0].end = 1 })
        XCTAssertTrue(hevc(3024, 1964, 60, average: 60) { $0.clips[0].end = 1 })
    }

    private func codec(_ url: URL) async throws -> (name: String, colors: [String]) {
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0], format = try await track.load(.formatDescriptions)[0], info = CMFormatDescriptionGetExtensions(format) as? [String: Any], type = CMFormatDescriptionGetMediaSubType(format)
        return (String([24, 16, 8, 0].map { Character(UnicodeScalar(UInt8(type >> $0 & 255))) }), ["CVImageBufferColorPrimaries", "CVImageBufferTransferFunction", "CVImageBufferYCbCrMatrix"].map { info?[$0] as? String ?? "" })
    }

    func testRetinaRecordingKeepsItsFrameRate() async throws {
        let video = try await makeBursts(rate: 60, 3024, 1964)
        var project = RecordingProject(length: try await AVURLAsset(url: video).load(.duration).seconds)
        project.titles = [.init(start: 0, end: 2)]
        let package = try await RecordingStore.create(from: video, info: RecordingInfo(density: 2, rate: 60))
        func export() async throws -> (url: URL, frames: Int, codec: String, colors: [String], seconds: Double) {
            let url = try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4")), kind = try await codec(url)
            return (url, try await frameCount(url, before: 1), kind.name, kind.colors, try await AVURLAsset(url: url).load(.duration).seconds)
        }
        let saved = try await export()
        XCTAssertEqual(saved.codec, "hvc1")
        XCTAssertEqual(Double(saved.frames), 60, accuracy: 3)
        // 存出来的还能再剪、能转 GIF
        let again = try await RecordingStore.create(from: saved.url, info: RecordingInfo(rate: 60))
        var second = again.project
        second.clips[0].end = 1
        second.titles = [.init(start: 0, end: 1)]
        let resaved = try await RecordingExporter.export(again, project: second, nextTo: folder.appending(path: "b.mp4")), length = try await AVURLAsset(url: resaved).load(.duration).seconds
        XCTAssertEqual(length, 1, accuracy: 0.05)
        let gif = folder.appending(path: "a.gif")
        try await GIFExporter.export(saved.url, to: gif, framesPerSecond: 10)
        XCTAssertGreaterThan(CGImageSourceGetCount(try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))), 5)
        // 不能用 HEVC 时退回 H.264，不能存不了
        let preset = RecordingExporter.hevcPreset
        defer { RecordingExporter.hevcPreset = preset }
        RecordingExporter.hevcPreset = "没有这个预设"
        let old = try await export()
        XCTAssertEqual(old.codec, "avc1")
        XCTAssertEqual(Double(old.frames), 30, accuracy: 2)
        XCTAssertEqual(old.colors, saved.colors, "两种编码的颜色标记一致")
        XCTAssertEqual(old.seconds, saved.seconds, accuracy: 0.05)
    }

    func testLargeRecordingKeepsItsSize() async throws {
        let video = folder.appending(path: "5k.mp4"), writer = try RecordingWriter(url: video, width: 5120, height: 2880, fps: 60, color: .rec709, pointer: nil, systemAudio: false, microphone: false) { XCTFail("\($0)") }
        let frame = Self.buffer(5120, 2880) { Self.fill($0, 0.2, 0.6, 0.3); Self.fill($0, 1, 0, 0, CGRect(x: 0, y: 0, width: 200, height: 200)) }
        for n in 0..<10 { writer.queue.sync { writer.appendScreen(frame, at: CMTime(value: CMTimeValue(1000 + n), timescale: 10)) }; try await Task.sleep(for: .milliseconds(20)) }
        try await writer.finish(at: CMTime(value: 1010, timescale: 10))
        func export(_ rate: Int?, _ edit: (inout RecordingProject) -> Void) async throws -> (size: CGSize, codec: String, seconds: Double) {
            let package = try await RecordingStore.create(from: video, info: RecordingInfo(density: 2, rate: rate))
            var project = package.project
            edit(&project)
            let url = try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "a.mp4")), asset = AVURLAsset(url: url)
            return (try await asset.loadTracks(withMediaType: .video)[0].load(.naturalSize), try await codec(url).name, try await asset.load(.duration).seconds)
        }
        let edits: [(inout RecordingProject) -> Void] = [{ $0.clips[0].end = 0.5 }, { $0.clips[0].end = 0.5; $0.titles = [.init(start: 0, end: 1)] }]
        for edit in edits {
            let saved = try await export(60, edit), old = try await export(nil, edit)
            XCTAssertEqual(saved.size, CGSize(width: 5120, height: 2880))
            XCTAssertEqual(saved.codec, "hvc1")
            XCTAssertEqual(saved.seconds, 0.5, accuracy: 0.05)
            XCTAssertEqual(old.size, CGSize(width: 3840, height: 2160), "旧工程照旧")
            XCTAssertEqual(old.codec, "avc1")
        }
        let framed = try await export(60) { $0.backdrop = Backdrop(padding: 48) }
        XCTAssertEqual(framed.size.width, 5120, "加背景后长边不超过原来的大小")
        let preset = RecordingExporter.hevcPreset
        defer { RecordingExporter.hevcPreset = preset }
        RecordingExporter.hevcPreset = "没有这个预设"
        let fallback = try await export(60, edits[1])
        XCTAssertEqual(fallback.size, CGSize(width: 3840, height: 2160), "不能用 HEVC 时和以前一样")
        // 边界：正好 3840 不变
        func output(_ width: CGFloat, _ height: CGFloat) -> RecordingCompositor.Output { RecordingCompositor.output(size: CGSize(width: width, height: height), average: 20, project: RecordingProject(length: 1), info: RecordingInfo(rate: 30)) }
        XCTAssertEqual(output(3840, 2160), .init(rate: 30))
        XCTAssertEqual(output(3842, 1000), .init(hevc: true, rate: 30, limit: 3842))
        XCTAssertEqual(output(1000, 3842), .init(hevc: true, rate: 30, limit: 3842))
    }

    @MainActor
    func testRenderingCanBeSkipped() async throws {
        QuietWindows.install()
        var skips = 0
        let panel = RenderPanel { skips += 1 }
        func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
        let button = try XCTUnwrap(buttons(try XCTUnwrap(panel.window.contentView)).first)
        XCTAssertEqual(button.title, "跳过")
        button.performClick(nil)
        XCTAssertEqual(skips, 1)
        panel.close()
        XCTAssertFalse(panel.window.isVisible)

        // 与录完后的步骤相同：建工程、合成到一半取消，原始录像作为成片
        let raw = try await makeVideo(6) { ctx, t in Self.fill(ctx, CGFloat(t / 6), 0.5, 0.5) }
        var info = RecordingInfo(density: 1, rate: 30)
        info.cursor = CursorTrack(samples: [.init(time: 0, x: 0.5, y: 0.5, image: 0), .init(time: 6, x: 0.6, y: 0.5, image: 0)], images: [])
        let package = try await RecordingStore.create(from: raw, info: info), bytes = try Data(contentsOf: raw)
        let bake = Task { try await RecordingExporter.export(package, nextTo: raw) }
        try await Task.sleep(for: .milliseconds(60))
        bake.cancel()
        do { _ = try await bake.value; XCTFail("应当取消") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".snipgo-") }, [], "没有留下半个文件")
        XCTAssertEqual(try Data(contentsOf: raw), bytes, "原始录像原样保留")
        let target = folder.appending(path: "录屏.mp4")
        try FileManager.default.moveItem(at: raw, to: target)
        RecordingStore.link(target, to: package.id)
        let opened = try XCTUnwrap(RecordingStore.package(for: target))
        XCTAssertNil(opened.rendered, "打开剪辑窗口后仍可存储，那时再合成")
        let model = RecordingEditorModel(package: opened, url: target)
        XCTAssertTrue(model.isDirty)
        model.close()
        let saved = try await RecordingExporter.export(opened, nextTo: target), length = try await AVURLAsset(url: saved).load(.duration).seconds
        XCTAssertEqual(length, 6, accuracy: 0.05)
    }

    func testCameraBoxStaysInsideThePicture() {
        for shape in RecordingProject.Camera.Shape.allCases {
            for (x, y, size) in [(0.0, 0.0, 0.3), (1, 1, 0.3), (0.5, 0.5, 1)] {
                let content = CGRect(x: 40, y: 30, width: 1280, height: 720), box = RecordingRenderer.cameraBox(.init(x: x, y: y, size: size, shape: shape), content: content)
                XCTAssertTrue(content.insetBy(dx: -1, dy: -1).contains(box), "\(shape) \(box)")
            }
        }
    }
}
