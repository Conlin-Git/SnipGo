import XCTest
@testable import SnipCore

/// 坐标取自 Vision 对真实网页、菜单截图（2x）的识别结果
final class TranslationUnitsTests: XCTestCase {
    private func analyze(_ items: [(String, Double, Double, Double, Double)]) -> RecognizedText {
        let fragments = items.map { TextFragment(text: $0.0, minX: $0.1, minY: $0.2, maxX: $0.3, maxY: $0.4) }
        let result = TextLayout.analyze(fragments)
        XCTAssertEqual(result.text, TextLayout.compose(fragments), "显示的文字不受拆分影响")
        return result
    }

    private func texts(_ r: RecognizedText) -> [String] { r.units(for: r.text).map(\.text) }

    private let menu: [(String, Double, Double, Double, Double)] = [
        ("Open Recent", 23, 40, 181, 64), ("Close Tab", 23, 86, 144, 111), ("Save As Draft", 24, 133, 190, 157),
        ("Stage All Changes", 24, 181, 246, 207), ("Discard", 23, 231, 116, 254),
        ("Cherry-pick Commit", 23, 277, 271, 303), ("Squash and Merge", 23, 325, 249, 351),
    ]

    func testMenuItemsAreTranslatedSeparately() {
        let r = analyze(menu)
        XCTAssertEqual(texts(r), menu.map(\.0))
        XCTAssertEqual(r.units(for: r.text).map { $0.lead + $0.text }.joined(), r.text)
    }

    func testChineseMenuItemsAreTranslatedSeparately() {
        let items: [(String, Double, Double, Double, Double)] = [
            ("打开最近", 24, 35, 128, 61), ("关闭标签页", 23, 81, 154, 112), ("存为草稿", 23, 129, 128, 160),
            ("暂存全部更改", 23, 177, 180, 208), ("放弃修改", 24, 225, 128, 255),
        ]
        XCTAssertEqual(texts(analyze(items)), items.map(\.0))
    }

    func testWrappedParagraphStaysTogether() {
        XCTAssertEqual(texts(analyze([
            ("Release notes", 41, 54, 275, 82),
            ("This update fixes a memory leak that could occur when the", 40, 121, 848, 151),
            ("window was resized repeatedly while a download was still in", 38, 166, 862, 196),
            ("progress. We also improved startup time on older machines.", 41, 215, 866, 245),
            ("Known issue: exports larger than 2 GB may fail on network", 39, 282, 836, 317),
            ("drives. A fix is planned for the next release.", 40, 334, 630, 362),
        ])), [
            "Release notes",
            "This update fixes a memory leak that could occur when the window was resized repeatedly while a download was still in progress. We also improved startup time on older machines.",
            "Known issue: exports larger than 2 GB may fail on network drives. A fix is planned for the next release.",
        ])
    }

    func testIndentedChineseParagraphAndNavigation() {
        let r = analyze([
            ("首页", 40, 49, 100, 83), ("产品介绍", 217, 49, 338, 84), ("帮助中心", 455, 49, 578, 84), ("联系我们", 695, 49, 818, 84),
            ("更新说明", 37, 127, 180, 168),
            ("这次更新修复了下载过程中反复调整窗口大小会导致内存持", 98, 195, 874, 231),
            ("续增长的问题，同时缩短了旧款电脑上的启动时间。如果你仍然", 38, 247, 874, 287),
            ("遇到卡顿，请把日志发给我们。", 38, 297, 446, 337),
        ])
        XCTAssertEqual(texts(r), ["首页", "产品介绍", "帮助中心", "联系我们", "更新说明",
            "这次更新修复了下载过程中反复调整窗口大小会导致内存持续增长的问题，同时缩短了旧款电脑上的启动时间。如果你仍然遇到卡顿，请把日志发给我们。"])
    }

