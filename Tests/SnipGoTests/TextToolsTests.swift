import AppKit
import XCTest
@testable import SnipGo

/// 屏幕翻译、荧光笔贴合和屏幕标尺
@MainActor
final class TextToolsTests: XCTestCase {
    func testHighlighterSnapsToTheLine() throws {
        let lines = [CGRect(x: 100, y: 200, width: 400, height: 20), CGRect(x: 100, y: 160, width: 300, height: 20)]
        func stroke(_ a: CGPoint, _ b: CGPoint, wobble: CGFloat = 3) -> [CGPoint] {
            (0...20).map { CGPoint(x: a.x + (b.x - a.x) * CGFloat($0) / 20, y: a.y + (b.y - a.y) * CGFloat($0) / 20 + ($0 % 2 == 0 ? wobble : -wobble)) }
        }
        let part = try XCTUnwrap(HighlighterSnap.snap(stroke(CGPoint(x: 200, y: 214), CGPoint(x: 330, y: 206)), to: lines))
        XCTAssertEqual(part.points.map(\.y), [210, 210], "拉直并居中到这一行")
        XCTAssertEqual(part.width, 22.4, accuracy: 0.01)
        XCTAssertEqual(part.points[0].x - part.width / 2, 197, accuracy: 0.01, "起点还在原处")
        let whole = try XCTUnwrap(HighlighterSnap.snap(stroke(CGPoint(x: 391, y: 168), CGPoint(x: 106, y: 172)), to: lines))
        XCTAssertEqual(whole.points[0].y, 170)
        XCTAssertEqual(whole.points[0].x - whole.width / 2, 97, accuracy: 0.01, "靠近行首行尾时整行对齐，从右往左画也一样")
        XCTAssertEqual(whole.points[1].x + whole.width / 2, 403, accuracy: 0.01)
        XCTAssertNil(HighlighterSnap.snap(stroke(CGPoint(x: 200, y: 250), CGPoint(x: 330, y: 250)), to: lines), "不在文字上时保持原样")
        XCTAssertNil(HighlighterSnap.snap(stroke(CGPoint(x: 200, y: 220), CGPoint(x: 260, y: 150)), to: lines), "斜着画的不改")
        XCTAssertNil(HighlighterSnap.snap([CGPoint(x: 1, y: 1)], to: lines))
    }

    private func subtitle(_ text: String, background: CGFloat = 0.1) -> CGImage {
        SmartEditTests.page(CGSize(width: 900, height: 160), background: NSColor(white: background, alpha: 1)) { SmartEditTests.text(text, 60, 60, size: 40, color: .white) }
    }

    func testLiveTranslationOnlyWorksWhenNeeded() async {
        var image = subtitle("Good morning everyone"), asked: [[String]] = []
        let model = LiveTranslationModel(capture: { image }) { texts, from, to in
            asked.append(texts)
            XCTAssertEqual(from, "en")
            return texts.map { "【\($0)】" }
        }
        UserDefaults.standard.removeObject(forKey: SettingsKey.translateTarget)
        model.covers = false
        await model.tick()
        XCTAssertEqual(model.text, "【Good morning everyone】")
        XCTAssertEqual(model.recognitions, 1)
        await model.tick()
        XCTAssertEqual(model.recognitions, 1, "画面没变不再识别")
        image = subtitle("Good morning everyone", background: 0.25)
        await model.tick()
        XCTAssertEqual(model.recognitions, 2, "视频背景在变，重新识别")
        XCTAssertEqual(asked.count, 1, "文字没变不再翻译")
        image = subtitle("See you tomorrow")
        await model.tick()
        XCTAssertEqual(model.text, "【See you tomorrow】")
        image = subtitle("Good morning everyone")
        await model.tick()
        XCTAssertEqual(asked.count, 2, "翻译过的句子直接用上次的结果")
        image = subtitle(" ")
        await model.tick()
        XCTAssertEqual(model.text, "【Good morning everyone】", "字幕切换的一瞬间不闪")
        await model.tick()
        XCTAssertEqual(model.text, "", "真的没有文字了才清空")
        XCTAssertNil(model.layer)
    }

