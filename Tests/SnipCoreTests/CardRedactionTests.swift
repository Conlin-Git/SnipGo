import XCTest
@testable import SnipCore

final class CardRedactionTests: XCTestCase {
    private func fragments(_ fields: [String], gap: Double = 4) -> [TextFragment] {
        var left = 0.0
        return fields.map { text in
            let right = left + Double(text.count * 10)
            defer { left = right + gap }
            return TextFragment(text: text, minX: left, minY: 0, maxX: right, maxY: 20)
        }
    }

    func testEntireCardAfterPhoneAndDate() {
        for card in ["4111 1111 1111 1111", "６２２２－０２１２－３４５６－７８９０－１２３"] {
            let fields = ["138 0013 8000", "20261228", card]
            let hits = SensitiveText.hits(in: fragments(fields))
            XCTAssertEqual(hits.map(\.kind), [.phone, .bankCard])
            XCTAssertEqual(hits.last?.pieces, [.init(fragment: 2, characters: 0..<card.count)])
            let line = "📋 " + fields.joined(separator: "\t")
            XCTAssertEqual(SensitiveText.matches(in: line).map { String(line[$0.range]) }, [fields[0], card])
        }
    }

    func testUncertainGroupingKeepsBothEndsCovered() {
        let card = "6222 0212 3456 7890"
        for line in ["1234 " + card, card + " 5678", card + " " + card] {
            let matches = SensitiveText.matches(in: line)
            XCTAssertTrue(line.indices.allSatisfy { i in
                !line[i].isNumber || matches.contains { $0.kind == .bankCard && $0.range.contains(i) }
            })
        }
        let split = ["20261228", "4111", "1111", "1111", "1111"]
        let hits = SensitiveText.hits(in: fragments(split))
        XCTAssertEqual(hits.flatMap(\.pieces), (1...4).map { .init(fragment: $0, characters: 0..<4) })
        XCTAssertTrue(SensitiveText.hits(in: fragments(split, gap: 60)).isEmpty)
    }

    func testOtherSensitiveFieldsAfterCardStayCovered() {
        for (kind, field) in [(SensitiveText.Kind.idCard, "11010519491231002X"), (.email, "12345678@example.org")] {
            for split in 1..<field.count {
                let first = "4111 1111 1111 1111 " + field.prefix(split)
                let hits = SensitiveText.hits(in: fragments([String(first), String(field.dropFirst(split))], gap: 1))
                let covered = hits.filter { $0.kind == kind }.flatMap(\.pieces).filter { $0.fragment == 1 }.flatMap(\.characters)
                XCTAssertEqual(Set(covered), Set(0..<(field.count - split)), "\(kind) 断点 \(split)")
            }
        }
    }

    func testAdjacentPhoneAndCardAtEveryOCRBreak() {
        let card = "4111 1111 1111 1111", phone = "138 0013 8000"
        for fields in [["+1 415-555-0181", "212-555-0182"], ["+1 (415) 555-0181", "212-555-0182"],
                       ["+1415-555-0181212-555-0182"], ["415-555-0181212-555-0182"],
                       [phone, "20261228", card], ["20261228", card, phone], [card, "20261228", phone],
                       [card, "13800138000"], ["+44 20 7946 0958", card], ["+1 (415) 555-2671", card, "20261228"]] {
            let line = fields.joined(separator: " ")
            let required = line.replacingOccurrences(of: "20261228", with: "        ").enumerated()
                .compactMap { $0.element.isNumber ? $0.offset : nil }
            for split in 1...line.count {
                var parts = [String(line.prefix(split))]
                if split < line.count { parts.append(String(line.dropFirst(split))) }
                let hits = SensitiveText.hits(in: fragments(parts, gap: 1))
                let covered = Set(hits.flatMap(\.pieces).flatMap { piece in
                    piece.characters.map { $0 + (piece.fragment == 0 ? 0 : split) }
                })
                XCTAssertTrue(covered.isSuperset(of: required), "断点 \(split) 漏遮 \(Set(required).subtracting(covered))，字段 \(fields)")
            }
        }
    }
}
