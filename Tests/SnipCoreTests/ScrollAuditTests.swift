import CoreGraphics
import XCTest
@testable import SnipCore

final class ScrollAuditTests: XCTestCase {
    // 文档按绝对行号生成。吸底工具条只占视口，不能把它的背景当作新正文接上。
    private func frame(_ offset: Int, height: Int = 720, footer: Int, table: Bool = false,
                       body: ((Int, Int, UInt32) -> UInt32)? = nil) throws -> CGImageFrame {
        let width = 320
        let bitmap = try XCTUnwrap(CGImage.bitmap(width, height, CGColorSpace(name: CGColorSpace.sRGB)!))
        let base = try XCTUnwrap(bitmap.data)
        for row in 0..<height {
            let pixels = (base + row * bitmap.bytesPerRow).assumingMemoryBound(to: UInt32.self)
            var seed = UInt64(row + offset)
            for x in stride(from: 0, to: width, by: 10) {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                var luma = UInt32((seed >> 33) % 233)
                if table {
                    // 每条记录相隔 48 行，仅左边的编号不同。
                    let line = (row + offset) % 48
                    if line >= 18 || !(30..<220).contains(x) { luma = 255 }
                    else if x >= 80 { luma = UInt32((x + line) * 17 % 204) }
                }
                if let body { luma = body(row + offset, x, luma) }
                if row >= height - footer {
                    let button = x % 80 >= 10 && row >= height - footer + 8 && row < height - 8
                    luma = button ? 70 : (row == height - footer ? 60 : 224)
                }
                var pixel = 0xff000000 | luma * 0x010101
                memset_pattern4(pixels + x, &pixel, 10 * 4)
            }
        }
        return CGImageFrame(try XCTUnwrap(bitmap.makeImage()))
    }

    private func verifyScroll(step: Int, footer: Int, appearsAt: Int, table: Bool = false) throws {
        let stitcher = ScrollStitcher()
        let height = table ? 480 : 720
        for offset in stride(from: 0, through: 120, by: step) {
            let view = try frame(offset, height: height, footer: offset >= appearsAt ? footer : 0, table: table)
            let result = stitcher.process(view)
            if table {
                // 允许等下一帧再接，不允许多拼几条记录。
                XCTAssertLessThanOrEqual(stitcher.totalHeight, height + offset)
            } else {
                XCTAssertEqual(result, offset == 0 ? .first : .appended(step))
            }
        }
        let expected = try frame(0, height: height + 120, footer: footer, table: table)
        try assertOutput(stitcher, matches: expected)
    }

    private func assertOutput(_ stitcher: ScrollStitcher, matches expected: CGImageFrame) throws {
        let actual = CGImageFrame(try XCTUnwrap(stitcher.compose()))
        XCTAssertEqual(actual.height, expected.height)
        guard actual.height == expected.height else { return }
        let wrongRows = actual.withBGRA { a, aStride in
            expected.withBGRA { b, bStride in
                (0..<actual.height).filter { memcmp(a + $0 * aStride, b + $0 * bStride, actual.width * 4) != 0 }
            }
        }
        XCTAssertEqual(wrongRows.count, 0, "首处正文错位在第 \(wrongRows.first ?? -1) 行")
    }

    func testFooterAppearingDuringSlowScrollDoesNotReplaceBody() throws {
        try verifyScroll(step: 2, footer: 44, appearsAt: 20)
    }

    func testFlatBottomBorderStaysAtEndOnly() throws {
        try verifyScroll(step: 20, footer: 4, appearsAt: 0)
    }

    func testNewFooterDoesNotRepeatTableRecords() throws {
        try verifyScroll(step: 20, footer: 44, appearsAt: 20, table: true)
    }

    func testScrollingOneRecordDoesNotPinEmptyTableRows() throws {
        // 首对帧底部只有空表格，每滚动一条记录，横线仍留在同一位置。
        func table(_ offset: Int, height: Int = 480) throws -> CGImageFrame {
            try frame(offset, height: height, footer: 0) { y, x, luma in
                if y % 32 == 0 { return 210 }
                if (340..<700).contains(y) { return 255 }
                return (6..<22).contains(y % 32) && (30..<230).contains(x) ? luma : 255
            }
        }
        let stitcher = ScrollStitcher()
        for y in stride(from: 0, through: 512, by: 32) {
            XCTAssertEqual(stitcher.process(try table(y)), y == 0 ? .first : .appended(32))
            XCTAssertEqual(stitcher.fixedBottom, 0)
        }
        try assertOutput(stitcher, matches: table(0, height: 480 + 512))
    }

    func testSteadyScrollThroughTableWithAlmostNoTextInOverlap() throws {
        for lower in [680, 750] {
            func table(_ offset: Int, height: Int = 480) throws -> CGImageFrame {
                try frame(offset, height: height, footer: 0) { y, x, luma in
                    if y % 60 == 0 { return 210 }
                    if (300..<lower).contains(y) { return 255 }
                    return (6..<22).contains(y % 60) && (30..<230).contains(x) ? luma : 255
                }
            }
            let stitcher = ScrollStitcher()
            for y in stride(from: 0, through: 660, by: 60) {
                XCTAssertEqual(stitcher.process(try table(y)), y == 0 ? .first : .appended(60))
                XCTAssertEqual(stitcher.process(try table(y)), .unchanged)
            }
            try assertOutput(stitcher, matches: table(0, height: 480 + 660))
            // 没有连续滚动依据时，不从单独一幅空表格推测步长。
            let fresh = ScrollStitcher()
            XCTAssertEqual(fresh.process(try table(240)), .first)
            XCTAssertEqual(fresh.process(try table(300)), .rejected)
        }
    }

    func testChangingIndicatorDoesNotRejectCorrectTableScroll() throws {
        // 一列里的状态标记滚动时变色，编号仍能准确区分相隔三条记录的候选位移。
        func table(_ offset: Int, height: Int = 480) throws -> CGImageFrame {
            try frame(offset, height: height, footer: 0, table: true) { y, x, luma in
                if x == 270, (258..<290).contains(y) { return offset == 0 ? 35 : 144 }
                return luma
            }
        }
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(try table(0)), .first)
        XCTAssertEqual(stitcher.process(try table(156)), .appended(156))
        try assertOutput(stitcher, matches: table(0, height: 480 + 156))
    }
}
