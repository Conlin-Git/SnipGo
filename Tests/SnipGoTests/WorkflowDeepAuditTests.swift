import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class WorkflowDeepAuditTests: XCTestCase {
    private var root: URL!
    private var oldSocket: String?

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/sg-workflow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        oldSocket = ProcessInfo.processInfo.environment["SNIPGO_SOCKET"]
        setenv("SNIPGO_SOCKET", root.appending(path: "test.sock").path, 1)
    }

    override func tearDown() async throws {
        if let oldSocket { setenv("SNIPGO_SOCKET", oldSocket, 1) } else { unsetenv("SNIPGO_SOCKET") }
        try FileManager.default.removeItem(at: root)
    }

    func testClosingAndReopeningAutomationRejectsThePreviousConnection() async throws {
        let server = ControlServer()
        var captures = 0
        server.handle = { request, _ in
            if request.command == .capture { captures += 1 }
            return ControlReply(width: 123)
        }
        server.start()
        defer { server.stop() }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        XCTAssertEqual(try ControlSocket.withAddress(ControlSocket.path) { connect(fd, $0, $1) }, 0)
        let request = try JSONEncoder().encode(ControlRequest(command: .capture))
        XCTAssertTrue(ControlSocket.write(request, to: fd))
        // 另一个客户端已拿到回答，因此第一个连接已经被接受，但那行请求还没发完。
        func probe() async throws -> Int? {
            try await Task.detached { try ControlSocket.send(.init(command: .windows)).width }.value
        }
        let before = try await probe()
        XCTAssertEqual(before, 123)
        server.stop()
        server.start()
        if ControlSocket.write(Data([10]), to: fd) {
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let line = await Task.detached { ControlSocket.readLine(fd) }.value
            if let line { XCTAssertNotNil(try JSONDecoder().decode(ControlReply.self, from: line).error) }
        }
        XCTAssertEqual(captures, 0)
        let after = try await probe()
        XCTAssertEqual(after, 123)
    }

    func testAutomationNeverRemovesAnOrdinaryFileAtTheSocketLocation() throws {
        let url = URL(fileURLWithPath: ControlSocket.path), server = ControlServer()
        let bytes = Data("已存在的文件".utf8)
        try bytes.write(to: url)
        server.start()
        server.stop()
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        try? FileManager.default.removeItem(at: url)
        server.start()
        try FileManager.default.removeItem(at: url)
        try bytes.write(to: url)
        server.stop()
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testLineLimitDoesNotDependOnPacketSize() throws {
        func read(_ count: Int) throws -> Data? {
            var fds = [Int32](repeating: -1, count: 2)
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw CocoaError(.fileReadUnknown) }
            defer { close(fds[0]); close(fds[1]) }
            XCTAssertTrue(ControlSocket.write(Data(repeating: 65, count: count) + Data([10]), to: fds[0]))
            return ControlSocket.readLine(fds[1], limit: 128)
        }
        XCTAssertEqual(try read(127)?.count, 127)
        XCTAssertEqual(try read(128)?.count, 128)
        XCTAssertNil(try read(129))
    }

    func testInvalidOutputIsRejectedBeforeStartingCaptureOrRecording() throws {
        for path in ["", "--app", "--json", root.appending(path: "missing").path + "/", root.appending(path: "missing/file.png").path] {
            XCTAssertThrowsError(try CommandLineTool.parse(["capture", "-o", path]), path)
        }
        XCTAssertNoThrow(try CommandLineTool.parse(["capture", "-o", root.path + "/"]))
        XCTAssertNoThrow(try CommandLineTool.parse(["capture", "-o", "./--json"]))
        var asked = 0
        let server = MCPServer { _ in asked += 1; throw ControlError("模拟采集") }
        for path in ["~definitely_missing_sg_user/image.png", "/tmp/name\0suffix", root.appending(path: "missing").path + "/video.mp4"] {
            let params: [String: Any] = ["name": "record_screen", "arguments": ["seconds": 0.5, "save_to": path]]
            let input = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params])
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(server.respond(to: input))) as? [String: Any])
            XCTAssertEqual((reply["result"] as? [String: Any])?["isError"] as? Bool, true)
        }
        XCTAssertEqual(asked, 0)
    }

    func testMCPRejectsAnUnrelatedDocumentBeforeSendingAndAcceptsSupportedOutputs() throws {
        var requests: [ControlRequest] = []
        let server = MCPServer { requests.append($0); throw ControlError("模拟采集") }
        func ask(_ name: String, _ path: String) throws {
            var args: [String: Any] = ["save_to": path]
            if name == "record_screen" { args["seconds"] = 1 }
            let params: [String: Any] = ["name": name, "arguments": args]
            let input = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params])
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(server.respond(to: input))) as? [String: Any])
            XCTAssertEqual((response["result"] as? [String: Any])?["isError"] as? Bool, true)
        }
        let note = root.appending(path: "note.txt")
        try Data("原内容".utf8).write(to: note)
        try ask("record_screen", note.path)
        try ask("take_screenshot", note.path)
        XCTAssertTrue(requests.isEmpty)
        requests.removeAll()
        try ask("record_screen", root.appending(path: "demo.MP4").path)
        try ask("record_screen", root.appending(path: "demo.GiF").path)
        try ask("take_screenshot", root.appending(path: "screen.PNG").path)
        try ask("record_screen", root.path)
        XCTAssertEqual(requests.map(\.gif), [false, true, nil, false])
        XCTAssertEqual(try Data(contentsOf: note), Data("原内容".utf8))
    }

    func testRecordingCleanupLeavesNewFilesAndDirectoriesAtTheOldPathAlone() throws {
        let video = root.appending(path: "video.mp4"), fm = FileManager.default
        try Data("原视频".utf8).write(to: video)
        let original = try XCTUnwrap(ControlFileIdentity(video.path))
        try fm.moveItem(at: video, to: root.appending(path: "moved.mp4"))
        let replacement = Data("新内容".utf8)
        try replacement.write(to: video)
        original.removeIfUnchanged(video.path)
        XCTAssertEqual(try Data(contentsOf: video), replacement)
        let current = try XCTUnwrap(ControlFileIdentity(video.path))
        current.removeIfUnchanged(video.path)
        XCTAssertFalse(fm.fileExists(atPath: video.path))
        try fm.createDirectory(at: video, withIntermediateDirectories: false)
        original.removeIfUnchanged(video.path)
        XCTAssertTrue(fm.fileExists(atPath: video.path))
    }

    func testDeliveringARecordingToItsOwnPathLeavesTheResult() throws {
        let file = root.appending(path: "demo.mp4")
        let bytes = Data("模拟录屏".utf8)
        try bytes.write(to: file)
        let result = try CommandLineTool.deliver(ControlReply(path: file.path), to: file.path, command: .init(command: .record, seconds: 1))
        XCTAssertEqual(try Data(contentsOf: result), bytes)
    }

    func testBackdropPinDoesNotDiscardRetinaPixelsBeforeCopy() {
        let key = SettingsKey.saveAt1x, old = AppSettings.defaults.object(forKey: key)
        defer { AppSettings.defaults.set(old, forKey: key) }
        let image = SmartEditTests.page(CGSize(width: 400, height: 200)) {}
        func render(pin: Bool) -> (image: CGImage, size: NSSize) {
            CaptureCoordinator.renderOutput(image, size: NSSize(width: 200, height: 100), backdrop: Backdrop(padding: 20),
                                            isShaped: false, forPin: pin)
        }
        AppSettings.defaults.set(true, forKey: key)
        let pinned = render(pin: true)
        XCTAssertEqual(pinned.size, NSSize(width: 240, height: 140))
        XCTAssertEqual(pinned.image.width, 480)
        XCTAssertEqual(render(pin: false).image.width, 240)
        AppSettings.defaults.set(false, forKey: key)
        XCTAssertEqual(CaptureCoordinator.scaled(pinned.image, size: pinned.size).width, 480)
    }

    func testPinCopiesAtRequestedResolutionButLosslessPinsKeepTheirPixels() async throws {
        QuietWindows.install()
        let board = NSPasteboard.withUniqueName(), oldBoard = ImageOutput.pasteboard
        let defaults = AppSettings.defaults, keys = [SettingsKey.playSound, SettingsKey.saveAt1x, SettingsKey.saveOnCopy,
                                                     SettingsKey.savedCopy, SettingsKey.saveDirectory, SettingsKey.dateFolders, SettingsKey.imageFormat]
        let old = keys.map { ($0, defaults.object(forKey: $0)) }
        defer {
            for (key, value) in old { defaults.set(value, forKey: key) }
            ImageOutput.pasteboard = oldBoard
            board.releaseGlobally()
        }
        ImageOutput.pasteboard = board
        defaults.set(false, forKey: SettingsKey.playSound)
        defaults.set(false, forKey: SettingsKey.saveOnCopy)
        defaults.set(root.path, forKey: SettingsKey.saveDirectory)
        defaults.set("none", forKey: SettingsKey.dateFolders)
        defaults.set("jpg", forKey: SettingsKey.imageFormat)
        defaults.set("path", forKey: SettingsKey.savedCopy)
        let size = CGSize(width: 100, height: 60), image = SmartEditTests.page(CGSize(width: 200, height: 120)) {}
        for (lossless, scale, expected) in [(false, true, 100), (false, false, 200), (true, true, 200)] {
            defaults.set(scale, forKey: SettingsKey.saveAt1x)
            let pin = PinWindow(image: image, frame: CGRect(origin: .zero, size: size), baseSize: size, zoom: 1, lossless: lossless)
            defer { pin.close() }
            board.clearContents()
            pin.copyImage()
            for _ in 0..<200 where board.data(forType: .png) == nil { try await Task.sleep(for: .milliseconds(10)) }
            let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(board.data(forType: .png))))
            XCTAssertEqual(rep.pixelsWide, expected)
            XCTAssertEqual(rep.pixelsHigh, expected * 3 / 5)
            XCTAssertEqual(pin.image.width, 200)
            let saved = try await pin.saveOutput()
            XCTAssertEqual(saved.pathExtension, lossless ? "png" : "jpg")
            XCTAssertEqual(board.string(forType: .string), saved.path)
            XCTAssertEqual(NSBitmapImageRep(data: try Data(contentsOf: saved))?.pixelsWide, expected)
        }
    }

    func testPrefixHandlesCombiningMarksAndLongEmojiWithoutBreakingSave() async throws {
        let image = SmartEditTests.page(CGSize(width: 60, height: 40)) {}
        for input in ["a/\u{301}b:\u{301}", ".\u{FE0F}开头", String(repeating: "👨‍👩‍👧‍👦", count: 45)] {
            let prefix = AppSettings.safePrefix(input)
            XCTAssertFalse(prefix.unicodeScalars.contains { "/:".unicodeScalars.contains($0) })
            XCTAssertEqual(AppSettings.safePrefix(prefix), prefix)
            let url = try await ImageOutput.save(image, pointSize: CGSize(width: 60, height: 40), prepared: nil, directory: root, format: .png, prefix: prefix)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(url.lastPathComponent.utf8.first == 46)
        }
        XCTAssertEqual(AppSettings.safePrefix(String(repeating: "图", count: 46)), String(repeating: "图", count: 45))
    }

    func testMarkdownEscapesTheCaptionAsWellAsThePath() throws {
        let file = root.appending(path: "版本[二]备用] (a)#1.png")
        let markup = try XCTUnwrap(SavedCopy.markdown.text(for: file))
        XCTAssertTrue(markup.hasPrefix(#"![版本\[二\]备用\] (a)#1]("#), markup)
        XCTAssertTrue(markup.contains("%28a%29"))
        XCTAssertTrue(markup.contains("%231.png)"))
    }
}
