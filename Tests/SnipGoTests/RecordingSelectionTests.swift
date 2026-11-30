import AppKit
import ScreenCaptureKit
import XCTest
@testable import SnipGo

final class RecordingSelectionTests: XCTestCase {
    @MainActor
    func testDraggingBetweenOffsetDisplays() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try XCTUnwrap(NSScreen.main)
        let display = try XCTUnwrap(content.displays.first)
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 500, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let snapshot = ScreenSnapshot(screen: screen, display: display, image: try XCTUnwrap(bitmap.makeImage()))
        let canvas = CaptureCanvas(mode: .record, windowRects: [])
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

        canvas.selection = CGRect(x: -100, y: 100, width: 200, height: 140)
        XCTAssertTrue(canvas.recordingTarget?.view === right) // 等宽时取重叠更高的屏幕
        canvas.selection = CGRect(x: -200, y: 0, width: 200, height: 220)
        XCTAssertNil(canvas.recordingTarget) // 仅接触屏幕边缘
    }
}
