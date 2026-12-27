import AppKit
import ScreenCaptureKit
import SnipCore
import SwiftUI
import Translation
import XCTest
@testable import SnipGo

@MainActor
final class TextPanelTests: XCTestCase {
    private var window: NSWindow?
    private var savedTarget: Any?

    override func setUp() async throws {
        savedTarget = AppSettings.defaults.object(forKey: SettingsKey.translateTarget)
        AppSettings.defaults.removeObject(forKey: SettingsKey.translateTarget)
    }

    override func tearDown() async throws {
        window?.close()
        AppSettings.defaults.set(savedTarget, forKey: SettingsKey.translateTarget)
    }

    private static func image(_ lines: [String], height: Int? = nil) -> CGImage {
        let width = 1200, height = height ?? lines.count * 60 + 40
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (i, line) in lines.enumerated() {
            (line as NSString).draw(at: NSPoint(x: 40, y: CGFloat(height - 60 - i * 60)),
                                    withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black])
        }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()!
    }

    private func wait(_ seconds: Double = 20, until done: @escaping @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// 屏幕外的透明窗口：系统只在视图上屏后才提供翻译会话
    private func host(_ model: TextPanelModel) {
        QuietWindows.install()
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 320, height: 360),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: TextCardView(model: model, onClose: {}, onOpen: { _ in }))
        window.orderFrontRegardless()
        self.window = window
    }

    private func requireChineseAndEnglish() async throws {
        let en = Locale.Language(identifier: "en"), zh = Locale.Language(identifier: "zh-Hans")
        let availability = LanguageAvailability()
        guard await availability.status(from: en, to: zh) == .installed, await availability.status(from: zh, to: en) == .installed
        else { throw XCTSkip("本机没有安装中英文翻译语言包") }
    }

    func testTranslateRequestedWhileRecognizing() async {
        let model = TextPanelModel(image: Self.image(["Close Tab"]), translate: false)
        XCTAssertTrue(model.isRecognizing)
        model.startTranslation()
        XCTAssertEqual(model.mode, .translate)
        await wait { !model.isRecognizing }
        XCTAssertTrue(model.isTranslating, "识别完成后自动开始翻译")
    }

    func testShortWordsAreTranslated() async throws {
        try await requireChineseAndEnglish()
        let model = TextPanelModel(image: Self.image(["Cancel"]), translate: true)
        host(model)
        await wait { !model.isRecognizing && !model.isTranslating }
        XCTAssertNil(model.translateError)
        XCTAssertEqual(model.target, "zh-Hans")
        XCTAssertFalse(model.translatedText.isEmpty)
        XCTAssertNotEqual(model.translatedText, "Cancel")
    }

    func testMixedLanguagesTranslateOnlyWhatIsNeeded() async throws {
        try await requireChineseAndEnglish()
        let chinese = "重试三次仍失败时联系管理员。"
        let model = TextPanelModel(image: Self.image(["The request was rejected because the token has expired.", "", chinese]), translate: true)
        host(model)
        await wait { !model.isRecognizing && !model.isTranslating }
        XCTAssertEqual(model.target, "zh-Hans")
        XCTAssertTrue(model.translatedText.hasSuffix(chinese), model.translatedText)
        XCTAssertFalse(model.translatedText.contains("rejected"), model.translatedText)

        model.setTarget("en")
        await wait { !model.isTranslating }
        XCTAssertNil(model.translateError)
        XCTAssertTrue(model.translatedText.contains("rejected because the token has expired"), model.translatedText)
        XCTAssertFalse(model.translatedText.contains("管理员"), model.translatedText)
    }

    func testRestartingTranslationKeepsOnlyLatestResult() async throws {
        try await requireChineseAndEnglish()
        let model = TextPanelModel(image: Self.image(["Close Tab"]), translate: true)
        host(model)
        await wait { !model.isRecognizing && !model.isTranslating }
        model.sourceText = Array(repeating: "The compiler checks data races for you.", count: 30).joined(separator: "\n\n")
        model.startTranslation()
        try await Task.sleep(for: .milliseconds(30))
        model.sourceText = "Open Recent"
        model.startTranslation()
        await wait { !model.isTranslating }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(model.translateError)
        XCTAssertLessThan(model.translatedText.count, 20, model.translatedText)
        XCTAssertFalse(model.translatedText.isEmpty)
    }

    func testTallImagesAreRecognizedInTiles() async throws {
        XCTAssertEqual(TextRecognizer.tiles(height: 2880), [0..<2880])
        for height in [3001, 4200, 4201, 17_600, 50_000] {
            let tiles = TextRecognizer.tiles(height: height)
            XCTAssertEqual(tiles.first?.lowerBound, 0)
            XCTAssertEqual(tiles.last?.upperBound, height)
            for (a, b) in zip(tiles, tiles.dropFirst()) { XCTAssertGreaterThanOrEqual(a.upperBound - b.lowerBound, 200) }
        }
        let lines = (0..<290).map { "Line \(1000 + $0) retries failed jobs" }
        let found = try await TextRecognizer.recognize(Self.image(lines)).map(\.text)
        // 个别字母可能认错，行号必须按顺序完整出现：不缺行，切口处也不重复
        XCTAssertEqual(found.compactMap { Int($0.dropFirst(5).prefix(4)) }, Array(1000..<1290))
    }

    /// 换成翻译不了的目标语言后，图上不能还盖着上一次的译文
    func testCoverIsRemovedWhenNothingCanBeTranslated() async throws {
        try await requireChineseAndEnglish()
        let covered = AppSettings.defaults.object(forKey: SettingsKey.translationCovers)
        defer { AppSettings.defaults.set(covered, forKey: SettingsKey.translationCovers) }
        let model = TextPanelModel(image: Self.image(["Please restart the application to finish installing the update"]), translate: true)
        var shown: [Bool] = []
        model.covers = true
        model.onCover = { shown.append($0 != nil) }
        host(model)
        await wait { !model.isRecognizing && !model.isTranslating }
        XCTAssertEqual(shown, [true])
        XCTAssertTrue(model.canCover)
        model.setTarget("en")   // 原文就是英文
        await wait { !model.isTranslating }
        XCTAssertNotNil(model.translateError)
        XCTAssertEqual(shown, [true, false], "撤下旧译文")
        XCTAssertFalse(model.canCover)
        model.setTarget("zh-Hans")
        await wait { !model.isTranslating }
        XCTAssertEqual(shown, [true, false, true], "换回来后照常覆盖")
    }

    func testEditingTranslationUpdatesCoverAndDiscardsUnmappableLayout() throws {
        let saved = AppSettings.defaults.object(forKey: SettingsKey.translationCovers)
        defer { AppSettings.defaults.set(saved, forKey: SettingsKey.translationCovers) }
        // 使用真实卡片模型，注入合成的已翻译段落，不请求系统翻译会话。
        let model = TextPanelModel(image: Self.image([]), translate: false)
        var shown: [RecognizedText.Unit]?
        model.covers = true
        model.onCover = { shown = $0 }
        let rect = TextBounds(minX: 5, minY: 5, maxX: 95, maxY: 25)
        model.applyTranslation([.init(lead: "", text: "取消", lines: [rect])], translated: [0])
        let original = try XCTUnwrap(shown?.first)
        XCTAssertFalse(original.lines.isEmpty)

        model.translatedText = "修改后的译文"
        XCTAssertEqual(shown?.first?.text, model.translatedText)
        XCTAssertEqual(shown?.first?.lines, original.lines)
        model.covers = false
        XCTAssertNil(shown)
        model.translatedText = "再次修改"
        XCTAssertNil(shown)
        model.covers = true
        XCTAssertEqual(shown?.first?.text, "再次修改")

        model.translatedText = "第一行\n第二行"
        XCTAssertNil(shown)
        XCTAssertFalse(model.canCover)
        model.translatedText = "恢复成一行"
        XCTAssertEqual(shown?.first?.text, "恢复成一行")
        model.translatedText = ""
        XCTAssertNil(shown)
        XCTAssertTrue(model.translatedUnits.isEmpty)

        model.applyTranslation([.init(lead: "", text: "保留原文", lines: [rect]),
                                .init(lead: "  ", text: "左", lines: [rect]),
                                .init(lead: "\n\n", text: "右", lines: [rect])], translated: [1, 2])
        model.translatedText = "保留原文  上一页\n\n下一页"
        XCTAssertEqual(shown?.map(\.text), ["上一页", "下一页"])
        model.translatedText = "保留原文 上一页\n\n下一页"
        XCTAssertNil(shown)
    }

    /// 文字很多的长截图排版要几秒，界面不能跟着停住
    func testLongTextIsLaidOutOffTheMainThread() async {
        var fragments: [TextFragment] = []
        for i in 0..<900 {
            let y = Double(i) * 40
            fragments.append(TextFragment(text: "第 \(i) 行的一段正文内容，用来测试排版", minX: 60, minY: y, maxX: 700, maxY: y + 28))
            fragments.append(TextFragment(text: "status \(i)", minX: 900, minY: y, maxX: 1100, maxY: y + 28))
        }
        // Release 有时在两个定时器回调之间就能排完，直接检查实际工作的线程。
        let (recognized, table) = await TextPanelModel.layOut(fragments) { items in
            XCTAssertFalse(Thread.isMainThread)
            return TextLayout.analyze(items)
        }
        XCTAssertEqual(recognized, TextLayout.analyze(fragments))
        XCTAssertEqual(table, TextLayout.tableRows(fragments))
    }

    private static func page(_ width: Int, _ height: Int, _ items: [(text: String, x: Int, y: Int)], size: CGFloat = 26) -> CGImage {
        SmartEditTests.page(CGSize(width: width, height: height), background: .white) { for item in items { SmartEditTests.text(item.text, CGFloat(item.x), CGFloat(height - item.y - 34), size: size) } }
    }

    func testWideImagesAreRecognizedInColumns() async throws {
        // 单块 5K、两块 4K 并排仍按整张识别
        for width in [800, 5120, 7680] { XCTAssertEqual(TextRecognizer.columns(width: width), [0..<width]) }
        for width in [7681, 10_240, 11_520, 16_000, 40_000] {
            let columns = TextRecognizer.columns(width: width)
            XCTAssertEqual(columns.first?.lowerBound, 0)
            XCTAssertEqual(columns.last?.upperBound, width)
            for (a, b) in zip(columns, columns.dropFirst()) { XCTAssertGreaterThanOrEqual(a.upperBound - b.lowerBound, 1200) }
        }
        // 每行都是一整句，横穿所有分栏的交界
        let words = "the quick brown fox jumps over lazy dog while system captures long page content and stitches rows together".split(separator: " ").map(String.init)
        var lines: [String] = []
        for row in 0..<12 { lines.append((0..<130).map { words[($0 * 7 + row * 5) % words.count] }.joined(separator: " ")) }
        let chinese = String(repeating: "截图工具可以识别很长的一行中文文字并且保持顺序不变", count: 13)
        let image = Self.page(10_240, 1000, (lines + [chinese]).enumerated().map { ($1, 40, 40 + $0 * 70) })
        let text = TextLayout.compose(try await TextRecognizer.recognize(image)).components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(text.count, 13)
        for (found, line) in zip(text, lines) { XCTAssertEqual(found, line, "交界处不缺词、不重复、不切断") }
        XCTAssertEqual(text.last, chinese)
        // 看板那样的短句整句保留，不在交界处拆成两截
        let cards: [(text: String, x: Int, y: Int)] = (0..<11).flatMap { column in (0..<6).map { (text: "Card \(1000 + column * 6 + $0) update the build script", x: 60 + column * 920, y: 30 + $0 * 60) } }
        let cells = try await TextRecognizer.recognize(Self.page(10_240, 420, cards))
        XCTAssertEqual(cells.map(\.text).sorted(), cards.map(\.text))
        for cell in cells {
            let card = try XCTUnwrap(cards.first { $0.text == cell.text })
            XCTAssertEqual(cell.minX, Double(card.x), accuracy: 12)
            XCTAssertEqual((cell.minY + cell.maxY) / 2, Double(card.y) + 18, accuracy: 10)
        }
    }

    func testWordsForSplitting() {
        func words(_ text: String) -> [String] { TextRecognizer.words(text).map { String(text[$0]) } }
        XCTAssertEqual(words("the  quick fox"), ["the", "quick", "fox"])
        XCTAssertEqual(words("截图 工具"), ["截", "图", "工", "具"])
        XCTAssertEqual(words("用SwiftUI写"), ["用SwiftUI写"], "和字母连写时不断开，免得多出空格")
        XCTAssertEqual(words(" "), [])
    }

    func testWideImagesAreRedacted() async throws {
        var items: [(text: String, x: Int, y: Int)] = []
        for row in 0..<4 { for column in 0..<13 { items.append(("mail user\(1000 + row * 13 + column)@example.com now", 40 + column * 780, 60 + row * 200)) } }
        let image = Self.page(10_240, 900, items), found = try await TextRecognizer.redactions(in: image, .sensitive)
        XCTAssertEqual(found.kinds, ["邮箱"])
        XCTAssertEqual(found.rects.count, items.count, "每个邮箱正好一处")
        // 与小图里单独打码的位置一致
        let alone = try await TextRecognizer.redactions(in: Self.page(800, 200, [items[0]]), .sensitive).rects, first = try XCTUnwrap(found.rects.first { $0.midX < 800 && $0.midY < 200 })
        XCTAssertEqual(alone.count, 1)
        for (a, b) in [(alone[0].minX, first.minX), (alone[0].minY, first.minY), (alone[0].maxY, first.maxY)] { XCTAssertEqual(a, b, accuracy: 12) }
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 26)]).width }
        for item in items {
            let hits = found.rects.filter { $0.minY < CGFloat(item.y + 20) && $0.maxY > CGFloat(item.y + 10) && $0.midX > CGFloat(item.x) && $0.midX < CGFloat(item.x + 780) }
            XCTAssertEqual(hits.count, 1, "\(item)")
            guard let hit = hits.first else { continue }
            let start = CGFloat(item.x) + width("mail "), end = CGFloat(item.x) + width(String(item.text.dropLast(4)))
            XCTAssertTrue(hit.minX <= start + 2 && hit.maxX >= end - 2, "整个邮箱都盖住：\(item) \(hit)")
            XCTAssertTrue(hit.minX > start - 30 && hit.maxX < end + 90, "没有盖到旁边的内容：\(item) \(hit)")
        }
    }
}

