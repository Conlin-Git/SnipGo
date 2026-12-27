import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class CaptureRegressionTests: XCTestCase {
    func testClosedCardCannotClearTheNextTranslation() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let image = SmartEditTests.page {}
        let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: image), canvas: canvas)
        view.frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let rect = CGRect(x: 50, y: 50, width: 400, height: 260)
        canvas.selection = rect
        view.recognizeText()
        let old = try XCTUnwrap(view.subviews.compactMap { $0 as? TextResultCard }.first)
        XCTAssertNotNil(old.model.onCover)
        XCTAssertTrue(canvas.closeTextCard())
        canvas.translation = (rect, image)
        old.model.onCover?(nil)
        XCTAssertNotNil(canvas.translation, "关卡片后，旧翻译任务结束不能撤掉新译文")
    }

    func testExportWhileDrawingKeepsTheCover() throws {
        let size = CGSize(width: 160, height: 120)
        let image = SmartEditTests.page(size) {
            NSColor.black.setFill()
            NSRect(x: 60, y: 50, width: 40, height: 20).fill()
        }
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: image), canvas: canvas)
        view.frame = CGRect(origin: .zero, size: size)
        canvas.selection = view.bounds
        let erase = Annotation(tool: .mosaic, color: .black, width: 1,
                               points: [CGPoint(x: 40, y: 30), CGPoint(x: 120, y: 90)], variant: 2)
        canvas.current = erase
        let drawing = SmartEditTests.rgba(try XCTUnwrap(view.renderResult())).bytes
        let original = SmartEditTests.rgba(try XCTUnwrap(view.renderResult(annotated: false))).bytes
        XCTAssertEqual(original[(60 * 160 + 80) * 4], 0)
        XCTAssertEqual(drawing[(60 * 160 + 80) * 4], 255, "按住鼠标导出也要遮住内容")
        XCTAssertEqual(canvas.outputAnnotations.map(\.points), [erase.points])
        canvas.current = nil
        canvas.changeAnnotations { $0.append(erase) }
        XCTAssertTrue(drawing == SmartEditTests.rgba(try XCTUnwrap(view.renderResult())).bytes)

        let moved = erase.mapped(offset: CGPoint(x: 10, y: 20), scale: 1)
        canvas.previews = [0: moved]
        let record = EditRecord(size: size, annotations: canvas.outputAnnotations, backdrop: nil)
        XCTAssertEqual(record.annotations.map(\.points), [moved.points], "拖动时导出的历史也应采用预览位置")
        XCTAssertEqual(canvas.annotations.map(\.points), [erase.points], "导出不改变撤销记录")
    }

    func testCutRenumbersStepsInNumberOrderDespiteLayerChanges() throws {
        let cut = try XCTUnwrap(StripCut(from: CGPoint(x: 50, y: 100), to: CGPoint(x: 50, y: 200),
                                         in: CGRect(x: 0, y: 0, width: 400, height: 400)))
        let original = [3, 1, 2].map { number in
            Annotation(tool: .step, color: .red, width: 1, points: [CGPoint(x: 50, y: number * 100 - 50)], number: number)
        }
        let moved = cut.shift(original)
        XCTAssertEqual(moved.map(\.number), [2, 1], "剪掉第 2 步后，下一次添加第 3 步不能重号")
        XCTAssertEqual(moved.map { $0.points[0].y }, [150, 50])
        XCTAssertEqual(original.map(\.number), [3, 1, 2], "撤销仍能还原原编号")
    }

    func testHistoryCleanupNeverDeletesMatchingFolders() async throws {
        let files = FileManager.default, root = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        let previous = ImageOutput.storeDirectory
        ImageOutput.storeDirectory = root
        defer { ImageOutput.storeDirectory = previous; try? files.removeItem(at: root) }
        let folders = ["SnipGo-1.png", "SnipGoEdit-1.json", "SnipGoEdit-2.png"].map { root.appending(path: $0) }
        for folder in folders {
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([1]).write(to: folder.appending(path: "keep.txt"))
        }
        let note = root.appending(path: "SnipGoEdit-2.md")
        try Data([2]).write(to: note)
        _ = await ImageOutput.storedFiles(before: Date(timeIntervalSinceNow: 60), limit: 0)
        XCTAssertTrue(files.fileExists(atPath: note.path))
        for folder in folders { XCTAssertTrue(files.fileExists(atPath: folder.appending(path: "keep.txt").path), folder.lastPathComponent) }
        let file = CaptureFile(url: folders[0], byteCount: 0, width: 1, height: 1, preview: SmartEditTests.page(CGSize(width: 1, height: 1)) {})
        ImageOutput.discard([file])
        ImageOutput.finishCleanup()
        for folder in folders { XCTAssertTrue(files.fileExists(atPath: folder.appending(path: "keep.txt").path), folder.lastPathComponent) }
    }
}
