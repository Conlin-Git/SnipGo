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
        guard let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
            return encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "无法解析"]])
        }
        guard let message = json as? [String: Any], let method = message["method"] as? String else {
            return encode(["jsonrpc": "2.0", "id": (json as? [String: Any])?["id"] ?? NSNull(), "error": ["code": -32600, "message": "不是有效的请求"]])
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
            do {
                let name = params["name"] as? String ?? ""
                guard params.keys.allSatisfy({ ["name", "arguments", "_meta", "task"].contains($0) }),
                      let arguments = (params["arguments"] ?? [String: Any]()) as? [String: Any] else {
                    throw ControlError("请把工具参数放进 arguments 对象。")
                }
                // 与 tools/list 共用字段表，拼错范围时绝不能退回到主屏。
                if let schema = Self.tools.first(where: { $0["name"] as? String == name })?["inputSchema"] as? [String: Any],
                   let fields = schema["properties"] as? [String: Any], let extra = arguments.keys.first(where: { fields[$0] == nil }) {
                    throw ControlError("不支持参数 \(extra)。")
                }
                return result(["content": try call(name, arguments), "isError": false])
            } catch { return result(["content": [["type": "text", "text": error.localizedDescription]], "isError": true]) }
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

    /// 填了的参数类型不对就报错。不能当作没填：那样会改截整个屏幕，把没打算给的内容也交出去。null 等于没填。
    private static func value<T>(_ arguments: [String: Any], _ key: String, _ kind: String, _ convert: (Any) -> T?) throws -> T? {
        guard let raw = arguments[key], !(raw is NSNull) else { return nil }
        guard let value = convert(raw) else { throw ControlError("\(key) 要填\(kind)。") }
        return value
    }
    /// JSON 的 true 和 1 都会变成 NSNumber，要分开
    private static func isBool(_ value: Any) -> Bool { (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }
    private static func number(_ value: Any) -> NSNumber? { isBool(value) ? nil : value as? NSNumber }

    private func target(_ arguments: [String: Any]) throws -> ControlRequest.Target {
        var found: [ControlRequest.Target] = []
        if let screen = try Self.value(arguments, "screen", "整数", { Self.number($0) as? Int }) { found.append(.screen(screen)) }
        if let region = try Self.value(arguments, "region", "文字", { $0 as? String }) { found.append(.region(try CommandLineTool.region(region))) }
        if let id = try Self.value(arguments, "window_id", " list_windows 给出的整数编号", { (Self.number($0) as? Int).flatMap(UInt32.init(exactly:)) }) { found.append(.window(id)) }
        if let app = try Self.value(arguments, "app", "文字", { $0 as? String }) { found.append(.app(app)) }
        guard found.count <= 1 else { throw ControlError("screen、region、window_id、app 只能填一个。") }
        return found.first ?? .screen(nil)
    }

    private func path(_ arguments: [String: Any], extensions: [String]) throws -> String? {
        guard let path = try Self.value(arguments, "save_to", "文字", { $0 as? String }) else { return nil }
        guard path.hasPrefix("/") || path == "~" || path.hasPrefix("~/") else { throw ControlError("save_to 要写绝对路径。") }
        try CommandLineTool.checkOutput(path)
        let target = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        var folder: ObjCBool = false
        if !FileManager.default.fileExists(atPath: target.path, isDirectory: &folder) || !folder.boolValue {
            guard extensions.contains(target.pathExtension.lowercased()) else {
                throw ControlError("save_to 要以 .\(extensions.joined(separator: " 或 .")) 结尾。")
            }
        }
        return path
    }

    private func call(_ name: String, _ arguments: [String: Any]) throws -> [[String: Any]] {
        func text(_ value: String) -> [String: Any] { ["type": "text", "text": value] }
        switch name {
        case "list_windows":
            return [text(try CommandLineTool.json(try send(ControlRequest(command: .windows)).windows ?? []))]
        case "take_screenshot":
            let output = try path(arguments, extensions: ["png"]), request = ControlRequest(command: .capture, target: try target(arguments))
            try request.validate()
            let reply = try send(request)
            guard let file = reply.path, let image = Self.shrink(URL(fileURLWithPath: file)) else { throw ControlError("读不到截图。") }
            var note = "原图 \(reply.width ?? 0)×\(reply.height ?? 0) 像素"
            if let output { note += "，已保存到 \(try CommandLineTool.deliver(reply, to: output, command: request).path)" }
            return [["type": "image", "data": image.base64EncodedString(), "mimeType": "image/png"], text(note)]
        case "record_screen":
            guard let seconds = try Self.value(arguments, "seconds", "数字", { Self.number($0)?.doubleValue }),
                  let output = try path(arguments, extensions: ["mp4", "gif"]) else { throw ControlError("要填 seconds 和 save_to。") }
            let microphone = try Self.value(arguments, "microphone", " true 或 false", { Self.isBool($0) ? $0 as? Bool : nil })
            let request = ControlRequest(command: .record, target: try target(arguments), seconds: seconds, microphone: microphone, gif: output.lowercased().hasSuffix(".gif"))
            try request.validate()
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