    func testLiveTranslationCoversTheOriginal() async throws {
        let image = subtitle("Good morning everyone"), model = LiveTranslationModel(capture: { image }) { texts, _, _ in texts.map { _ in "大家早上好" } }
        defer { UserDefaults.standard.removeObject(forKey: "liveTranslateCovers") }
        model.covers = true
        await model.tick()
        let layer = try XCTUnwrap(model.layer)
        XCTAssertEqual([layer.width, layer.height], [900, 160])
        let fragments = try await TextRecognizer.recognize(layer)
        XCTAssertTrue(fragments.map(\.text).joined().contains("早上好"), "\(fragments)")
        model.covers = false
        await model.tick()
        XCTAssertNil(model.layer, "改回只显示在译文条里")
    }

    func testFailuresAreShownAndRetried() async {
        struct Broken: LocalizedError { var errorDescription: String? { "没有语言包" } }
        let image = subtitle("Hello there my friend")
        var works = false
        let model = LiveTranslationModel(capture: { image }) { texts, _, _ in if !works { throw Broken() }; return texts.map { _ in "你好" } }
        await model.tick()
        XCTAssertEqual(model.problem, "没有语言包")
        works = true
        await model.tick()
        XCTAssertNil(model.problem, "下一次自动重试")
        XCTAssertEqual(model.text, "你好")
    }

    func testSimilarTextCountsAsTheSame() {
        let line = "The quick brown fox jumps over the lazy dog near the river bank"
        XCTAssertTrue(LiveTranslationModel.isSame(line, line.replacingOccurrences(of: "river", with: "rlver")))
        XCTAssertTrue(LiveTranslationModel.isSame("Hello, world", "hello world"))
        XCTAssertFalse(LiveTranslationModel.isSame("Version 12", "Version 13"), "短句里的数字变化要认出来")
        XCTAssertFalse(LiveTranslationModel.isSame(line, "Something completely different is written here on this screen now"))
        XCTAssertFalse(LiveTranslationModel.isSame("", ""))
    }

    func testRulerMeasuresAndCopies() async throws {
        QuietWindows.install()
        // 2 倍图：左边方块 100×60 像素在 (40, 30)
        let image = SmartEditTests.page(CGSize(width: 800, height: 400)) { NSColor.darkGray.setFill(); NSRect(x: 40, y: 400 - 90, width: 100, height: 60).fill() }
        let view = RulerView(image: image, frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        for _ in 0..<100 where !view.isReady { try await Task.sleep(for: .milliseconds(20)) }
        func event(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        UserDefaults.standard.removeObject(forKey: "pixelLabels")
        view.mouseMoved(with: try event(.mouseMoved, CGPoint(x: 45, y: 170)))
        let gap = try XCTUnwrap(view.live)
        XCTAssertEqual(gap.pixels, CGSize(width: 100, height: 60))
        XCTAssertEqual(view.text(gap), "50 × 30 pt")
        XCTAssertEqual(gap.rect, CGRect(x: 20, y: 155, width: 50, height: 30))
        view.pasteboard = NSPasteboard(name: .init("snipgo-ruler-\(UUID().uuidString)"))
        defer { view.pasteboard.releaseGlobally() }
        view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 8, y: 190)))
        view.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 120, y: 120)))
        view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 120, y: 120)))
        XCTAssertEqual(view.kept.count, 1)
        XCTAssertFalse(view.kept[0].isGap)
        XCTAssertEqual(view.kept[0].pixels, CGSize(width: 100, height: 60), "框收紧到内容")
        XCTAssertEqual(view.pasteboard.string(forType: .string), "50 × 30 pt")
    }
}
