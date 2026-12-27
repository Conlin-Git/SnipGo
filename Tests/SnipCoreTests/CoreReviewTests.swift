import CoreGraphics
import XCTest
@testable import SnipCore

/// 仅使用本地合成的 OCR 框和滚动图像。
final class CoreReviewTests: XCTestCase {
    private func hits(_ a: String, _ b: String) -> [SensitiveText.Hit] {
        let x = Double(a.count * 10)
        return SensitiveText.hits(in: [
            TextFragment(text: a, minX: 0, minY: 0, maxX: x, maxY: 20),
            TextFragment(text: b, minX: x + 4, minY: 0, maxX: x + 4 + Double(b.count * 10), maxY: 20)
        ])
    }

    // 片段内已有空白时，不能让一条号码规则跨过边界，最终漏掉第一个字段。
    func testCardBeforeSSNWithTrailingSpace() {
        let found = hits("4111 1111 1111 1111 ", "078-05-1120")
        XCTAssertEqual(found.map(\.kind), [.bankCard, .idCard])
        XCTAssertEqual(found.flatMap(\.pieces), [
            .init(fragment: 0, characters: 0..<19), .init(fragment: 1, characters: 0..<11)
        ])
    }

    func testTwoPhonesWithTrailingSpace() {
        let found = hits("+44 20 7946 0958 ", "138 0013 8000")
        XCTAssertEqual(found.map(\.kind), [.phone, .phone])
        XCTAssertEqual(found.flatMap(\.pieces), [
            .init(fragment: 0, characters: 0..<16), .init(fragment: 1, characters: 0..<13)
        ])
    }

    func testFourDigitLabelDoesNotStealLastGroupOfCardNumber() {
        for label in ["2026 ", "１２３４\t"] {
            let found = hits(label, "4111 1111 1111 1111")
            XCTAssertEqual(found.map(\.kind), [.bankCard])
            XCTAssertEqual(found.flatMap(\.pieces), [.init(fragment: 1, characters: 0..<19)])
        }
    }

    func testAdjacentNumbersInsideOneOCRFragment() {
        for (first, last) in [("4111 1111 1111 1111", "078-05-1120"), ("+44 20 7946 0958", "138 0013 8000")] {
            for gap in [" ", "\t"] {
                let line = "📋 " + first + gap + last
                XCTAssertEqual(SensitiveText.matches(in: line).map { String(line[$0.range]) }, [first, last])
            }
        }
        let line = "编号 2026 1228 0012 078-05-1120"
        XCTAssertEqual(SensitiveText.matches(in: line).map { String(line[$0.range]) }, ["078-05-1120"])
    }

    // 160 × 360，顶部和底部各 36 行，底栏有一条深色分隔线。
    // 默认每 24 像素一条记录，前后重复，中间 108 像素包含不同的内容。
    private func frame(offset: Int, height: Int = 360, distinct: Range<Int> = 84..<192,
                       pitch: Int = 24) throws -> CGImageFrame {
        let ctx = try XCTUnwrap(CGImage.bitmap(160, height, CGColorSpace(name: CGColorSpace.sRGB)!))
        let base = try XCTUnwrap(ctx.data)
        for y in 0..<height {
            let row = (base + y * ctx.bytesPerRow).assumingMemoryBound(to: UInt32.self)
            if y < 36 || y >= height - 36 {
                row.update(repeating: y == height - 36 ? 0xff222222 : 0xffeeeeee, count: 160)
                continue
            }
            let position = y + offset - 36
            let seed = distinct.contains(position) ? position + 500 : position % pitch
            for x in stride(from: 0, to: 160, by: 10) {
                let shade = UInt32((seed * 71 + x * 13 + x * seed / 19) % 217)
                let tone: UInt32 = position % pitch < 12 && (20...120).contains(x) ? shade : 255
                row.advanced(by: x).update(repeating: 0xff000000 | tone * 0x010101, count: 10)
            }
        }
        return CGImageFrame(try XCTUnwrap(ctx.makeImage()))
    }

    func testFastTableScrollWaitsForDistinctOverlap() throws {
        // 滚动 164 和 212 行后，唯一的编号都已移出，两种步长产生完全相同的画面。
        func table(_ offset: Int) throws -> CGImageFrame {
            try frame(offset: offset, distinct: 106..<182, pitch: 48)
        }
        for distance in [164, 212] {
            let stitcher = ScrollStitcher()
            XCTAssertEqual(stitcher.process(try table(12)), .first)
            XCTAssertEqual(stitcher.process(try table(12 + distance)), .rejected)
            XCTAssertEqual(stitcher.totalHeight, 360)
            XCTAssertEqual(stitcher.process(try table(16)), .appended(4))
        }
    }

    func testTableBounceCannotAddRepeatedRows() throws {
        func table(_ offset: Int) throws -> CGImageFrame {
            try frame(offset: offset, distinct: 90..<198, pitch: 32)
        }
        let first = ScrollStitcher()
        XCTAssertEqual(first.process(try table(150)), .first)
        XCTAssertEqual(first.process(try table(30)), .rejected)
        XCTAssertEqual(first.totalHeight, 360)

        let moving = ScrollStitcher()
        XCTAssertEqual(moving.process(try table(72)), .first)
        XCTAssertEqual(moving.process(try table(76)), .appended(4))
        XCTAssertEqual(moving.process(try table(12)), .rejected)
        XCTAssertEqual(moving.totalHeight, 364)
    }

    func testDistinctMiddleSurvivesRepeatedEdges() throws {
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(try frame(offset: 0)), .first)
        for offset in stride(from: 4, through: 120, by: 4) {
            stitcher.process(try frame(offset: offset))
        }
        let expected = try frame(offset: 0, height: 480)
        let actual = CGImageFrame(try XCTUnwrap(stitcher.compose()))
        XCTAssertEqual(actual.height, expected.height)
        XCTAssertEqual(actual.width, expected.width)
        guard actual.height == expected.height, actual.width == expected.width else { return }
        let same = actual.withBGRA { a, sa in expected.withBGRA { b, sb in
            (0..<expected.height).allSatisfy { memcmp(a + $0 * sa, b + $0 * sb, expected.width * 4) == 0 }
        } }
        XCTAssertTrue(same, "最终长图必须包含所有正文行，且只保留一份底栏")
    }
}
