import CoreGraphics
import XCTest
@testable import SnipCore

final class CoreDeepAuditTests: XCTestCase {
    func testNumericCodeAndFollowingFieldBothRemainMasked() {
        let code = String(repeating: "１", count: 6)
        for separator in [",", ";", ":", "!", "?", "|", "/"] {
            let undivided = "验证码：" + code + separator + "1234"
            XCTAssertEqual(SensitiveText.matches(in: undivided).first?.range.upperBound, undivided.endIndex)
            for field in ["138 0013 8000", "(415) 555-2671", "+86 138 0013 8000",
                          "4111 1111 1111 1111", "11010519491231002X"] {
                let line = "📋 验证码：" + code + separator + field
                let matches = SensitiveText.matches(in: line)
                XCTAssertEqual(matches.map { String(line[$0.range]) }, [code, field], separator)
            }
        }
    }

    func testGroupedPhoneNextToCardDoesNotLeaveLastDigitsUnmasked() {
        for phone in ["138 0013 8000", "010-12345678", "(415) 555-2671", "+1 (415) 555-2671"] {
            for separator in [" ", "\t"] {
                let card = "4111 1111 1111 1111"
                let line = phone + separator + card
                let matches = SensitiveText.matches(in: line)
                XCTAssertEqual(matches.map(\.kind), [.phone, .bankCard])
                XCTAssertEqual(matches.map { String(line[$0.range]) }, [phone, card])
            }
        }
    }

    func testTouchingFragmentsKeepSplitLabelsAndOriginalSpaces() {
        for label in ["验证码：", ""] {
            let line = label + (label.isEmpty ? "+1 (415) 555-2671" : String(repeating: "1", count: 6))
            for split in 1..<line.count {
                let x = Double(split * 10)
                let fragments = [
                    TextFragment(text: String(line.prefix(split)), minX: 0, minY: 0, maxX: x, maxY: 20),
                    TextFragment(text: String(line.dropFirst(split)), minX: x + 1, minY: 0, maxX: Double(line.count * 10 + 1), maxY: 20)
                ]
                let hits = SensitiveText.hits(in: fragments)
                let positions = hits.flatMap(\.pieces).flatMap { piece in
                    piece.characters.map { $0 + (piece.fragment == 0 ? 0 : split) }
                }
                XCTAssertEqual(positions, Array(label.count..<line.count), "断点 \(split)")
            }
        }
    }

    // 绝对行号生成正文，遮在视口上的纯色条没有分隔线。高度正确时仍要比对像素。
    private func frame(_ offset: Int, height: Int = 240, footer: Int = 0, shade: UInt32 = 255,
                       whiteRows: Range<Int> = 0..<0) throws -> CGImageFrame {
        let context = try XCTUnwrap(CGImage.bitmap(160, height, CGColorSpace(name: CGColorSpace.sRGB)!))
        let data = try XCTUnwrap(context.data)
        for y in 0..<height {
            let row = (data + y * context.bytesPerRow).assumingMemoryBound(to: UInt32.self)
            for x in 0..<160 {
                let line = y + offset
                let value = UInt32((line * 71 + x * 13 + x * line / 19) % 217)
                let tone = y >= height - footer ? shade : whiteRows.contains(line) ? 255 : value
                row[x] = 0xff000000 | tone * 0x010101
            }
        }
        return CGImageFrame(try XCTUnwrap(context.makeImage()))
    }

    private func assertImage(_ stitcher: ScrollStitcher, equals expected: CGImageFrame) throws {
        let output = CGImageFrame(try XCTUnwrap(stitcher.compose()))
        XCTAssertEqual(output.height, expected.height)
        XCTAssertEqual(output.width, expected.width)
        guard output.height == expected.height, output.width == expected.width else { return }
        let allRowsMatch = output.withBGRA { a, sa in expected.withBGRA { b, sb in
            (0..<output.height).allSatisfy { memcmp(a + $0 * sa, b + $0 * sb, output.width * 4) == 0 }
        } }
        XCTAssertTrue(allRowsMatch)
    }

    func testSolidFooterDoesNotReplaceBodyDuringSlowScroll() throws {
        for shade: UInt32 in [255, 238] {
            for appears in [0, 20] {
                let stitcher = ScrollStitcher()
                for offset in stride(from: 0, through: 60, by: 2) {
                    stitcher.process(try frame(offset, footer: offset >= appears ? 24 : 0, shade: shade))
                }
                XCTAssertEqual(stitcher.fixedBottom, 24)
                try assertImage(stitcher, equals: frame(0, height: 300, footer: 24, shade: shade))
            }
        }
    }

