import AppKit

@MainActor
final class RecentThumbnailPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(image: NSImage, screen: NSScreen, export: @escaping () -> NSURL?, dropped: @escaping () -> Void = {}, actions: [RecentThumbnailAction: () -> Void], open: @escaping () -> Void) {
        let area = screen.visibleFrame
        let rect = NSRect(x: area.maxX - 222, y: area.minY + 16, width: 206, height: 74)
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        canHide = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        contentView = RecentThumbnailView(image: image, size: rect.size, export: export, dropped: dropped, actions: actions, open: open)
    }

    func present() {
        orderFrontRegardless()
        (contentView as? RecentThumbnailView)?.scheduleDismissal()
    }
}

enum RecentThumbnailAction: CaseIterable {
    case edit, copy, save, pin, delete

    var symbol: String {
        switch self {
        case .edit: return "pencil"
        case .copy: return "doc.on.doc"
        case .save: return "tray.and.arrow.down"
        case .pin: return "pin"
        case .delete: return "trash"
        }
    }

    var title: String {
        switch self {
        case .edit: return "继续编辑"
        case .copy: return "复制"
        case .save: return "保存到文件"
        case .pin: return "钉在桌面"
        case .delete: return "从历史中删除"
        }
    }
}

/// 浮窗不会成为当前窗口，第一次点击就要生效
private final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class RecentThumbnailView: NSVisualEffectView, NSDraggingSource {
    private let preview: NSImageView
    private let export: () -> NSURL?
    private let dropped: () -> Void
    private let actions: [RecentThumbnailAction: () -> Void]
    private let open: () -> Void
    private var buttons: [FirstClickButton] = []
    private var dismissTask: Task<Void, Never>?
    private var press: NSPoint?
    private var dragging = false
    /// 拖到一半时缩略图可能被新截图顶掉，留住自己才等得到拖放结束
    private var whileDragging: RecentThumbnailView?
    private var hovering = false

    init(image: NSImage, size: NSSize, export: @escaping () -> NSURL?, dropped: @escaping () -> Void, actions: [RecentThumbnailAction: () -> Void], open: @escaping () -> Void) {
        self.export = export
        self.dropped = dropped
        self.actions = actions
        self.open = open
        preview = NSImageView(image: image)
        super.init(frame: NSRect(origin: .zero, size: size))
        material = .popover
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        preview.frame = NSRect(x: 8, y: 8, width: 76, height: 58)
        preview.imageScaling = .scaleProportionallyUpOrDown
        addSubview(preview)
        let title = NSTextField(labelWithString: "最近截图")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = NSRect(x: 94, y: 42, width: 105, height: 19)
        addSubview(title)
        for (i, action) in RecentThumbnailAction.allCases.enumerated() {
            let b = FirstClickButton(frame: NSRect(x: 90 + CGFloat(i) * 22, y: 12, width: 22, height: 24))
            b.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: action.title)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
            b.isBordered = false
            b.contentTintColor = .labelColor
            b.toolTip = action.title
            b.tag = i
            b.target = self
            b.action = #selector(actionClicked(_:))
            buttons.append(b)
            addSubview(b)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("打开最近截图")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityPerformPress() -> Bool { open(); return true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return buttons.contains { $0 === hit } ? hit : self
    }

    @objc private func actionClicked(_ sender: NSButton) { actions[RecentThumbnailAction.allCases[sender.tag]]?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    func scheduleDismissal() {
        dismissTask?.cancel()
        guard !hovering, !dragging, press == nil else { return }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.window?.orderOut(nil)
        }
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; dismissTask?.cancel() }
    override func mouseExited(with event: NSEvent) { hovering = false; scheduleDismissal() }

    override func mouseDown(with event: NSEvent) {
        press = event.locationInWindow
        dismissTask?.cancel()
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil else { return }
        press = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { open() }
        else { scheduleDismissal() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = press, !dragging else { return }
        let current = event.locationInWindow
        guard hypot(current.x - start.x, current.y - start.y) >= 4 else { return }
        press = nil
        guard let url = export() else { NSSound.beep(); scheduleDismissal(); return }
        dragging = true
        whileDragging = self
        let item = NSDraggingItem(pasteboardWriter: url)
        item.setDraggingFrame(preview.frame, contents: preview.image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        dragging = false
        whileDragging = nil
        dropped()
        if operation == .copy { window?.orderOut(nil) }
        else { hovering = window?.frame.contains(point) == true; scheduleDismissal() }
    }
}
