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
        _ = NSApplication.shared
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
}

@MainActor
final class ShortcutRecorderTests: XCTestCase {
    func testLeavingWindowEndsRecording() throws {
        _ = NSApplication.shared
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
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let snapshot = ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), display: try XCTUnwrap(content.displays.first),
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
