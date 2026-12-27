import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class EraseOpacityRegressionTests: XCTestCase {
    func testMixedScaleMaskOnlyDarkensTheDiscardedSourceColumn() throws {
        QuietWindows.install()
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        let screen = try XCTUnwrap(NSScreen.main)
        let left = SelectionView(snapshot: .init(screen: screen, image: SmartEditTests.page(frame.size) {}), canvas: canvas)
        let right = SelectionView(snapshot: .init(screen: screen, image: SmartEditTests.page(.init(width: 400, height: 400)) {}), canvas: canvas)
        left.frame = frame
        right.frame = frame
        right.setBoundsOrigin(.init(x: 200, y: 0))
        canvas.selection = CGRect(x: 100.5, y: 0, width: 260, height: 200)

        for variant in [1, 2] {
            canvas.load([Annotation(tool: .mosaic, color: .black, width: 14,
                                    points: [.init(x: 90, y: 25.25), .init(x: 148.25, y: 174.75)], variant: variant)])
            let image = try XCTUnwrap(left.renderResult())
            let bytes = SmartEditTests.rgba(image).bytes
            // 左屏第一列缺半颗像素，打码处应填黑。其余白色像素贴着框的上下边缘也不能变灰。
            XCTAssertEqual(bytes[200 * image.width * 4], 0)
            for y in [50, 349] {
                let row = (y * image.width + 1) * 4
                XCTAssertTrue(bytes[row..<(row + 95 * 4)].allSatisfy { $0 == 255 }, "样式 \(variant) 第 \(y) 行出现灰边")
            }
        }
    }

    func testOpaqueImageStaysOpaqueAtFractionalEraseEdges() throws {
        QuietWindows.install()
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        let image = SmartEditTests.page(frame.size) {}
        let view = SelectionView(snapshot: .init(screen: try XCTUnwrap(NSScreen.main), image: image, area: frame), canvas: canvas)
        view.frame = frame
        canvas.selection = frame
        let fill = Annotation(tool: .rect, color: .black, width: 1,
                              points: [.init(x: 105, y: 85), .init(x: 140, y: 125)], variant: 1)
        for offset: CGFloat in [0.25, 0.5, 0.75] {
            let erase = Annotation(tool: .mosaic, color: .black, width: 14,
                                   points: [.init(x: 80 + offset, y: 70 + offset), .init(x: 120 - offset, y: 130 - offset)], variant: 2)
            for marks in [[erase], [fill, erase]] {
                canvas.load(marks)
                let result = SmartEditTests.rgba(try XCTUnwrap(view.renderResult())).bytes
                XCTAssertTrue(stride(from: 3, to: result.count, by: 4).allSatisfy { result[$0] == 255 },
                              "擦除边缘出现半透明像素，偏移 \(offset)")
                // 白图的擦除框外缘在首次绘制和缓存重绘时都不应出现灰线。
                for _ in 0..<2 {
                    let layer = SmartEditTests.page(frame.size, background: .clear) { view.draw(view.bounds) }
                    let preview = SmartEditTests.page(frame.size) { NSGraphicsContext.current!.cgContext.draw(layer, in: frame) }
                    let edge = 4 * (100 * image.width + 80)
                    XCTAssertEqual(Int(SmartEditTests.rgba(preview).bytes[edge]), Int(result[edge]), accuracy: 2)
                }
            }
        }
    }
}
