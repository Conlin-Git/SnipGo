import AppKit
import ScreenCaptureKit

/// 接收命令行的截图和录屏请求。默认关闭：开启后，本机上当前用户运行的任何程序都能借 SnipGo 的录屏权限截屏，
/// 所以由用户自己决定，而且每次截图都会照常弹出缩略图、录屏照常显示边框和菜单栏计时。
@MainActor
final class ControlServer {
    static let shared = ControlServer()
    private var listener: DispatchSourceRead?
    private var endpoint: (path: String, identity: ControlFileIdentity, id: UUID)?
    /// 处理请求；测试时替换。disconnected 在对方提前断开时回调
    var handle: (ControlRequest, _ disconnected: @escaping (@escaping @MainActor () -> Void) -> Void) async throws -> ControlReply = { request, disconnected in
        try await ControlActions.run(request, disconnected: disconnected)
    }

    /// 按偏好设置启动或停止
    func refresh() {
        if AppSettings.allowsAutomation { start() } else { stop() }
    }

    func start() {
        guard listener == nil else { return }
        let path = ControlSocket.path
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let previous = ControlFileIdentity(path) {
            guard previous.isSocket else { NSLog("SnipGo: 命令行服务路径已被其他文件占用"); return }
            previous.removeIfUnchanged(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        // 套接字只有当前用户能读写。umask 是整个进程共用的，改它会影响别的线程正在建的文件；先改权限再 listen，中间也没有人连得上
        guard (try? ControlSocket.withAddress(path) { bind(fd, $0, $1) }) == 0,
              let identity = ControlFileIdentity(path), identity.isSocket else {
            NSLog("SnipGo: 无法创建命令行服务（%d）", errno)
            close(fd)
            return
        }
        guard chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            NSLog("SnipGo: 无法启动命令行服务（%d）", errno)
            close(fd)
            identity.removeIfUnchanged(path)
            return
        }
        let id = UUID()
        endpoint = (path, identity, id)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            var user = uid_t(), group = gid_t()
            guard getpeereid(client, &user, &group) == 0, user == getuid() else { close(client); return }
            Self.serve(client, self, id: id)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        listener = source
    }

    func stop() {
        guard let listener else { return }
        listener.cancel()
        self.listener = nil
        if let endpoint { endpoint.identity.removeIfUnchanged(endpoint.path) }
        endpoint = nil
    }

    private final class Client: @unchecked Sendable {
        let fd: Int32
        private let lock = NSLock()
        private var finished = false
        private var onClose: (@MainActor () -> Void)?
        private var watcher: DispatchSourceRead?
        /// 还在用 fd 的有几处：回写结果，以及监听断开。都用完才能关闭，否则这个编号会被新连接占用，关到别人头上
        private var users = 1

        init(_ fd: Int32) { self.fd = fd }

        /// 对方提前断开（比如按了 ⌃C）时回调一次；再次调用换掉回调
        func whenClosed(_ action: @escaping @MainActor () -> Void) {
            lock.withLock {
                guard !finished else { return }
                onClose = action
                guard watcher == nil else { return }
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
                source.setEventHandler { [weak self] in self?.readable() }
                source.setCancelHandler { [self] in release() }
                users += 1
                watcher = source
                source.resume()
            }
        }

        /// 只关心对方有没有断开。请求之后多发来的内容读掉不管，留着会让系统不停地通知有数据可读
        private func readable() {
            var byte: UInt8 = 0
            let count = recv(fd, &byte, 1, 0)
            guard count == 0 || count < 0 && errno != EAGAIN && errno != EINTR else { return }
            let (source, action) = lock.withLock { (watcher, finished ? nil : onClose) }
            source?.cancel()
            if let action { Task { @MainActor in action() } }
        }

        func finish(_ reply: ControlReply) {
            let source = lock.withLock { finished = true; onClose = nil; return watcher }
            source?.cancel()
            // 对方可能迟迟不读，不能在主线程上等
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                if let data = try? JSONEncoder().encode(reply) { _ = ControlSocket.write(data + Data([10]), to: fd) }
                release()
            }
        }

        private func release() {
            if lock.withLock({ users -= 1; return users == 0 }) { close(fd) }
        }
    }

