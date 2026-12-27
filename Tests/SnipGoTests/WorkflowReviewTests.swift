import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class WorkflowReviewTests: XCTestCase {
    func testLegacyFilePrefixCanStillBeImported() async throws {
        let id = "SnipGoReview." + UUID().uuidString
        let settings = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { settings.removePersistentDomain(forName: id) }
        // 26 个旗帜共 208 字节，v1.9.4 接受这个前缀，含时间与扩展名的文件名仍短于 255 字节。
        let prefix = String(repeating: "🇨🇳", count: 26)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let size = CGSize(width: 80, height: 40)
        let image = SmartEditTests.page(size) {}
        let result = try await ImageOutput.save(image, pointSize: size, prepared: nil, directory: folder, format: .png, prefix: prefix)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.path))
        let data = try PropertyListSerialization.data(fromPropertyList: ["SnipGoSettings": 1, "values": [SettingsKey.filePrefix: prefix]], format: .xml, options: 0)
        var notices = 0
        let count = try SettingsTransfer.import(data, into: settings) { notices += 1 }
        XCTAssertEqual(count, 1, "旧版允许的前缀应当迁移，过长时可在导入时做安全截断")
        XCTAssertEqual(notices, 1)
        XCTAssertEqual(settings.string(forKey: SettingsKey.filePrefix), String(prefix.prefix(25)))
        for invalid in [prefix + "/", prefix + ":x", prefix + "/\u{301}", "." + prefix, String(repeating: "x", count: 46)] {
            let file = try PropertyListSerialization.data(fromPropertyList: ["SnipGoSettings": 1, "values": [SettingsKey.filePrefix: invalid]], format: .xml, options: 0)
            XCTAssertEqual(try SettingsTransfer.import(file, into: settings), 0)
            XCTAssertEqual(settings.string(forKey: SettingsKey.filePrefix), String(prefix.prefix(25)))
        }
    }

    func testHostedHistoryLimitTakesEffectWithoutAnotherCapture() async throws {
        QuietWindows.install()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let oldStore = ImageOutput.storeDirectory, oldRecordings = RecentRecordings.file
        let defaults = AppSettings.defaults, old = defaults.object(forKey: "recentLimit")
        let history = RecentCaptures.shared
        ImageOutput.storeDirectory = root
        RecentRecordings.file = root.appending(path: "recordings.json")
        defer {
            history.clear()
            ImageOutput.finishCleanup()
            ImageOutput.storeDirectory = oldStore
            RecentRecordings.file = oldRecordings
            defaults.set(old, forKey: "recentLimit")
            try? FileManager.default.removeItem(at: root)
        }
        defaults.set(3, forKey: "recentLimit")
        history.clear()
        let size = CGSize(width: 60, height: 40), image = SmartEditTests.page(size) {}
        for _ in 0..<3 {
            let file = try await ImageOutput.prepare(image, pointSize: size)
            history.add(file, showsThumbnail: false)
        }
        func count() -> Int? {
            (Mirror(reflecting: history).descendant("history") as? RecentCaptureHistory)?.entries.count
        }
        XCTAssertEqual(count(), 3)
        defaults.set(1, forKey: "recentLimit")
        HostedMode.apply("recentLimit")
        XCTAssertEqual(RecentCaptureHistory.limit, 1)
        XCTAssertEqual(count(), 1, "音羽设置已改为 1，但历史未缩减")
        history.applyLimit()
        XCTAssertEqual(count(), 1, "独立版的处理作为对照")
    }

    func testHistoryDoesNotPickUnrelatedReplacement() async throws {
        QuietWindows.install()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let stored = RecentRecordings.file
        RecentRecordings.file = root.appending(path: "recordings.json")
        defer { RecentRecordings.file = stored; try? FileManager.default.removeItem(at: root) }
        let movie = root.appending(path: "demo.gif")
        let encoder = try GIFEncoder(url: movie, width: 40, height: 30)
        try encoder.add([UInt8](repeating: 90, count: 40 * 30 * 4), from: 0, to: 1.5)
        try encoder.finish()
        await RecentRecordings.add(movie)
        XCTAssertEqual(RecentRecordings.all().count, 1)
        let entry = try XCTUnwrap(RecentRecordings.all().first)
        let cached = RecentCaptures.Row.recording(entry.item, entry.url)
        var legacy = entry.item
        legacy.bookmark = try movie.bookmarkData(options: .minimalBookmark)
        XCTAssertNotNil(legacy.url)
        XCTAssertNotNil(cached.verifiedRecording)
        try FileManager.default.removeItem(at: movie)
        try Data("新文件".utf8).write(to: movie)
        XCTAssertTrue(RecentRecordings.all().isEmpty, "历史记录不能指向已删除文件的同名替代品")
        XCTAssertNil(legacy.url)
        XCTAssertNil(cached.verifiedRecording, "面板保持打开时也要在复制、拖出前检查")
        let replacement = try RecordingBookmark.make(movie)
        var newer = entry.item
        newer.bookmark = replacement
        XCTAssertNotEqual(cached.identity, RecentCaptures.Row.recording(newer, entry.url).identity)
        let menuItem = NSMenuItem()
        menuItem.representedObject = cached.identity
        XCTAssertEqual(menuItem.representedObject as? RecentCaptures.Row.Identity, cached.identity)
    }

    func testClearDiscardsPendingRecordingAddsButKeepsFiles() async throws {
        QuietWindows.install()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let stored = RecentRecordings.file
        RecentRecordings.file = root.appending(path: "recordings.json")
        defer { RecentRecordings.file = stored; try? FileManager.default.removeItem(at: root) }
        let movie = root.appending(path: "pending.gif")
        let encoder = try GIFEncoder(url: movie, width: 40, height: 30)
        for i in 0..<12 {
            try encoder.add([UInt8](repeating: UInt8(i), count: 40 * 30 * 4), from: Double(i) / 12, to: Double(i + 1) / 12)
        }
        try encoder.finish()
        let queued = RecentRecordings.enqueue(movie)
        RecentRecordings.clear()
        await queued.value
        XCTAssertTrue(RecentRecordings.all().isEmpty)

        // add 开始后在等异步读取媒体信息时清空。
        let clear = Task { @MainActor in RecentRecordings.clear() }
        await RecentRecordings.add(movie)
        await clear.value
        XCTAssertTrue(RecentRecordings.all().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path))
        await RecentRecordings.add(movie)
        XCTAssertEqual(RecentRecordings.all().count, 1, "清空之后的新记录仍可加入")
    }

    func testSameSizeRewriteInvalidatesRecordingBookmark() throws {
        let movie = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: movie) }
        try Data("原始内容".utf8).write(to: movie)
        let item = RecentRecording(bookmark: try RecordingBookmark.make(movie), time: Date(), duration: 1, width: 16, height: 16)
        XCTAssertNotNil(item.url)
        let generation = try movie.resourceValues(forKeys: [.generationIdentifierKey]).generationIdentifier
        if generation != nil, !(generation is NSNull) {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10)], ofItemAtPath: movie.path)
            XCTAssertNotNil(item.url, "内容版本未变，单改文件日期不应丢失原工程")
        }
        let file = try FileHandle(forWritingTo: movie)
        try file.write(contentsOf: Data("外部改写".utf8))
        try file.close()
        XCTAssertNil(item.url)
    }
}
