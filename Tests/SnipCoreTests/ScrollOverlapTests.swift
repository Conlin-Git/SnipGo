import CoreGraphics
import XCTest
@testable import SnipCore

final class ScrollOverlapTests: XCTestCase {
    private func page(_ height: Int, blockWidth: Int = 10, shade: (Int, Int) -> Int) throws -> CGImageFrame {
        let width = 320
        let ctx = try XCTUnwrap(CGImage.bitmap(width, height, CGColorSpace(name: CGColorSpace.sRGB)!))
        let data = try XCTUnwrap(ctx.data)
        for y in 0..<height {
            let row = (data + y * ctx.bytesPerRow).assumingMemoryBound(to: UInt32.self)
            for x in stride(from: 0, to: width, by: blockWidth) {
                let color = UInt32(shade(x, y)) * 0x010101 | 0xff000000
                row.advanced(by: x).update(repeating: color, count: blockWidth)
            }
        }
        return CGImageFrame(try XCTUnwrap(ctx.makeImage()))
    }

    private func pattern(_ x: Int, _ y: Int) -> Int { (y * 71 + x * 13 + x * y / 19) % 217 }

    private func compareRows(_ stitcher: ScrollStitcher, _ expected: CGImageFrame) throws {
        let actual = CGImageFrame(try XCTUnwrap(stitcher.compose()))
        XCTAssertEqual(actual.height, expected.height)
        XCTAssertEqual(actual.width, expected.width)
        guard actual.height == expected.height, actual.width == expected.width else { return }
        let errors = actual.withBGRA { a, sa in expected.withBGRA { b, sb in
            (0..<actual.height).filter { memcmp(a + $0 * sa, b + $0 * sb, actual.width * 4) != 0 }
        } }
        XCTAssertEqual(errors, [], "拼接后有错误行")
    }

    func testFixedButtonDoesNotCoverWhitespaceTwice() throws {
        // 第二种位置的按钮边缘落在采样列块内部，列块的均值随背景变化。
        for (blockWidth, button) in [(10, 260..<280), (2, 264..<284), (2, 262..<278), (2, 262..<288)] {
            func frame(_ offset: Int, height: Int = 240) throws -> CGImageFrame {
                try page(height, blockWidth: blockWidth) { x, y in
                    if (160..<180).contains(y), button.contains(x) { return 0 }
                    if (280..<300).contains(y + offset) { return 255 }
                    return pattern(x, y + offset)
                }
            }
            let stitcher = ScrollStitcher()
            for offset in [0, 60, 120] {
                XCTAssertEqual(stitcher.process(try frame(offset)), offset == 0 ? .first : .appended(60))
            }
            try compareRows(stitcher, frame(0, height: 360))
        }
    }

    func testFloatingButtonAppearingDuringScrollDoesNotReplaceWhitespace() throws {
        func frame(_ offset: Int, height: Int = 240) throws -> CGImageFrame {
            try page(height) { x, y in
                if offset >= 80, (178..<198).contains(y), (260..<290).contains(x) { return 0 }
                if (256..<280).contains(y + offset) { return 255 }
                return pattern(x, y + offset)
            }
        }
        let stitcher = ScrollStitcher()
        for offset in [0, 40, 80, 120, 160] {
            XCTAssertEqual(stitcher.process(try frame(offset)), offset == 0 ? .first : .appended(40))
            _ = stitcher.preview(scale: 0.5, maxHeight: 500)
            if offset >= 80 { try compareRows(stitcher, frame(0, height: 240 + offset)) }
        }
    }

    func testIsolatedContentConfirmedAfterTemporaryFooter() throws {
        func frame(_ offset: Int, height: Int = 240) throws -> CGImageFrame {
            try page(height) { x, y in
                let line = y + offset
                if (256..<280).contains(line) {
                    return offset != 40 && (258..<278).contains(line) && (260..<290).contains(x) ? 0 : 255
                }
                return pattern(x, line)
            }
        }
        let stitcher = ScrollStitcher()
        for offset in [0, 40, 80, 80, 120] {
            stitcher.process(try frame(offset))
            _ = stitcher.preview(scale: 0.5, maxHeight: 500)
        }
        try compareRows(stitcher, frame(0, height: 360))
    }

    func testNarrowContentReappearsAfterTemporaryFooter() throws {
        for width in [10, 20, 30] {
            func frame(_ offset: Int, height: Int = 240) throws -> CGImageFrame {
                try page(height) { x, y in
                    if offset == 40, y >= 216 { return 255 }
                    let line = y + offset
                    if (256..<280).contains(line), !(160..<(160 + width)).contains(x) { return 255 }
                    return pattern(x, line)
                }
            }
            let stitcher = ScrollStitcher()
            for offset in [0, 40, 80, 120] {
                XCTAssertEqual(stitcher.process(try frame(offset)), offset == 0 ? .first : .appended(40))
                if offset >= 80 { try compareRows(stitcher, frame(0, height: 240 + offset)) }
            }
        }
    }

