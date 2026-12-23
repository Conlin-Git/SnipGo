import AppKit
import SwiftUI
import XCTest
@testable import SnipGo

/// 崩溃、卡死、越界和安全边界
@MainActor
final class StabilityTests: XCTestCase {
    // MARK: 设置导入

    private func file(_ values: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["SnipGoSettings": 1, "values": values], format: .xml, options: 0)
    }

    func testImportRejectsBrokenValues() throws {
        let name = "snipgo.test.broken", target = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { target.removePersistentDomain(forName: name) }
        let nan = String(decoding: try file([SettingsKey.imageQuality: 0.5]), as: UTF8.self)
        for bad in ["nan", "inf", "-inf"] {
            let data = Data(nan.replacingOccurrences(of: "<real>0.5</real>", with: "<real>\(bad)</real>").utf8)
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(bad))
            XCTAssertEqual(try SettingsTransfer.import(data, into: target), 0, bad)
        }
        let bad: [(String, Any)] = [
            (SettingsKey.imageQuality, 7), (SettingsKey.imageQuality, "0.5"), (SettingsKey.imageQuality, true), (SettingsKey.recordFPS, 61), (SettingsKey.recordFPS, "60"), (SettingsKey.gifFPS, 1.5),
            (SettingsKey.captureDelay, -3), (SettingsKey.windowStyle, "glass"), (SettingsKey.recordResolution, 1080), (SettingsKey.recordFormat, "avi"), (SettingsKey.savedCopy, "x"), (SettingsKey.dateFolders, true),
            (SettingsKey.annotationSize, 99), (SettingsKey.annotationColor, -1), (SettingsKey.annotationCustomColor, "red"), ("recentLimit", 0), ("recentLimit", 1e300), ("annotationVariant.0", 999), ("annotationTextStyle", 9),
            ("annotationTextAlignment", 5), ("liveTranslateInterval", 0.001), (SettingsKey.playSound, "yes"), (SettingsKey.playSound, 5), (SettingsKey.translateTarget, 3),
        ]
        for (key, value) in bad { XCTAssertEqual(try SettingsTransfer.import(file([key: value]), into: target), 0, "\(key) = \(value)") }
        XCTAssertTrue((target.persistentDomain(forName: name) ?? [:]).isEmpty)
    }

    /// 每个会导出的键，应用自己写进去的值都要能导回来；以后加了键忘记写校验也会在这里发现
    func testImportAcceptsEverythingTheAppWrites() throws {
        let name = "snipgo.test.good", target = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { target.removePersistentDomain(forName: name) }
        var good: [String: [Any]] = [
            SettingsKey.imageQuality: [0.3, 0.92, 1, 1.0], SettingsKey.imageFormat: ImageFormat.allCases.map(\.rawValue), SettingsKey.recordResolution: RecordingResolution.allCases.map(\.rawValue),
            SettingsKey.savedCopy: SavedCopy.allCases.map(\.rawValue), SettingsKey.windowStyle: WindowStyle.allCases.map(\.rawValue), SettingsKey.dateFolders: DateFolders.allCases.map(\.rawValue),
            SettingsKey.recordFormat: ["mp4", "gif"], SettingsKey.recordFPS: AppSettings.recordRates, SettingsKey.gifFPS: AppSettings.gifRates, SettingsKey.captureDelay: AppSettings.captureDelays,
            SettingsKey.annotationColor: Array(0...AnnotationPalette.customIndex), SettingsKey.annotationSize: [0, 1, 2], SettingsKey.annotationCustomColor: [AnnotationPalette.hex(.systemTeal)],
            SettingsKey.translateTarget: ["en", "zh-Hans"], SettingsKey.filePrefix: ["SnipGo_", "{app}-", ""], SettingsKey.backdrop: [try JSONEncoder().encode(Backdrop())], "stampChoice": ["👍", "picture:\(UUID().uuidString)"],
            "recentLimit": [1, 5, 100], "annotationTextStyle": [0, 1, 2, 3], "annotationTextAlignment": [0, 1, 2], "liveTranslateInterval": LiveTranslationModel.intervals,
        ]
        for tool in AnnotationTool.allCases { good["annotationVariant.\(tool.rawValue)"] = [0] + Array(tool.variants.indices) }
        for key in SettingsTransfer.fixed where good[key] == nil { good[key] = [true, false, 1, 0] }   // 其余都是开关
        for (key, values) in good { for value in values { XCTAssertEqual(try SettingsTransfer.import(file([key: value]), into: target), 1, "\(key) = \(value)") } }
        AppSettings.registerDefaults()
        for (key, value) in UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain) where SettingsTransfer.fixed.contains(key) {
            XCTAssertEqual(try SettingsTransfer.import(file([key: value]), into: target), 1, "默认值 \(key) = \(value)")
        }
    }

    func testBrokenQualityFallsBack() {
        for bad in [Double.nan, .infinity, -.infinity, 0] { XCTAssertEqual(AppSettings.validQuality(bad), 0.92) }
        XCTAssertEqual(AppSettings.validQuality(5), 1)
        XCTAssertEqual(AppSettings.validQuality(0.01), 0.3)
        XCTAssertEqual(AppSettings.validQuality(0.77), 0.77)
    }

    // MARK: 屏幕和尺寸

    func testEmptySizesDoNotProduceBrokenWindows() {
        QuietWindows.install()
        let broken = CaptureCoordinator.editorArea(image: CGSize(width: 800, height: 600), size: .zero, visible: CGRect(x: 0, y: 0, width: 1440, height: 900))
        XCTAssertTrue(broken.area.width.isFinite && broken.area.height.isFinite && broken.zoom.isFinite && broken.area.width > 0, "\(broken)")
        let before = PinManager.count
        PinManager.pin(SmartEditTests.page(CGSize(width: 20, height: 20)) {}, frame: .zero, pointSize: .zero, remember: false)
        XCTAssertEqual(PinManager.count, before)
        LiveWindowPin.open(CapturableWindow(id: 1, rect: CGRect(x: 0, y: 0, width: 100, height: 100)), region: CGRect(x: 900, y: 900, width: 50, height: 50))
    }

    func testFileStampMatchesTheOldFormat() {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        for seconds in stride(from: 0.0, to: 2_000_000_000, by: 86_399 * 911) {
            let date = Date(timeIntervalSince1970: seconds)
            XCTAssertEqual(ImageOutput.stamp(date), f.string(from: date))
        }
    }

    // MARK: 翻译会话

    /// 没有界面就永远拿不到会话：等一会儿报错，不能一直挂着
    func testTranslationWithoutSessionTimesOut() async {
        let translator = UnitTranslator()
        translator.patience = .milliseconds(150)
        do { _ = try await translator.translate(["Hi"], from: "en", to: "zh-Hans"); XCTFail("应当超时") } catch { XCTAssertTrue(error is TranslateLanguages.NoSession, "\(error)") }
        translator.patience = .seconds(60)
        let waiting = Task { try await translator.translate(["Hi"], from: "en", to: "zh-Hans") }
        try? await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        do { _ = try await waiting.value; XCTFail("应当取消") } catch { XCTAssertTrue(error is CancellationError) }
        // 新的请求顶掉旧的，关闭时也都有结果
        let first = Task { try await translator.translate(["A"], from: "en", to: "zh-Hans") }
        try? await Task.sleep(for: .milliseconds(30))
        let second = Task { try await translator.translate(["B"], from: "en", to: "zh-Hans") }
        do { _ = try await first.value; XCTFail("应当被顶掉") } catch { XCTAssertTrue(error is CancellationError) }
        translator.cancel()
        do { _ = try await second.value; XCTFail("应当取消") } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testCardStopsWaitingAndLetsGo() async throws {
        let saved = AppSettings.defaults.object(forKey: SettingsKey.translateTarget)
        AppSettings.defaults.removeObject(forKey: SettingsKey.translateTarget)
        defer { AppSettings.defaults.set(saved, forKey: SettingsKey.translateTarget) }
        func text() -> CGImage {
            SmartEditTests.page(CGSize(width: 600, height: 120)) { ("Please restart the application" as NSString).draw(at: CGPoint(x: 30, y: 40), withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black]) }
        }
        var model: TextPanelModel? = TextPanelModel(image: text(), translate: true)
        model?.patience = .milliseconds(200)
        let end = Date().addingTimeInterval(20)
        while model?.isRecognizing == true || model?.isTranslating == true, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model?.isTranslating, false, "拿不到会话时不能一直转圈")
        XCTAssertNotNil(model?.translateError)
        weak var gone = model
        model = nil
        XCTAssertNil(gone)
        // 刚打开就关掉：后台识别不再拖住整张图和卡片
        var early: TextPanelModel? = TextPanelModel(image: text(), translate: true)
        weak var closed = early
        try await Task.sleep(for: .milliseconds(5))
        early = nil
        XCTAssertNil(closed)
    }

    // MARK: 命令行服务

    /// 请求之后多发来的内容不能让监听空转；断开仍然通知，之后不再通知
    func testExtraBytesDoNotSpin() async throws {
        let folder = URL(fileURLWithPath: "/tmp").appending(path: "snipgo-spin-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        setenv("SNIPGO_SOCKET", folder.appending(path: "c.sock").path, 1)
        defer { unsetenv("SNIPGO_SOCKET"); try? FileManager.default.removeItem(at: folder) }
        let server = ControlServer(), closed = expectation(description: "知道对方断开了")
        server.handle = { _, disconnected in
            await withCheckedContinuation { done in disconnected { closed.fulfill(); done.resume() } }
            return ControlReply(path: "/x")
        }
        server.start()
        defer { server.stop() }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertEqual(try ControlSocket.withAddress(ControlSocket.path) { connect(fd, $0, $1) }, 0)
        XCTAssertTrue(ControlSocket.write(try JSONEncoder().encode(ControlRequest(command: .record, seconds: 5)) + Data([10]), to: fd))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(ControlSocket.write(Data(repeating: 65, count: 300), to: fd))
        try await Task.sleep(for: .milliseconds(100))
        func cpu() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        }
        let before = cpu()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertLessThan(cpu() - before, 0.3, "没有断开也没有新内容时应当闲着")
        close(fd)
        await fulfillment(of: [closed], timeout: 3)
    }

    /// 命令行本来是另一个进程。在同一个进程里模拟时，阻塞的等待要用单独的线程，占满协作线程池的话服务端也跑不动
    nonisolated private static func send(_ request: ControlRequest) async -> ControlReply? {
        await withCheckedContinuation { done in Thread.detachNewThread { done.resume(returning: try? ControlSocket.send(request)) } }
    }

    /// 几十个客户端同时连接，有的不等结果就断开；同时后台在存图、主线程在取文件名。配合 Thread Sanitizer 运行
    func testManyClientsAndSavesAtOnce() async throws {
        let folder = URL(fileURLWithPath: "/tmp").appending(path: "snipgo-many-\(UUID().uuidString.prefix(8))"), pictures = folder.appending(path: "p")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        setenv("SNIPGO_SOCKET", folder.appending(path: "c.sock").path, 1)
        defer { unsetenv("SNIPGO_SOCKET"); try? FileManager.default.removeItem(at: folder) }
        let server = ControlServer()
        server.handle = { request, disconnected in
            disconnected {}
            try await Task.sleep(for: .milliseconds(Int(request.seconds ?? 0)))
            disconnected {}
            return ControlReply(path: "/x\(request.seconds ?? 0)")
        }
        server.start()
        defer { server.stop() }
        let image = SmartEditTests.page(CGSize(width: 60, height: 40)) {}
        let answered = await withTaskGroup(of: Bool.self) { group in
            for i in 0..<48 {
                group.addTask {
                    if i % 4 == 3 { _ = try? await ImageOutput.save(image, pointSize: NSSize(width: 30, height: 20), prepared: nil, directory: pictures, format: .jpg, prefix: "a"); return false }
                    let request = ControlRequest(command: .record, seconds: Double(i % 7) * 5)
                    guard i % 4 == 2 else {
                        // 排队的连接太多时系统会直接拒绝，稍等再连
                        for _ in 0..<50 { if let reply = await Self.send(request) { return reply.path == "/x\(request.seconds ?? 0)" }; try? await Task.sleep(for: .milliseconds(20)) }
                        return false
                    }
                    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                    var on: Int32 = 1
                    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                    _ = try? ControlSocket.withAddress(ControlSocket.path) { connect(fd, $0, $1) }
                    _ = ControlSocket.write(((try? JSONEncoder().encode(request)) ?? Data()) + Data([10]), to: fd)
                    close(fd)
                    return false
                }
            }
            for i in 0..<200 { AppSettings.captureApp = "应用 \(i)"; _ = ImageOutput.stamp(); if i % 20 == 0 { await Task.yield() } }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        AppSettings.captureApp = nil
        XCTAssertEqual(answered, 24, "认真等的都拿到了自己的结果")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pictures.path).count, 12, "同一秒存的也不重名")
        let last = await Self.send(ControlRequest(command: .record, seconds: 1))
        XCTAssertEqual(last?.path, "/x1.0", "之后照常工作")
    }

    func testMCPRejectsWrongTypes() throws {
        var asked: [ControlRequest] = []
        let server = MCPServer { asked.append($0); return ControlReply(path: "/nowhere", width: 1, height: 1) }
        func fails(_ name: String, _ arguments: String) throws {
            let count = asked.count
            let data = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)}}"#.utf8)
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(server.respond(to: data))) as? [String: Any])
            XCTAssertEqual((reply["result"] as? [String: Any])?["isError"] as? Bool, true, arguments)
            XCTAssertEqual(asked.count, count, "参数不对时不能截图：\(arguments)")
        }
        for bad in [#"{"window_id":"7"}"#, #"{"window_id":-1}"#, #"{"window_id":7.5}"#, #"{"window_id":true}"#, #"{"window_id":99999999999}"#, #"{"screen":"2"}"#, #"{"screen":true}"#, #"{"region":[1,2,3,4]}"#, #"{"app":5}"#, #"{"save_to":5}"#] {
            try fails("take_screenshot", bad)
        }
        for bad in [#"{"seconds":true,"save_to":"/tmp/a.mp4"}"#, #"{"seconds":"3","save_to":"/tmp/a.mp4"}"#, #"{"seconds":3,"save_to":"/tmp/a.mp4","microphone":1}"#, #"{"seconds":3,"save_to":"/tmp/a.mp4","microphone":"yes"}"#] {
            try fails("record_screen", bad)
        }
        // null 等于没填；正确的照常发出
        for (good, target) in [(#"{"window_id":null}"#, ControlRequest.Target.screen(nil)), (#"{"window_id":7}"#, .window(7)), (#"{"window_id":7.0}"#, .window(7)), (#"{"screen":2,"app":null}"#, .screen(2))] {
            _ = server.respond(to: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"take_screenshot","arguments":\#(good)}}"#.utf8))
            XCTAssertEqual(asked.last?.target, target, good)
        }
    }

    func testOddDurationsAreReportedNotFatal() {
        setenv("SNIPGO_SOCKET", "/tmp/snipgo-none-\(UUID().uuidString.prefix(8))", 1)
        defer { unsetenv("SNIPGO_SOCKET") }
        for seconds in [Double.nan, .infinity, -.infinity, -5, 1e300] { XCTAssertThrowsError(try ControlSocket.send(ControlRequest(command: .record, seconds: seconds))) }
    }

    /// 音羽发来的按键看不懂时保留原来的快捷键，只有明确清除才清
    func testMalformedShortcutIsNotAClear() {
        var received: [(String, Bool)] = []
        let bridge = OtohaBridge()
        bridge.start(.init(settings: {}, action: { _ in }, changed: { _ in }, shortcut: { received.append(($0, $1 != nil)) }, state: { [:] }))
        bridge.receive(#"{"kind":"shortcut","id":"capture","keyCode":"18","modifiers":1,"characters":"1"}"#)
        bridge.receive(#"{"kind":"shortcut","id":"capture","keyCode":18}"#)
        XCTAssertTrue(received.isEmpty)
        bridge.receive(#"{"kind":"shortcut","id":"capture","keyCode":18,"modifiers":1179648,"characters":"1"}"#)
        bridge.receive(#"{"kind":"shortcut","id":"capture"}"#)
        XCTAssertEqual(received.map(\.1), [true, false])
        DistributedNotificationCenter.default().removeObserver(bridge)
    }

    // MARK: 字幕

    /// 在后台线程排版；中英文行高一致；很多条之后仍留着刚用过的
    func testCaptionsAreDrawnInTheBackground() async throws {
        let painter = TextPainter(render: CGSize(width: 1920, height: 1080))
        let sizes = try await Task.detached { () -> [CGSize] in
            XCTAssertFalse(Thread.isMainThread)
            return try ["Hello world", "这里是字幕", "日本語テキスト"].map { try XCTUnwrap(painter.image($0, size: 50, color: .white, filled: true)).extent.size }
        }.value
        XCTAssertEqual(Set(sizes.map(\.height)), [81], "\(sizes)")
        XCTAssertEqual(painter.image("一\n二\n三", size: 50, color: .white, filled: true)?.extent.height, 59 * 3 + 22)
        let long = try XCTUnwrap(painter.image(String(repeating: "很长的字幕会自动折行 ", count: 20), size: 50, color: .white, filled: false)).extent
        XCTAssertLessThanOrEqual(long.width, 1920 * 0.86 + 60)
        XCTAssertGreaterThan(long.height, 150)
        XCTAssertNil(painter.image(" \n ", size: 50, color: .white, filled: true))
        let kept = try XCTUnwrap(painter.image("常用", size: 20, color: .white, filled: true))
        for i in 0..<(TextPainter.limit * 2) {
            _ = painter.image("第 \(i) 条", size: 12, color: .white, filled: true)
            if i % 40 == 0 { XCTAssertTrue(painter.image("常用", size: 20, color: .white, filled: true) === kept, "一直在用的不丢") }
        }
    }
}
