import AppKit

/// 录完合成鼠标和摄像头时，右下角显示进度；不想等可以跳过，直接进剪辑窗口
@MainActor
final class RenderPanel: NSObject {
    private let panel: FloatingPanel
    private let bar = NSProgressIndicator()
    private let skip: () -> Void
    var progress = 0.0 { didSet { bar.doubleValue = progress } }

    init(skip: @escaping () -> Void) {
        self.skip = skip
        let area = NSScreen.main?.visibleFrame ?? .zero
        panel = FloatingPanel(rect: NSRect(x: area.maxX - 276, y: area.minY + 16, width: 260, height: 74), level: .statusBar)
        super.init()
        let title = NSTextField(labelWithString: "正在合成鼠标和摄像头…")
        title.textColor = ToolbarStyle.icon
        let button = NSButton(title: "跳过", target: self, action: #selector(skipClicked))
        button.toolTip = "先不合成，直接打开剪辑窗口；存储时再合成"
        button.controlSize = .small
        bar.isIndeterminate = false
        bar.maxValue = 1
        let top = NSStackView(views: [title, NSView(), button])
        let stack = NSStackView(views: [top, bar])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.appearance = NSAppearance(named: .darkAqua)
        stack.translatesAutoresizingMaskIntoConstraints = true
        stack.frame = NSRect(origin: .zero, size: panel.frame.size)
        stack.autoresizingMask = [.width, .height]
        for view in [top, bar] { view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true }
        let background = HUDBackgroundView(frame: stack.frame)
        background.addSubview(stack)
        panel.contentView = background
        panel.canHide = false
        panel.orderFrontRegardless()
    }

    var window: NSWindow { panel }
    func close() { panel.close() }

    @objc private func skipClicked() { skip() }
}
