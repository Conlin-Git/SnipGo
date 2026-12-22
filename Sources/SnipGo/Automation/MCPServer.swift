import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 让 AI 客户端调用截图：标准输入输出上的 JSON-RPC，一行一条消息
final class MCPServer {
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    /// 给模型看的图片长边上限，再大也会被客户端缩小
    static let longEdge = 1568
    private let send: (ControlRequest) throws -> ControlReply

    init(send: @escaping (ControlRequest) throws -> ControlReply = ControlSocket.send) { self.send = send }

    func run() {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty, let reply = respond(to: Data(line.utf8)) else { continue }
            print(String(decoding: reply, as: UTF8.self))
        }
    }

    /// 通知不需要回答，返回 nil
    func respond(to data: Data) -> Data? {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let method = message["method"] as? String else {
            return encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "无法解析"]])
        }
        guard let id = message["id"] else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        func result(_ value: [String: Any]) -> Data? { encode(["jsonrpc": "2.0", "id": id, "result": value]) }
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            return result(["protocolVersion": Self.versions.contains(asked) ? asked : Self.versions[0], "capabilities": ["tools": [String: Any]()],
                           "serverInfo": ["name": "snipgo", "title": "SnipGo", "version": version]])
        case "ping": return result([:])
        case "tools/list": return result(["tools": Self.tools])
        case "tools/call":
            do { return result(["content": try call(params["name"] as? String ?? "", params["arguments"] as? [String: Any] ?? [:]), "isError": false]) }
            catch { return result(["content": [["type": "text", "text": error.localizedDescription]], "isError": true]) }
        default: return encode(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "不支持 \(method)"]])
        }
    }

    private func encode(_ value: [String: Any]) -> Data? { try? JSONSerialization.data(withJSONObject: value, options: .withoutEscapingSlashes) }

    // MARK: 工具

    private static let area: [String: Any] = [
        "screen": ["type": "integer", "description": "第几块屏幕，从 1 开始。都不填时为主屏"],
        "region": ["type": "string", "description": "x,y,宽,高；以主屏左上角为原点，单位 pt，例如 100,80,640,360"],
        "window_id": ["type": "integer", "description": "list_windows 给出的窗口编号；窗口被挡住也能截到"],
        "app": ["type": "string", "description": "应用名称，截取它最前面的窗口，例如 Safari"],
    ]

    private static func tool(_ name: String, _ title: String, _ description: String, _ properties: [String: Any], required: [String] = [], readOnly: Bool = true) -> [String: Any] {
        ["name": name, "title": title, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false],
         "annotations": ["readOnlyHint": readOnly, "openWorldHint": false]]
    }

    private static let tools: [[String: Any]] = [
        tool("list_windows", "列出窗口", "列出屏幕上打开的窗口：编号、应用、标题、位置和大小。截取某个窗口前先用它找到编号。", [:]),
        tool("take_screenshot", "截图", "截取屏幕、区域或某个窗口，返回图片。screen、region、window_id、app 最多填一个。",
             area.merging(["save_to": ["type": "string", "description": "另存一份原尺寸 PNG 到这个绝对路径（可选）"]]) { a, _ in a }, readOnly: false),
        tool("record_screen", "录屏", "录制屏幕、区域或某个窗口若干秒，保存为 MP4；路径以 .gif 结尾时存成 GIF。录完才会返回。",
             area.merging(["seconds": ["type": "number", "description": "录制秒数，0.5 到 600"], "save_to": ["type": "string", "description": "保存的绝对路径，以 .mp4 或 .gif 结尾"],
                           "microphone": ["type": "boolean", "description": "是否录麦克风，默认不录"]]) { a, _ in a }, required: ["seconds", "save_to"], readOnly: false),
    ]

    private func target(_ arguments: [String: Any]) throws -> ControlRequest.Target {
        var found: [ControlRequest.Target] = []
        if let screen = arguments["screen"] as? Int { found.append(.screen(screen)) }
        if let region = arguments["region"] as? String { found.append(.region(try CommandLineTool.region(region))) }
        if let id = arguments["window_id"] as? Int, let id = UInt32(exactly: id) { found.append(.window(id)) }
        if let app = arguments["app"] as? String { found.append(.app(app)) }
        guard found.count <= 1 else { throw ControlError("screen、region、window_id、app 只能填一个。") }
        return found.first ?? .screen(nil)
    }

    private func path(_ arguments: [String: Any]) throws -> String? {
        guard let path = arguments["save_to"] as? String else { return nil }
        guard path.hasPrefix("/") || path.hasPrefix("~") else { throw ControlError("save_to 要写绝对路径。") }
        return path
    }

    private func call(_ name: String, _ arguments: [String: Any]) throws -> [[String: Any]] {
        func text(_ value: String) -> [String: Any] { ["type": "text", "text": value] }
        switch name {
        case "list_windows":
            return [text(try CommandLineTool.json(try send(ControlRequest(command: .windows)).windows ?? []))]
        case "take_screenshot":
            let output = try path(arguments), request = ControlRequest(command: .capture, target: try target(arguments)), reply = try send(request)
            guard let file = reply.path, let image = Self.shrink(URL(fileURLWithPath: file)) else { throw ControlError("读不到截图。") }
            var note = "原图 \(reply.width ?? 0)×\(reply.height ?? 0) 像素"
            if let output { note += "，已保存到 \(try CommandLineTool.deliver(reply, to: output, command: request).path)" }
            return [["type": "image", "data": image.base64EncodedString(), "mimeType": "image/png"], text(note)]
        case "record_screen":
            guard let seconds = (arguments["seconds"] as? NSNumber)?.doubleValue, let output = try path(arguments) else { throw ControlError("要填 seconds 和 save_to。") }
            let request = ControlRequest(command: .record, target: try target(arguments), seconds: seconds, microphone: arguments["microphone"] as? Bool, gif: output.lowercased().hasSuffix(".gif"))
            let reply = try send(request), file = try CommandLineTool.deliver(reply, to: output, command: request)
            return [text(String(format: "已保存到 %@，时长 %.1f 秒，%d×%d", file.path, reply.duration ?? 0, reply.width ?? 0, reply.height ?? 0))]
        default: throw ControlError("没有名为 \(name) 的工具。")
        }
    }

    static func shrink(_ url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: longEdge] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }
}
