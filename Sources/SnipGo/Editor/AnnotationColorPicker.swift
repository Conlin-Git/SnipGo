import AppKit

/// 自定义标注颜色：使用系统取色盘，浮在截图遮罩之上
@MainActor
final class AnnotationColorPicker: NSObject {
    static let shared = AnnotationColorPicker()
    private var onChange: ((NSColor) -> Void)?

    /// anchor：样式行的屏幕位置，取色盘放在它旁边
    func show(_ color: NSColor, near anchor: NSRect?, onChange: @escaping (NSColor) -> Void) {
        let panel = NSColorPanel.shared
        self.onChange = nil   // 设置初始颜色也会触发回调
        panel.showsAlpha = false
        panel.isContinuous = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.setTarget(self)
        panel.setAction(#selector(changed(_:)))
        panel.color = color
        if !panel.isVisible, let anchor, let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) })?.visibleFrame {
            let size = panel.frame.size
            var x = anchor.maxX + 12
            if x + size.width > screen.maxX { x = anchor.minX - size.width - 12 }
            panel.setFrameOrigin(NSPoint(x: min(max(x, screen.minX), screen.maxX - size.width),
                                         y: min(max(anchor.midY - size.height / 2, screen.minY), screen.maxY - size.height)))
        }
        panel.orderFront(nil)
        self.onChange = onChange
    }

    /// 关闭取色盘；没有打开时返回 false
    @discardableResult
    func close() -> Bool {
        guard onChange != nil else { return false }
        onChange = nil
        let wasVisible = NSColorPanel.shared.isVisible
        NSColorPanel.shared.setTarget(nil)
        NSColorPanel.shared.orderOut(nil)
        return wasVisible
    }

    @objc private func changed(_ panel: NSColorPanel) {
        guard let color = panel.color.usingColorSpace(.sRGB) else { return }
        onChange?(color)
    }
}