@MainActor
final class ShortcutRecorderTests: XCTestCase {
    func testLeavingWindowEndsRecording() throws {
        QuietWindows.install()
        var ended = 0
        let token = NotificationCenter.default.addObserver(forName: .shortcutRecordingEnded, object: nil, queue: nil) { _ in ended += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let control = ShortcutRecorderControl(action: .capture)
        window.contentView?.addSubview(control)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        control.mouseDown(with: click)
        window.close()
        XCTAssertEqual(ended, 1, "关闭窗口后恢复全局快捷键")
        control.mouseDown(with: click)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertEqual(ended, 2, "切到其他应用后恢复全局快捷键")
    }
}

@MainActor
final class TextCardDismissTests: XCTestCase {
    func testClosingCardKeepsSelection() async throws {
        QuietWindows.install()
        let snapshot = ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main),
                                      image: try XCTUnwrap(CGContext(data: nil, width: 1000, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()))
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
        let view = SelectionView(snapshot: snapshot, canvas: canvas)
        window.contentView = view
        canvas.selection = CGRect(x: 100, y: 300, width: 300, height: 200)
        canvas.refreshBars()
        XCTAssertFalse(canvas.closeTextCard(), "没有卡片时，Esc 应退出截图")
        let bar = try XCTUnwrap(view.subviews.compactMap { $0 as? TextToolBarView }.first)
        bar.onCommand?(.recognizeText)
        XCTAssertTrue(view.subviews.contains { $0 is TextResultCard })
        XCTAssertTrue(canvas.closeTextCard(), "有卡片时，Esc 只关闭卡片")
        XCTAssertFalse(view.subviews.contains { $0 is TextResultCard })
        XCTAssertNotNil(canvas.selection)
        XCTAssertFalse(canvas.closeTextCard())
    }
}
