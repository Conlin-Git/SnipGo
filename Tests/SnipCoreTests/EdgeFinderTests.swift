import CoreGraphics
import XCTest
@testable import SnipCore

final class EdgeFinderTests: XCTestCase {
    /// 白底上两个方块：左 (40,30) 100×60，右 (200,30) 80×60；坐标左上角为原点
    private func page() throws -> EdgeFinder {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        func fill(_ r: CGRect, _ gray: CGFloat) { ctx.setFillColor(CGColor(gray: gray, alpha: 1)); ctx.fill(CGRect(x: r.minX, y: 200 - r.maxY, width: r.width, height: r.height)) }
        fill(CGRect(x: 0, y: 0, width: 400, height: 200), 1)
        fill(CGRect(x: 40, y: 30, width: 100, height: 60), 0.3)
        fill(CGRect(x: 200, y: 30, width: 80, height: 60), 0.98)      // 和底色只差一点点
        return try XCTUnwrap(EdgeFinder(try XCTUnwrap(ctx.makeImage())))
    }

    func testGapsStopAtEdges() throws {
        let finder = try page()
        let inside = finder.gap(atX: 90, y: 50)
        XCTAssertEqual(inside.x, 40..<140)
        XCTAssertEqual(inside.y, 30..<90)
        let between = finder.gap(atX: 160, y: 50)
        XCTAssertEqual(between.x, 140..<400, "很浅的方块按默认灵敏度算同一种颜色")
        XCTAssertEqual(finder.gap(atX: 160, y: 50, tolerance: 2).x, 140..<200, "灵敏度调高后能分清")
        XCTAssertEqual(between.y, 0..<200)
        XCTAssertEqual(finder.gap(atX: -5, y: 999).x, 0..<400, "超出画面时取最近的点")
    }

    func testFrameShrinksToContent() throws {
        let finder = try page()
        XCTAssertEqual(finder.content(in: CGRect(x: 20, y: 10, width: 140, height: 120)), CGRect(x: 40, y: 30, width: 100, height: 60))
        XCTAssertNil(finder.content(in: CGRect(x: 10, y: 120, width: 200, height: 60)), "空白处没有内容")
        XCTAssertEqual(finder.content(in: CGRect(x: 30, y: 20, width: 260, height: 80), tolerance: 2), CGRect(x: 40, y: 30, width: 240, height: 60))
    }
}
