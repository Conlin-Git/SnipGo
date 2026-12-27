import AVFoundation
import ImageIO
import XCTest
@testable import SnipGo

@MainActor final class RecordingAuditTests: XCTestCase {
    private var folder: URL!
    private var original: (projects: URL, recordings: URL)!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-audit-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        original = (RecordingStore.directory, RecentRecordings.file)
        RecordingStore.directory = folder.appending(path: "Projects")
        RecentRecordings.file = folder.appending(path: "recordings.json")
    }

    override func tearDown() async throws {
        RecordingStore.directory = original.projects
        RecentRecordings.file = original.recordings
        try? FileManager.default.removeItem(at: folder)
    }

    private func video(caret: Bool = false) async throws -> URL {
        // 用 ProRes 隔离单像素变化，H.264 压缩可能在相邻列产生额外色差。
        let url = folder.appending(path: caret ? "caret.mov" : "original.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: caret ? .mov : .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: caret ? AVVideoCodecType.proRes4444 : AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for i in 0..<2 {
            let image = RecordingLayersTests.buffer(320, 180) { ctx in
                ctx.setFillColor(CGColor(gray: caret ? 1 : CGFloat(i), alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
                if caret && i == 1 {
                    ctx.setFillColor(CGColor(gray: 0, alpha: 1))
                    ctx.fill(CGRect(x: 19, y: 30, width: 1, height: 120))
                }
            }
            XCTAssertTrue(adaptor.append(image, withPresentationTime: CMTime(value: Int64(i), timescale: 1)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    func testDeletingOriginalDoesNotLetCopyInheritPrivateDraft() async throws {
        let url = try await video()
        var package = try await RecordingStore.forEditing(url, info: .init())
        package.project.captions = [.init(start: 0, end: 1, text: "尚未导出的字幕")]
        try RecordingStore.save(package)
        // 1.9.3 已有书签但没有额外记录文件标识。
        try url.bookmarkData().write(to: package.folder.appending(path: "owner.bookmark"))
        XCTAssertEqual(RecordingStore.package(for: url)?.id, package.id)
        let copy = folder.appending(path: "copy.mp4")
        try FileManager.default.copyItem(at: url, to: copy)
        XCTAssertNil(RecordingStore.package(for: copy))
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(RecordingStore.captions(for: copy).isEmpty)
        let opened = try await RecordingStore.forEditing(copy, info: .init())
        XCTAssertNotEqual(opened.id, package.id)
        XCTAssertTrue(opened.project.captions.isEmpty)
    }

    func testLegacyProjectGainsBookmarkAndSurvivesMove() async throws {
        let url = try await video()
        let package = try await RecordingStore.forEditing(url, info: .init())
        let bookmark = package.folder.appending(path: "owner.bookmark")
        XCTAssertTrue(RecordingStore.owns(url, project: package.id))
        try FileManager.default.removeItem(at: bookmark)
        XCTAssertFalse(RecordingStore.owns(url, project: package.id))
        let reopened = try await RecordingStore.forEditing(url, info: .init())
        XCTAssertEqual(reopened.id, package.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bookmark.path))
        let destination = folder.appending(path: "moved")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let moved = destination.appending(path: "renamed.mp4")
        try FileManager.default.moveItem(at: url, to: moved)
        XCTAssertEqual(RecordingStore.package(for: moved)?.id, package.id)
        XCTAssertTrue(RecordingStore.owns(moved, project: package.id))
        try Data("bad".utf8).write(to: bookmark)
        XCTAssertNil(RecordingStore.package(for: moved))
        XCTAssertFalse(RecordingStore.owns(moved, project: package.id))
    }

    func testCopyAtDeletedOriginalPathDoesNotInheritDraft() async throws {
        let url = try await video()
        let package = try await RecordingStore.forEditing(url, info: .init())
        let copy = folder.appending(path: "copy.mp4")
        try FileManager.default.copyItem(at: url, to: copy)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: copy, to: url)
        XCTAssertNil(RecordingStore.package(for: url))
        XCTAssertFalse(RecordingStore.owns(url, project: package.id))
    }

    func testReopeningRenamedLegacyVideoStoresPersistentOwner() async throws {
        let url = try await video()
        let package = try await RecordingStore.forEditing(url, info: .init())
        let bookmark = package.folder.appending(path: "owner.bookmark")
        try url.bookmarkData().write(to: bookmark)
        let moved = folder.appending(path: "renamed.mp4")
        try FileManager.default.moveItem(at: url, to: moved)
        let reopened = try await RecordingStore.forEditing(moved, info: .init())
        XCTAssertEqual(reopened.id, package.id)
        let keys: Set<URLResourceKey> = [.volumeSupportsPersistentIDsKey, .volumeUUIDStringKey, .fileIdentifierKey]
        let current = try moved.resourceValues(forKeys: keys)
        guard current.volumeSupportsPersistentIDs == true, let volume = current.volumeUUIDString, let file = current.fileIdentifier else {
            throw XCTSkip("当前卷没有持久文件编号或卷 UUID")
        }
        let saved = try XCTUnwrap(URL.resourceValues(forKeys: keys, fromBookmarkData: Data(contentsOf: bookmark)))
        XCTAssertEqual(saved.volumeSupportsPersistentIDs, true)
        XCTAssertEqual(saved.volumeUUIDString, volume)
        XCTAssertEqual(saved.fileIdentifier, file)
    }

    func testLegacyBookmarkRejectsCopyAtOriginalPath() async throws {
        let url = try await video()
        let package = try await RecordingStore.forEditing(url, info: .init())
        try url.bookmarkData().write(to: package.folder.appending(path: "owner.bookmark"))
        let copy = folder.appending(path: "replacement.mp4")
        try FileManager.default.copyItem(at: url, to: copy)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: copy, to: url)
        XCTAssertNil(RecordingStore.package(for: url))
        XCTAssertFalse(RecordingStore.owns(url, project: package.id))
    }

    func testSaveLeavesUnrelatedFileAtOldPathAlone() async throws {
        let url = try await video()
        let package = try await RecordingStore.forEditing(url, info: .init())
        let draft = try await RecordingExporter.export(package, nextTo: url)
        let moved = folder.appending(path: "renamed.mp4")
        try FileManager.default.moveItem(at: url, to: moved)
        let other = Data("other".utf8)
        try other.write(to: url, options: .withoutOverwriting)
        let occupied = folder.appending(path: "original_2.mp4")
        try other.write(to: occupied, options: .withoutOverwriting)
        let saved = try RecordingExporter.replace(url, with: draft, project: package.id)
        XCTAssertEqual(saved.lastPathComponent, "original_3.mp4")
        XCTAssertEqual(try Data(contentsOf: url), other)
        XCTAssertEqual(try Data(contentsOf: occupied), other)
        XCTAssertEqual(try Data(contentsOf: moved), try Data(contentsOf: saved))
        XCTAssertEqual(RecordingStore.package(for: saved)?.id, package.id)
        XCTAssertTrue(RecordingStore.owns(saved, project: package.id))
        XCTAssertFalse(RecordingStore.owns(moved, project: package.id))
    }

    func testSaveAfterExternalRewritePublishesSeparateVideo() async throws {
        let url = try await video()
        let package = try await RecordingStore.forEditing(url, info: .init())
        let draft = try await RecordingExporter.export(package, nextTo: url)
        let exported = try Data(contentsOf: draft)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data("外部改写".utf8))
        try handle.close()
        let modified = try Data(contentsOf: url)
        XCTAssertEqual(modified.count, exported.count)
        XCTAssertNotEqual(modified, exported)
        guard !RecordingStore.owns(url, project: package.id) else { return XCTFail("原件被改写，不能再覆盖") }
        let saved = try RecordingExporter.replace(url, with: draft, project: package.id)
        XCTAssertNotEqual(saved, url)
        XCTAssertEqual(try Data(contentsOf: url), modified)
        XCTAssertEqual(try Data(contentsOf: saved), exported)
        XCTAssertTrue(RecordingStore.owns(saved, project: package.id))
    }

    func testSaveDuringTrimWritesThatSelectionAndTracksUndo() async throws {
        let url = try await video()
        let package = try await RecordingStore.forEditing(url, info: .init())
        let target = folder.appending(path: "output.mp4")
        let model = RecordingEditorModel(package: package, url: target)
        defer { model.close() }
        var trimmed = package.project
        trimmed.trimClip(trimmed.clips[0].id, start: 1)
        model.drag(to: trimmed)
        model.save()
        model.finishDrag(from: package.project)
        try await waitForSave(model)
        let duration = try await AVURLAsset(url: target).load(.duration).seconds
        XCTAssertEqual(duration, trimmed.duration, accuracy: 0.01)
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(RecordingStore.load(package.id)?.rendered, trimmed)
        model.undo()
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(model.project, package.project)
        model.redo()
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.project, trimmed)
    }

    func testSaveFinishesBeforeDragEndsAndUserReturnsToStart() async throws {
        let url = try await video()
        let package = try await RecordingStore.forEditing(url, info: .init())
        let model = RecordingEditorModel(package: package, url: folder.appending(path: "drag.mp4"))
        defer { model.close() }
        var trimmed = package.project
        trimmed.trimClip(trimmed.clips[0].id, start: 1)
        model.drag(to: trimmed)
        model.save()
        try await waitForSave(model)
        XCTAssertEqual(RecordingStore.load(package.id)?.project, trimmed, "存储已完成时重新打开不应撤回裁剪")
        model.drag(to: package.project)
        model.finishDrag(from: package.project)
        XCTAssertTrue(model.isDirty)
        XCTAssertFalse(model.canUndo)
        XCTAssertTrue(model.writeNow())
        XCTAssertEqual(RecordingStore.load(package.id)?.project, package.project)
        XCTAssertEqual(RecordingStore.load(package.id)?.rendered, trimmed)
    }

    func testReleasingAtAnotherPositionDuringSaveKeepsLastChangeDirty() async throws {
        let url = try await video()
        let package = try await RecordingStore.forEditing(url, info: .init())
        let target = folder.appending(path: "changed.mp4")
        let model = RecordingEditorModel(package: package, url: target)
        defer { model.close() }
        var trimmed = package.project
        trimmed.trimClip(trimmed.clips[0].id, start: 1)
        model.drag(to: trimmed)
        model.save()
        var later = trimmed
        later.trimClip(later.clips[0].id, start: 0.5)
        model.drag(to: later)
        model.finishDrag(from: package.project)
        try await waitForSave(model)
        let duration = try await AVURLAsset(url: target).load(.duration).seconds
        XCTAssertEqual(duration, trimmed.duration, accuracy: 0.01)
        XCTAssertTrue(model.isDirty)
        let disk = try XCTUnwrap(RecordingStore.load(package.id))
        XCTAssertEqual(disk.rendered, trimmed)
        XCTAssertEqual(disk.project, later)
    }

    private func waitForSave(_ model: RecordingEditorModel) async throws {
        let deadline = Date().addingTimeInterval(10)
        while (model.isBusy || RecentRecordings.all().isEmpty) && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(RecentRecordings.all().isEmpty)
    }

    func testGIFFindsSinglePixelCaretChange() async throws {
        let video = try await video(caret: true)
        let output = try await GIFExporter.export(video, to: folder.appending(path: "caret.gif"), framesPerSecond: 15)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        let second = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 1, nil))
        XCTAssertLessThan(SmartEditTests.rgba(second).bytes[(90 * 320 + 19) * 4], 50)
    }

    func testGIFPreservesSinglePixelGridLinesOnLargeWhiteCanvas() throws {
        let width = 960, height = 540
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in stride(from: 19, to: height, by: 20) {
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = 0
                pixels[i + 1] = 0
                pixels[i + 2] = 0
            }
        }
        let url = folder.appending(path: "grid.gif")
        let encoder = try GIFEncoder(url: url, width: width, height: height)
        try encoder.add(pixels, from: 0, to: 1)
        try encoder.finish()
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let data = SmartEditTests.rgba(image).bytes
        XCTAssertLessThan(data[19 * width * 4], 10)
        XCTAssertGreaterThan(data[18 * width * 4], 245)
    }
}
