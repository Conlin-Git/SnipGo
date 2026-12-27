import XCTest
@testable import SnipCore

final class RedactionAuditTests: XCTestCase {
    private func fragments(_ pieces: [String], gap: Double = 3) -> [TextFragment] {
        var x = 0.0
        return pieces.map { text in
            let width = Double(text.count * 10)
            defer { x += width + gap }
            return TextFragment(text: text, minX: x, minY: 0, maxX: x + width, maxY: 20)
        }
    }

    func testEmailSplitAtPunctuation() {
        for parts in [["alex", "@", "example.org"], ["alex@", "example.org"], ["alex", "@example.org"],
                      ["alex.smith@example.", "org"], ["alex.", "smith@example.org"], ["alex", "+tag@example.org"]] {
            let hits = SensitiveText.hits(in: fragments(parts))
            XCTAssertEqual(hits.map(\.kind), [.email], "\(parts)")
            XCTAssertEqual(hits.first?.pieces, parts.indices.map { .init(fragment: $0, characters: 0..<parts[$0].count) }, "\(parts)")
        }
        XCTAssertTrue(SensitiveText.hits(in: fragments(["alex@", "example.org"], gap: 90)).isEmpty)
        XCTAssertEqual(SensitiveText.hits(in: fragments(["Contact", "alex@example.org"])).first?.pieces.map(\.fragment), [1])
    }

    func testFullWidthDigitsAndPunctuationKeepCharacterPositions() {
        let hits = SensitiveText.hits(in: fragments(["☎️ 电话 １３８－００１３－８０００", "邮箱 alex＠example．org"]))
        XCTAssertEqual(hits.map(\.kind), [.phone, .email])
        XCTAssertEqual(hits.flatMap(\.pieces), [.init(fragment: 0, characters: 5..<18), .init(fragment: 1, characters: 3..<19)])
    }

    func testFullWidthFieldSeparatorsKeepBothMasks() {
        let code = String(repeating: "１", count: 6)
        for separator in ["，", "；", "！", "：", "？", "．", "。", "、"] {
            for phone in ["138 0013 8000", "(415) 555-2671", "１３８ ００１３ ８０００"] {
                let text = "☎️ 验证码：" + code + separator + phone
                let found = SensitiveText.matches(in: text)
                XCTAssertEqual(found.map(\.kind), [.secret, .phone], separator)
                XCTAssertEqual(found.map { String(text[$0.range]) }, [code, phone], separator)
            }
        }
        XCTAssertEqual(SensitiveText.matches(in: "１．13800138000").map(\.kind), [.phone])
        XCTAssertTrue(SensitiveText.matches(in: "1.13800138000").isEmpty)
    }

    func testEmbeddedLandlineDoesNotShortenCardMask() {
        let text = "4111 0100 12345678"
        let hits = SensitiveText.matches(in: text)
        XCTAssertEqual(hits.map(\.kind), [.bankCard])
        XCTAssertEqual(hits.map { String(text[$0.range]) }, [text])
    }

    func testTightOCRFragmentsKeepEveryDigitAndLetter() {
        let samples: [(SensitiveText.Kind, String)] = [
            (.phone, "13800138000"), (.bankCard, "4111111111111111"),
            (.idCard, "11010519491231002X"), (.email, "alex.smith+audit@example.org")
        ]
        for (kind, sample) in samples {
            for split in 1..<sample.count {
                let parts = [String(sample.prefix(split)), String(sample.dropFirst(split))]
                let hits = SensitiveText.hits(in: fragments(parts, gap: 1))
                XCTAssertEqual(hits.map(\.kind), [kind], "\(kind) \(split)")
                XCTAssertEqual(hits.first?.pieces, parts.indices.map { .init(fragment: $0, characters: 0..<parts[$0].count) })
                XCTAssertFalse(SensitiveText.hits(in: fragments(parts, gap: 80)).contains { $0.pieces.count > 1 })
            }
        }
        let two = SensitiveText.hits(in: fragments(["13800138000", "13800138000"], gap: 1))
        XCTAssertEqual(two.map(\.kind), [.phone, .phone])
    }
}