    private func list(_ records: String, offset: Int, height: Int = 324) throws -> CGImageFrame {
        let rows = Array(records.utf8)
        return try page(height) { x, y in
            if y < 36 || y >= height - 36 { return y == height - 36 ? 60 : 238 }
            let line = y + offset - 36
            if line % 28 >= 16 || !(20...200).contains(x) { return 255 }
            return pattern(x, Int(rows[line / 28]) * 37 + line % 28)
        }
    }

    func testRepeatingItemsInDistinctOrderCanScroll() throws {
        // 前进 4 像素和回滚 192 像素都能对齐。此时结束只能导出已确认的首帧。
        let records = "ABCDDCBABC"
        let first = try list(records, offset: 0)
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(first), .first)
        XCTAssertEqual(stitcher.process(try list(records, offset: 4)), .rejected)
        try compareRows(stitcher, first)
        XCTAssertEqual(stitcher.process(try list(records, offset: 8)), .rejected)
        try compareRows(stitcher, first)
        XCTAssertEqual(stitcher.process(try list(records, offset: 12)), .appended(12))
        for offset in stride(from: 16, through: 28, by: 4) {
            XCTAssertEqual(stitcher.process(try list(records, offset: offset)), .appended(4), "偏移 \(offset)")
        }
        try compareRows(stitcher, list(records, offset: 0, height: 352))
    }

    func testIdenticalFramesUseScrollDirectionOnlyToResolveAmbiguity() throws {
        let cycle = String(repeating: "ABCDDCB", count: 6)
        let first = try list(cycle, offset: 588)
        let forward = ScrollStitcher(), backward = ScrollStitcher(), unknown = ScrollStitcher()
        for (index, offset) in [588, 396, 204, 12].enumerated() {
            let image = try list(cycle, offset: offset)
            XCTAssertEqual(forward.process(image, direction: .forward), index == 0 ? .first : .appended(4))
            XCTAssertEqual(backward.process(image, direction: .backward), index == 0 ? .first : .rejected)
            try compareRows(backward, first)
            if index < 3 {
                unknown.process(image)
                try compareRows(unknown, first)
            }
        }
        try compareRows(forward, list("ABCDDCBABC", offset: 0, height: 336))
    }

    func testForwardListWithPeriodJustOutsideSearchRange() throws {
        // 252 像素正文，周期 224。小步前进和大幅回滚的画面相同，只有前进事件可消除歧义。
        func frame(_ offset: Int, height: Int = 324) throws -> CGImageFrame {
            try page(height) { x, y in
                if y < 36 || y >= height - 36 { return y == 35 || y == height - 36 ? 60 : 238 }
                let line = (y + offset - 36) % 224
                if line % 28 >= 16 || !(20...200).contains(x) { return 255 }
                return pattern(x, line)
            }
        }
        let first = try frame(0)
        for direction in [ScrollStitcher.Direction.forward, .backward, .unknown] {
            let stitcher = ScrollStitcher()
            XCTAssertEqual(stitcher.process(first), .first)
            for offset in [4, 8, 12, 16] {
                let result = stitcher.process(try frame(offset), direction: direction)
                XCTAssertEqual(result, direction == .forward ? .appended(4) : .rejected)
                try compareRows(stitcher, direction == .forward ? frame(0, height: 324 + offset) : first)
            }
        }
    }

    func testRepeatingListCannotAdvanceOnOneAmbiguousJump() throws {
        for (cycle, distance) in [("ABCDDCBA", 168), ("ABACCDBC", 216)] {
            let records = String(repeating: cycle, count: 3)
            let first = try list(records, offset: distance)
            let back = try list(records, offset: 0)
            let stitcher = ScrollStitcher()
            XCTAssertEqual(stitcher.process(first), .first)
            for frame in [back, back, first, back] {
                stitcher.process(frame)
                try compareRows(stitcher, first)
            }
        }
    }

    func testTwoFastReverseJumpsCannotConfirmAnApparentSmallStep() throws {
        let records = String(repeating: "ABCDDCBA", count: 4)
        for step in [216, 220] {
            let first = try list(records, offset: 2 * step)
            let stitcher = ScrollStitcher()
            XCTAssertEqual(stitcher.process(first), .first)
            for offset in [step, 0] {
                XCTAssertEqual(stitcher.process(try list(records, offset: offset)), .rejected)
                try compareRows(stitcher, first)
            }
        }
    }

    func testPeriodicTableScrollingBackDoesNotAppend() throws {
        func frame(_ offset: Int, period: Int) throws -> CGImageFrame {
            try page(360) { x, y in
                if y < 72 || y >= 288 { return 238 }
                let line = (y - 72 + offset) % period
                if line % 48 >= 16 || !(20...200).contains(x) { return 255 }
                return pattern(x, line)
            }
        }
        // 正文高 216 像素。周期小于和大于视口时，回滚超过 3/4 都不能接成下一段。
        for period in [192, 240] {
            for distance in [168, 170, 172, 174, 176, 180] {
                let stitcher = ScrollStitcher()
                let first = try frame(distance, period: period)
                XCTAssertEqual(stitcher.process(first), .first)
                XCTAssertEqual(stitcher.process(try frame(0, period: period)), .rejected)
                try compareRows(stitcher, first)
            }
        }
    }
}
