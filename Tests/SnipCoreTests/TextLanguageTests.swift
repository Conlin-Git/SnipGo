import XCTest
@testable import SnipCore

final class TextLanguageTests: XCTestCase {
    private func identify(_ text: String, page: String? = nil) -> String? {
        TextLanguage.identify(text, in: .init(page ?? text))
    }

    func testShortInterfaceWordsAreEnglish() {
        for word in ["Cancel", "Merge", "Stage", "OK", "General", "npm install", "Changelog", "Docs"] {
            XCTAssertEqual(identify(word), "en", word)
        }
    }

    func testMixedChineseAndEnglish() {
        XCTAssertEqual(identify("使用 SwiftUI 开发 macOS 应用"), "zh-Hans")
        XCTAssertEqual(identify("设置 Settings"), "zh-Hans")
        XCTAssertEqual(identify("Please sign in again and retry 登录"), "en")
    }

    func testChineseJapaneseKorean() {
        XCTAssertEqual(identify("确认"), "zh-Hans")
        XCTAssertEqual(identify("這個設定會影響所有使用者"), "zh-Hant")
        XCTAssertEqual(identify("設定", page: "設定\nファイルを開く\n閉じる"), "ja", "同页有假名时，纯汉字短词按日文处理")
        XCTAssertEqual(identify("こんにちは"), "ja")
        XCTAssertEqual(identify("서버에 연결"), "ko")
    }

    func testLongTextUsesRecognizer() {
        XCTAssertEqual(identify("Le serveur a refusé la connexion parce que la session a expiré."), "fr")
        XCTAssertEqual(identify("The server refused the connection because the session has expired."), "en")
    }

    func testNothingToTranslate() {
        XCTAssertNil(identify("12:30 - 45%"))
        XCTAssertNil(TextLanguage.dominant([(nil, "123")]))
    }

    func testDominantLanguage() {
        XCTAssertEqual(TextLanguage.dominant([("zh-Hans", "重试"), ("en", "The request was rejected")]), "en")
        XCTAssertEqual(TextLanguage.dominant([("zh-Hans", "这个接口在高并发下会偶发超时"), ("en", "Retry")]), "zh-Hans")
    }
}
