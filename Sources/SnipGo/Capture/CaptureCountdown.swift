import AppKit

/// 延时截图的倒计时：屏幕下方显示剩余秒数，不抢焦点、不挡鼠标，截图前撤下
@MainActor
enum CaptureCountdown {
    static func run(seconds: Int) async throws {
        let mouse = NSEvent.mouseLocation
        // 合盖、插拔显示器的瞬间可能一块屏幕都没有
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
        else { throw NSError(domain: "SnipGo", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可用的显示器"]) }
        let size = NSSize(width: 150, height: 92)
        let panel = FloatingPanel(rect: NSRect(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.minY + 48,
                                               width: size.width, height: size.height))
        panel.ignoresMouseEvents = true
        panel.canHide = false
        let content = HUDBackgroundView(frame: NSRect(origin: .zero, size: size))
        let number = label(size: 40, weight: .semibold, frame: NSRect(x: 0, y: 32, width: size.width, height: 50))
        let hint = label(size: 12, weight: .regular, frame: NSRect(x: 0, y: 12, width: size.width, height: 17))
        hint.stringValue = "秒后截图 · Esc 取消"
        content.addSubview(number)
        content.addSubview(hint)
        panel.contentView = content
        defer { panel.close() }
        for left in stride(from: seconds, to: 0, by: -1) {
            number.stringValue = String(left)
            panel.orderFrontRegardless()
            try await Task.sleep(for: .seconds(1))
        }
        panel.orderOut(nil)
        try await Task.sleep(for: .milliseconds(80))   // 等倒计时从画面上消失
    }

    private static func label(size: CGFloat, weight: NSFont.Weight, frame: NSRect) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = .monospacedDigitSystemFont(ofSize: size, weight: weight)
        field.textColor = ToolbarStyle.icon
        field.alignment = .center
        field.frame = frame
        return field
    }
}
