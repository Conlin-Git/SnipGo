import AppKit
import XCTest
@testable import SnipGo

/// 音羽按 Resources/OtohaSettings.json 画设置页，这里保证清单与代码一致。
@MainActor
final class HostedModeTests: XCTestCase {
    private func rows() throws -> [[String: Any]] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/OtohaSettings.json")
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(manifest["schema"] as? Int, 1)
        let sections = try XCTUnwrap(manifest["pages"] as? [[String: Any]]).flatMap { $0["sections"] as? [[String: Any]] ?? [] }
        return sections.flatMap { $0["rows"] as? [[String: Any]] ?? [] }
    }

    func testManifestMatchesCode() throws {
        let rows = try rows()
        let byKey = Dictionary(uniqueKeysWithValues: rows.compactMap { row in (row["key"] as? String).map { ($0, row) } })
        func pairs(_ key: String) -> [String] {
            (byKey[key]?["options"] as? [[String: Any]] ?? []).map { "\($0["value"] ?? "")=\($0["title"] ?? "")" }
        }
        XCTAssertEqual(pairs("savedCopy"), SavedCopy.allCases.map { "\($0.rawValue)=\($0.title)" })
        XCTAssertEqual(pairs("dateFolders"), DateFolders.allCases.map { "\($0.rawValue)=\($0.title)" })
        XCTAssertEqual(pairs("imageFormat"), ImageFormat.allCases.map { "\($0.rawValue)=\($0.rawValue)" })
        XCTAssertEqual(pairs("windowStyle"), WindowStyle.allCases.map { "\($0.rawValue)=\($0.title)" })
        XCTAssertEqual(pairs("recordResolution"), RecordingResolution.allCases.map { "\($0.rawValue)=\($0.title)" })
        XCTAssertEqual(pairs("recordFPS"), AppSettings.recordRates.map { "\($0)=\($0) 帧" })
        XCTAssertEqual(pairs("gifFPS"), AppSettings.gifRates.map { "\($0)=\($0) 帧" })
        XCTAssertEqual(byKey["recentLimit"]?["max"] as? Int, RecentCaptureHistory.maximum)

        // 没存过的键，代码按注册的默认值读；没注册的按关闭、空或首个选项读
        AppSettings.registerDefaults()
        let registered = UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)
        for (key, row) in byKey {
            let value = try XCTUnwrap(row["default"] as? NSObject, key)
            if key == SettingsKey.saveDirectory {
                XCTAssertEqual(((value as? String ?? "") as NSString).expandingTildeInPath, AppSettings.defaultSaveDirectory)
            } else if let expected = registered[key] as? NSObject {
                XCTAssertEqual(value, expected, key)
            } else {
                XCTAssertTrue(["recentLimit"].contains(key) ? value == 5 as NSNumber : value == false as NSNumber || value == "" as NSString || value == "none" as NSString, key)
            }
        }
        let shortcuts = rows.filter { $0["type"] as? String == "shortcut" }
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: shortcuts.map { ($0["id"] as? String ?? "", $0["label"] as? String ?? "") }),
                       Dictionary(uniqueKeysWithValues: HotKeyAction.allCases.map { ($0.rawValue, $0.title) }))
        // 新加的偏好设置容易忘记写进清单
        let settings = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SnipGo/Preferences/PreferencesView.swift"), encoding: .utf8)
        let shown = settings.matches(of: #/@AppStorage\((?:SettingsKey\.(\w+)|"(\w+)")\)/#).map { String($0.output.1 ?? $0.output.2 ?? "") }
        XCTAssertGreaterThan(shown.count, 25)
        XCTAssertEqual(shown.filter { byKey[$0] == nil }, ["shortcutConflicts"])
    }

    func testStateCoversManifest() throws {
        let rows = try rows(), state = HostedMode.state
        XCTAssertTrue(JSONSerialization.isValidJSONObject(state))
        let permissions = try XCTUnwrap(state["permissions"] as? [String: String]), notices = try XCTUnwrap(state["notices"] as? [String: String])
        for row in rows {
            guard let id = row["id"] as? String else { continue }
            if row["type"] as? String == "permission" { XCTAssertNotNil(permissions[id], id) }
            if row["type"] as? String == "status" { XCTAssertNotNil(notices[id], id) }
        }
        for (_, list) in try XCTUnwrap(state["options"] as? [String: [[String: Any]]]) { XCTAssertEqual(list.first?["title"] as? String, "系统默认") }
    }

    func testShortcutFromHost() {
        let action = HotKeyAction.openFile, saved = AppSettings.defaults.object(forKey: action.defaultsKey)
        defer { AppSettings.defaults.set(saved, forKey: action.defaultsKey) }
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags, _ text: String) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                             characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
        }
        HostedMode.setShortcut("openFile", press(31, [.command, .shift], "o"))
        XCTAssertEqual(action.shortcut?.displayString, "⇧⌘O")
        HostedMode.setShortcut("openFile", press(31, [.shift], "O"))
        XCTAssertEqual(action.shortcut?.displayString, "⇧⌘O", "没有修饰键的组合不保存")
        XCTAssertNotEqual((HostedMode.state["notices"] as? [String: String])?["shortcuts"], "")
        HostedMode.setShortcut("openFile", press(96, [], ""))
        XCTAssertEqual(action.shortcut?.displayString, "F5")
        HostedMode.setShortcut("openFile", nil)
        XCTAssertNil(action.shortcut)
        HostedMode.setShortcut("missing", nil)
    }

    func testPrefixIsCleaned() {
        let saved = AppSettings.defaults.string(forKey: SettingsKey.filePrefix)
        defer { AppSettings.defaults.set(saved, forKey: SettingsKey.filePrefix) }
        AppSettings.defaults.set("a/b:c", forKey: SettingsKey.filePrefix)
        HostedMode.apply(SettingsKey.filePrefix)
        XCTAssertEqual(AppSettings.defaults.string(forKey: SettingsKey.filePrefix), "abc")
    }
}
