import AppKit
import XCTest
@testable import SnipGo

final class AutomationTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: "/tmp").appending(path: "snipgo-cli-\(UUID().uuidString.prefix(8))")   // 套接字路径不能太长
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func testArguments() throws {
        XCTAssertNil(CommandLineTool.run(["SnipGo"]), "没有命令时照常启动应用")
        XCTAssertNil(CommandLineTool.run(["SnipGo", "--otoha-host"]), "音羽启动时的参数不当成命令")
        XCTAssertNil(CommandLineTool.run(["SnipGo", "-NSDocumentRevisionsDebugMode", "YES"]))
        XCTAssertEqual(try CommandLineTool.parse(["capture"]).request.target, .screen(nil))
        let region = try CommandLineTool.parse(["capture", "--region", "10, 20,300,200", "-o", "a.png", "--json"])
        XCTAssertEqual(region.request.target, .region(CGRect(x: 10, y: 20, width: 300, height: 200)))
        XCTAssertEqual(region.output, "a.png")
        XCTAssertTrue(region.json)
        let record = try CommandLineTool.parse(["record", "--app", "Safari", "-t", "3.5", "-o", "demo.GIF"]).request
        XCTAssertEqual(record, ControlRequest(command: .record, target: .app("Safari"), seconds: 3.5, gif: true))
        for bad in [["capture", "--region", "1,2,3"], ["capture", "--region", "0,0,-5,10"], ["capture", "--screen", "0"], ["capture", "--screen", "1", "--app", "X"], ["record"],
                    ["capture", "-t", "3"], ["capture", "--what"], ["capture", "-o"], ["capture", "--mic"]] {
            XCTAssertThrowsError(try CommandLineTool.parse(bad), bad.joined(separator: " "))
        }
        for target in [ControlRequest.Target.screen(nil), .screen(2), .region(CGRect(x: 1, y: 2, width: 3, height: 4)), .window(9), .app("备忘录")] {
            let request = ControlRequest(command: .capture, target: target)
            XCTAssertEqual(try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(request)), request)
        }
    }

    /// 真正走一遍套接字：请求、出错、对方提前断开、关闭后连不上
    @MainActor
    func testSocketRoundTrip() async throws {
        setenv("SNIPGO_SOCKET", folder.appending(path: "c.sock").path, 1)
        defer { unsetenv("SNIPGO_SOCKET") }
        let server = ControlServer()
        let closed = expectation(description: "知道对方断开了")
        server.handle = { request, disconnected in
            if case .app(let name) = request.target { throw ControlError("「\(name)」没有打开的窗口。") }
            if request.command == .record {
                await withCheckedContinuation { done in disconnected { closed.fulfill(); done.resume() } }
            }
            return ControlReply(path: "/x.png", width: 5, height: 6)
        }
        server.start()
        let mode = try FileManager.default.attributesOfItem(atPath: ControlSocket.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode.map { $0 & 0o077 }, 0, "其他用户不能连接")
        func send(_ request: ControlRequest) async throws -> ControlReply { try await Task.detached { try ControlSocket.send(request) }.value }
        let reply = try await send(ControlRequest(command: .capture))
        XCTAssertEqual(reply, ControlReply(path: "/x.png", width: 5, height: 6))
        do { _ = try await send(ControlRequest(command: .capture, target: .app("X"))); XCTFail("应当报错") } catch { XCTAssertEqual(error.localizedDescription, "「X」没有打开的窗口。") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertEqual(try ControlSocket.withAddress(ControlSocket.path) { connect(fd, $0, $1) }, 0)
        XCTAssertTrue(ControlSocket.write(try JSONEncoder().encode(ControlRequest(command: .record, seconds: 5)) + Data([10]), to: fd))
        try await Task.sleep(for: .milliseconds(200))
        close(fd)
        await fulfillment(of: [closed], timeout: 3)
        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: ControlSocket.path))
        do { _ = try await send(ControlRequest(command: .windows)); XCTFail("应当连不上") } catch { XCTAssertTrue(error.localizedDescription.contains("偏好设置")) }
    }

    /// 对方发了请求却不读结果（比如被 ⌃Z 挂起）时，主线程照常工作；慢慢读也能读全
    @MainActor
    func testSlowReadersDoNotBlockTheApp() async throws {
        setenv("SNIPGO_SOCKET", folder.appending(path: "s.sock").path, 1)
        defer { unsetenv("SNIPGO_SOCKET") }
        let list = (0..<400).map { ControlReply.Window(id: $0, app: "应用 \($0)", title: "一个比较长的窗口标题，用来撑满缓冲区", x: 0, y: 0, width: 1200, height: 800) }
        let server = ControlServer()
        server.handle = { _, _ in ControlReply(windows: list) }
        server.start()
        defer { server.stop() }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertEqual(try ControlSocket.withAddress(ControlSocket.path) { connect(fd, $0, $1) }, 0)
        XCTAssertTrue(ControlSocket.write(try JSONEncoder().encode(ControlRequest(command: .windows)) + Data([10]), to: fd))
        // 主线程真被卡住时由后台断开，免得测试一直等
        let rescue = DispatchWorkItem { close(fd) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: rescue)
        var slowest = 0.0
        for _ in 0..<40 {
            let before = Date()
            try await Task.sleep(for: .milliseconds(20))
            slowest = max(slowest, -before.timeIntervalSinceNow)
        }
        rescue.cancel()
        XCTAssertLessThan(slowest, 1.5, "主线程没有停住")
        let line = try await Task.detached { try XCTUnwrap(ControlSocket.readLine(fd)) }.value
        XCTAssertEqual(try JSONDecoder().decode(ControlReply.self, from: line).windows, list)
        close(fd)
        let other = try await Task.detached { try ControlSocket.send(ControlRequest(command: .windows)) }.value
        XCTAssertEqual(other.windows?.count, 400)
    }

    @MainActor
    func testMCPTools() throws {
        let page = folder.appending(path: "page.png")
        try NSBitmapImageRep(cgImage: SmartEditTests.page(CGSize(width: 3000, height: 1000)) {}).representation(using: .png, properties: [:])?.write(to: page)
        var asked: [ControlRequest] = []
        let server = MCPServer { request in
            asked.append(request)
            if request.command == .windows { return ControlReply(windows: [.init(id: 7, app: "Safari", title: "首页", x: 0, y: 0, width: 800, height: 600)]) }
            return ControlReply(path: page.path, width: 3000, height: 1000)
        }
        func call(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
            let data = try XCTUnwrap(server.respond(to: JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])))
            XCTAssertFalse(data.contains(10), "一条消息占一行")
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return reply["result"] as? [String: Any] ?? reply
        }
        XCTAssertEqual(try call("initialize", ["protocolVersion": "2025-03-26"])["protocolVersion"] as? String, "2025-03-26")
        XCTAssertEqual(try call("initialize", ["protocolVersion": "1999-01-01"])["protocolVersion"] as? String, "2025-11-25")
        XCTAssertNil(server.respond(to: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)), "通知不回答")
        let tools = try XCTUnwrap(try call("tools/list")["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["list_windows", "take_screenshot", "record_screen"])
        XCTAssertNotNil(try call("resources/list")["error"])
        let copy = folder.appending(path: "copy.png")
        let shot = try call("tools/call", ["name": "take_screenshot", "arguments": ["window_id": 7, "save_to": copy.path]])
        XCTAssertEqual(asked.last?.target, .window(7))
        let content = try XCTUnwrap(shot["content"] as? [[String: Any]])
        let image = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(Data(base64Encoded: XCTUnwrap(content[0]["data"] as? String)))))
        XCTAssertEqual(image.pixelsWide, MCPServer.longEdge, "给模型的图缩小")
        XCTAssertEqual(NSBitmapImageRep(data: try Data(contentsOf: copy))?.pixelsWide, 3000, "另存的是原尺寸")
        XCTAssertTrue(FileManager.default.fileExists(atPath: page.path), "历史里的截图不动")
        let twice = try call("tools/call", ["name": "take_screenshot", "arguments": ["window_id": 7, "app": "Safari"]])
        XCTAssertEqual(twice["isError"] as? Bool, true)
        let relative = try call("tools/call", ["name": "record_screen", "arguments": ["seconds": 2, "save_to": "a.mp4"]])
        XCTAssertEqual(relative["isError"] as? Bool, true, "只收绝对路径")
    }

    @MainActor
    func testRecordingsJoinTheHistory() async throws {
        let old = RecentRecordings.file
        RecentRecordings.file = folder.appending(path: "recordings.json")
        defer { RecentRecordings.file = old }
        func gif(_ name: String) throws -> URL {
            let url = folder.appending(path: name), encoder = try GIFEncoder(url: url, width: 40, height: 30)
            try encoder.add([UInt8](repeating: 90, count: 40 * 30 * 4), from: 0, to: 1.5)
            try encoder.finish()
            return url
        }
        let first = try gif("演示.gif"), second = try gif("报错.gif")
        await RecentRecordings.add(first)
        await RecentRecordings.add(second)
        await RecentRecordings.add(first)
        XCTAssertEqual(RecentRecordings.all().map(\.url.lastPathComponent), ["演示.gif", "报错.gif"], "同一个文件只留一条，最近的在前")
        XCTAssertEqual(RecentRecordings.all()[0].item.duration, 1.5, accuracy: 0.02)
        let renamed = folder.appending(path: "发布演示.gif")
        try FileManager.default.moveItem(at: first, to: renamed)
        try FileManager.default.removeItem(at: second)
        XCTAssertEqual(RecentRecordings.all().map(\.url.lastPathComponent), ["发布演示.gif"], "改名后仍能找到，删掉的不列出")
        func rows(_ kind: Int, _ query: String) -> [RecentCaptures.Row] {
            RecentCaptures.rows(captures: [], recordings: RecentRecordings.all(), kind: kind, query: query) { _ in "" }
        }
        XCTAssertEqual(rows(0, "").count, 1)
        XCTAssertEqual(rows(1, "").count, 0, "只看截图")
        XCTAssertEqual(rows(2, "发布 40x30").count, 1)
        XCTAssertEqual(rows(2, "没有的字").count, 0)
        XCTAssertEqual(rows(0, "")[0].canEdit, false, "GIF 不能再剪辑")
        RecentRecordings.remove(renamed)
        XCTAssertTrue(RecentRecordings.all().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path), "只从列表移除")
    }
}
