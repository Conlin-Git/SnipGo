import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class MagnifierConsistencyReviewTests: XCTestCase {
    func testMagnifierOutOfSourcePreviewMatchesExport() throws {
        QuietWindows.install()
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        let source = SmartEditTests.page(frame.size, background: .white) {
            NSColor.red.setFill()
            CGRect(x: 10, y: 90, width: 18, height: 20).fill()
        }
        let editor = SelectionView(snapshot: .init(screen: try XCTUnwrap(NSScreen.main), image: source, area: frame), canvas: canvas)
        editor.frame = frame
        canvas.selection = frame
        // 原先 400×200，左侧裁去 200 像素，历史重开后镜心移到新画布以外。
        let lens = Annotation(tool: .magnifier, color: .black, width: 2,
                              points: [CGPoint(x: -160, y: 10), CGPoint(x: 60, y: 190)])
        canvas.load([lens])
        func rgb(_ images: [CGImage]) -> [UInt8] {
            let joined = SmartEditTests.page(frame.size) {
                let context = NSGraphicsContext.current!.cgContext
                context.setFillColor(CGColor(gray: 0.16, alpha: 1))
                context.fill(frame)
                for image in images { context.draw(image, in: frame) }
            }
            let i = 4 * (100 * 200 + 20)
            return Array(SmartEditTests.rgba(joined).bytes[i..<(i + 3)])
        }
        let expected = rgb([try XCTUnwrap(editor.renderResult())])
        for _ in 0..<2 {
            let layer = SmartEditTests.page(frame.size, background: .clear) { editor.draw(editor.bounds) }
            let seen = rgb([source, layer])
            XCTAssertEqual(seen, expected, "编辑器显示灰色区域，导出却能看见红色底图")
        }
    }
}
