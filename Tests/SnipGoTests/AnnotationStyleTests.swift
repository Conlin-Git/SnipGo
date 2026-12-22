import AppKit
import ScreenCaptureKit
import XCTest
@testable import SnipGo

private final class StyleTestWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override func makeKeyAndOrderFront(_ sender: Any?) {}
}

@MainActor
private final class SelectionRecorder: SelectionViewDelegate {
    var selected = 0
    var commands: [ToolbarCommand] = []
    func selectionViewDidBegin(_ view: SelectionView) {}
    func selectionViewDidSelect(_ view: SelectionView) { selected += 1 }
    func selectionView(_ view: SelectionView, perform command: ToolbarCommand) { commands.append(command) }
}

final class AnnotationStyleTests: XCTestCase {
    func testPaletteRoundTripAndCustomSlot() throws {
        for (i, color) in AnnotationPalette.colors.enumerated() {
            XCTAssertEqual(AnnotationPalette.index(of: color), i)
            XCTAssertEqual(AnnotationPalette.hex(try XCTUnwrap(AnnotationPalette.color(hex: AnnotationPalette.hex(color)))), AnnotationPalette.hex(color))
        }
        XCTAssertEqual(AnnotationPalette.index(of: NSColor(srgbRed: 0.1, green: 0.2, blue: 0.3, alpha: 1)), AnnotationPalette.customIndex)
        XCTAssertNil(AnnotationPalette.color(hex: "123456"))
        XCTAssertNil(AnnotationPalette.color(hex: "#12"))
        for tool in AnnotationTool.allCases { XCTAssertEqual(AnnotationPalette.sizes(for: tool).count, 3) }
    }

    func testResizingKeepsOppositePointFixed() {
        // 从右上往左下画的矩形，控制点仍按左下、右下、右上、左上排列
        let rect = Annotation(tool: .rect, color: .red, width: 4, points: [CGPoint(x: 90, y: 80), CGPoint(x: 10, y: 20)])
        XCTAssertEqual(rect.handles, [CGPoint(x: 10, y: 20), CGPoint(x: 90, y: 20), CGPoint(x: 90, y: 80), CGPoint(x: 10, y: 80)])
        let resized = rect.resized(handle: 1, to: CGPoint(x: 120, y: 5))
        XCTAssertEqual(AnnotationRenderer.rect(resized.points[0], resized.points[1]), CGRect(x: 10, y: 5, width: 110, height: 75))

        let arrow = Annotation(tool: .arrow, color: .red, width: 4, points: [.zero, CGPoint(x: 50, y: 50)])
        XCTAssertEqual(arrow.resized(handle: 0, to: CGPoint(x: 5, y: 9)).points, [CGPoint(x: 5, y: 9), CGPoint(x: 50, y: 50)])
        XCTAssertEqual(arrow.resized(handle: 1, to: CGPoint(x: 5, y: 9)).points, [.zero, CGPoint(x: 5, y: 9)])
        XCTAssertTrue(Annotation(tool: .pen, color: .red, width: 4, points: [.zero, CGPoint(x: 9, y: 9)]).handles.isEmpty)
    }

    @MainActor
    func testRestylingKeepsSelectionAndMergesContinuousChanges() {
        let canvas = CaptureCanvas(mode: .screenshot)
        canvas.changeAnnotations { $0.append(Annotation(tool: .rect, color: .red, width: 4, points: [.zero, CGPoint(x: 40, y: 40)])) }
        canvas.selectedIndex = 0
        canvas.restyleSelected { $0.size = 7 }
        XCTAssertEqual(canvas.selectedIndex, 0)
        for step in 1...5 { canvas.restyleSelected(continuous: true) { $0.color = NSColor(srgbRed: 0, green: 0, blue: CGFloat(step) / 5, alpha: 1) } }
        XCTAssertEqual(AnnotationPalette.hex(canvas.annotations[0].color), "#0000FF")
        canvas.undoAnnotationChange()   // 一次撤销整段取色
        XCTAssertEqual(canvas.annotations[0].color, .red)
        XCTAssertEqual(canvas.annotations[0].width, 7)
        canvas.undoAnnotationChange()
        XCTAssertEqual(canvas.annotations[0].width, 4)
        canvas.selectedIndex = 0
        canvas.restyleSelected { $0.size = 4 }   // 没有变化时不占用撤销步骤
        canvas.undoAnnotationChange()
        XCTAssertTrue(canvas.annotations.isEmpty)
    }

