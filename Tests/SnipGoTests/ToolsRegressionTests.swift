import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class ToolsRegressionTests: XCTestCase {
    func testNarrowPinsKeepTheirAspectRatioWhenZoomed() {
        QuietWindows.install()
        for size in [CGSize(width: 12, height: 300), CGSize(width: 300, height: 12)] {
            let pin = PinWindow(image: SmartEditTests.page(size) {}, frame: CGRect(origin: .zero, size: size),
                                baseSize: size, zoom: 1, lossless: true)
            defer { pin.close() }
            for scale in [0.5, 1.0, 1.5] {
                pin.setZoom(scale)
                XCTAssertEqual(pin.frame.width, size.width * scale, accuracy: 0.5)
                XCTAssertEqual(pin.frame.height, size.height * scale, accuracy: 0.5)
            }
        }
    }

    func testNarrowLivePinsKeepBothDimensionsPositive() {
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 900)
        for size in [CGSize(width: 1, height: 900), CGSize(width: 1600, height: 1)] {
            let frame = LiveWindowPin.initialFrame(for: size, on: screen)
            XCTAssertGreaterThanOrEqual(frame.width, 1)
            XCTAssertGreaterThanOrEqual(frame.height, 1)
            XCTAssertTrue(screen.contains(frame))
        }
    }

    func testClearingSourceCancelsPendingTranslationAndRemovesPreviousText() async throws {
        let saved = AppSettings.defaults.object(forKey: SettingsKey.translationCovers)
        defer { AppSettings.defaults.set(saved, forKey: SettingsKey.translationCovers) }
        let model = TextPanelModel(image: SmartEditTests.page {}, translate: false)
        for _ in 0..<200 where model.isRecognizing { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(model.isRecognizing)
        model.sourceText = "Open file"
        model.startTranslation()
        XCTAssertTrue(model.isTranslating)
        model.showRecognition()
        model.translatedText = "旧译文"
        model.covers = true
        var cleared = false
        model.onCover = { cleared = $0 == nil }
        model.sourceText = " \n"
        model.startTranslation()
        XCTAssertFalse(model.isTranslating)
        XCTAssertTrue(model.translatedText.isEmpty)
        XCTAssertNil(model.sourceLanguage)
        XCTAssertTrue(cleared)
    }

    func testPausedTranslationClearsCoverWithoutWaitingForAnotherFrame() async throws {
        let saved = AppSettings.defaults.object(forKey: "liveTranslateCovers")
        defer { AppSettings.defaults.set(saved, forKey: "liveTranslateCovers") }
        let image = SmartEditTests.page(CGSize(width: 720, height: 120)) {
            SmartEditTests.text("Good morning everyone", 40, 40, size: 36)
        }
        let model = LiveTranslationModel(capture: { image }) { texts, _, _ in texts.map { _ in "大家早上好" } }
        model.supports = { _, _ in true }
        model.covers = true
        await model.tick()
        XCTAssertNotNil(model.layer)
        model.paused = true
        model.covers = false
        XCTAssertNil(model.layer)
    }
}