    func testDocumentWhitespaceIsNotAStickyFooter() throws {
        let blank = 190..<280
        let stitcher = ScrollStitcher()
        for offset in stride(from: 0, through: 100, by: 10) {
            stitcher.process(try frame(offset, whiteRows: blank))
            XCTAssertEqual(stitcher.fixedBottom, 0)
        }
        try assertImage(stitcher, equals: frame(0, height: 340, whiteRows: blank))

        let still = ScrollStitcher()
        let white = try frame(0, whiteRows: 0..<240)
        XCTAssertEqual(still.process(white), .first)
        XCTAssertEqual(still.process(white), .unchanged)
        XCTAssertEqual(still.totalHeight, 240)
    }

    func testSingleFrameSolidFooterIsReplacedByRevealedBody() throws {
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(try frame(0)), .first)
        XCTAssertEqual(stitcher.process(try frame(40, footer: 24, shade: 238)), .appended(40))
        XCTAssertEqual(stitcher.process(try frame(80)), .appended(40))
        XCTAssertEqual(stitcher.fixedBottom, 0)
        try assertImage(stitcher, equals: frame(0, height: 320))
    }

    func testLocalMotionAboveStationaryTextIsNotNewContent() throws {
        // 中间只有 144 行在动，底下还有一行完全静止的文字。
        func image(_ offset: Int) throws -> CGImageFrame {
            let ctx = try XCTUnwrap(CGImage.bitmap(320, 360, CGColorSpace(name: CGColorSpace.sRGB)!))
            let data = try XCTUnwrap(ctx.data)
            for y in 0..<360 {
                let row = (data + y * ctx.bytesPerRow).assumingMemoryBound(to: UInt32.self)
                let position = (90..<234).contains(y) ? y + offset : y
                var seed = UInt64(position)
                for x in stride(from: 0, to: 320, by: 10) {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    var tone: UInt32 = 255
                    if !(90..<270).contains(y) { tone = 238 }
                    else if position % 35 < 15, (position / 35) % 6 != 4, (20...200).contains(x) {
                        tone = UInt32((seed >> 33) % 233)
                    }
                    row.advanced(by: x).update(repeating: 0xff000000 | tone * 0x010101, count: 10)
                }
            }
            return CGImageFrame(try XCTUnwrap(ctx.makeImage()))
        }
        let first = try image(0)
        for offset in [32, 40, 48] {
            let stitcher = ScrollStitcher()
            stitcher.process(first)
            stitcher.process(try image(offset))
            try assertImage(stitcher, equals: first)
        }
    }

    // 高度 360，上下各 72、64 像素浅灰边。每 48 行一条记录，只有左侧编号不同。
    func testSolidBordersNeedUniqueForwardTableMotion() throws {
        func table(_ offset: Int, height: Int = 360, local: Bool = false, numbered: Bool = true) throws -> CGImageFrame {
            let ctx = try XCTUnwrap(CGImage.bitmap(320, height, CGColorSpace(name: CGColorSpace.sRGB)!))
            let data = try XCTUnwrap(ctx.data)
            for y in 0..<height {
                let row = (data + y * ctx.bytesPerRow).assumingMemoryBound(to: UInt32.self)
                let line = (y + offset) % 48
                var seed = UInt64(y + offset)
                for x in stride(from: 0, to: 320, by: 10) {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    var tone: UInt32 = 255
                    if y < 72 || y >= height - 64 { tone = 238 }
                    else if (!local || (124..<244).contains(y)), line < 18, (30..<220).contains(x) {
                        tone = x < 80 ? (numbered ? UInt32((seed >> 33) % 233) : 255) : UInt32((x + line) * 17 % 204)
                    }
                    let pixel = 0xff000000 | tone * 0x010101
                    row.advanced(by: x).update(repeating: pixel, count: 10)
                }
            }
            return CGImageFrame(try XCTUnwrap(ctx.makeImage()))
        }
        let forward = ScrollStitcher()
        XCTAssertEqual(forward.process(try table(0)), .first)
        for offset in [40, 80, 120] { XCTAssertEqual(forward.process(try table(offset)), .appended(40)) }
        try assertImage(forward, equals: table(0, height: 480))

        // 快速回滚和剪掉编号的周期表格都不能沿错误方向接出一段。
        for (from, to, numbered) in [(40, 0, true), (136, 0, true), (0, 154, true),
                                     (32, 0, false), (0, 64, false)] {
            let stitcher = ScrollStitcher()
            let first = try table(from, numbered: numbered)
            stitcher.process(first)
            stitcher.process(try table(to, numbered: numbered))
            try assertImage(stitcher, equals: first)
        }

        let animation = ScrollStitcher()
        animation.process(try table(0, local: true))
        animation.process(try table(40, local: true))
        XCTAssertEqual(animation.totalHeight, 360)
    }
}
