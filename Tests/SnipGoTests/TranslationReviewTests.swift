import AppKit
import SnipCore
import XCTest
@testable import SnipGo

@MainActor
final class TranslationReviewTests: XCTestCase {
    func testImmediateExportAndClosingCardUseLatestTranslation() throws {
        QuietWindows.install()
        let saved = AppSettings.defaults.object(forKey: SettingsKey.translationCovers)
        defer { AppSettings.defaults.set(saved, forKey: SettingsKey.translationCovers) }
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let frame = CGRect(x: 0, y: 0, width: 460, height: 240)
        let image = SmartEditTests.page(frame.size) { SmartEditTests.text("Cancel", 40, 96, size: 32) }
        let view = SelectionView(snapshot: .init(screen: try XCTUnwrap(NSScreen.main), image: image, area: frame), canvas: canvas)
        view.frame = frame
        canvas.selection = frame
        view.recognizeText()
        let model = try XCTUnwrap(view.subviews.compactMap { ($0 as? TextResultCard)?.model }.first)
        model.covers = true
        let bounds = TextBounds(minX: 40, minY: 105, maxX: 150, maxY: 148)
        model.applyTranslation([.init(lead: "", text: "取消", lines: [bounds])], translated: [0])
        let original = try XCTUnwrap(view.renderResult())
        model.translatedText = "手改"
        model.translatedText = "第二版"
        let edited = try XCTUnwrap(view.renderResult())
        XCTAssertFalse(SmartEditTests.rgba(original).bytes == SmartEditTests.rgba(edited).bytes)
        func assertLatestLayer() throws {
            let expected = try XCTUnwrap(TranslationOverlay.render(model.translatedUnits, on: image))
            let actual = try XCTUnwrap(canvas.translation?.image)
            XCTAssertTrue(SmartEditTests.rgba(expected).bytes == SmartEditTests.rgba(actual).bytes)
        }
        try assertLatestLayer()
        model.translatedText = "第三版"
        view.closeTextCard()
        try assertLatestLayer()
    }

    func testNegationsAndReplacedWordsInvalidateLiveTranslation() {
        let before = "Please confirm that you can attend the meeting this afternoon."
        for replacement in ["cannot", "can't", "can not", "may"] {
            XCTAssertFalse(LiveTranslationModel.isSame(before, before.replacingOccurrences(of: "can", with: replacement)))
        }
        let first = "The administrator has confirmed that the files will be deleted at the end of the day."
        XCTAssertFalse(LiveTranslationModel.isSame(first, first.replacingOccurrences(of: "will be", with: "will not be")))
    }

    func testLiveTranslationRecognizesNegation() async throws {
        QuietWindows.install()
        let prefs = AppSettings.defaults
        let keys = [SettingsKey.translateTarget, "liveTranslateCovers"]
        let old = keys.map { ($0, prefs.object(forKey: $0)) }
        defer { for (key, value) in old { prefs.set(value, forKey: key) } }
        let a = "You can open the document now"
        let b = "You cannot open the document now"
        let first = "You can open this document and share the final report with everyone on the team"
        let second = first.replacingOccurrences(of: "can ", with: "cannot ")
        XCTAssertFalse(LiveTranslationModel.isSame(first, second))
        var current = first
        var asked: [String] = []
        func page(_ line: String) -> CGImage {
            SmartEditTests.page(CGSize(width: 1950, height: 160)) { SmartEditTests.text(line, 44, 64, size: 36) }
        }
        let model = LiveTranslationModel(capture: { page(current) }) { texts, _, _ in
            asked += texts
            return texts.map { $0.contains("cannot") ? "禁止分享" : "允许分享" }
        }
        model.supports = { _, _ in true }
        model.covers = false
        model.setTarget("zh-Hans")
        await model.tick()
        XCTAssertEqual(model.text, "允许分享")
        current = second
        let image = page(current)
        let reread = try await TextRecognizer.recognize(image).map(\.text).joined(separator: " ")
        XCTAssertTrue(reread.contains("cannot"), reread)
        await model.tick()
        XCTAssertEqual(model.recognitions, 2)
        XCTAssertEqual(asked.count, 2, "文字变成否定后需要重译")
        XCTAssertEqual(model.text, "禁止分享")
        XCTAssertFalse(LiveTranslationModel.isSame(a,b))
    }
}
