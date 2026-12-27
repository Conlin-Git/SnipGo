import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class InteractionAuditTests: XCTestCase {
    private func subtitle(_ text: String) -> CGImage {
        SmartEditTests.page(CGSize(width: 900, height: 160)) { SmartEditTests.text(text, 40, 50, size: 36) }
    }

    func testLiveTranslationClearsFailureAfterReturningToBlankScreen() async {
        struct Lost: Error {}
        var lost = true
        let empty = subtitle(" ")
        let model = LiveTranslationModel(capture: { if lost { throw Lost() }; return empty }) { texts, _, _ in texts }
        await model.tick()
        XCTAssertNotNil(model.problem)
        lost = false
        for _ in 0..<3 { await model.tick() }
        XCTAssertNil(model.problem)
        XCTAssertTrue(model.text.isEmpty)
        XCTAssertNil(model.layer)
    }

    func testPausingDuringTranslationFreezesThePreviousSubtitleUntilResume() async {
        let saved = AppSettings.defaults.object(forKey: "liveTranslateCovers")
        defer { AppSettings.defaults.set(saved, forKey: "liveTranslateCovers") }
        var image = subtitle("Good morning everyone")
        var pause: (() -> Void)?
        let model = LiveTranslationModel(capture: { image }) { texts, _, _ in
            pause?()
            return texts
        }
        model.supports = { _, _ in true }
        model.covers = true
        await model.tick()
        let first = model.text, layer = model.layer
        XCTAssertFalse(first.isEmpty)
        XCTAssertNotNil(layer)
        pause = { [weak model] in model?.paused = true }
        image = subtitle("See you tomorrow")
        await model.tick()
        XCTAssertTrue(model.paused)
        XCTAssertEqual(model.text, first)
        XCTAssertTrue(model.layer === layer)
        pause = nil
        model.paused = false
        await model.tick()
        XCTAssertTrue(model.text.contains("tomorrow"))
        XCTAssertFalse(model.layer === layer)
    }

    func testRetranslationImmediatelyRetiresPreviousTextAndCover() async throws {
        let saved = AppSettings.defaults.object(forKey: SettingsKey.translationCovers)
        defer { AppSettings.defaults.set(saved, forKey: SettingsKey.translationCovers) }
        let model = TextPanelModel(image: subtitle("Open file"), translate: false)
        for _ in 0..<200 where model.isRecognizing { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(model.isRecognizing)
        model.covers = true
        model.translatedText = "旧译文"
        var removed = false
        model.onCover = { removed = $0 == nil }
        model.sourceText = "Save the document"
        model.startTranslation()
        XCTAssertTrue(model.isTranslating)
        XCTAssertTrue(model.translatedText.isEmpty)
        XCTAssertTrue(removed)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("保留", forType: .string)
        model.copyPrimary(to: board)
        XCTAssertEqual(board.string(forType: .string), "保留")
        model.showRecognition()
        XCTAssertFalse(model.isTranslating)
        model.copyPrimary(to: board)
        XCTAssertEqual(board.string(forType: .string), "Save the document")
    }

    func testImportedShortcutsCannotCaptureOrdinaryTyping() throws {
        let name = "SnipGo.shortcut.audit.\(UUID())"
        let target = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { target.removePersistentDomain(forName: name) }
        let key = HotKeyAction.capture.defaultsKey
        func load(_ code: Any, _ flags: Any, _ label: String) throws -> Int {
            let shortcut: [String: Any] = ["keyCode": code, "modifiers": flags, "key": label]
            let file = try PropertyListSerialization.data(fromPropertyList: ["SnipGoSettings": 1, "values": [key: shortcut]], format: .xml, options: 0)
            return try SettingsTransfer.import(file, into: target)
        }
        let cmd = Int(NSEvent.ModifierFlags.command.rawValue)
        XCTAssertEqual(try load(0, cmd, "A"), 1)
        for (code, flags, label) in [(0 as Any, 0 as Any, "A"), (0, Int(NSEvent.ModifierFlags.shift.rawValue), "A"),
                                     (true, cmd, "S"), (0, false, "A"), (65536, cmd, "A"), (0, cmd, "")] {
            XCTAssertEqual(try load(code, flags, label), 0)
        }
        XCTAssertEqual(target.dictionary(forKey: key)?["modifiers"] as? Int, cmd)
        XCTAssertEqual(target.dictionary(forKey: key)?["key"] as? String, "A")
        XCTAssertEqual(try load(122, 0, "F1"), 1)
    }

    func testAutomationRejectsInvalidTargetsAndDurationsBeforeDispatch() throws {
        var requests: [ControlRequest] = []
        let server = MCPServer { requests.append($0); throw ControlError("模拟请求") }
        for arguments in [["screen": Int.min] as [String: Any], ["screen": 0], ["window_id": 0], ["app": "  "],
                          ["seconds": 0.1, "save_to": "/tmp/unused.mp4"], ["seconds": 601, "save_to": "/tmp/unused.mp4"]] {
            let tool = arguments["seconds"] == nil ? "take_screenshot" : "record_screen"
            let params: [String: Any] = ["name": tool, "arguments": arguments]
            let input = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params])
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(server.respond(to: input))) as? [String: Any])
            XCTAssertEqual((json["result"] as? [String: Any])?["isError"] as? Bool, true)
        }
        XCTAssertTrue(requests.isEmpty, "\(requests)")
        for args in [["capture", "--app", " "], ["capture", "--window", "0"], ["record", "-t", "nan"], ["record", "-t", "601"]] {
            XCTAssertThrowsError(try CommandLineTool.parse(args))
        }
        for t in ["0.5", "600"] { XCTAssertNoThrow(try CommandLineTool.parse(["record", "-t", t])) }
    }
}