    @MainActor
    func testDraggingHandleAndClickingWindow() async throws {
        _ = NSApplication.shared
        let (window, view, canvas) = try await makeView(windows: [CapturableWindow(id: 0, rect: CGRect(x: 40, y: 40, width: 300, height: 200))])
        defer { canvas.detachViews(); withExtendedLifetime(window) {} }
        let recorder = SelectionRecorder()
        view.delegate = recorder

        // 单击窗口得到选区，并触发一次后续动作
        canvas.hoverRect = canvas.windows[0].rect
        try drag(view, from: CGPoint(x: 100, y: 100), to: CGPoint(x: 100, y: 100))
        XCTAssertEqual(canvas.selection, canvas.windows[0].rect)
        XCTAssertEqual(recorder.selected, 1)

        canvas.changeAnnotations { $0.append(Annotation(tool: .rect, color: .red, width: 4, points: [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 160)])) }
        try drag(view, from: CGPoint(x: 150, y: 100), to: CGPoint(x: 150, y: 100))   // 点边框选中
        XCTAssertEqual(canvas.selectedIndex, 0)
        try drag(view, from: CGPoint(x: 200, y: 160), to: CGPoint(x: 900, y: 220))   // 拖右上角，超出选区时停在边上
        let points = canvas.annotations[0].points
        XCTAssertEqual(AnnotationRenderer.rect(points[0], points[1]), CGRect(x: 100, y: 100, width: 240, height: 120))
        XCTAssertEqual(canvas.selectedIndex, 0)
        try drag(view, from: CGPoint(x: 160, y: 100), to: CGPoint(x: 170, y: 110))   // 移动后保持选中
        XCTAssertEqual(canvas.selectedIndex, 0)
        XCTAssertEqual(canvas.selection, canvas.windows[0].rect)
        XCTAssertEqual(recorder.selected, 1)

        try drag(view, from: CGPoint(x: 60, y: 200), to: CGPoint(x: 60, y: 200))     // 点空白处取消选中
        XCTAssertNil(canvas.selectedIndex)
    }

    @MainActor
    func testStyleChangesWhileEditingExistingTextAreKept() async throws {
        _ = NSApplication.shared
        let saved = (AppSettings.annotationColorIndex, AppSettings.annotationSize)
        defer { (AppSettings.annotationColorIndex, AppSettings.annotationSize) = saved }
        let (window, view, canvas) = try await makeView(windows: [])
        defer { canvas.detachViews(); withExtendedLifetime(window) {} }
        canvas.selection = CGRect(x: 40, y: 100, width: 400, height: 280)
        canvas.changeAnnotations { $0.append(Annotation(tool: .text, color: AnnotationPalette.colors[0], width: 0, points: [CGPoint(x: 100, y: 300)], text: "hello", fontSize: 22)) }
        canvas.refreshBars()
        try drag(view, from: CGPoint(x: 110, y: 290), to: CGPoint(x: 110, y: 290))
        XCTAssertTrue(canvas.hasPendingText)
        let bar = try XCTUnwrap(view.subviews.compactMap { $0 as? StyleBarView }.first)
        bar.onCommand?(.color(4))
        bar.onCommand?(.size(2))
        canvas.commitPendingText()
        XCTAssertEqual(AnnotationPalette.index(of: canvas.annotations[0].color), 4)
        XCTAssertEqual(canvas.annotations[0].fontSize, 32)
        XCTAssertEqual(canvas.annotations[0].text, "hello")
    }

    @MainActor
    func testRestoringSelectionClipsToVisibleScreens() async throws {
        _ = NSApplication.shared
        let (window, view, canvas) = try await makeView(windows: [])
        defer { canvas.detachViews(); withExtendedLifetime(window) {} }
        XCTAssertTrue(view.restore(CGRect(x: 400, y: 300, width: 400, height: 400)))
        XCTAssertEqual(canvas.selection, CGRect(x: 400, y: 300, width: 100, height: 100))
        XCTAssertFalse(view.restore(CGRect(x: 2000, y: 0, width: 100, height: 100)))
    }

    func testNewActionsHaveNoDefaultShortcut() {
        let preset = HotKeyAction.allCases.filter { $0.defaultShortcut != nil }
        XCTAssertEqual(Set(preset), [.capture, .recent, .record])
        XCTAssertEqual(HotKeyAction.capture.defaultsKey, "hotKey.capture")
        XCTAssertEqual(HotKeyAction.record.defaultsKey, "hotKey.record")
        XCTAssertEqual(HotKeyAction.recent.defaultsKey, "hotKey.recent")
        XCTAssertEqual(Set(HotKeyAction.allCases.map(\.defaultsKey)).count, HotKeyAction.allCases.count)
    }

    @MainActor
    private func makeView(windows: [CapturableWindow]) async throws -> (NSWindow, SelectionView, CaptureCanvas) {
        let content = try await SCShareableContent.currentProcess
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 500, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let snapshot = ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), display: try XCTUnwrap(content.displays.first),
                                      image: try XCTUnwrap(bitmap.makeImage()))
        let canvas = CaptureCanvas(mode: .screenshot, windows: windows)
        let window = StyleTestWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        let view = SelectionView(snapshot: snapshot, canvas: canvas)
        window.contentView = view
        return (window, view, canvas)
    }

    @MainActor
    private func drag(_ view: SelectionView, from start: CGPoint, to end: CGPoint) throws {
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                                             windowNumber: try XCTUnwrap(view.window).windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, start))
        if start != end { view.mouseDragged(with: try event(.leftMouseDragged, end)) }
        view.mouseUp(with: try event(.leftMouseUp, end))
    }
}
