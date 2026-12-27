import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class CardRedactionImageTests: XCTestCase {
    func testRedactionCoversBothAdjacentPhoneNumbers() async throws {
        QuietWindows.install()
        let line = "+1 415-555-0181 212-555-0182"
        let font = NSFont.systemFont(ofSize: 36)
        let image = SmartEditTests.page(CGSize(width: 900, height: 130)) {
            SmartEditTests.text(line, 30, 30, size: font.pointSize)
        }
        let masks = try await TextRecognizer.redactions(in: image, .sensitive)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        for i in line.indices where line[i].isNumber {
            let left = (String(line[..<i]) as NSString).size(withAttributes: attributes).width
            let right = (String(line[...i]) as NSString).size(withAttributes: attributes).width
            let center = CGPoint(x: 30 + (left + right) / 2, y: 130 - 30 - font.pointSize / 2)
            XCTAssertTrue(masks.rects.contains { $0.contains(center) }, "数字位置 \(center) 未被覆盖")
        }
    }

    func testRedactionCoversFinalDigitOnRenderedImage() async throws {
        QuietWindows.install()
        let line = "138 0013 8000 20261228 4111 1111 1111 1111"
        let font = NSFont.systemFont(ofSize: 36)
        let image = SmartEditTests.page(CGSize(width: 1500, height: 130)) {
            SmartEditTests.text(line, 30, 30, size: font.pointSize)
        }
        let masks = try await TextRecognizer.redactions(in: image, .sensitive)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let lastX = 30 + (line as NSString).size(withAttributes: attributes).width
            - ("1" as NSString).size(withAttributes: attributes).width / 2
        XCTAssertTrue(masks.rects.contains { $0.minX <= lastX && $0.maxX >= lastX },
                      "末位数字的横坐标为 \(lastX)，遮罩最右侧为 \(masks.rects.map(\.maxX).max() ?? 0)")
    }
}
