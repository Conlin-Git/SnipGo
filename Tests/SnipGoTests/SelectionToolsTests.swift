import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class SelectionToolsTests: XCTestCase {
    private let limit = CGRect(x: 0, y: 0, width: 1000, height: 800)

    func testRatioIsKeptAndStaysInside() {
        for (title, ratio) in SelectionShape.ratios { if let ratio {
            for end in [CGPoint(x: 700, y: 520), CGPoint(x: 100, y: 90), CGPoint(x: 990, y: 410), CGPoint(x: 0, y: 800), CGPoint(x: 520, y: 0)] {
                let r = AnnotationRenderer.rect(CGPoint(x: 500, y: 400), SelectionShape.corner(from: CGPoint(x: 500, y: 400), to: end, ratio: ratio, in: limit))
                XCTAssertEqual(r.width / r.height, ratio, accuracy: 0.001, title)
                XCTAssertTrue(limit.insetBy(dx: -0.01, dy: -0.01).contains(r), "\(title) \(r)")
            }
            let start = CGRect(x: 200, y: 200, width: 320, height: 320 / ratio).intersection(limit)
            for handle in 0..<8 {
                let r = SelectionShape.locked(start.insetBy(dx: -20, dy: -13), ratio: ratio, handle: handle, in: limit)
                XCTAssertEqual(r.width / r.height, ratio, accuracy: 0.001, "\(title) 节点 \(handle)")
                XCTAssertTrue(limit.insetBy(dx: -0.01, dy: -0.01).contains(r), "\(title) 节点 \(handle) \(r)")
            }
        } }
    }

    func testFixedSizeKeepsTopLeftAndFits() {
        XCTAssertEqual(SelectionShape.resized(CGRect(x: 100, y: 500, width: 50, height: 100), to: CGSize(width: 400, height: 300), in: limit),
                       CGRect(x: 100, y: 300, width: 400, height: 300))
        let large = SelectionShape.resized(CGRect(x: 900, y: 10, width: 50, height: 50), to: CGSize(width: 1920, height: 1080), in: limit)
        XCTAssertTrue(limit.contains(large))
        XCTAssertEqual(large.width / large.height, 16.0 / 9, accuracy: 0.001)
    }

    func testDraggingWithLockedRatio() throws {
        _ = NSApplication.shared
        defer { CaptureCanvas.ratio = nil }
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let image = SmartEditTests.page(CGSize(width: 1000, height: 800)) {}
        let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: image), canvas: canvas)
        let window = NSWindow(contentRect: limit, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, _ flags: NSEvent.ModifierFlags = []) throws {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            switch type { case .leftMouseDown: view.mouseDown(with: e); case .leftMouseDragged: view.mouseDragged(with: e); default: view.mouseUp(with: e) }
        }
        CaptureCanvas.ratio = 16.0 / 9
        try send(.leftMouseDown, 100, 700); try send(.leftMouseDragged, 420, 600); try send(.leftMouseUp, 420, 600)
        XCTAssertEqual(canvas.selection, CGRect(x: 100, y: 520, width: 320, height: 180))
        canvas.selection = nil
        try send(.leftMouseDown, 100, 700); try send(.leftMouseDragged, 300, 650, .shift); try send(.leftMouseUp, 300, 650, .shift)
        XCTAssertEqual(canvas.selection, CGRect(x: 100, y: 500, width: 200, height: 200), "按住 ⇧ 为正方形")
    }

    func testElementLevelsGrowToWindow() {
        let window = CGRect(x: 0, y: 0, width: 800, height: 600)
        let button = CGRect(x: 10, y: 10, width: 80, height: 24), row = CGRect(x: 0, y: 0, width: 400, height: 44)
        let levels = ElementPicker.levels([CGRect(x: 20, y: 14, width: 3, height: 3), button, button.insetBy(dx: -0.2, dy: -0.1), row,
                                           CGRect(x: -50, y: -50, width: 1000, height: 900), window], window: window)
        XCTAssertEqual(levels, [button, row, window])
        XCTAssertEqual(ElementPicker.levels([], window: window), [window], "拿不到控件时仍可选窗口")
    }

    func testJoiningImages() throws {
        let red = SmartEditTests.page(CGSize(width: 200, height: 100), background: .red) {}, blue = SmartEditTests.page(CGSize(width: 100, height: 100), background: .blue) {}
        let tall = try XCTUnwrap(ImageCompose.join([red, blue], vertical: true))
        XCTAssertEqual([tall.width, tall.height], [100, 150], "宽度按最小的对齐")
        let (width, bytes) = SmartEditTests.rgba(tall)
        XCTAssertGreaterThan(bytes[(10 * width + 50) * 4], 200, "先选的在上面")
        XCTAssertGreaterThan(bytes[(140 * width + 50) * 4 + 2], 200)
        let wide = try XCTUnwrap(ImageCompose.join([red, blue], vertical: false))
        XCTAssertEqual([wide.width, wide.height], [300, 100])
        XCTAssertNil(ImageCompose.join([red], vertical: true))
    }

    func testCutoutOfPlainImageFindsNothing() async throws {
        let subject = try? await ImageCompose.cutout(SmartEditTests.page(CGSize(width: 300, height: 200)) {})
        XCTAssertNil(subject ?? nil)
    }

    func testURLsMapToActions() throws {
        func action(_ s: String) throws -> HotKeyAction? { AppDelegate.action(for: try XCTUnwrap(URL(string: s))) }
        for item in HotKeyAction.allCases { XCTAssertEqual(try action("snipgo://\(item.rawValue)"), item) }
        XCTAssertEqual(try action("SNIPGO://fullscreen"), .fullScreen)
        XCTAssertNil(try action("snipgo://quit"))
        XCTAssertNil(try action("https://capture"))
    }
}
