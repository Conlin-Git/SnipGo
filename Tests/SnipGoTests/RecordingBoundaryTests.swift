import AppKit
import ScreenCaptureKit
import XCTest
@testable import SnipGo

final class RecordingBoundaryTests: XCTestCase {
    @MainActor
    func testSessionShowsMasksBeforeAsyncStartupAndRemovesThemOnStop() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let content = try await SCShareableContent.currentProcess
        let display = try XCTUnwrap(content.displays.first { $0.displayID == ScreenSnapshotter.displayID(of: screen) })
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let snapshot = ScreenSnapshot(screen: screen, display: display, image: try XCTUnwrap(bitmap.makeImage()))
        RecordingSession.start(snapshot: snapshot, rect: CGRect(x: 10, y: 10, width: 100, height: 80))
        let panels = NSApp.windows.compactMap { $0 as? RecordingBoundary }.filter(\.isVisible)
        XCTAssertEqual(panels.count, NSScreen.screens.count)
        for panel in panels {
            XCTAssertTrue(panel.isOnActiveSpace)
            XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllApplications))
        }
        let delegate = AppDelegate()
        XCTAssertTrue(delegate.handleEscape())
        for _ in 0..<100 where RecordingSession.isRecording {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(RecordingSession.isRecording)
        XCTAssertFalse(panels.contains(where: \.isVisible))
        XCTAssertFalse(delegate.handleEscape())
    }

    @MainActor
    func testCompositedWindowKeepsTheCutoutTransparent() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let panel = RecordingBoundary(screen: screen, localRect: CGRect(x: 16, y: 16, width: 32, height: 32))
        defer { panel.close() }
        panel.setFrame(CGRect(origin: screen.visibleFrame.origin, size: CGSize(width: 64, height: 64)), display: true)
        panel.orderFrontRegardless()
        let content = try await SCShareableContent.currentProcess
        let window = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(panel.windowNumber) })
        let config = SCStreamConfiguration()
        config.width = 64
        config.height = 64
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                               configuration: config)
        let pixels = NSBitmapImageRep(cgImage: image)
        XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 32, y: 32)).alphaComponent, 0, accuracy: 0.02)
        XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 8, y: 32)).alphaComponent, 0.4, accuracy: 0.03)
    }

    @MainActor
    func testMaskLeavesOnlyTheRecordedRegionClear() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let region = CGRect(x: 12, y: 16, width: 32, height: 20)
        for cutout in [region, nil, CGRect(origin: .zero, size: screen.frame.size)] {
            let panel = RecordingBoundary(screen: screen, localRect: cutout)
            defer { panel.close() }
            XCTAssertEqual(panel.frame, screen.frame)
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertFalse(panel.canBecomeMain)
            XCTAssertLessThan(panel.level.rawValue, NSWindow.Level.mainMenu.rawValue)

            let view = try XCTUnwrap(panel.contentView)
            // 只取左下角的 64 × 64 pt，同时抽查开孔内、开孔外及全屏模式。
            let bitmap = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                                 bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
            view.draw(CGRect(x: 0, y: 0, width: 64, height: 64))
            NSGraphicsContext.restoreGraphicsState()
            let pixels = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
            for (x, y) in [(5, 5), (25, 25), (52, 25), (25, 48)] {
                let isClear = cutout?.contains(CGPoint(x: x, y: y)) == true
                XCTAssertEqual(Int(pixels[(63 - y) * 256 + x * 4 + 3]), isClear ? 0 : 102, accuracy: 1)
            }
        }
    }
}
