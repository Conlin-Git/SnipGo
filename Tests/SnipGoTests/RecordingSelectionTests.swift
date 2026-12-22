import AppKit
import ScreenCaptureKit
import XCTest
@testable import SnipGo

final class RecordingSelectionTests: XCTestCase {
    @MainActor
    func testLastRecordingRoundTrip() {
        for value in [LastRecording.full, .region(CGRect(x: 12.5, y: 3, width: 640, height: 360))] { XCTAssertEqual(LastRecording(value.text), value) }
        XCTAssertNil(LastRecording(""))
        XCTAssertEqual(AppDelegate.action(for: URL(string: "snipgo://pauserecord")!), .pauseRecord)
        XCTAssertEqual(Microphone.level(-160), 0)
        XCTAssertEqual(Microphone.level(0), 1)
        XCTAssertEqual(Microphone.level(-25), 0.5, accuracy: 0.001)
    }

    @MainActor
    func testDraggingBetweenOffsetDisplays() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 500, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let snapshot = ScreenSnapshot(screen: screen, image: try XCTUnwrap(bitmap.makeImage()))
        let canvas = CaptureCanvas(mode: .record, windows: [CapturableWindow(id: 7, rect: CGRect(x: -400, y: 300, width: 220, height: 180))])
        defer { canvas.detachViews() }

        func overlay(_ frame: CGRect) -> (NSWindow, SelectionView) {
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            let view = SelectionView(snapshot: snapshot, canvas: canvas)
            window.contentView = view
            view.setBoundsOrigin(frame.origin)
            return (window, view)
        }
        let (leftWindow, left) = overlay(CGRect(x: -500, y: 220, width: 500, height: 400))
        let (rightWindow, right) = overlay(CGRect(x: 0, y: 0, width: 500, height: 400))
        defer { withExtendedLifetime((leftWindow, rightWindow)) {} }

        func drag(_ view: SelectionView, from start: CGPoint, to end: CGPoint) throws {
            func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                                timestamp: 0, windowNumber: try XCTUnwrap(view.window).windowNumber,
                                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            view.mouseDown(with: try event(.leftMouseDown, start))
            view.mouseDragged(with: try event(.leftMouseDragged, end))
            view.mouseUp(with: try event(.leftMouseUp, end))
        }

        let region = CGRect(x: 100, y: 100, width: 200, height: 140)
        right.preselectDefaultRecordRegion()
        XCTAssertEqual(canvas.selection, CGRect(x: 100, y: 110, width: 300, height: 240))
        canvas.selection = region
        left.preselectDefaultRecordRegion()
        XCTAssertEqual(canvas.selection, CGRect(x: -400, y: 330, width: 300, height: 240))
        right.preselectDefaultRecordRegion()
        XCTAssertEqual(canvas.selection, CGRect(x: 100, y: 110, width: 300, height: 240))
        canvas.selection = region
        // 左屏只盖住顶部 20 pt，但横向占 120/200，应胜过右屏的 80/200。
        try drag(right, from: CGPoint(x: 190, y: 190), to: CGPoint(x: -30, y: 190))
        XCTAssertTrue(canvas.recordingTarget?.view === left)
        XCTAssertEqual(canvas.recordingTarget?.localRect, CGRect(x: 380, y: 0, width: 120, height: 20))
        let bar = try XCTUnwrap(left.subviews.compactMap { $0 as? RecordControlBar }.first)
        XCTAssertFalse(bar.isHidden)
        XCTAssertTrue(try XCTUnwrap(right.subviews.compactMap { $0 as? RecordControlBar }.first).isHidden)
        let spanning = canvas.selection
        bar.onCommand?(.fullScreen)
        XCTAssertEqual(canvas.selection, left.bounds)
        bar.onCommand?(.region)
        XCTAssertEqual(canvas.selection, spanning)

        // 从另一块屏幕接手拖动，完整移入左屏后保留选区尺寸。
        try drag(left, from: CGPoint(x: -40, y: 228), to: CGPoint(x: -220, y: 428))
        XCTAssertEqual(canvas.recordingTarget?.localRect, CGRect(x: 200, y: 80, width: 200, height: 140))
        XCTAssertTrue(canvas.recordingTarget?.view === left)

        // 录窗口：先挑窗口，单击选中，范围不能拖动；切回区域时恢复原来的选区
        let region2 = canvas.selection
        bar.onCommand?(.window)
        XCTAssertNil(canvas.selection)
        bar.onCommand?(.record)
        XCTAssertNil(canvas.recordWindow, "没选窗口时不会开始")
        try drag(left, from: CGPoint(x: -300, y: 400), to: CGPoint(x: -250, y: 420))
        XCTAssertEqual(canvas.recordWindow?.id, 7)
        XCTAssertEqual(canvas.selection, CGRect(x: -400, y: 300, width: 220, height: 180))
        try drag(left, from: CGPoint(x: -100, y: 260), to: CGPoint(x: -60, y: 260))
        XCTAssertEqual(canvas.recordWindow?.id, 7, "点空白处保持原来的窗口")
        try XCTUnwrap(left.subviews.compactMap { $0 as? RecordControlBar }.first).onCommand?(.region)
        XCTAssertNil(canvas.recordWindow)
        XCTAssertEqual(canvas.selection, region2)

        // 沿用上次的范围；放不进这块屏幕时用默认大小
        right.preselectDefaultRecordRegion(last: .region(CGRect(x: 20, y: 30, width: 100, height: 90)))
        XCTAssertEqual(canvas.selection, CGRect(x: 20, y: 30, width: 100, height: 90))
        right.preselectDefaultRecordRegion(last: .region(CGRect(x: 20, y: 30, width: 900, height: 90)))
        XCTAssertEqual(canvas.selection, CGRect(x: 100, y: 110, width: 300, height: 240))
        right.preselectDefaultRecordRegion(last: .full)
        XCTAssertEqual(canvas.selection, right.bounds)
        XCTAssertTrue(canvas.recordFullScreen)
        canvas.recordFullScreen = false

        canvas.selection = CGRect(x: -100, y: 100, width: 200, height: 140)
        XCTAssertTrue(canvas.recordingTarget?.view === right) // 等宽时取重叠更高的屏幕
        canvas.selection = CGRect(x: -200, y: 0, width: 200, height: 220)
        XCTAssertNil(canvas.recordingTarget) // 仅接触屏幕边缘
    }
}
