import AppKit
import CoreText
import SnipCore
import XCTest
@testable import SnipGo

final class ScrollPreviewTests: XCTestCase {
    @MainActor
    func testPreviewGrowsWithTextBesideStationaryNavigation() async throws {
        let width = 2400, height = 1200, sidebar = 430
        let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        func frame(at offset: Int, height: Int) -> CGImage {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for line in 0..<60 {
                context.setFillColor(gray: line % 3 == 0 ? 0.6 : 0.9, alpha: 1)
                context.fill(CGRect(x: 0, y: line * 40, width: sidebar, height: 40))
                let text = NSAttributedString(string: "\(line). " + String(repeating: "Scroll capture ", count: line % 5 + 1),
                                              attributes: [.font: font])
                context.textPosition = CGPoint(x: 860, y: height + offset - line * 42 - 26)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            return context.makeImage()!
        }

        let processor = ScrollFrameProcessor()
        let updated = expectation(description: "预览包含最后一次滚动")
        var results = [ScrollStitcher.Result]()
        var previews = [Int]()
        processor.onResult = { result, _ in results.append(result) }
        processor.onPreview = { total, _, _ in
            previews.append(total)
            if total == height + 159 { updated.fulfill() }
        }
        for offset in [0, 32, 33, 97, 39, 97, 159] {
            let input = frame(at: offset, height: height)
            processor.queue.async { processor.process(CGImageFrame(input)) }
        }
        await fulfillment(of: [updated], timeout: 5)
        let output = await withCheckedContinuation { continuation in
            processor.stopAndCompose(true) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(results, [.first, .appended(32), .appended(1), .appended(64), .rejected, .unchanged, .appended(62)])
        XCTAssertEqual(previews.first, height)
        XCTAssertEqual(previews.last, height + 159)
        let image = try XCTUnwrap(output)
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height + 159)
        let png = try await ImageOutput.prepare(image, pointSize: CGSize(width: width / 2, height: image.height / 2))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(png.url as CFURL, nil))
        let saved = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(saved.width, width)
        XCTAssertEqual(saved.height, height + 159)
        let expected = CGImageFrame(frame(at: 0, height: saved.height))
        expected.withBGRA { src, srcStride in
            CGImageFrame(saved).withBGRA { dst, dstStride in
                for y in 0..<saved.height {
                    if memcmp(src + y * srcStride + sidebar * 4, dst + y * dstStride + sidebar * 4, (width - sidebar) * 4) != 0 {
                        return XCTFail("导出正文在第 \(y) 行错位")
                    }
                }
            }
        }
    }
}
