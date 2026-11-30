import AppKit
import XCTest
@testable import SnipGo

final class RecordingBoundaryTests: XCTestCase {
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
