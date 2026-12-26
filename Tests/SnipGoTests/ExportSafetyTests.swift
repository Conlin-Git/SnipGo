import AVFoundation
import AppKit
import SnipCore
import XCTest

@testable import SnipGo

@MainActor final class ExportSafetyTests: XCTestCase {
    private var root: URL!
    private var old: (URL, URL, URL)!
    override func setUp() async throws {
        QuietWindows.install()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ExportSafety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        old = (RecordingStore.directory, ImageOutput.storeDirectory, RecentRecordings.file)
        RecordingStore.directory = root.appending(path: "Projects")
        ImageOutput.storeDirectory = root
        RecentRecordings.file = root.appending(path: "recordings.json")
    }

    override func tearDown() async throws {
        (RecordingStore.directory, ImageOutput.storeDirectory, RecentRecordings.file) = old
        try? FileManager.default.removeItem(at: root)
    }

    private func video(portrait: Bool = false) async throws -> URL {
        let url = root.appending(path: portrait ? "in.mov" : "in.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: portrait ? .mov : .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180])
        if portrait { input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 180,
            ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        let deadline = Date().addingTimeInterval(20)
        for i in 0..<60 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, Date() < deadline else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(1))
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let px = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(px, [])
            memset(CVPixelBufferGetBaseAddress(px), i == 0 ? 0 : 255, CVPixelBufferGetBytesPerRow(px) * 180)
            CVPixelBufferUnlockBaseAddress(px, [])
            XCTAssertTrue(adaptor.append(px, withPresentationTime: CMTime(value: Int64(i), timescale: 60)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    func testOneFrameTrimRemovesBlackFrame() async throws {
        let src = try await video()
        var pkg = try await RecordingStore.create(from: src, info: .init(rate: 60))
        let id = pkg.project.clips[0].id
        for t in [1.0 / 60, 2.0 / 60] {
            pkg.project.trimClip(id, start: t)
            let out = try await RecordingExporter.export(pkg, nextTo: src)
            let length = try await AVURLAsset(url: out).load(.duration).seconds
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: out))
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            let first = try await gen.image(at: .zero).image
            XCTAssertEqual(length, pkg.project.duration, accuracy: 0.002)
            XCTAssertGreaterThan(SmartEditTests.rgba(first).bytes[0], 200)
        }
    }

    func testTrimKeepsPortraitOrientation() async throws {
        let src = try await video(portrait: true)
        var pkg = try await RecordingStore.create(from: src, info: .init())
        pkg.project.trimClip(pkg.project.clips[0].id, start: 0.2)
        let out = try await RecordingExporter.export(pkg, nextTo: src)
        pkg.project.titles = [.init(start: 0.3, end: 0.7, text: "Title")]
        let withTitle = try await RecordingExporter.export(pkg, nextTo: src)
        for url in [src, out, withTitle] {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            let frame = try await gen.image(at: .zero).image
            XCTAssertEqual([frame.width, frame.height], [180, 320])
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            let white = try await gen.image(at: CMTime(value: 1, timescale: 10))
            let pixels = SmartEditTests.rgba(white.image).bytes
            let indices: [Int] = [0, 179, 28890, 57420, 57599]
            let points = indices.map { pixels[$0 * 4] }
            XCTAssertTrue(points.allSatisfy { $0 > 210 }, "\(url == src ? "源" : url == out ? "剪辑" : "标题") \(white.actualTime.seconds) \(points)")
        }
        let gif = try await GIFExporter.export(out, to: root.appending(path: "portrait.gif"), unique: true)
        let size = await RecentRecordings.describe(gif)
        XCTAssertEqual([size?.width, size?.height], [180, 320])
    }

    func testCopyCannotChangeOriginalProject() async throws {
        let src = try await video()
        let copy = root.appending(path: "copy.mp4")
        let pkg = try await RecordingStore.create(from: src, info: .init())
        RecordingStore.link(src, to: pkg.id)
        try FileManager.default.copyItem(at: src, to: copy)
        XCTAssertNil(RecordingStore.package(for: copy))
        var other = try await RecordingStore.forEditing(copy, info: .init())
        XCTAssertNotEqual(other.id, pkg.id)
        other.project.trimClip(other.project.clips[0].id, start: 0.4)
        try RecordingStore.save(other)
        XCTAssertEqual(RecordingStore.package(for: copy)?.project.duration, 0.6)
        XCTAssertEqual(RecordingStore.package(for: src)?.project.duration, 1)
        let renamed = root.appending(path: "renamed.mp4")
        try FileManager.default.moveItem(at: src, to: renamed)
        XCTAssertEqual(RecordingStore.package(for: renamed)?.id, pkg.id)
    }

    private func view(_ image: CGImage) throws -> (SelectionView, CaptureCanvas) {
        let area = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let canvas = CaptureCanvas(mode: .screenshot)
        let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: image, area: area), canvas: canvas)
        view.frame = area
        canvas.selection = area
        return (view, canvas)
    }

