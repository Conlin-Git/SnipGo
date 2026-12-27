import AVFoundation
import CoreImage
import XCTest
@testable import SnipGo

final class RecordingRegressionTests: XCTestCase {
    @MainActor
    func testPortraitTrackUsesDisplayOrientationInHistoryAndTimeline() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let package = RecordingPackage(id: UUID(), folder: folder, info: .init(), project: .init(length: 1))
        let writer = try AVAssetWriter(outputURL: package.source, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let image = RecordingLayersTests.buffer(320, 180) { $0.fill(CGRect(x: 0, y: 0, width: 320, height: 180)) }
        XCTAssertTrue(adaptor.append(image, withPresentationTime: .zero))
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)

        let info = await RecentRecordings.describe(package.source)
        XCTAssertEqual([info?.width, info?.height], [180, 320])
        let model = RecordingEditorModel(package: package, url: package.source)
        defer { model.close() }
        let deadline = Date().addingTimeInterval(5)
        while model.thumbnails.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let thumbnail = try XCTUnwrap(model.thumbnails.first)
        XCTAssertLessThan(thumbnail.width, thumbnail.height)
    }

    func testTrimmingAcceleratedClipsCannotPullInUnselectedFrames() {
        var project = RecordingProject(length: 3)
        XCTAssertTrue(project.split(at: 0.25))
        XCTAssertTrue(project.split(at: 2.75))
        project.clips[0].speed = 8
        project.clips[2].speed = 8
        let original = project.clips
        project.trimClip(original[0].id, start: 0.1)
        project.trimClip(original[2].id, end: 2.9)
        XCTAssertEqual(project.clips, original, "加速后已不足最短时长，不能再剪短，更不能越过原录像边界")
        project.trimClip(original[0].id, end: 0.5)
        project.trimClip(original[2].id, start: 2.5)
        XCTAssertEqual(project.clips[0].end, 0.5)
        XCTAssertEqual(project.clips[2].start, 2.5)
    }

    func testRemovingIdleTimeKeepsShortAcceleratedClipsOutsideTheCut() {
        var project = RecordingProject(length: 6)
        XCTAssertTrue(project.split(at: 0.5))
        project.clips[0].speed = 8
        let first = project.clips[0]
        XCTAssertEqual(project.remove([]), 0)
        XCTAssertEqual(project.remove([1...1]), 0)
        XCTAssertEqual(project.remove([2...4]), 2)
        XCTAssertEqual(project.clips.first, first)
        XCTAssertEqual(project.clips.map(\.start), [0, 0.5, 4])
    }

    func testAnnotationChangesDuringPauseOnlyAppearAfterResuming() async throws {
        let screen = RecordingLayersTests.buffer(320, 160) { context in
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 160))
        }
        let white = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 160))
        for (initiallyWhite, resume) in [(false, false), (true, false), (false, true), (true, true)] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
            defer { try? FileManager.default.removeItem(at: url) }
            let recorder = try RecordingWriter(url: url, width: 320, height: 160, fps: 30, color: .rec709,
                                               pointer: nil, systemAudio: false, microphone: false) { XCTFail($0.localizedDescription) }
            recorder.setOverlay(initiallyWhite ? white : nil)
            let start = CMClockGetTime(CMClockGetHostTimeClock()) - CMTime(value: 4, timescale: 1)
            recorder.queue.sync { recorder.appendScreen(screen, at: start) }
            recorder.pause(true, at: start + CMTime(value: 2, timescale: 1))
            recorder.setOverlay(initiallyWhite ? nil : white)
            if resume { recorder.pause(false, at: start + CMTime(value: 4, timescale: 1)) }
            try await recorder.finish(at: start + CMTime(value: 5, timescale: 1))

            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let tail = try await generator.image(at: CMTime(value: resume ? 179 : 119, timescale: 60)).image
            let (_, bytes) = await SmartEditTests.rgba(tail)
            let expectedWhite = resume ? !initiallyWhite : initiallyWhite
            XCTAssertEqual(Int(bytes[0]), expectedWhite ? 255 : 0, accuracy: 8, "暂停前有标注 \(initiallyWhite)，继续录制 \(resume)")
        }
    }
}
