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

    func testCameraBoxStaysInsideThePicture() {
        for shape in RecordingProject.Camera.Shape.allCases {
            for (x, y, size) in [(0.0, 0.0, 0.3), (1, 1, 0.3), (0.5, 0.5, 1)] {
                let content = CGRect(x: 40, y: 30, width: 1280, height: 720), box = RecordingRenderer.cameraBox(.init(x: x, y: y, size: size, shape: shape), content: content)
                XCTAssertTrue(content.insetBy(dx: -1, dy: -1).contains(box), "\(shape) \(box)")
            }
        }
    }
}