    private nonisolated static func serve(_ fd: Int32, _ server: ControlServer?, id: UUID) {
        var on: Int32 = 1, timeout = timeval(tv_sec: 10, tv_usec: 0)
        // 对方已经断开时这一步会失败，之后再往里写，系统会用 SIGPIPE 结束整个应用
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else { close(fd); return }
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        DispatchQueue.global(qos: .userInitiated).async {
            let client = Client(fd)
            guard let line = ControlSocket.readLine(fd, limit: 64_000), let request = try? JSONDecoder().decode(ControlRequest.self, from: line) else {
                client.finish(ControlReply(error: "看不懂的请求。"))
                return
            }
            Task { @MainActor in
                // 关闭后即使马上重新开启，旧连接也不能再发起采集。
                guard let server, server.endpoint?.id == id else { client.finish(ControlReply(error: "命令行服务已关闭，请重新连接。")); return }
                do { client.finish(try await server.handle(request, client.whenClosed)) }
                catch { client.finish(ControlReply(error: error.localizedDescription)) }
            }
        }
    }
}

/// 请求对应的实际操作
@MainActor
enum ControlActions {
    static func run(_ request: ControlRequest, disconnected: @escaping (@escaping @MainActor () -> Void) -> Void) async throws -> ControlReply {
        try request.validate()
        guard CGPreflightScreenCaptureAccess() else { throw ControlError("SnipGo 还没有录屏权限，请先在系统设置中允许。") }
        switch request.command {
        case .windows: return ControlReply(windows: try await windows())
        case .capture: return try await capture(request.target)
        case .record: return try await record(request, disconnected: disconnected)
        }
    }

