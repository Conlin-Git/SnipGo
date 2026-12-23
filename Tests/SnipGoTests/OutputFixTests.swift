import AppKit
import ImageIO
import SnipCore
import UniformTypeIdentifiers
import XCTest
@testable import SnipGo

/// 识别、输出、历史、钉图、更新和命令行的修复
@MainActor
final class OutputFixTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "snipgo-output-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func names(_ folder: URL? = nil) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: (folder ?? root).path).sorted() }

    private func lines(_ count: Int, width: CGFloat = 1000) -> CGImage {
        SmartEditTests.page(CGSize(width: width, height: CGFloat(count * 50 + 40))) { for i in 0..<count { SmartEditTests.text("Line \(1000 + i) retries failed jobs", 40, CGFloat(20 + i * 50), size: 26) } }
    }

    // MARK: 识别

    /// 关掉卡片后，长截图剩下的分段不再识别；之后手动和后台识别都照常
    func testCancelledRecognitionStops() async throws {
        let long = lines(400)   // 约十段
        _ = try await TextRecognizer.recognize(lines(3))
        let task = Task { try await TextRecognizer.recognize(long) }
        try await Task.sleep(for: .milliseconds(150))
        let start = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("应当取消") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertLessThan(-start.timeIntervalSinceNow, 2)
        let quick = try await TextRecognizer.recognize(lines(3)), quiet = try await TextRecognizer.recognize(lines(3), priority: .background)
        XCTAssertEqual(quick.count, 3)
        XCTAssertEqual(quiet.count, 3, "手动识别取消后，后台识别不会一直被挡住")
        let early = Task { try await TextRecognizer.redactions(in: long, .allText) }
        early.cancel()
        do { _ = try await early.value; XCTFail("应当取消") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    /// 清空历史后重新建索引时会短暂有两个后台识别，手动识别要让两个都停下
    func testManualRecognitionInterruptsEveryBackgroundOne() async throws {
        let big = lines(55, width: 2400)
        let running = (0..<2).map { _ in Task { try await TextRecognizer.recognize(big, priority: .background) } }
        try await Task.sleep(for: .milliseconds(120))
        let found = try await TextRecognizer.recognize(lines(2))
        XCTAssertEqual(found.count, 2)
        for task in running {
            do { _ = try await task.value; XCTFail("应当让出") } catch { XCTAssertTrue(error is TextRecognizer.Interrupted, "\(error)") }
        }
        let again = try await TextRecognizer.recognize(big, priority: .background)
        XCTAssertEqual(again.count, 55, "让出后可以重新来")
    }

    func testRepeatedLinesAreJudgedByTheirHeight() {
        func line(_ text: String, _ y: Double, _ height: Double, x: Double = 10) -> TextFragment { TextFragment(text: text, minX: x, minY: y, maxX: x + 200, maxY: y + height) }
        // 1 倍屏上的小字：相邻两行只隔 11 像素
        var result = [line("一", 80, 9), line("二", 91, 9), line("三", 102, 9)]
        TextRecognizer.append([line("二", 92, 9), line("三", 102, 9), line("四", 113, 9), line("五", 124, 9)], offset: 0, keeping: 100..<Double.infinity, to: &result)
        XCTAssertEqual(result.map(\.text), ["一", "二", "三", "四", "五"])
        // 大字在两段里的框差了十几个像素，仍是同一行；左右不挨着的不算
        var large = [line("标题", 1000, 60)]
        TextRecognizer.append([line("标题", 1014, 58), line("右边", 1010, 60, x: 400)], offset: 0, keeping: 1000..<Double.infinity, to: &large)
        XCTAssertEqual(large.map(\.text), ["标题", "右边"])
    }

    /// 译文沿用原文的颜色
    func testTranslationKeepsTheInkColour() throws {
        let page = SmartEditTests.page(CGSize(width: 900, height: 160)) { SmartEditTests.text("Quarterly report", 60, 60, size: 48, color: NSColor(srgbRed: 0.1, green: 0.3, blue: 0.8, alpha: 1)) }
        let unit = RecognizedText.Unit(lead: "", text: "季度报告", lines: [TextBounds(minX: 60, minY: 52, maxX: 440, maxY: 100)], charWidth: 24)
        let layer = try XCTUnwrap(TranslationOverlay.render([unit], on: page)), pixels = SmartEditTests.rgba(layer).bytes
        var darkest = (255, 255, 255)
        for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 3] == 255 && Int(pixels[i]) + Int(pixels[i + 1]) < darkest.0 + darkest.1 { darkest = (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2])) }
        XCTAssertEqual(Double(darkest.0), 26, accuracy: 24)
        XCTAssertEqual(Double(darkest.1), 77, accuracy: 24)
        XCTAssertEqual(Double(darkest.2), 204, accuracy: 24)
    }

    func testColumnWidthsFollowEdits() {
        let model = TextPanelModel(image: lines(1), translate: false)
        XCTAssertEqual(model.columnWidths, [])
        model.table = [["a", "一段比较长的内容占得更宽"], ["b"], ["", String(repeating: "很长", count: 60), "c"]]
        func width(_ text: String) -> CGFloat { max(64, min(260, ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14)]).width) + 20)) }
        XCTAssertEqual(model.columnWidths, [64, 260, 64])
        model.table[2][1] = "短"
        XCTAssertEqual(model.columnWidths, [64, width("一段比较长的内容占得更宽"), 64], "变短后跟着收窄")
        model.table[0][0] = "第一列改长了一些文字"
        XCTAssertEqual(model.columnWidths[0], width("第一列改长了一些文字"))
        var rows = (0..<400).map { r in (0..<8).map { "\(r)-\($0) 单元格" } }
        model.table = rows
        _ = model.columnWidths
        let start = Date()
        for i in 0..<20 { rows[i][0] += "字"; model.table = rows; _ = model.columnWidths }
        XCTAssertLessThan(-start.timeIntervalSinceNow, 0.5, "改一格不重新量整张表")
    }

    // MARK: 历史

    /// 拖出去的图刚松手就被新截图挤出历史，对方还读得到；用户自己清空则马上删
    func testDroppedFilesOutliveEviction() async throws {
        let store = ImageOutput.storeDirectory, limit = UserDefaults.standard.object(forKey: "recentLimit")
        let recordings = RecentRecordings.file
        RecentRecordings.file = root.appending(path: "recordings.json")
        let folder = root.appending(path: "store")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        ImageOutput.storeDirectory = folder
        UserDefaults.standard.set(1, forKey: "recentLimit")
        defer { ImageOutput.storeDirectory = store; UserDefaults.standard.set(limit, forKey: "recentLimit"); RecentRecordings.file = recordings }
        let image = SmartEditTests.page(CGSize(width: 40, height: 20)) {}, history = RecentCaptures()
        history.dropGrace = .milliseconds(400)
        func add() async throws -> URL {
            let file = try await ImageOutput.prepare(image, pointSize: NSSize(width: 20, height: 10))
            history.add(file, showsThumbnail: false)
            return file.url
        }
        func exists(_ url: URL) -> Bool { ImageOutput.finishCleanup(); return FileManager.default.fileExists(atPath: url.path) }
        func drag(_ url: URL) throws { history.beginDrag([try XCTUnwrap(CaptureFile.load(url))]) }   // 单独一份引用，松手后只由历史保管

        let first = try await add()
        try drag(first)
        let second = try await add()
        XCTAssertTrue(exists(first), "正在拖的不删")
        history.endDrag()
        XCTAssertTrue(exists(first), "刚松手的先留着")
        for _ in 0..<100 where exists(first) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(exists(first), "过一会儿照常删掉")
        try drag(second)
        history.endDrag()
        history.clear()
        for _ in 0..<50 where exists(second) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(exists(second), "清空历史不等")
        let third = try await add()
        try drag(third)
        history.endDrag()
        _ = try await add()
        history.finishBeforeExit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: third.path), "退出前删干净，下次启动不会再出现")
    }

    /// 清空几百张时主线程不等磁盘
    func testManyFilesAreDeletedInTheBackground() async throws {
        let bytes = Data(repeating: 1, count: 4000), preview = SmartEditTests.page(CGSize(width: 8, height: 8)) {}
        var files: [CaptureFile] = []
        for i in 0..<300 {
            let url = root.appending(path: "SnipGo-\(i).png")
            let file = CaptureFile(url: url, byteCount: 4000, width: 8, height: 8, preview: preview)
            for part in [url, file.editBase, file.editRecord, file.textIndex] { try bytes.write(to: part) }
            files.append(file)
        }
        XCTAssertEqual(try names().count, 1200)
        let start = Date()
        files.removeAll()
        let waited = -start.timeIntervalSinceNow
        ImageOutput.finishCleanup()
        XCTAssertLessThan(waited, max(0.01, -start.timeIntervalSinceNow / 2), "主线程只是交代一声")
        XCTAssertEqual(try names(), [], "没有残留")
    }

    func testRecordingsAreFoundByCachedCaptions() throws {
        let item = RecentRecording(bookmark: Data(), time: Date(), duration: 3, width: 640, height: 360)
        let a = URL(fileURLWithPath: "/x/演示.mp4"), b = URL(fileURLWithPath: "/x/报错.mp4")
        func found(_ query: String) -> [URL] {
            RecentCaptures.rows(captures: [], recordings: [(item, a), (item, b)], kind: 0, query: query, captions: { $0 == a ? "先打开设置" : "" }) { _ in "" }.compactMap(\.recording)
        }
        XCTAssertEqual(found("设置"), [a])
        XCTAssertEqual(found("报错"), [b])
        XCTAssertEqual(found("").count, 2)
    }

    // MARK: 输出

    /// 扩展范围的色彩空间建不了 8 位画布，不能因此导不出 JPG
    func testExtendedRangeImagesBecomeJPG() async throws {
        for name in [CGColorSpace.extendedSRGB, CGColorSpace.extendedLinearSRGB, CGColorSpace.extendedDisplayP3] {
            let space = try XCTUnwrap(CGColorSpace(name: name))
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 60, height: 40, bitsPerComponent: 16, bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 30, height: 40))
            let image = try XCTUnwrap(ctx.makeImage())
            XCTAssertEqual(image.colorSpace?.name, name)
            let url = try await ImageOutput.save(image, pointSize: NSSize(width: 30, height: 20), prepared: nil, directory: root, format: .jpg, prefix: "a")
            let bytes = SmartEditTests.rgba(try XCTUnwrap(CGImageSourceCreateImageAtIndex(XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil)), 0, nil))).bytes
            XCTAssertGreaterThan(bytes[(20 * 60 + 10) * 4], 240, name as String)
            XCTAssertLessThan(bytes[(20 * 60 + 10) * 4 + 1], 30)
            XCTAssertEqual(bytes[(20 * 60 + 50) * 4 + 2], 255, "透明处铺白")
            XCTAssertNotNil(ImageCompressor.fit(image, within: 100_000))
        }
    }

    func testCompressedImagesKeepTheirPointSize() throws {
        let image = SmartEditTests.page(CGSize(width: 1400, height: 900)) { for i in 0..<16 { SmartEditTests.text("Row \(i) the quick brown fox", 40, CGFloat(20 + i * 54), size: 30) } }
        for limit in [5_000_000, 60_000, 12_000] {
            let result = try XCTUnwrap(ImageCompressor.fit(image, within: limit, width: 700))
            XCTAssertLessThanOrEqual(result.data.count, limit)
            XCTAssertEqual(try XCTUnwrap(NSImage(data: result.data)).size.width, 700, accuracy: 8, "\(result.width)")
        }
        XCTAssertEqual(try XCTUnwrap(NSImage(data: XCTUnwrap(ImageCompressor.fit(image, within: 5_000_000)).data)).size.width, 1400, accuracy: 1)
    }

    func testStoredCaptureLoadsWithItsPointSize() async throws {
        let store = ImageOutput.storeDirectory
        ImageOutput.storeDirectory = root
        defer { ImageOutput.storeDirectory = store }
        for (pixels, points) in [(1001, 500.5), (999, 333.0), (777, 777.0)] {
            let file = try await ImageOutput.prepare(SmartEditTests.page(CGSize(width: CGFloat(pixels), height: 40)) {}, pointSize: NSSize(width: points, height: 40 * points / Double(pixels)))
            let (image, size) = try await ImageOutput.load(file)
            XCTAssertEqual(image.width, pixels)
            XCTAssertEqual(size.width, try XCTUnwrap(NSImage(contentsOf: file.url)).size.width, accuracy: 0.0001, "和之前用 NSImage 读到的一样")
            let copy = root.appending(path: "另存.png")
            try Data("旧".utf8).write(to: copy)
            try await ImageOutput.export(file, to: copy)
            XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: file.url))
        }
    }

    // MARK: 钉图

    func testClipboardNotesHaveALimitedHeight() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func note(_ text: String) throws -> NSSize {
            board.clearContents()
            board.setString(text, forType: .string)
            return try XCTUnwrap(ClipboardPin.contents(of: board).first).size
        }
        let tall = try note("a" + String(repeating: "\n行", count: 3900))
        XCTAssertLessThan(tall.height, 7000)
        XCTAssertEqual(try note((0..<ClipboardPin.lineLimit).map { "\($0)" }.joined(separator: "\n")).height, try note((0..<ClipboardPin.lineLimit).map { "\($0)" }.joined(separator: "\r\n")).height, accuracy: 1, "正好放得下时不截断")
        XCTAssertGreaterThan(try note("一\n\n\n二").height, try note("一\n二").height, "空行照常保留")
    }

    /// 竖着拍的照片按拍摄方向摆正，宽高和内容一致
    func testRotatedPhotosArePinnedUpright() throws {
        let photo = root.appending(path: "p.jpg"), image = SmartEditTests.page(CGSize(width: 400, height: 200)) {}
        let target = try XCTUnwrap(CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.writeObjects([photo as NSURL])
        let pinned = try XCTUnwrap(ClipboardPin.contents(of: board).first)
        XCTAssertEqual([pinned.image.width, pinned.image.height], [200, 400])
        XCTAssertEqual(pinned.size.height / pinned.size.width, 2, accuracy: 0.01)
    }

    func testLivePinStaysWithinTheScreen() {
        let screen = CGSize(width: 1920, height: 1080)
        for ratio in [0.05, 0.4, 1, 1.78, 12] as [CGFloat] {
            for wanted in [-50, 0, 60, 500, 90_000] as [CGFloat] {
                let width = LivePinPanel.width(wanted, ratio: ratio, on: screen)
                XCTAssertTrue(width > 0 && width <= 1920 && width / ratio <= 1080.5, "\(ratio) \(wanted) → \(width)")
            }
        }
        XCTAssertEqual(LivePinPanel.width(10, ratio: 1.78, on: screen), 120)
        XCTAssertEqual(LivePinPanel.width(700, ratio: 1.78, on: screen), 700)
    }

    // MARK: 更新

    /// 用假的应用和假的 open、mv 走一遍替换脚本的每条路
    func testUpdateScriptAlwaysLeavesAWorkingApp() throws {
        let files = FileManager.default
        func tool(_ name: String, _ body: String, in bin: URL) throws {
            let url = bin.appending(path: name)
            try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        func app(_ url: URL, _ version: String) throws {
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            try version.write(to: url.appending(path: "version"), atomically: true, encoding: .utf8)
        }
        struct Outcome { var status: Int32, version: String?, opened: String, left: [String], work: Bool, script: Bool }
        func run(_ name: String, pid: String = "999999", source: Bool = true, tools: [String: String] = [:]) throws -> Outcome {
            let box = root.appending(path: name), bin = box.appending(path: "bin"), place = box.appending(path: "应用 程序"), work = box.appending(path: "SnipGoUpdate-\(UUID().uuidString)")
            for folder in [bin, place, work] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
            let target = place.appending(path: "SnipGo.app"), staged = work.appending(path: "SnipGo.app"), log = box.appending(path: "opened")
            try app(target, "旧")
            if source { try app(staged, "新") }
            try tool("open", "echo \"$1\" >> '\(log.path)'", in: bin)
            for (name, body) in tools { try tool(name, body, in: bin) }
            let script = box.appending(path: "run.sh")
            try Updater.replacer.write(to: script, atomically: true, encoding: .utf8)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [script.path, pid, staged.path, target.path]
            p.environment = ["PATH": bin.path + ":/usr/bin:/bin"]
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            return Outcome(status: p.terminationStatus, version: try? String(contentsOf: target.appending(path: "version"), encoding: .utf8), opened: (try? String(contentsOf: log, encoding: .utf8)) ?? "",
                           left: try names(place), work: files.fileExists(atPath: work.path), script: files.fileExists(atPath: script.path))
        }
        func check(_ o: Outcome, _ status: Int32, _ version: String, opened: Bool, _ note: String) {
            XCTAssertEqual(o.status, status, note)
            XCTAssertEqual(o.version, version, note)
            XCTAssertEqual(o.opened.split(separator: "\n").count, opened ? 1 : 0, note)
            XCTAssertTrue(!opened || o.opened.hasSuffix("/SnipGo.app\n"), note)
            XCTAssertEqual(o.left, ["SnipGo.app"], note)
            XCTAssertFalse(o.work || o.script, "临时文件都清掉：\(note)")
        }
        check(try run("ok"), 0, "新", opened: true, "正常替换")
        check(try run("missing", source: false), 1, "旧", opened: true, "新应用不完整")
        check(try run("first", tools: ["mv": "exit 1"]), 1, "旧", opened: true, "旧版本挪不开")
        // 第二次改名失败：旧版本已经挪走，要放回来
        check(try run("second", tools: ["mv": "case \"$1\" in *.updating) exit 1;; esac; exec /bin/mv \"$@\""]), 1, "旧", opened: true, "新版本放不进去")
        check(try run("busy", pid: String(ProcessInfo.processInfo.processIdentifier), tools: ["sleep": "exit 0"]), 1, "旧", opened: false, "旧版本一直不退出")
    }

    func testReleasePageStaysOnOurRepository() throws {
        func page(_ url: String) throws -> URL {
            let base = "https://github.com/Conlin-Git/SnipGo/releases/download/v9.9.9/"
            let assets = ["SnipGo-9.9.9.dmg", "SnipGo-9.9.9.dmg.sig"].map { ["name": $0, "browser_download_url": base + $0] }
            return try Updater.parse(JSONSerialization.data(withJSONObject: ["draft": false, "prerelease": false, "tag_name": "v9.9.9", "html_url": url, "assets": assets] as [String: Any])).pageURL
        }
        XCTAssertEqual(try page("https://github.com/Conlin-Git/SnipGo/releases/tag/v9.9.9").lastPathComponent, "v9.9.9")
        XCTAssertEqual(try page("https://example.com/x"), Updater.releasesPage)
    }

    // MARK: 快捷键

    /// 录制时点「×」要一起退出录制；拿不到焦点时不进入录制
    func testClearingWhileRecordingEndsIt() throws {
        QuietWindows.install()
        let action = HotKeyAction.ruler, saved = AppSettings.defaults.object(forKey: action.defaultsKey)
        defer { AppSettings.defaults.set(saved, forKey: action.defaultsKey) }
        action.shortcut = Shortcut(keyCode: 31, modifiers: [.command, .option], key: "O")
        var posted: [Notification.Name] = []
        let tokens = [Notification.Name.shortcutRecordingBegan, .shortcutRecordingEnded, .shortcutsChanged].map { name in NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in posted.append(name) } }
        defer { tokens.forEach(NotificationCenter.default.removeObserver) }
        final class Stubborn: NSView {
            var holds = false
            override var acceptsFirstResponder: Bool { true }
            override func resignFirstResponder() -> Bool { !holds }
        }
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let control = ShortcutRecorderControl(action: action), other = Stubborn(frame: .zero)
        window.contentView?.addSubview(control)
        window.contentView?.addSubview(other)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let clear = try XCTUnwrap(control.subviews.compactMap { $0 as? NSButton }.first)
        control.mouseDown(with: click)
        XCTAssertEqual(posted, [.shortcutRecordingBegan])
        clear.sendAction(clear.action, to: clear.target)
        XCTAssertNil(action.shortcut)
        XCTAssertEqual(posted, [.shortcutRecordingBegan, .shortcutsChanged, .shortcutRecordingEnded], "先说改了再说录完，只重新注册一次")
        clear.sendAction(clear.action, to: clear.target)
        XCTAssertEqual(posted.count, 4, "不在录制时只通知改了")
        // 按新组合键的顺序也一样
        posted = []
        control.mouseDown(with: click)
        control.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0, context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40)))
        XCTAssertEqual(action.shortcut?.displayString, "⇧⌘K")
        XCTAssertEqual(posted, [.shortcutRecordingBegan, .shortcutsChanged, .shortcutRecordingEnded])
        posted = []
        XCTAssertTrue(window.makeFirstResponder(other))
        other.holds = true
        control.mouseDown(with: click)
        XCTAssertEqual(posted, [], "没拿到焦点就不停用全局快捷键")
        other.holds = false
    }

    // MARK: 命令行

    func testResultsAreDeliveredWithoutLosingFiles() throws {
        let files = FileManager.default, content = Data(repeating: 7, count: 300_000)
        func source(_ name: String) throws -> URL { let url = root.appending(path: name); try content.write(to: url); return url }
        let shot = try source("shot.png"), capture = ControlRequest(command: .capture), record = ControlRequest(command: .record, seconds: 1)
        func mode(_ url: URL) -> Int? { (try? files.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int }
        let out = root.appending(path: "out")
        try files.createDirectory(at: out, withIntermediateDirectories: false)
        // 已有的文件被覆盖，权限不变
        let old = out.appending(path: "a.png")
        try Data("旧".utf8).write(to: old)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: old.path)
        XCTAssertEqual(try CommandLineTool.deliver(ControlReply(path: shot.path), to: old.path, command: capture).path, old.path)
        XCTAssertEqual(try Data(contentsOf: old), content)
        XCTAssertEqual(mode(old), 0o600)
        XCTAssertTrue(files.fileExists(atPath: shot.path), "历史里的截图不动")
        // 符号链接换成文件，指向的内容不动
        let real = out.appending(path: "real.txt"), link = out.appending(path: "link.png")
        try Data("别动".utf8).write(to: real)
        try files.createSymbolicLink(at: link, withDestinationURL: real)
        _ = try CommandLineTool.deliver(ControlReply(path: shot.path), to: link.path, command: capture)
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "别动")
        XCTAssertEqual(try Data(contentsOf: link), content)
        // 同一秒存进同一个文件夹，各是各的
        let many = root.appending(path: "many")
        try files.createDirectory(at: many, withIntermediateDirectories: false)
        let saved = try (0..<4).map { _ in try CommandLineTool.deliver(ControlReply(path: shot.path), to: many.path, command: capture) }
        XCTAssertEqual(Set(saved.map(\.lastPathComponent)).count, 4)
        XCTAssertEqual(try names(many).count, 4)
        XCTAssertTrue(saved.allSatisfy { $0.lastPathComponent.hasPrefix("SnipGo_") && $0.pathExtension == "png" })
        // 录屏交付后删掉临时文件；存不了时留着
        let video = try source("v.mp4"), movie = out.appending(path: "v.mp4")
        XCTAssertThrowsError(try CommandLineTool.deliver(ControlReply(path: video.path), to: root.appending(path: "没有/这个/v.mp4").path, command: record))
        XCTAssertTrue(files.fileExists(atPath: video.path))
        _ = try CommandLineTool.deliver(ControlReply(path: video.path), to: movie.path, command: record)
        XCTAssertEqual(try Data(contentsOf: movie), content)
        XCTAssertFalse(files.fileExists(atPath: video.path))
        XCTAssertEqual(try names(out), ["a.png", "link.png", "real.txt", "v.mp4"], "不留下临时文件")
    }

    func testMCPErrorCodesAndConfig() throws {
        let server = MCPServer { _ in throw ControlError("不该请求") }
        func reply(_ text: String) throws -> (code: Int?, id: Any?) {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(server.respond(to: Data(text.utf8)))) as? [String: Any])
            return ((json["error"] as? [String: Any])?["code"] as? Int, json["id"])
        }
        XCTAssertEqual(try reply("{oops").code, -32700)
        XCTAssertEqual(try reply("[1,2]").code, -32600)
        XCTAssertEqual(try reply("3").code, -32600)
        let known = try reply(#"{"jsonrpc":"2.0","id":7}"#)
        XCTAssertEqual(known.code, -32600)
        XCTAssertEqual(known.id as? Int, 7)
        XCTAssertEqual(try reply(#"{"jsonrpc":"2.0","id":8,"method":"nope"}"#).code, -32601)
        let path = #"/Users/a/引"号\目录/SnipGo.app/Contents/MacOS/SnipGo"#
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(CommandLineHelp.mcpConfig(path).utf8)) as? [String: [String: [String: Any]]])
        XCTAssertEqual(config["mcpServers"]?["snipgo"]?["command"] as? String, path)
        XCTAssertEqual(config["mcpServers"]?["snipgo"]?["args"] as? [String], ["mcp"])
        XCTAssertFalse(CommandLineHelp.mcpConfig("/a/b").contains("\\/"))
    }
}
