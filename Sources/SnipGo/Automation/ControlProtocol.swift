import CoreGraphics
import Foundation

/// 命令行（以及由它提供的 MCP）与正在运行的 SnipGo 之间的一问一答，各占一行 JSON。
/// 坐标以主屏左上角为原点，单位 pt，与系统的 screencapture 一致。
struct ControlRequest: Codable, Equatable {
    enum Command: String, Codable { case windows, capture, record }

    enum Target: Codable, Equatable {
        case screen(Int?)            // 第几块屏幕，从 1 开始；nil 为主屏
        case region(CGRect)
        case window(UInt32)
        case app(String)             // 该应用最前面的窗口
    }

    var command: Command
    var target: Target = .screen(nil)
    /// 录制秒数
    var seconds: Double?
    var microphone: Bool?
    var gif: Bool?

    /// 客户端与接收端共用的检查。先核对编号，再减一取屏幕，避免越界和整数溢出。
    func validate() throws {
        switch target {
        case .screen(let number?) where number < 1: throw ControlError("屏幕编号从 1 开始。")
        case .window(0): throw ControlError("请选择有效的窗口编号。")
        case .app(let name) where name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            throw ControlError("请填写应用名称。")
        case .region(let rect):
            guard rect.size.width >= 1, rect.size.height >= 1, rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.maxX.isFinite, rect.maxY.isFinite else { throw ControlError("区域宽高至少为 1，坐标必须是有限数。") }
        default: break
        }
        if command == .record {
            guard let seconds, (0.5...600).contains(seconds) else { throw ControlError("录制时长要在 0.5 到 600 秒之间。") }
        }
    }
}

struct ControlReply: Codable, Equatable {
    struct Window: Codable, Equatable {
        var id: UInt32
        var app: String
        var title: String
        var x: Int, y: Int, width: Int, height: Int
    }

    var error: String?
    /// 结果文件，由命令行复制到用户指定的位置
    var path: String?
    var width: Int?
    var height: Int?
    var duration: Double?
    var windows: [Window]?
}

struct ControlError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// 清理临时文件时核对目录项本身。用户可能已经把别的文件放到了原处。
struct ControlFileIdentity: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    let isSocket: Bool

    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        isSocket = (info.st_mode & S_IFMT) == S_IFSOCK
    }

    func removeIfUnchanged(_ path: String) {
        if Self(path) == self { unlink(path) }
    }
}

/// 本机套接字，只有当前用户能连接
enum ControlSocket {
    static var path: String {
        if let custom = ProcessInfo.processInfo.environment["SNIPGO_SOCKET"], !custom.isEmpty { return custom }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SnipGo/control.sock").path
    }

    static func withAddress<R>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) throws -> R {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw ControlError("套接字路径太长。") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    }

    static func write(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n <= 0 { if n < 0, errno == EINTR { continue }; return false }
                sent += n
            }
            return true
        }
    }

    /// 读到换行为止；对方关闭或超出上限时返回 nil
    static func readLine(_ fd: Int32, limit: Int = 4_000_000) -> Data? {
        var data = Data(), chunk = [UInt8](repeating: 0, count: 65_536)
        while data.count <= limit {
            let n = read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            let end = chunk[..<n].firstIndex(of: 10) ?? n
            guard end <= limit - data.count else { return nil }
            data.append(contentsOf: chunk[..<end])
            if end < n { return data }
        }
        return nil
    }

    /// 命令行一侧：发出请求并等待结果
    static func send(_ request: ControlRequest) throws -> ControlReply {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlError("无法创建连接。") }
        defer { close(fd) }
        // SnipGo 卡住时不能一直等。录屏要等录完，GIF 还要转换，按时长放宽
        let seconds = request.seconds.flatMap { $0.isFinite ? $0 : nil } ?? 0
        let limit = request.command == .record ? 600 + min(max(seconds, 0), 600) * 3 : 120
        var on: Int32 = 1, sending = timeval(tv_sec: 10, tv_usec: 0), waiting = timeval(tv_sec: Int(limit), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sending, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &waiting, socklen_t(MemoryLayout<timeval>.size))
        guard try withAddress(path, { connect(fd, $0, $1) }) == 0 else {
            throw ControlError("连接不上 SnipGo。请先打开 SnipGo，并在 偏好设置 › 命令行和 AI 中打开「允许命令行和 AI 客户端截图」。")
        }
        guard write(try JSONEncoder().encode(request) + Data([10]), to: fd), let line = readLine(fd) else { throw ControlError("SnipGo 没有返回结果，可能已经退出或没有响应。") }
        let reply = try JSONDecoder().decode(ControlReply.self, from: line)
        if let error = reply.error { throw ControlError(error) }
        return reply
    }
}
