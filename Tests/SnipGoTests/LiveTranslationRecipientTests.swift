import AppKit
import SnipCore
import XCTest
@testable import SnipGo

@MainActor
final class LiveTranslationRecipientTests: XCTestCase {
    func testChangeOfRecipientMustBeTranslated() {
        for (first, second) in [
            ("Please send files to Ali", "Please send files to all"),
            ("Please send files to ali", "Please send files to all"),
            ("Please forward the message to Liana", "Please forward the message to Llana"),
            ("Por favor, envía los archivos a Ali", "Por favor, envía los archivos a All"),
            ("请把这一整份文件的完整内容逐字转发给收件人ali处理", "请把这一整份文件的完整内容逐字转发给收件人all处理")
        ] {
            XCTAssertFalse(LiveTranslationModel.isSame(first, second))
            XCTAssertFalse(LiveTranslationModel.isSame(second, first))
        }
    }

    func testSubtitleUpdatesAfterRecipientChanges() async {
        for width in [1920, 3840] {
            await checkSubtitle(from: "Please send files to Ali", to: "Please send files to all", width: width)
        }
    }

    func testPersistentLetterChangeIsConfirmedEvenOnAStillFrame() async {
        for (first, second) in [
            ("Please send files to maria", "Please send files to marla"),
            ("Please send files to bianca", "Please send files to blanca"),
            ("Everybody saw the system is failing", "Everybody saw the system is falling")
        ] {
            await checkSubtitle(from: first, to: second, confirm: true)
        }
    }

    func testSingleRecognitionErrorDoesNotReplaceSubtitle() async {
        let line = "The quick brown fox jumps over the lazy dog near the river bank"
        await checkSubtitle(from: line, to: line.replacingOccurrences(of: "river", with: "rlver"), confirm: true, transient: true)
    }

    func testDifferentMisreadsMustNotConfirmOneAnother() async {
        let line = "The river and field are lovely today"
        await checkSubtitle(from: line, to: "The rlver and field are lovely today", confirm: true,
                            transient: true, differentMisread: "The river and fleld are lovely today")
    }

    private func checkSubtitle(from first: String, to second: String, width: Int = 1920,
                               confirm: Bool = false, transient: Bool = false, differentMisread: String? = nil) async {
        let defaults = AppSettings.defaults
        let saved = [SettingsKey.translateTarget, "liveTranslateCovers"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        // 用真实的字形变化触发画面检测。只替换 OCR 和翻译服务，避免受本机模型及语言包影响。
        func page(_ text: String) -> CGImage {
            SmartEditTests.page(CGSize(width: width, height: width * 9 / 16)) {
                SmartEditTests.text(text, 40, 64, size: width == 1920 ? 20 : 32)
            }
        }
        var current = first
        var image = page(first)
        var requests: [String] = []
        let model = LiveTranslationModel(capture: { image }) { texts, _, _ in
            requests += texts
            return texts.map { "译文：\($0)" }
        }
        model.recognize = { _ in [TextFragment(text: current, minX: 0, minY: 0, maxX: 120, maxY: 40)] }
        model.supports = { _, _ in true }
        model.covers = false
        model.setTarget("zh-Hans")
        await model.tick()
        XCTAssertEqual(model.text, "译文：\(first)")
        current = second
        image = page(second)
        await model.tick()
        XCTAssertEqual(model.recognitions, 2, "\(width) 像素宽的画面未检测到字形变化")
        if confirm {
            XCTAssertEqual(model.text, "译文：\(first)")
            XCTAssertEqual(requests, [first])
            if let differentMisread {
                current = differentMisread
                await model.tick()
                XCTAssertEqual(requests, [first])
            }
            if transient { current = first }
            await model.tick()
            XCTAssertEqual(model.recognitions, differentMisread == nil ? 3 : 4)
        }
        XCTAssertEqual(model.text, "译文：\(current)")
        let recognitions = model.recognitions
        await model.tick()
        XCTAssertEqual(model.recognitions, recognitions, "确认后静止画面不应重复识别")
        XCTAssertEqual(requests, transient ? [first] : [first, second])
        XCTAssertEqual(model.text, "译文：\(current)")
    }
}
