import AppKit
import ApplicationServices

/// 长截图自动滚动：滚一小段，等画面接上再滚下一段，几次没有新内容就认为到底了。
/// 鼠标要留在选区里；移出选区会暂停，移回来继续，随时可以自己接着滚。
@MainActor
final class AutoScroller {
    enum Stop: Equatable {
        case user       // 手动停止
        case bottom     // 滚到底
        case lost       // 连续接不上
        case limit      // 达到长度上限
    }

    /// 系统相关的操作，测试时替换
    struct Environment {
        /// 向下滚动若干像素（pt）
        var scroll: (CGFloat) -> Void
        var pointerInside: () -> Bool
        var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    }

    private(set) var isRunning = false
    /// 已拼接的总高度和连续接不上的帧数，由长截图会话更新
    var totalHeight = 0
    var missedFrames = 0
    var reachedLimit = false
    var onStop: ((Stop) -> Void)?
    private var task: Task<Void, Never>?
    private let environment: Environment
    private let step: CGFloat

    /// 每一步滚过选区高度的三成，留足重叠；吸顶、吸底栏较高时仍能接上
    init(viewHeight: CGFloat, environment: Environment) {
        step = min(max(viewHeight * 0.3, 24), 420)
        self.environment = environment
    }

    func start() {
        guard !isRunning, !reachedLimit else { return }
        isRunning = true
        missedFrames = 0
        task = Task { await run() }
    }

    func stop() { finish(.user) }

    private func finish(_ reason: Stop) {
        guard isRunning else { return }
        isRunning = false
        task?.cancel()
        task = nil
        onStop?(reason)
    }

    private func run() async {
        var idle = 0
        while isRunning, !Task.isCancelled {
            guard environment.pointerInside() else {
                await environment.sleep(.milliseconds(120))
                continue
            }
            let before = totalHeight
            // 拆成小步连续发送，采集到的画面是连续移动的
            let ticks = 8
            for _ in 0..<ticks {
                guard isRunning, environment.pointerInside() else { break }
                environment.scroll((step / CGFloat(ticks)).rounded(.up))
                await environment.sleep(.milliseconds(16))
            }
            // 等拼接结果；网页懒加载时新内容会晚一点出来，越往后等得越久
            let patience = 12 + idle * 14
            for _ in 0..<patience where totalHeight == before && isRunning && !reachedLimit {
                await environment.sleep(.milliseconds(50))
            }
            guard isRunning else { return }
            if reachedLimit { finish(.limit); return }
            if totalHeight > before {
                idle = 0
                missedFrames = 0
                await environment.sleep(.milliseconds(40))
                continue
            }
            if missedFrames >= 4 { finish(.lost); return }
            idle += 1
            if idle >= 3 { finish(.bottom); return }
        }
    }

    // MARK: - 系统事件

    /// 向其他应用发送滚动事件需要辅助功能权限。没有时请求一次，返回当前是否可用。
    static func requestAccess() -> Bool {
        CGPreflightPostEventAccess() || CGRequestPostEventAccess()
    }

    static func openAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
    }

    /// 对 rect（全局 Cocoa 坐标）内的内容滚动
    static func live(in rect: CGRect) -> Environment {
        Environment(scroll: { distance in
            // 负值是向下滚，不受「自然滚动」设置影响
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -Int32(distance), wheel2: 0, wheel3: 0)?
                .post(tap: .cghidEventTap)
        }, pointerInside: { rect.contains(NSEvent.mouseLocation) })
    }

    /// 滚动事件总是送到鼠标下的窗口，开始前把鼠标放进选区
    static func movePointer(into rect: CGRect) {
        guard !rect.insetBy(dx: 4, dy: 4).contains(NSEvent.mouseLocation) else { return }
        let height = NSScreen.screens.first?.frame.height ?? 0
        CGWarpMouseCursorPosition(CGPoint(x: rect.midX, y: height - rect.midY))
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}