    func testSettingsPageKeepsTitlesAndDescriptionsApart() {
        XCTAssertEqual(texts(analyze([
            ("Branch protection", 34, 39, 298, 69), ("Require a pull request before merging", 31, 94, 487, 122),
            ("All commits must be made to a non-protected branch", 32, 120, 592, 154),
            ("Dismiss stale approvals", 33, 189, 315, 215), ("New commits will dismiss existing reviews", 24, 215, 479, 253),
            ("Lock branch", 32, 285, 180, 305), ("Users cannot push to matching branches", 32, 315, 464, 341),
            ("On", 914, 93, 956, 123), ("Off", 910, 187, 956, 215), ("Off", 909, 282, 955, 312),
        ])), ["Branch protection", "Require a pull request before merging", "All commits must be made to a non-protected branch",
              "Dismiss stale approvals", "New commits will dismiss existing reviews", "Lock branch",
              "Users cannot push to matching branches", "On", "Off", "Off"])
    }

    func testHeadingListAndMixedLanguageParagraphs() {
        XCTAssertEqual(texts(analyze([
            ("Getting started", 39, 57, 359, 101),
            ("Swift concurrency lets you write asynchronous code that reads like a straight line.", 34, 133, 1157, 178),
            ("The compiler checks data races for you, so most bugs never reach production.", 40, 190, 1116, 224),
            ("• Install the toolchain", 82, 255, 388, 281), ("• Run the migration assistant", 79, 295, 496, 338),
        ])), ["Getting started",
              "Swift concurrency lets you write asynchronous code that reads like a straight line. The compiler checks data races for you, so most bugs never reach production.",
              "• Install the toolchain", "• Run the migration assistant"])
        XCTAssertEqual(texts(analyze([
            ("这个接口在高并发下会偶发超时，需要先确认连接池配置。", 38, 50, 802, 90),
            ("The request was rejected because the token has expired. Please sign in again and", 39, 134, 1155, 162),
            ("retry.", 39, 181, 114, 212), ("重试三次仍失败时联系管理员。", 37, 258, 443, 296),
        ])), ["这个接口在高并发下会偶发超时，需要先确认连接池配置。",
              "The request was rejected because the token has expired. Please sign in again and retry.",
              "重试三次仍失败时联系管理员。"])
    }

    func testEditingOneLineKeepsOtherUnits() {
        let r = analyze(menu)
        let edited = r.text.replacingOccurrences(of: "Discard", with: "Discard All")
        XCTAssertEqual(r.units(for: edited).map(\.text), menu.map { $0.0 == "Discard" ? "Discard All" : $0.0 })
    }

    func testAddedOrRemovedLinesFallBackToText() {
        let r = analyze(menu)
        XCTAssertEqual(r.units(for: "Close Tab\nDiscard").map(\.text), ["Close Tab", "Discard"])
        let typed = "The quick brown fox jumps over\nthe lazy dog and runs away from\nhome.\n\nNext part"
        XCTAssertEqual(RecognizedText.empty.units(for: typed), [
            .init(lead: "", text: "The quick brown fox jumps over the lazy dog and runs away from home."),
            .init(lead: "\n\n", text: "Next part"),
        ])
        XCTAssertEqual(r.units(for: " \n"), [])
    }

    func testBulletsAndNumbers() {
        for text in ["• a", "- item", "1. first", "2、第二", "(3) third", "a) x"] { XCTAssertTrue(TextLayout.startsWithBullet(text), text) }
        for text in ["3.5 GB of memory", "2026 plan", "and more", "-"] { XCTAssertFalse(TextLayout.startsWithBullet(text), text) }
    }

    func testKoreanKeepsSpacesBetweenLines() {
        XCTAssertEqual(TextLayout.reflow("서버에 연결할 수\n없습니다. 나중에"), "서버에 연결할 수 없습니다. 나중에")
    }

    /// 改了两栏的第一行，右栏剩下的部分从下一行算起，前面是换行而不是空格
    func testEditingAcrossColumnsKeepsLineBreaks() {
        let r = analyze([("Left heading here", 40, 40, 300, 66), ("This update fixes a memory leak that could", 700, 40, 1240, 66),
                         ("Other label", 40, 80, 200, 106), ("occur when the window was resized", 700, 80, 1130, 106)])
        let lines = r.text.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        let units = r.units(for: ["Edited first line", lines[1]].joined(separator: "\n"))
        XCTAssertEqual(units.first?.text, "Edited first line")
        XCTAssertTrue(units.dropFirst().first?.lead.contains("\n") == true, "\(units)")
        XCTAssertTrue(units.contains { $0.text.contains("resized") })
    }
}
