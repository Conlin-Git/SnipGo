import XCTest
@testable import SnipCore

final class SensitiveTextTests: XCTestCase {
    private func found(_ text: String) -> [String] { SensitiveText.matches(in: text).map { "\($0.kind.rawValue):\(text[$0.range])" } }

    func testFindsCommonSecrets() {
        XCTAssertEqual(found("联系人 13800138000 或 +86 139-1234-5678"), ["phone:13800138000", "phone:+86 139-1234-5678"])
        XCTAssertEqual(found("座机 010-62345678，分机 8001"), ["phone:010-62345678"])
        XCTAssertEqual(found("Call (415) 555-2671 or +44 20 7946 0958"), ["phone:(415) 555-2671", "phone:+44 20 7946 0958"])
        XCTAssertEqual(found("身份证 11010519491231002X"), ["idCard:11010519491231002X"])
        XCTAssertEqual(found("SSN 078-05-1120"), ["idCard:078-05-1120"])
        XCTAssertEqual(found("发到 zhang.san+work@mail.example.com 。"), ["email:zhang.san+work@mail.example.com"])
        XCTAssertEqual(found("卡号 6222 0212 3456 7890 123"), ["bankCard:6222 0212 3456 7890 123"])
        XCTAssertEqual(found("card 4111111111111111"), ["bankCard:4111111111111111"])
        XCTAssertEqual(found("export KEY=ghp_abcdefghijklmnopqrstuvwxyz0123456789"), ["secret:ghp_abcdefghijklmnopqrstuvwxyz0123456789"])
        XCTAssertEqual(found("AKIAIOSFODNN7EXAMPLE"), ["secret:AKIAIOSFODNN7EXAMPLE"])
        XCTAssertEqual(found("密码：hunter2!x"), ["secret:hunter2!x"], "只遮住值，保留标签")
        XCTAssertEqual(found("password = \"s3cret-value\""), ["secret:s3cret-value"])
    }

