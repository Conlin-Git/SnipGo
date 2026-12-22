import AppKit
import ImageIO
import XCTest
@testable import SnipGo

@MainActor
final class DailyUseTests: XCTestCase {
    private var root: URL!
    private var saved: [String: Any?] = [:]

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for key in [SettingsKey.filePrefix, SettingsKey.saveDirectory, SettingsKey.dateFolders, SettingsKey.saveAt1x] { saved[key] = AppSettings.defaults.object(forKey: key) }
    }

    override func tearDown() async throws {
        for (key, value) in saved { AppSettings.defaults.set(value, forKey: key) }
        try? FileManager.default.removeItem(at: root)
    }

    func testNamesAndFolders() async throws {
        AppSettings.defaults.set("{app}_", forKey: SettingsKey.filePrefix)
        AppSettings.defaults.set(root.path, forKey: SettingsKey.saveDirectory)
        AppSettings.captureApp = "备忘录/测试:版"
        defer { AppSettings.captureApp = nil }
        XCTAssertEqual(AppSettings.filePrefix, "备忘录测试版_", "应用名里的路径分隔符要去掉")
        AppSettings.defaults.set("day", forKey: SettingsKey.dateFolders)
        let image = SmartEditTests.page(CGSize(width: 40, height: 20)) {}
        let url = try await ImageOutput.save(image, pointSize: NSSize(width: 20, height: 10), prepared: nil, format: .heic)
        let day = try XCTUnwrap(DateFolders.day.folder(for: Date()))
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, day)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("备忘录测试版_"))
        XCTAssertEqual(url.pathExtension, "heic")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.heic")
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-03-05T12:00:00Z"))
        XCTAssertEqual(DateFolders.month.folder(for: date), "2026-03")
        XCTAssertNil(DateFolders.none.folder(for: date))
    }

    func testDownscaleOnlyShrinksRetina() {
        let image = SmartEditTests.page(CGSize(width: 400, height: 200)) {}
        AppSettings.defaults.set(true, forKey: SettingsKey.saveAt1x)
        XCTAssertEqual(CaptureCoordinator.scaled(image, size: NSSize(width: 200, height: 100)).width, 200)
        XCTAssertEqual(CaptureCoordinator.scaled(image, size: NSSize(width: 400, height: 200)).width, 400)
        AppSettings.defaults.set(false, forKey: SettingsKey.saveAt1x)
        XCTAssertEqual(CaptureCoordinator.scaled(image, size: NSSize(width: 200, height: 100)).width, 400)
    }

    func testTextCanBeSelectedOnImage() async throws {
        guard LiveTextView.isSupported else { throw XCTSkip("本机不支持实况文本") }
        let image = SmartEditTests.page(CGSize(width: 1200, height: 400)) {
            SmartEditTests.text("Quarterly report", 100, 260, size: 48)
            SmartEditTests.text("会议纪要已经发到邮箱", 100, 120, size: 48)
        }
        let live = LiveTextView(image: image, frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 600, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(live)
        window.orderFrontRegardless()
        defer { window.close() }
        let end = Date().addingTimeInterval(15)
        while !live.isReady, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(live.hasText(at: NSPoint(x: 120, y: 143)), "还不知道位置时不拦鼠标")
        live.setText(try await TextRecognizer.recognize(image))
        XCTAssertTrue(live.transcript.contains("Quarterly report"), live.transcript)
        XCTAssertTrue(live.transcript.contains("会议纪要"), live.transcript)
        XCTAssertTrue(live.hasText(at: NSPoint(x: 120, y: 143)), "文字处可以选")
        XCTAssertFalse(live.hasText(at: NSPoint(x: 560, y: 20)), "空白处交给选区")
        XCTAssertNil(live.hitTest(NSPoint(x: 560, y: 20)))
    }

    func testDuplicateKeepsInsideAndNumbersSteps() {
        let canvas = CaptureCanvas(mode: .screenshot)
        canvas.selection = CGRect(x: 0, y: 0, width: 200, height: 200)
        canvas.changeAnnotations { $0.append(Annotation(tool: .step, color: .red, width: 1, points: [CGPoint(x: 180, y: 20)], fontSize: 18, number: 1)) }
        canvas.selectedIndex = 0
        canvas.duplicateSelected()
        XCTAssertEqual(canvas.annotations.map(\.number), [1, 2])
        XCTAssertEqual(canvas.selectedIndex, 1)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 200, height: 200).contains(canvas.annotations[1].points[0]))
        canvas.undoAnnotationChange()
        XCTAssertEqual(canvas.annotations.count, 1)
    }

    func testHistoryIsSearchableByText() async throws {
        let previous = ImageOutput.storeDirectory
        ImageOutput.storeDirectory = root
        defer { ImageOutput.storeDirectory = previous }
        var history = RecentCaptureHistory()
        var texts: [URL: String] = [:]
        for line in ["Invoice 2026-118", "会议纪要 第三季度", "Error: connection timed out"] {
            let file = try await ImageOutput.prepare(SmartEditTests.page(CGSize(width: 900, height: 200)) { SmartEditTests.text(line, 40, 80, size: 40) }, pointSize: NSSize(width: 450, height: 100))
            history.add(file)
            texts[file.url] = await ImageOutput.indexText(of: file)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.textIndex.path))
        }
        func find(_ q: String) -> [String] { RecentCaptures.filter(history.entries, query: q) { texts[$0.url] ?? "" }.map { texts[$0.file.url]! } }
        XCTAssertEqual(find("").count, 3)
        XCTAssertEqual(find("invoice").count, 1)
        XCTAssertEqual(find("error TIMED").count, 1, "多个词都要出现，不分大小写")
        XCTAssertEqual(find("会议").count, 1)
        XCTAssertEqual(find("900x200").count, 3)
        XCTAssertEqual(find("不存在").count, 0)
        history.clear()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [], "索引随截图一起删除")
    }

    func testLivePinGeometry() {
        let window = CGRect(x: 100, y: 200, width: 800, height: 600)
        XCTAssertEqual(LiveWindowPin.sourceRect(region: window, in: window), CGRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertEqual(LiveWindowPin.sourceRect(region: CGRect(x: 150, y: 700, width: 200, height: 50), in: window), CGRect(x: 50, y: 50, width: 200, height: 50))
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1055)
        for size in [CGSize(width: 1900, height: 1000), CGSize(width: 300, height: 1000), CGSize(width: 120, height: 60)] {
            let f = LiveWindowPin.initialFrame(for: size, on: screen)
            XCTAssertTrue(screen.contains(f))
            XCTAssertEqual(f.width / f.height, size.width / size.height, accuracy: 0.02)
        }
    }

    func testRemovingOneCaptureDeletesItsFile() async throws {
        let previous = ImageOutput.storeDirectory
        ImageOutput.storeDirectory = root
        defer { ImageOutput.storeDirectory = previous }
        var history = RecentCaptureHistory()
        let image = SmartEditTests.page(CGSize(width: 40, height: 20)) {}
        var file: CaptureFile? = try await ImageOutput.prepare(image, pointSize: NSSize(width: 20, height: 10))
        history.add(file!)
        history.add(try await ImageOutput.prepare(image, pointSize: NSSize(width: 20, height: 10)))
        history.remove(file!)
        file = nil
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
    }
}
