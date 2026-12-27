import CoreGraphics
import Foundation

/// 命令行用法。实际的截图和录屏由正在运行的 SnipGo 完成，这里只负责发请求和存文件。
enum CommandLineTool {
    static let usage = """
    用法：snipgo <命令> [选项]

      windows                      列出屏幕上的窗口（JSON）
      capture [范围] [-o 文件]      截图，保存为 PNG
      record  [范围] -t 秒数 [-o 文件] [--mic]
                                   录屏，保存为 MP4；文件名以 .gif 结尾时存成 GIF
      mcp                          作为 MCP 服务运行，供 AI 客户端调用

    范围（默认为主屏）：
      --screen 2                   第几块屏幕
      --region x,y,宽,高            以主屏左上角为原点，单位 pt
      --window 1234                窗口编号，由 windows 命令给出
      --app Safari                 该应用最前面的窗口

      -o 文件                       省略时存到当前文件夹
      --json                       以 JSON 输出文件位置和尺寸

    需要先打开 SnipGo，并在 偏好设置 › 命令行和 AI 中允许。
    """

    struct Options: Equatable {
        var request: ControlRequest
        var output: String?
        var json = false
    }

    /// 第一个参数是命令时按命令行运行，返回退出码；否则返回 nil，照常启动应用
    static func run(_ arguments: [String]) -> Int32? {
        guard arguments.count > 1 else { return nil }
        let command = arguments[1]
        if ["help", "--help", "-h"].contains(command) { print(usage); return 0 }
        guard ["windows", "capture", "record", "mcp"].contains(command) else { return nil }
        if command == "mcp" { MCPServer().run(); return 0 }
        do {
            let options = try parse(Array(arguments.dropFirst()))
            let reply = try ControlSocket.send(options.request)
            if options.request.command == .windows {
                print(try json(reply.windows ?? []))
                return 0
            }
            let file = try deliver(reply, to: options.output, command: options.request)
            if options.json {
                print(try json(ControlReply(path: file.path, width: reply.width, height: reply.height, duration: reply.duration)))
            } else { print(file.path) }
            return 0
        } catch {
            FileHandle.standardError.write(Data(("snipgo: " + error.localizedDescription + "\n").utf8))
            return 1
        }
    }

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func parse(_ arguments: [String]) throws -> Options {
        guard let name = arguments.first, let command = ControlRequest.Command(rawValue: name) else { throw ControlError("不认识的命令。") }
        var options = Options(request: ControlRequest(command: command)), rest = arguments.dropFirst(), targets = 0
        func value(_ option: String) throws -> String {
            guard let next = rest.popFirst() else { throw ControlError("\(option) 后面缺少内容。") }
            return next
        }
        while let option = rest.popFirst() {
            switch option {
            case "-o", "--output":
                let path = try value(option)
                guard !path.hasPrefix("--"), !["-o", "-t"].contains(path) else { throw ControlError("\(option) 后面缺少文件名。") }
                options.output = path
            case "--json": options.json = true
            case "--mic" where command == .record: options.request.microphone = true
            case "-t", "--seconds":
                guard command == .record, let seconds = Double(try value(option)) else { throw ControlError("-t 后面要写录制的秒数，只用于 record。") }
                options.request.seconds = seconds
            case "--screen":
                guard let number = Int(try value(option)), number > 0 else { throw ControlError("--screen 后面要写第几块屏幕，从 1 开始。") }
                options.request.target = .screen(number); targets += 1
            case "--region":
                options.request.target = .region(try region(try value(option))); targets += 1
            case "--window":
                guard let id = UInt32(try value(option)) else { throw ControlError("--window 后面要写窗口编号。") }
                options.request.target = .window(id); targets += 1
            case "--app": options.request.target = .app(try value(option)); targets += 1
            default: throw ControlError("不认识的选项 \(option)，运行 snipgo help 查看用法。")
            }
        }
        guard targets <= 1 else { throw ControlError("范围只能指定一个。") }
        if command == .record {
            guard options.request.seconds != nil else { throw ControlError("录屏要用 -t 指定秒数。") }
            options.request.gif = options.output?.lowercased().hasSuffix(".gif") == true
        }
        try options.request.validate()
        if let output = options.output { try checkOutput(output) }
        return options
    }

    /// 在开始采集前拦下明显无法交付的路径。写入时仍需处理目录被移走等情况。
    static func checkOutput(_ path: String) throws {
        guard !path.isEmpty, !path.utf8.contains(0) else { throw ControlError("保存路径无效。") }
        let target = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let directory = path.hasSuffix("/") ? target : target.deletingLastPathComponent()
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &folder), folder.boolValue else {
            throw ControlError("保存文件夹不存在或无法访问：\(directory.path)")
        }
    }

    static func region(_ text: String) throws -> CGRect {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false).map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4, let x = parts[0], let y = parts[1], let w = parts[2], let h = parts[3],
              x.isFinite, y.isFinite, w > 0, h > 0, (x + w).isFinite, (y + h).isFinite else { throw ControlError("区域的写法是 x,y,宽,高，例如 100,80,640,360。") }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// 把结果存到用户指定的位置。由命令行自己写文件，用的是调用者的权限；不覆盖已有文件夹。
    /// 先复制成同目录的临时文件再改名：录屏可能有好几 GB，同一磁盘上复制不占空间也不用等；中途失败时原来的文件和录屏都还在。
    static func deliver(_ reply: ControlReply, to output: String?, command: ControlRequest) throws -> URL {
        guard let path = reply.path else { throw ControlError("SnipGo 没有返回文件。") }
        let source = URL(fileURLWithPath: path), files = FileManager.default
        let temporary = command.command == .record ? ControlFileIdentity(path) : nil
        var target = URL(fileURLWithPath: ((output ?? ".") as NSString).expandingTildeInPath)
        var isFolder: ObjCBool = false
        let folder = files.fileExists(atPath: target.path, isDirectory: &isFolder) && isFolder.boolValue ? target : target.deletingLastPathComponent()
        let staging = folder.appendingPathComponent(".SnipGo-\(UUID().uuidString).tmp")
        defer { try? files.removeItem(at: staging) }
        try files.copyItem(at: source, to: staging)
        if isFolder.boolValue {
            // 一秒内连着截几张时依次加上序号
            let base = "SnipGo_\(ImageOutput.stamp())"
            var number = 0
            while true {
                target = folder.appendingPathComponent(base + (number == 0 ? "" : "_\(number)") + ".\(source.pathExtension)")
                do { try files.moveItem(at: staging, to: target); break } catch let error as CocoaError where error.code == .fileWriteFileExists { number += 1 }
            }
        } else {
            // 覆盖时沿用原文件的权限；是符号链接就换掉链接本身，不动它指向的文件
            let old = try? files.attributesOfItem(atPath: target.path)
            if old?[.type] as? FileAttributeType == .typeRegular, let mode = old?[.posixPermissions] { try? files.setAttributes([.posixPermissions: mode], ofItemAtPath: staging.path) }
            guard rename(staging.path, target.path) == 0 else { throw ControlError("无法写入 \(target.path)：\(String(cString: strerror(errno)))") }
        }
        temporary?.removeIfUnchanged(path)   // 录屏是临时文件；同路径替换后的成片必须保留
        return target
    }
}
