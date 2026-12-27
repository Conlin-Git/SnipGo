import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class HistoryDeepAuditTests: XCTestCase {
    func testClearingAndQuittingCleanUpEvictedScreenshotsHeldByAClient() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let history = RecentCaptures(), oldStore = ImageOutput.storeDirectory, oldRecordings = RecentRecordings.file
        let defaults = AppSettings.defaults, keys = ["recentLimit", SettingsKey.keepRecent]
        let old = keys.map { ($0, defaults.object(forKey: $0)) }
        ImageOutput.storeDirectory = folder
        RecentRecordings.file = folder.appending(path: "recordings.json")
        defaults.set(1, forKey: "recentLimit")
        defaults.set(true, forKey: SettingsKey.keepRecent)
        defer {
            history.clear()
            ImageOutput.finishCleanup()
            ImageOutput.storeDirectory = oldStore
            RecentRecordings.file = oldRecordings
            for (key, value) in old { defaults.set(value, forKey: key) }
            try? FileManager.default.removeItem(at: folder)
        }
        let size = CGSize(width: 60, height: 40), image = SmartEditTests.page(size) {}
        func add() async throws -> CaptureFile {
            let file = try await ImageOutput.prepare(image, pointSize: size)
            history.add(file, showsThumbnail: false)
            return file
        }
        let first = try await add(), last = try await add()
        defer { withExtendedLifetime((first, last)) {} }
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path))
        history.finishBeforeExit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: last.url.path))
        let next = try await add()
        history.clear()
        ImageOutput.finishCleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: last.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: next.url.path))
    }

    func testClearingHistoryWhileLoadingDoesNotRestoreDeletedScreenshots() async throws {
        QuietWindows.install()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let history = RecentCaptures(), oldStore = ImageOutput.storeDirectory, oldRecordings = RecentRecordings.file
        let key = SettingsKey.keepRecent, keep = AppSettings.defaults.object(forKey: key)
        ImageOutput.storeDirectory = folder
        RecentRecordings.file = folder.appending(path: "recordings.json")
        AppSettings.defaults.set(true, forKey: key)
        defer {
            history.clear()
            ImageOutput.finishCleanup()
            ImageOutput.storeDirectory = oldStore
            RecentRecordings.file = oldRecordings
            AppSettings.defaults.set(keep, forKey: key)
            try? FileManager.default.removeItem(at: folder)
        }
        let size = CGSize(width: 60, height: 40)
        let image = SmartEditTests.page(size) {}
        let file = try await ImageOutput.prepare(image, pointSize: size)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: file.url.path)
        let pending = history.restoreStoredFiles()
        history.clear()
        history.finishBeforeExit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path), "退出时不能依赖主线程异步回调")
        await pending.value
        ImageOutput.finishCleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        let saved = try await ImageOutput.save(image, pointSize: size, prepared: file, directory: folder, format: .png)
        XCTAssertEqual(NSBitmapImageRep(data: try Data(contentsOf: saved))?.pixelsWide, 60)
    }

    func testInsertingAndEvictingScreenshotsDoesNotSelectADifferentFile() async throws {
        QuietWindows.install()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let history = RecentCaptures(), oldStore = ImageOutput.storeDirectory, oldRecordings = RecentRecordings.file
        let limit = AppSettings.defaults.object(forKey: "recentLimit")
        ImageOutput.storeDirectory = folder
        RecentRecordings.file = folder.appending(path: "recordings.json")
        AppSettings.defaults.set(3, forKey: "recentLimit")
        defer {
            history.clear()
            ImageOutput.finishCleanup()
            ImageOutput.storeDirectory = oldStore
            RecentRecordings.file = oldRecordings
            AppSettings.defaults.set(limit, forKey: "recentLimit")
            try? FileManager.default.removeItem(at: folder)
        }
        let size = CGSize(width: 50, height: 30), image = SmartEditTests.page(size) {}
        func add() async throws -> URL {
            let file = try await ImageOutput.prepare(image, pointSize: size)
            history.add(file, showsThumbnail: false)
            return file.url
        }
        let first = try await add(), second = try await add()
        history.show()
        func find(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, table.dataSource === history { return table }
            return view.subviews.lazy.compactMap(find).first
        }
        let table = try XCTUnwrap(NSApp.windows.compactMap(\.contentView).compactMap(find).first)
        defer { table.window?.close() }
        func selected() -> [URL] {
            table.selectedRowIndexes.compactMap { history.tableView(table, pasteboardWriterForRow: $0) as? URL }
        }
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        XCTAssertEqual(selected(), [second, first])
        _ = try await add()
        XCTAssertEqual(selected(), [second, first])
        _ = try await add()
        XCTAssertEqual(selected(), [second])
        _ = try await add()
        XCTAssertTrue(selected().isEmpty)
    }
}
