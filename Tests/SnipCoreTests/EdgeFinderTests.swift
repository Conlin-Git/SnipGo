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

extension EdgeFinderTests {
    func testStrongEdgesAttractTheSelection() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        ctx.setFillColor(CGColor(gray: 0.7, alpha: 1)); ctx.fill(CGRect(x: 60, y: 200 - 160, width: 150, height: 120))   // 像素 y 40..<160
        for i in 0..<4 { ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(x: 100, y: 200 - 60 - i * 30, width: 1, height: 6)) }   // 零碎的短线，像文字笔画
        let finder = try XCTUnwrap(EdgeFinder(try XCTUnwrap(ctx.makeImage())))
        XCTAssertEqual(finder.edge(near: 56, vertical: true, span: 38..<163, reach: 8), 60)
        XCTAssertEqual(finder.edge(near: 214, vertical: true, span: 38..<163, reach: 8), 210)
        XCTAssertEqual(finder.edge(near: 45, vertical: false, span: 55..<215, reach: 8), 40)
        XCTAssertNil(finder.edge(near: 100, vertical: true, span: 38..<163, reach: 8), "文字笔画不算边界")
        XCTAssertNil(finder.edge(near: 40, vertical: true, span: 38..<163, reach: 8), "太远的不吸")
        XCTAssertNil(finder.edge(near: 60, vertical: true, span: 50..<60, reach: 8), "太短的选区不判断")
    }

    /// 选区伸出画面、只有一行一列的图、不合理的范围都只是找不到，不能崩溃
    func testEdgesOutsideTheImage() throws {
        func image(_ w: Int, _ h: Int) throws -> CGImage {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
            return try XCTUnwrap(ctx.makeImage())
        }
        let finder = try XCTUnwrap(EdgeFinder(image(100, 60)))
        XCTAssertEqual(finder.edge(near: 52, vertical: true, span: 0..<60, reach: 4), 50)
        for near in [-500, -9, 109, 500] { XCTAssertNil(finder.edge(near: near, vertical: true, span: 0..<60, reach: 8), "\(near)") }
        XCTAssertNil(finder.edge(near: 52, vertical: true, span: 0..<60, reach: -1))
        XCTAssertEqual(finder.edge(near: 50, vertical: true, span: 0..<60, reach: -1), 50)
        XCTAssertNil(finder.edge(near: 52, vertical: true, span: 200..<300, reach: 8))
        XCTAssertNil(try XCTUnwrap(EdgeFinder(image(1, 60))).edge(near: 0, vertical: true, span: 0..<60, reach: 8))
        XCTAssertNil(try XCTUnwrap(EdgeFinder(image(60, 1))).edge(near: 0, vertical: false, span: 0..<60, reach: 8))
    }
}