    /// JSON、配置文件和请求头里的写法，只遮住值
    func testFindsQuotedKeysAndHeaders() {
        for (text, value) in [
            (#""password": "hunter2-prod-9","#, "hunter2-prod-9"), (#""api_key":"a8f3k2l9d0s1""#, "a8f3k2l9d0s1"), ("'token': 'a8f3k2l9d0s1'", "a8f3k2l9d0s1"),
            (#""accessKey": "LTAI5tKq8mNxYz""#, "LTAI5tKq8mNxYz"), (#""clientSecret" : "p@ss/word+1=""#, "p@ss/word+1="), (#""密码": "hunter2x""#, "hunter2x"),
            ("“password”: “hunter2x”", "hunter2x"), (#""password": "cut-off-9"#, "cut-off-9"), ("secretKey: k9s8d7f6g5h4", "k9s8d7f6g5h4"), ("SECRET_KEY=k9s8d7f6", "k9s8d7f6"),
            ("Authorization: Bearer a8f3k2l9d0s1a8f3", "a8f3k2l9d0s1a8f3"), (#""Authorization": "Basic dXNlcjpwYXNz""#, "dXNlcjpwYXNz"),
        ] { XCTAssertEqual(found(text), ["secret:\(value)"], text) }
        XCTAssertEqual(found(#"{"user":"li","password":"hunter2x","token":"abcd1234"}"#), ["secret:hunter2x", "secret:abcd1234"], "写在一行也逐个遮住")
    }

    /// 相近的单词、说明文字和占位内容不遮
    func testLeavesSimilarWordsAlone() {
        for text in ["tokenizer: cl100k_base", #""tokenizer": "cl100k_base""#, "secretary: Alice Smith", #""secretary": "Alice""#, "password 是必填项", #""password" 是必填项"#, #""password": "请输入密码""#,
                     #""password": "Enter your password""#, #""password": null,"#, #""token": 15234,"#, #""token": "string""#, #""token_type": "bearer""#, #""passwordPolicy": "strict""#, #""max_tokens": 4096"#,
                     "Authorization: Bearer YOUR_ACCESS_TOKEN", "Authorization: Bearer <access_token>", "Authorization: Basic information", "Bearer authentication is required", #"<input type="password" name="login2024">"#] {
            XCTAssertEqual(found(text), [], text)
        }
    }

    func testLeavesOrdinaryNumbersAlone() {
        for text in ["订单号 4111111111111112", "2026-12-22 11:52:47", "版本 1.4.0 (26)", "共 12345678 条", "密码：请输入登录密码",
                     "192.168.1.100", "价格 1380 元", "3.13800138000", "11111111111111111111", "0.6222021234567890"] {
            XCTAssertEqual(found(text), [], text)
        }
    }

    /// 字段名、占位值、数量和算式不遮；真正的密钥一个不漏
    func testFieldNamesAndCountsAreNotSecrets() {
        for text in ["pk_user_subscription_id", "SELECT pk_customer_order_items FROM t", "max_token: 4096", "total_token=15234", "maxToken: 8192", "password: null", "password: undefined,", "token = false;", "secret: none",
                     "0000-0000-0000-0000", "1111 1111 1111 1111", "5+100 200 300 400"] { XCTAssertEqual(found(text), [], text) }
        for (text, value) in [("sk-proj-a8F3k2L9d0S1a8f3", "sk-proj-a8F3k2L9d0S1a8f3"), ("pk_live_51HxYzAbCdEfGhIjKl", "pk_live_51HxYzAbCdEfGhIjKl"), ("SK-ABCDEF0123456789XY", "SK-ABCDEF0123456789XY"),
                              ("access_token: a8f3k2l9d0s1", "a8f3k2l9d0s1"), ("refreshToken=abcd-efgh", "abcd-efgh"), ("验证码：482913", "482913"), ("password: 123456", "123456"), ("token: 482913", "482913"),
                              ("password: nullify9", "nullify9"), ("admin_token: s3cr3tvalue", "s3cr3tvalue"), ("ADMIN_TOKEN=abcd1234efgh", "abcd1234efgh"), ("adminToken = Xy12345678", "Xy12345678"),
                              ("INPUT_TOKEN=ab12cd34", "ab12cd34"), (#""admin_token": "s3cr3tvalue""#, "s3cr3tvalue"), ("max_token: 12ab34cd", "12ab34cd"), ("admin_token: 48291357", "48291357"), ("密码：password", "password")] { XCTAssertEqual(found(text), ["secret:\(value)"], text) }
        XCTAssertEqual(found("Tel+44 20 7946 0958"), ["phone:+44 20 7946 0958"])
        XCTAssertEqual(found("卡号 6222-0000-0000-0000"), ["bankCard:6222-0000-0000-0000"])
    }

    func testNumberSplitAcrossFragments() {
        func piece(_ text: String, _ x0: Double, _ x1: Double, _ y: Double = 10) -> TextFragment {
            TextFragment(text: text, minX: x0, minY: y, maxX: x1, maxY: y + 20)
        }
        let card = [piece("卡号", 0, 40), piece("6222", 50, 90), piece("0212", 100, 140), piece("3456", 150, 190), piece("7890", 200, 240)]
        let hits = SensitiveText.hits(in: card)
        XCTAssertEqual(hits.map(\.kind), [.bankCard])
        XCTAssertEqual(hits.first?.pieces.map(\.fragment), [1, 2, 3, 4])
        XCTAssertEqual(hits.first?.pieces.map(\.characters), Array(repeating: 0..<4, count: 4))
        // 表格里相隔很远的四列四位数不是卡号
        XCTAssertEqual(SensitiveText.hits(in: [piece("1234", 0, 40), piece("5678", 200, 240), piece("9012", 400, 440), piece("3456", 600, 640)]), [])
        // 标签和值隔得远仍然成对
        let form = SensitiveText.hits(in: [piece("Password:", 0, 90), piece("tiger-42", 300, 380)])
        XCTAssertEqual(form.map(\.pieces), [[.init(fragment: 1, characters: 0..<8)]])
    }

    func testUnitsKnowWhereTheyAre() {
        let fragments = [
            TextFragment(text: "Save", minX: 10, minY: 10, maxX: 60, maxY: 30), TextFragment(text: "Cancel", minX: 200, minY: 10, maxX: 270, maxY: 30),
            TextFragment(text: "This update fixes a memory leak that could occur when the", minX: 10, minY: 100, maxX: 600, maxY: 124),
            TextFragment(text: "window was resized repeatedly.", minX: 10, minY: 134, maxX: 320, maxY: 158),
        ]
        let result = TextLayout.analyze(fragments)
        let units = result.units(for: result.text)
        XCTAssertEqual(units.map(\.lines.count), [1, 1, 2])
        XCTAssertEqual(units[1].lines, [TextBounds(minX: 200, minY: 10, maxX: 270, maxY: 30)])
        XCTAssertEqual(units[2].lines.last, TextBounds(minX: 10, minY: 134, maxX: 320, maxY: 158))
        XCTAssertTrue(result.units(for: "Save").allSatisfy(\.lines.isEmpty), "增删过行就不知道位置，不能盖回原图")
    }
}
