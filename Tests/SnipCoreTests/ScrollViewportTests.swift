import CoreVideo
import XCTest
@testable import SnipCore

final class ScrollViewportTests: XCTestCase {
    // 与采集器相同的 BGRA 缓冲区。正文按文档坐标绘制，固定栏按视口坐标绘制。
    private func viewport(width: Int, height: Int, offset: Int, sidebar: Int = 0,
                          header: Int = 0, footer: Int = 0, scrollbar: Bool = false,
                          animation: Int = 0) throws -> PixelBufferFrame {
        var pb: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base + y * stride
            func fill(_ start: Int, _ end: Int, _ tone: Int) {
                var pixel = 0xff000000 | (UInt32(tone) * 0x010101)
                memset_pattern4(row + start * 4, &pixel, (end - start) * 4)
            }
            let fixed = y < header || y >= height - footer
            let docY = fixed ? y : y + offset
            var x = 0
            while x < width {
                let tone = (docY * 137 + x * 53 + docY * x / 17) % 191
                fill(x, min(width, x + 48), 35 + tone)
                x += 48
            }
            if sidebar > 0 {
                fill(0, sidebar, (y / 17) % 3 == 0 ? 50 : 230)
            }
            if scrollbar, !fixed {
                let thumb = (header + offset / 6)..<(header + offset / 6 + height / 5)
                fill(width - 20, width, thumb.contains(y) ? 40 : 240)
            }
            if animation > 0, abs(y - height / 2) < 80 {
                fill(width / 2, width / 2 + 240, ((y + animation) * 77) % 241)
            }
        }
        return try XCTUnwrap(PixelBufferFrame(buffer: buffer) { _ in XCTFail("不应转换整个采集缓冲区"); return nil })
    }

    func testLocalAnimationDoesNotExtendScreenshot() throws {
        let stitcher = ScrollStitcher()
        for phase in [1, 12, 22, 28] {
            let frame = try viewport(width: 1920, height: 1080, offset: 0, animation: phase)
            let result = stitcher.process(frame)
            XCTAssertTrue([.first, .unchanged, .rejected].contains(result))
            XCTAssertEqual(stitcher.totalHeight, 1080)
        }
    }

    func testWideViewportWithSidebarAndScrollIndicator() throws {
        let width = 2560, height = 1440, sidebar = 523, header = 94, footer = 86
        func frame(_ offset: Int) throws -> PixelBufferFrame {
            try viewport(width: width, height: height, offset: offset, sidebar: sidebar,
                         header: header, footer: footer, scrollbar: true)
        }
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(try frame(0)), .first)
        var offset = 0
        for step in [73, 5, 1, 213, 94] {
            offset += step
            XCTAssertEqual(stitcher.process(try frame(offset)), .appended(step))
        }
        XCTAssertEqual(stitcher.fixedTop, header)
        XCTAssertEqual(stitcher.fixedBottom, footer)
        XCTAssertEqual(stitcher.process(try frame(offset - 90)), .rejected)
        XCTAssertEqual(stitcher.process(try frame(offset)), .unchanged)
        XCTAssertEqual(stitcher.process(try frame(offset + height)), .rejected)
        let result = try XCTUnwrap(stitcher.compose())
        XCTAssertEqual(result.width, width)
        XCTAssertEqual(result.height, height + offset)
        guard result.height == height + offset else { return }
        let expected = try viewport(width: width, height: result.height, offset: 0, header: header, footer: footer)
        let actual = CGImageFrame(result)
        expected.withBGRA { src, srcStride in
            actual.withBGRA { dst, dstStride in
                let range = (sidebar * 4)..<((width - 20) * 4)
                for y in 0..<(result.height - footer) {
                    if memcmp(src + y * srcStride + range.lowerBound, dst + y * dstStride + range.lowerBound, range.count) != 0 {
                        return XCTFail("正文在第 \(y) 行错位")
                    }
                }
            }
        }
    }

    func testFourKViewportContinuesBeyondTwoScreens() throws {
        let stitcher = ScrollStitcher()
        let width = 3840, height = 2160
        for offset in [0, 740, 1480, 2220] {
            let frame = try viewport(width: width, height: height, offset: offset)
            XCTAssertEqual(stitcher.process(frame), offset == 0 ? .first : .appended(740))
        }
        let result = try XCTUnwrap(stitcher.compose())
        XCTAssertEqual(result.width, width)
        XCTAssertEqual(result.height, height + 2220)
    }

    func testFiveKViewportKeepsWholeFirstFrame() throws {
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(try viewport(width: 5120, height: 2880, offset: 0)), .first)
        XCTAssertEqual(stitcher.totalHeight, 2880)
        XCTAssertGreaterThan(stitcher.heightLimit, 2880)
    }
}