    func testMCPArguments() throws {
        var seen: [ControlRequest.Target] = []
        let server = MCPServer { req in
            seen.append(req.target)
            throw ControlError("mock")
        }
        let tests: [Any] = [["window_id": 7], ["windowId": 7], "window 7", ["region": "10,,20,30,40"], ["window_id": "7"], [:],
                            ["region": "0,0,inf,5"], ["region": "nan,1,1,1"], ["region": "0,1,2,3,"]]
        for (index, arguments) in tests.enumerated() {
            seen = []
            let body: [String: Any] = ["id": 17, "method": "tools/call", "params": ["name": "take_screenshot", "arguments": arguments]]
            _ = server.respond(to: try JSONSerialization.data(withJSONObject: body))
            XCTAssertEqual(seen.count, [0, 5].contains(index) ? 1 : 0, "case \(index)")
        }
        seen = []
        for params: [String: Any] in [
            ["name": "take_screenshot", "window_id": 7],
            ["name": "record_screen", "arguments": ["windowId": 7, "seconds": 1, "save_to": "/tmp/unused.mp4"] as [String: Any]]
        ] {
            let body: [String: Any] = ["id": 18, "method": "tools/call", "params": params]
            _ = server.respond(to: try JSONSerialization.data(withJSONObject: body))
        }
        XCTAssertTrue(seen.isEmpty)
    }

    func testMasksReplacePixelsInTransparentPNG() async throws {
        let size = CGSize(width: 440, height: 144)
        let picture = SmartEditTests.page(size, background: .clear) { SmartEditTests.text("Sample 12345", 60, 50, size: 44) }
        let (v, c) = try view(picture)
        defer { c.detachViews() }
        for (tool, variant) in [(AnnotationTool.mosaic, 2), (.mosaic, 1), (.blur, 1)] {
            c.load([.init(tool: tool, color: .black, width: 0, points: [.init(x: 18, y: 12), .init(x: 420, y: 133)], variant: variant)])
            let result = try XCTUnwrap(v.renderResult())
            let file = try await ImageOutput.prepare(result, pointSize: size)
            let final = try await ImageOutput.load(file).image
            let uncovered = SmartEditTests.rgba(picture).bytes
            let masked = SmartEditTests.rgba(final).bytes
            let solid = stride(from: 3, to: uncovered.count, by: 4).filter { uncovered[$0] == 255 }
            XCTAssertGreaterThan(solid.count, 100)
            XCTAssertLessThan(solid.filter { masked[$0] == 255 }.count, solid.count / 20)
            if variant == 2 { XCTAssertTrue(solid.allSatisfy { masked[$0] == 0 }) }
        }
    }