    /// 屏幕上的普通窗口，最前面的在前
    static func windows() async throws -> [ControlReply.Window] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let known = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return ScreenSnapshotter.orderedWindows().compactMap { window in
            guard let match = known[window.id] else { return nil }
            return .init(id: window.id, app: match.owningApplication?.applicationName ?? "", title: match.title ?? "", x: Int(window.rect.minX), y: Int(top - window.rect.maxY),
                         width: Int(window.rect.width), height: Int(window.rect.height))
        }
    }

    /// 要截取的内容：窗口，或一块屏幕上的区域（屏幕本地坐标，左下角原点）
    private enum Source {
        case window(CapturableWindow, ScreenSnapshot)
        case area(ScreenSnapshot, CGRect)
    }

    private static func find(_ target: ControlRequest.Target) async throws -> Source {
        let snapshots = try await ScreenSnapshotter.captureAll()
        guard let first = snapshots.first else { throw ControlError("没有可用的屏幕。") }
        switch target {
        case .screen(let number):
            let screens = NSScreen.screens
            let number = number ?? 1
            guard number > 0, number <= screens.count else { throw ControlError("没有第 \(number) 块屏幕，现在共有 \(screens.count) 块。") }
            guard let shot = snapshots.first(where: { $0.screen == screens[number - 1] }) else { throw ControlError("无法采集第 \(number) 块屏幕。") }
            return .area(shot, CGRect(origin: .zero, size: shot.screen.frame.size))
        case .region(let rect):
            let global = CGRect(x: rect.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - rect.maxY, width: rect.width, height: rect.height)
            guard rect.width >= 1, rect.height >= 1, let shot = snapshots.first(where: { $0.screen.frame.contains(global) }) else { throw ControlError("区域要完整地落在同一块屏幕内。") }
            return .area(shot, global.offsetBy(dx: -shot.screen.frame.minX, dy: -shot.screen.frame.minY))
        case .window(let id):
            guard let window = ScreenSnapshotter.orderedWindows().first(where: { $0.id == id }) else { throw ControlError("没有编号为 \(id) 的窗口，可以先用 snipgo windows 查看。") }
            return .window(window, owner(of: window, in: snapshots) ?? first)
        case .app(let name):
            let list = try await windows()
            guard let match = list.first(where: { $0.app.localizedCaseInsensitiveCompare(name) == .orderedSame }) ?? list.first(where: { $0.app.localizedCaseInsensitiveContains(name) }),
                  let window = ScreenSnapshotter.orderedWindows().first(where: { $0.id == match.id }) else { throw ControlError("「\(name)」没有打开的窗口。") }
            return .window(window, owner(of: window, in: snapshots) ?? first)
        }
    }

    private static func owner(of window: CapturableWindow, in snapshots: [ScreenSnapshot]) -> ScreenSnapshot? {
        func shared(_ s: ScreenSnapshot) -> CGFloat { let r = s.screen.frame.intersection(window.rect); return r.isNull ? 0 : r.width * r.height }
        return snapshots.max { shared($0) < shared($1) }
    }

    private static func capture(_ target: ControlRequest.Target) async throws -> ControlReply {
        let image: CGImage, size: CGSize
        switch try await find(target) {
        case .area(let shot, let rect):
            let scale = CGFloat(shot.image.width) / shot.screen.frame.width
            let pixels = CGRect(x: rect.minX * scale, y: (shot.screen.frame.height - rect.maxY) * scale, width: rect.width * scale, height: rect.height * scale).integral
            guard let part = shot.image.cropping(to: pixels) else { throw ControlError("截取失败。") }
            (image, size) = (part, rect.size)
        case .window(let window, _):
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let match = content.windows.first(where: { $0.windowID == window.id }) else { throw ControlError("窗口已经关闭。") }
            let filter = SCContentFilter(desktopIndependentWindow: match), config = SCStreamConfiguration(), scale = CGFloat(filter.pointPixelScale)
            config.width = Int(window.rect.width * scale)
            config.height = Int(window.rect.height * scale)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            config.captureResolution = .best
            (image, size) = (try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config), window.rect.size)
        }
        let file = try await ImageOutput.prepare(image, pointSize: size)
        RecentCaptures.shared.add(file)   // 弹出缩略图，让用户知道刚刚截了图
        // 历史满了会删掉旧文件，留一会儿让命令行取走
        Task { try? await Task.sleep(for: .seconds(30)); withExtendedLifetime(file) {} }
        return ControlReply(path: file.url.path, width: image.width, height: image.height)
    }

    private static func record(_ request: ControlRequest, disconnected: @escaping (@escaping @MainActor () -> Void) -> Void) async throws -> ControlReply {
        guard let seconds = request.seconds, (0.5...600).contains(seconds) else { throw ControlError("录制时长要在 0.5 到 600 秒之间。") }
        guard !RecordingSession.isRecording, !CaptureCoordinator.shared.isActive else { throw ControlError("SnipGo 正在截图或录屏，请稍后再试。") }
        let source = try await find(request.target)
        guard !RecordingSession.isRecording, !CaptureCoordinator.shared.isActive else { throw ControlError("SnipGo 正在截图或录屏，请稍后再试。") }
        let video: URL = try await withCheckedThrowingContinuation { done in
            let plan = RecordingSession.Plan(seconds: seconds, microphone: request.microphone == true) { done.resume(with: $0) }
            switch source {
            case .area(let shot, let rect): RecordingSession.start(snapshot: shot, rect: rect, plan: plan)
            case .window(let window, let shot):
                RecordingSession.start(snapshot: shot, rect: window.rect.offsetBy(dx: -shot.screen.frame.minX, dy: -shot.screen.frame.minY), window: window, plan: plan)
            }
            // 断开通知可能已排在主线程队列里，不能误停之后新开的录制。
            disconnected { [weak session = RecordingSession.current] in session?.stop() }
        }
        disconnected {}   // 已经录完，之后对方断开不能停掉别的录屏
        var result = video
        if request.gif == true {
            result = video.deletingPathExtension().appendingPathExtension("gif")
            let temporary = ControlFileIdentity(video.path)
            defer { temporary?.removeIfUnchanged(video.path) }
            result = try await GIFExporter.export(video, to: result, unique: true)
        }
        // 命令行会把文件搬走；没来取的话稍后清掉
        if let identity = ControlFileIdentity(result.path) {
            Task { try? await Task.sleep(for: .seconds(120)); identity.removeIfUnchanged(result.path) }
        }
        let size = await RecentRecordings.describe(result)
        return ControlReply(path: result.path, width: size?.width, height: size?.height, duration: size?.duration)
    }
}
