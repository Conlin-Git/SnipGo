import XCTest
@testable import SnipCore

final class TextRegressionTests: XCTestCase {
    func testWindowsLineEndingsKeepParagraphsAndTableCells() {
        let text = "The quick brown fox jumps over\r\nthe lazy dog.\r\n\r\nNext part"
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        XCTAssertEqual(TextLayout.paragraphs(text), ["The quick brown fox jumps over\nthe lazy dog.", "Next part"])
        XCTAssertEqual(RecognizedText.empty.units(for: text), RecognizedText.empty.units(for: normalized))
        XCTAssertEqual(TextLayout.tabSeparated([["first\r\nsecond", "third"]]), "first second\tthird")
    }
}