    func testSettingsBounds() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for padding: CGFloat in [80, -50, 1e20] {
            let value = try JSONEncoder().encode(Backdrop(padding: padding))
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["SnipGoSettings": 1, "values": [SettingsKey.backdrop: value]], format: .xml, options: 0)
            let n = try SettingsTransfer.import(data, into: defaults)
            let stored = try JSONDecoder().decode(Backdrop.self, from: XCTUnwrap(defaults.data(forKey: SettingsKey.backdrop)))
            XCTAssertEqual(n, padding == 80 ? 1 : 0)
            XCTAssertEqual(stored.padding, 80)
        }
    }

    func testClipPositionsFollowDragUndoAndRedo() async throws {
        let src = try await video()
        let pkg = try await RecordingStore.create(from: src, info: .init())
        let model = RecordingEditorModel(package: pkg, url: src)
        defer { model.close() }
        model.edit { $0.split(at: 0.5) }
        let original = model.project
        var moved = original
        moved.trimClip(moved.clips[0].id, start: 0.2)
        model.drag(to: moved)
        XCTAssertEqual(model.clipStarts, moved.starts)
        XCTAssertEqual(model.timelineDuration, moved.duration)
        model.finishDrag(from: original)
        model.undo()
        XCTAssertEqual(model.clipStarts, original.starts)
        model.redo()
        XCTAssertEqual(model.clipStarts, moved.starts)
        XCTAssertEqual(model.timelineDuration, moved.duration)
    }

    func testUnwritableProject() async throws {
        let src = try await video()
        let pkg = try await RecordingStore.create(from: src, info: .init())
        let model = RecordingEditorModel(package: pkg, url: src)
        model.addTitle()
        let moved = root.appending(path: "moved")
        try FileManager.default.moveItem(at: pkg.folder, to: moved)
        XCTAssertFalse(model.writeNow())
        XCTAssertNotNil(model.notice)
        try FileManager.default.moveItem(at: moved, to: pkg.folder)
        XCTAssertTrue(model.writeNow())
        XCTAssertNil(model.notice)
        model.close()
        XCTAssertEqual(RecordingStore.load(pkg.id)?.project.titles.count, 1)
    }

    func testScrollIdenticalPreviewSize() async throws {
        let page = SmartEditTests.page(.init(width: 1200, height: 590)) {
            for i in 0..<12 {
                SmartEditTests.text("第\(i)列", CGFloat(i * 100 + 8), 540, size: 22)
                for y in 0..<16 { SmartEditTests.text("\((i*37+y*101)%997)", CGFloat(i * 100 + 8), CGFloat(500 - y * 30), size: 18) }
            }
        }
        for (height, limit) in [(300, 550), (590, 900)] {
            let dx = 90
            let processor = ScrollFrameProcessor(stitcher: ScrollStitcher(maxHeight: limit))
            var horizontal = false
            var previews: [Int] = []
            processor.onHorizontal = { horizontal = true }
            processor.onPreview = { total, _, _ in previews.append(total) }
            for x in [0, dx] {
                let part = try XCTUnwrap(page.cropping(to: .init(x: x, y: 0, width: 500, height: height)))
                processor.queue.async { processor.process(CGImageFrame(part)) }
            }
            for _ in 0..<100 where previews.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
            let result = await withCheckedContinuation { cc in processor.stopAndCompose(true) { cc.resume(returning: $0) } }
            XCTAssertTrue(horizontal)
            XCTAssertEqual(previews, [height, min(500 + dx, limit)])
            XCTAssertEqual(result?.width, min(500 + dx, limit))
        }
    }

    func testGIFNameCollisionDuringExport() async throws {
        let source = try await video(), target = root.appending(path: "out.gif")
        let other = Data("other".utf8)
        let output = try await GIFExporter.export(source, to: target, unique: true) { progress in
            if progress == 1 { try? other.write(to: target, options: .withoutOverwriting) }
        }
        XCTAssertEqual(try Data(contentsOf: target), other)
        XCTAssertNotEqual(output, target)
        let info = await RecentRecordings.describe(output)
        XCTAssertEqual(info?.width, 320)
        let second = try await GIFExporter.export(source, to: target, unique: true)
        XCTAssertNotEqual(second, output)
        XCTAssertEqual(try Data(contentsOf: target), other)
    }

    func testSubtitlesCannotReplaceOrEmptyExistingFile() throws {
        let video = root.appending(path: "in.mp4"), target = root.appending(path: "in.srt")
        try Data("keep".utf8).write(to: target)
        var project = RecordingProject(length: 3)
        project.captions = [.init(start: 0, end: 0.8, text: "Sample")]
        let output = try CaptionMaker.exportSRT(project, nextTo: video)
        XCTAssertNotEqual(output, target)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), CaptionMaker.srt(project))
        project.trimClip(project.clips[0].id, start: 1.1)
        XCTAssertThrowsError(try CaptionMaker.exportSRT(project, nextTo: video))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "keep")
    }

    func testJoinPreflightsAndKeepsPixelsAndDensity() async throws {
        var loads = 0
        let red = SmartEditTests.page(.init(width: 200, height: 100), background: .red) {}
        let blue = SmartEditTests.page(.init(width: 100, height: 100), background: .blue) {}
        XCTAssertNil(ImageCompose.join(sizes: Array(repeating: (1024, 7200), count: 9), vertical: true) { _ in
            loads += 1
            return red
        })
        XCTAssertNil(ImageCompose.join(sizes: [(10, Int.max), (10, 100)], vertical: true) { _ in
            loads += 1
            return red
        })
        XCTAssertEqual(loads, 0)
        let a = try await ImageOutput.prepare(red, pointSize: .init(width: 100, height: 50))
        let b = try await ImageOutput.prepare(blue, pointSize: .init(width: 100, height: 100))
        for vertical in [true, false] {
            let joined = try await ImageOutput.join([a, b], vertical: vertical)
            let (image, size) = try XCTUnwrap(joined)
            let expected = try XCTUnwrap(ImageCompose.join([red, blue], vertical: vertical))
            XCTAssertTrue(SmartEditTests.rgba(image).bytes == SmartEditTests.rgba(expected).bytes)
            XCTAssertEqual(size.width, CGFloat(image.width) / 2, accuracy: 0.1)
        }
    }

    func testExitPurgesScreenshotWhileKeepingRecording() async throws {
        let key = SettingsKey.keepRecent, previous = AppSettings.defaults.object(forKey: key)
        defer { AppSettings.defaults.set(previous, forKey: key) }
        AppSettings.defaults.set(false, forKey: key)
        let src = try await video()
        await RecentRecordings.add(src)
        let size = CGSize(width: 120, height: 80), image = SmartEditTests.page(size) {}
        let file = try await ImageOutput.prepare(image, pointSize: size)
        let edit = EditSource(base: image, record: EditRecord(size: size, annotations: [], backdrop: nil))
        await ImageOutput.attach(edit, to: file)
        let history = RecentCaptures()
        history.add(file, edit: edit, showsThumbnail: false)
        history.finishBeforeExit()
        XCTAssertEqual(RecentRecordings.all().count, 1)
        for url in [file.url, file.editBase, file.editRecord, file.textIndex] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        await ImageOutput.attach(edit, to: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.editBase.path))
    }

    func testGIFLongHold() async throws {
        let url = root.appending(path: "hold.gif")
        let gif = try GIFEncoder(url: url, width: 16, height: 16)
        try gif.add([UInt8](repeating: 255, count: 16 * 16 * 4), from: 0, to: 700)
        try gif.add([UInt8](repeating: 0, count: 16 * 16 * 4), from: 700, to: 701)
        try gif.finish()
        let info = await RecentRecordings.describe(url)
        XCTAssertEqual(info?.duration ?? 0, 701, accuracy: 0.01)
    }

    func testTailTrimAndUneditedSource() {
        for fps in [24.0, 30, 60, 120] {
            var project = RecordingProject(length: 1)
            XCTAssertTrue(project.isUntouched)
            project.trimClip(project.clips[0].id, end: 1 - 1 / fps)
            XCTAssertFalse(project.isUntouched)
        }
    }

    func testStyleBarFitsAfterToolChanges() throws {
        let bar = StyleBarView(frame: .zero)
        let stack = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSStackView }.first)
        for tool in [AnnotationTool.text, .rect, .spotlight, .mosaic, .stamp, .arrow, .text] {
            bar.refresh(tool: tool)
            XCTAssertGreaterThan(bar.frame.width, 0)
            XCTAssertEqual(bar.bounds.size, stack.frame.size)
            for item in stack.arrangedSubviews where !item.isHidden && item.superview === stack {
                XCTAssertTrue(stack.bounds.insetBy(dx: -1, dy: -1).contains(item.frame))
            }
        }
    }

    func testNumbersAreNeverIgnored() {
        for (a, b) in [("938452", "938459"), ("1.50", "150"), ("-150", "150"), ("12%", "12"), ("12 kg", "12 mg")] {
            XCTAssertFalse(LiveTranslationModel.isSame("Your current order number is " + a, "Your current order number is " + b))
        }
    }
}
