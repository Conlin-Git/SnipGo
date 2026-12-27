import AppKit
import SnipCore
import XCTest
@testable import SnipGo

@MainActor
final class TranslationOutputTests: XCTestCase {
    private let frame = CGRect(x: 0, y: 0, width: 620, height: 1100)
    private let bounds = TextBounds(minX: 40, minY: 64, maxX: 180, maxY: 112)

    func testClosingWhileRenderingDeliversLatestTranslationOnce() async throws {
        QuietWindows.install()
        let saved = AppSettings.defaults.object(forKey: SettingsKey.translationCovers)
        defer { AppSettings.defaults.set(saved, forKey: SettingsKey.translationCovers) }
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let image = SmartEditTests.page(frame.size) { SmartEditTests.text("Cancel", 40, 990, size: 32) }
        let view = SelectionView(snapshot: .init(screen: try XCTUnwrap(NSScreen.main), image: image, area: frame), canvas: canvas)
        view.frame = frame
        canvas.selection = frame
        view.recognizeText()
        let model = try XCTUnwrap(view.subviews.compactMap { ($0 as? TextResultCard)?.model }.first)
        model.covers = true
        model.applyTranslation([.init(lead: "", text: "取消", lines: [bounds])], translated: [0])
        let old = try XCTUnwrap(canvas.pendingTranslation)
        model.translatedText = "最终版本"
        let units = model.translatedUnits
        let rendering = try XCTUnwrap(canvas.pendingTranslation)
        XCTAssertTrue(old.isCancelled)
        var outputs: [CGImage] = []
        for _ in 0..<2 {
            canvas.whenTranslationReady {
                if let result = view.renderResult() { outputs.append(result) }
            }
        }
        view.closeTextCard()
        XCTAssertNil(canvas.translation, "关闭卡片不能在主线程重绘长图")
        XCTAssertFalse(rendering.isCancelled)
        XCTAssertTrue(outputs.isEmpty)
        XCTAssertNil(view.renderResult(), "绘制期间禁止误导出原图")
        XCTAssertNotNil(view.renderResult(translated: false))
        await rendering.value
        XCTAssertNil(canvas.pendingTranslation)
        let expected = try XCTUnwrap(TranslationOverlay.render(units, on: image))
        let layer = try XCTUnwrap(canvas.translation?.image)
        XCTAssertTrue(SmartEditTests.rgba(expected).bytes == SmartEditTests.rgba(layer).bytes)
        XCTAssertEqual(outputs.count, 1)
        let output = try XCTUnwrap(outputs.first)
        XCTAssertFalse(SmartEditTests.rgba(output).bytes == SmartEditTests.rgba(image).bytes)
        XCTAssertTrue(SmartEditTests.rgba(output).bytes == SmartEditTests.rgba(try XCTUnwrap(view.renderResult())).bytes)
    }

    func testRemovingMaskWhileWaitingCancelsExportButKeepsPreview() async throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        canvas.selection = frame
        let mask = Annotation(tool: .mosaic, color: .black, width: 0, points: [.zero, CGPoint(x: 90, y: 80)])
        canvas.changeAnnotations { $0.append(mask) }
        let image = SmartEditTests.page(frame.size) {}
        canvas.cover([.init(lead: "", text: "文字", lines: [bounds])], on: image, at: frame)
        let rendering = try XCTUnwrap(canvas.pendingTranslation)
        canvas.whenTranslationReady { XCTFail("撤销打码后不能导出未遮挡的画面") }
        canvas.undoAnnotationChange()
        XCTAssertTrue(canvas.annotations.isEmpty)
        await rendering.value
        XCTAssertNotNil(canvas.translation)
    }

    func testSelectionChangeDisabledCoverAndTeardownCancelPendingExport() async throws {
        let image = SmartEditTests.page(frame.size) {}
        for change in 0...2 {
            let canvas = CaptureCanvas(mode: .screenshot)
            canvas.selection = frame
            canvas.cover([.init(lead: "", text: "文字", lines: [bounds])], on: image, at: frame)
            let rendering = try XCTUnwrap(canvas.pendingTranslation)
            canvas.whenTranslationReady { XCTFail("取消后不应执行旧操作") }
            switch change {
            case 0:
                canvas.selection = frame.insetBy(dx: 10, dy: 10)
                canvas.selection = frame
            case 1: canvas.cover(nil, on: image, at: frame)
            default: canvas.detachViews()
            }
            await rendering.value
            XCTAssertTrue(rendering.isCancelled)
            XCTAssertNil(canvas.pendingTranslation)
            XCTAssertNil(canvas.translation)
            canvas.detachViews()
        }
    }

    func testEditTakesPriorityOverQueuedOutput() async throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        canvas.selection = frame
        let image = SmartEditTests.page(frame.size) {}
        let units = [RecognizedText.Unit(lead: "", text: "文字", lines: [bounds])]
        canvas.cover(units, on: image, at: frame)
        let rendering = try XCTUnwrap(canvas.pendingTranslation)
        var actions: [String] = []
        canvas.whenTranslationReady { actions.append("复制") }
        canvas.whenTranslationReady(editing: true) { actions.append("打码") }
        canvas.whenTranslationReady { actions.append("保存") }
        await rendering.value
        XCTAssertEqual(actions, ["打码"])
        canvas.cover(units, on: image, at: frame)
        let again = try XCTUnwrap(canvas.pendingTranslation)
        canvas.whenTranslationReady { XCTFail("不能在用户新建文字时关闭窗口") }
        canvas.editingTextIndex = nil
        await again.value
    }
}
