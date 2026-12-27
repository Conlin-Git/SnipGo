import AVFoundation
import ImageIO
import ScreenCaptureKit
import XCTest
@testable import SnipGo

/// 只用临时文件和合成画面，不访问实际屏幕或摄像头。
final class RecordDeepAuditTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-record-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func video(_ name: String, transform: CGAffineTransform = .identity, frames: [CGFloat] = [1, 0]) async throws -> URL {
        let url = folder.appending(path: name)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for (i, gray) in frames.enumerated() {
            let buffer = RecordingLayersTests.buffer(320, 180) { ctx in
                ctx.setFillColor(CGColor(gray: gray, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
                ctx.setFillColor(CGColor(gray: 0, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
            }
            while !input.isReadyForMoreMediaData, writer.status == .writing { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: 1)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frames.count), timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    func testGIFMatchesRotatedAndMirroredVideoAtDisplayWidth() async throws {
        let transforms = [
            CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0),
            CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 320),
            CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 320, ty: 180),
            CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 320, ty: 0),
        ]
        func corners(_ image: CGImage) async -> [Bool] {
            let pixels = await SmartEditTests.rgba(image).bytes
            let w = image.width, h = image.height
            return [(w/4, h/4), (3*w/4, h/4), (w/4, 3*h/4), (3*w/4, 3*h/4)].map { x, y in pixels[(y * w + x) * 4] > 128 }
        }
        for (i, transform) in transforms.enumerated() {
            let input = try await video("input-\(i).mp4", transform: transform)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: input))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceAfter = .zero
            let reference = try await generator.image(at: .zero).image
            let base = folder.appending(path: "\(i)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            var package = RecordingPackage(id: UUID(), folder: base, info: .init(), project: .init(length: 2))
            try FileManager.default.copyItem(at: input, to: package.source)
            package.project.muted = true
            let draft = try await RecordingExporter.export(package, nextTo: input, full: false)
            for (j, movie) in [input, draft].enumerated() {
                let gif = try await GIFExporter.export(movie, to: base.appending(path: "\(j).gif"), maxWidth: 144, framesPerSecond: 15)
                let source = try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                XCTAssertEqual([image.width, image.height], [144, transform.a == 0 ? 256 : 81])
                let found = await corners(image), expected = await corners(reference)
                XCTAssertEqual(found, expected, "\(transform)")
            }
        }
    }

    @MainActor
    func testIdleRemovalKeepsVisibleCameraMotionAtItsOffset() async throws {
        let package = RecordingPackage(id: UUID(), folder: folder, info: .init(camera: 2), project: .init(length: 8))
        _ = try await video("source.mp4", frames: [1, 0, 0, 0, 0, 0, 0, 0])
        _ = try await video("camera.mp4", frames: [1, 1, 1, 0, 0, 0])
        let model = RecordingEditorModel(package: package, url: package.source)
        defer { model.close() }
        for hidden in [false, true] {
            model.edit { $0.camera.hidden = hidden }
            model.removeIdle(.idle)
            let deadline = Date().addingTimeInterval(5)
            while model.isBusy && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.isBusy)
            XCTAssertFalse(model.project.places(from: 1, to: 1.1).isEmpty)
            XCTAssertTrue(model.project.places(from: 3, to: 3.1).isEmpty)
            XCTAssertEqual(model.project.places(from: 5, to: 5.1).isEmpty, hidden)
            model.undo()
            XCTAssertEqual(model.project.clips, package.project.clips)
        }
    }

    func testResumingAfterSystemBlankDoesNotRepeatOldScreen() async throws {
        let url = folder.appending(path: "blank.mp4")
        let recorder = try RecordingWriter(url: url, width: 320, height: 180, fps: 30, color: .rec709, pointer: nil,
                                           systemAudio: false, microphone: false) { XCTFail($0.localizedDescription) }
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        func send(_ status: SCFrameStatus, _ time: Int64) throws {
            let buffer = RecordingLayersTests.buffer(320, 180) { ctx in
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            }
            let sample = try CMSampleBuffer(imageBuffer: buffer, formatDescription: CMVideoFormatDescription(imageBuffer: buffer),
                                            sampleTiming: .init(duration: .invalid, presentationTimeStamp: CMTime(value: time, timescale: 1), decodeTimeStamp: .invalid))
            let array = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)) as NSArray
            try XCTUnwrap(array.firstObject as? NSMutableDictionary)[SCStreamFrameInfo.status.rawValue] = status.rawValue
            recorder.queue.sync { recorder.stream(stream, didOutputSampleBuffer: sample, of: .screen) }
        }
        try send(.complete, 100)
        recorder.pause(true, at: CMTime(value: 102, timescale: 1))
        try send(.blank, 103)
        recorder.pause(false, at: CMTime(value: 104, timescale: 1))
        try send(.idle, 105)
        try await recorder.finish(at: CMTime(value: 108, timescale: 1))
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for (second, gray) in [(1, 255), (3, 0), (5, 0)] {
            let image = try await generator.image(at: CMTime(value: Int64(second), timescale: 1)).image
            let bytes = await SmartEditTests.rgba(image).bytes
            XCTAssertEqual(Int(bytes[0]), gray, accuracy: 8, "第 \(second) 秒")
        }
    }

    func testSRTDoesNotLoseCaptionSplitByAcceleratedCut() {
        var project = RecordingProject(length: 2)
        project.captions = [.init(start: 0.68, end: 1.32, text: "保持显示")]
        project.clips[0].speed = 8
        let expected = CaptionMaker.srt(project)
        XCTAssertFalse(expected.isEmpty)
        XCTAssertTrue(project.split(at: 0.125))
        XCTAssertEqual(CaptionMaker.srt(project), expected)
        project.captions[0].text = "  "
        XCTAssertTrue(CaptionMaker.srt(project).isEmpty)
    }

    func testWideCameraFitsSquarePortraitAndClassicScreen() {
        for (width, height) in [(720, 1280), (600, 600), (1024, 768)] {
            let content = CGRect(x: 40, y: 50, width: width, height: height)
            for x in [0.0, 0.5, 1.0] {
                let box = RecordingRenderer.cameraBox(.init(x: x, y: x, size: 1, shape: .wide), content: content)
                XCTAssertTrue(content.contains(box), "\(content) 容纳 \(box)")
                XCTAssertEqual(box.width, box.height * 16 / 9, accuracy: 1)
            }
        }
    }

    func testHiddenCameraCanBeExportedWithoutCameraFile() async throws {
        var package = RecordingPackage(id: UUID(), folder: folder, info: .init(camera: 0), project: .init(length: 2))
        _ = try await video("source.mp4")
        package.project.camera.hidden = true
        let draft = try await RecordingExporter.export(package, nextTo: package.source)
        let tracks = try await AVURLAsset(url: draft).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
    }

    func testProjectRejectsDamagedTimeRangesBeforeTimelineDrawing() throws {
        var project = RecordingProject(length: 5)
        for (start, end, speed) in [(0.0, 5.0, 0.0), (0, 5, -1), (2, 1, 1), (1, 1, 1)] {
            project.clips = [.init(start: start, end: end, speed: speed)]
            let encoded = try JSONEncoder().encode(project)
            XCTAssertThrowsError(try JSONDecoder().decode(RecordingProject.self, from: encoded))
        }
    }

    func testAudioOnlyMP4DoesNotCreateABlankVideoProject() async throws {
        let original = RecordingStore.directory
        RecordingStore.directory = folder.appending(path: "projects")
        defer { RecordingStore.directory = original }
        let sound = folder.appending(path: "audio.m4a"), movie = folder.appending(path: "audio.mp4")
        do {
            let audio = try AVAudioFile(forWriting: sound, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1])
            let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 48_000))
            silence.frameLength = 48_000
            silence.floatChannelData?[0].update(repeating: 0, count: 48_000)
            try audio.write(from: silence)
        }
        try FileManager.default.moveItem(at: sound, to: movie)
        let duration = try await AVURLAsset(url: movie).load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0)
        do {
            _ = try await RecordingStore.create(from: movie, info: .init())
            XCTFail("没有视频轨的文件不能新建录屏工程")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: RecordingStore.directory.path))
        }
    }
}
