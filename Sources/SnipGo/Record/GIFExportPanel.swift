import AppKit

/// 录制格式选 GIF 时，录完直接转换；右下角显示进度，可以取消并保留 MP4
@MainActor
final class GIFExportPanel: NSObject {
    private static var current: [GIFExportPanel] = []
    private let panel: FloatingPanel
    private let bar = NSProgressIndicator()
    private var task: Task<Void, Never>?

    static func run(_ source: URL, removesSource: Bool) {
        let export = GIFExportPanel()
        current.append(export)
        export.start(source, removesSource: removesSource)
    }

    private override init() {
        let area = NSScreen.main?.visibleFrame ?? .zero
        panel = FloatingPanel(rect: NSRect(x: area.maxX - 276, y: area.minY + 16, width: 260, height: 74), level: .statusBar)
        super.init()
        let title = NSTextField(labelWithString: "正在生成 GIF…")
        title.textColor = ToolbarStyle.icon
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        cancel.toolTip = "停止转换，保留录好的 MP4"
        cancel.controlSize = .small
        bar.isIndeterminate = false
        bar.maxValue = 1
        let top = NSStackView(views: [title, NSView(), cancel])
        let stack = NSStackView(views: [top, bar])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.appearance = NSAppearance(named: .darkAqua)
        stack.frame = NSRect(origin: .zero, size: panel.frame.size)
        stack.autoresizingMask = [.width, .height]
        let background = HUDBackgroundView(frame: stack.frame)
        background.addSubview(stack)
        panel.contentView = background
        panel.canHide = false
        panel.orderFrontRegardless()
    }

    @objc private func cancel() { task?.cancel() }

    private func start(_ source: URL, removesSource: Bool) {
        task = Task {
            var result = source
            do {
                let target = ImageOutput.uniqueURL(ext: "gif")
                try await GIFExporter.export(source, to: target) { value in Task { @MainActor [weak self] in self?.bar.doubleValue = value } }
                result = target
                if removesSource { try? FileManager.default.removeItem(at: source) }
            } catch is CancellationError {
            } catch { CaptureCoordinator.showError("无法生成 GIF，已保留 MP4", error) }
            panel.close()
            Self.current.removeAll { $0 === self }
            await RecentRecordings.add(result)
            NSWorkspace.shared.activateFileViewerSelecting([result])
        }
    }
}
