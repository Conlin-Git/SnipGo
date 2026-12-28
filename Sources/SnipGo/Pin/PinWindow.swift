import AppKit

/// 管理所有钉图窗口
@MainActor
enum PinManager {
    private static var windows: [PinWindow] = []

    static var count: Int { windows.count }

    /// 钉图
    /// - Parameters:
    ///   - image: 像素图
    ///   - frame: 初始位置（全局 Cocoa 坐标，pt）
    ///   - pointSize: 100% 缩放时的尺寸（pt）
    ///   - lossless: 长截图保存为无损 PNG
    ///   - remember: 是否加入最近截图
    static func pin(_ image: CGImage, frame: NSRect, pointSize: NSSize, lossless: Bool = false, remember: Bool = true,
                    edit: EditSource? = nil) {
        guard pointSize.width > 0, pointSize.height > 0 else { return }
        // 合盖、插拔显示器的瞬间可能一块屏幕都没有；图不能丢，先按原位置钉着，屏幕回来后照常显示
        let screen = NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(origin: frame.origin, size: NSSize(width: 1440, height: 900))
        // 太大的图（如长图）先缩小到屏幕内
        let fit = min(1, (visible.height * 0.9) / pointSize.height, (visible.width * 0.9) / pointSize.width)
        var rect = NSRect(x: frame.minX, y: frame.maxY - pointSize.height * fit,
                          width: pointSize.width * fit, height: pointSize.height * fit)
        rect.origin.x = min(max(rect.minX, visible.minX), visible.maxX - rect.width)
        rect.origin.y = min(max(rect.minY, visible.minY), visible.maxY - rect.height)

        let w = PinWindow(image: image, frame: rect, baseSize: pointSize, zoom: fit, lossless: lossless)
        windows.append(w)
        w.orderFrontRegardless()
        w.makeKey()
        if remember { w.addToHistory(edit) }
    }

    static func remove(_ w: PinWindow) {
        windows.removeAll { $0 === w }
    }

    static func restoreMouse() { windows.forEach { $0.ignoresMouseEvents = false } }

    static func closeAll() {
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
    }
}

/// 钉在桌面最上层的图片窗口：拖动移动，滚轮 / 触控板捏合缩放
final class PinWindow: NSPanel {
    let image: CGImage
    let baseSize: NSSize
    private(set) var zoom: CGFloat
    private let pinView: PinView
    private let lossless: Bool
    private weak var captureFile: CaptureFile?
    private var preparingFile: Task<CaptureFile?, Never>?
    private var outputInProgress = false

    static let minZoom: CGFloat = 0.1
    static let maxZoom: CGFloat = 8
    private let minimumZoom: CGFloat

    init(image: CGImage, frame: NSRect, baseSize: NSSize, zoom: CGFloat, lossless: Bool) {
        self.image = image
        self.baseSize = baseSize
        self.zoom = zoom
        self.lossless = lossless
        // 长边至少留 20 pt 便于点击，短边按同一比例缩放。长图始终可以缩回初始大小。
        minimumZoom = min(zoom, max(Self.minZoom, 20 / max(baseSize.width, baseSize.height)))
        pinView = PinView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // 高于所有应用窗口（含全屏应用），仅低于截图遮罩
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        canHide = false   // 应用被隐藏时，钉图仍要留在桌面上
        animationBehavior = .none
        pinView.pinWindow = self
        pinView.layer?.contents = image
        pinView.layer?.contentsGravity = .resize
        pinView.layer?.magnificationFilter = zoom >= 2 ? .nearest : .linear
        pinView.autoresizingMask = [.width, .height]
        contentView = pinView
    }

    override var canBecomeKey: Bool { true }

    func setZoom(_ newZoom: CGFloat, anchor: NSPoint? = nil) {
        let z = min(max(newZoom, minimumZoom), Self.maxZoom)
        let old = frame
        let size = NSSize(width: max(1, baseSize.width * z), height: max(1, baseSize.height * z))
        let a = anchor ?? NSPoint(x: old.midX, y: old.midY)
        let rx = old.width > 0 ? (a.x - old.minX) / old.width : 0.5
        let ry = old.height > 0 ? (a.y - old.minY) / old.height : 0.5
        let origin = NSPoint(x: a.x - size.width * rx, y: a.y - size.height * ry)
        zoom = z
        pinView.layer?.magnificationFilter = z >= 2 ? .nearest : .linear
        setFrame(NSRect(origin: origin, size: size), display: true)
        pinView.flashZoomLabel()
    }

    func zoom(by factor: CGFloat, anchor: NSPoint? = nil) {
        setZoom(zoom * factor, anchor: anchor)
    }

    @discardableResult
    func addToHistory(_ edit: EditSource? = nil) -> Task<CaptureFile?, Never> {
        let image = self.image
        let size = baseSize
        // 在派发任务前取得当前批次。清空历史后，旧批次的结果不能再写回截图与编辑底图。
        let pending = RecentCaptures.shared.pendingPins
        let task = Task<CaptureFile?, Never> { [weak self] in
            defer { self?.preparingFile = nil }
            guard let file = try? await ImageOutput.prepare(image, pointSize: size, pendingPins: pending),
                  pending.finish(file.url), let self, self.isVisible else { return nil }
            self.captureFile = file
            RecentCaptures.shared.add(file, edit: edit)
            return file
        }
        preparingFile = task
        return task
    }

    /// 只在交付普通截图时按设置缩小。钉图和历史保留原像素，不能用原尺寸的缓存覆盖缩小后的结果。
    private func output() async -> (CGImage, CaptureFile?) {
        if !lossless, AppSettings.saveAt1x {
            let scaled = await Task.detached(priority: .userInitiated) { [image, baseSize] in
                CaptureCoordinator.scaled(image, size: baseSize)
            }.value
            if scaled !== image { return (scaled, nil) }
        }
        if let captureFile { return (image, captureFile) }
        return (image, await preparingFile?.value)
    }

    func copyImage() {
        guard !outputInProgress else { return }
        outputInProgress = true
        Task {
            defer { outputInProgress = false }
            do {
                let (picture, file) = await output()
                try await ImageOutput.copy(picture, pointSize: baseSize, prepared: file)
                ImageOutput.playCaptureSound()
            } catch {
                CaptureCoordinator.showError("复制失败", error, level: .screenSaver)
            }
        }
    }

    func saveImage() {
        guard !outputInProgress else { return }
        outputInProgress = true
        Task {
            defer { outputInProgress = false }
            SaveLocationGuide.runIfNeeded()
            do {
                let url = try await saveOutput()
                ImageOutput.playCaptureSound()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                CaptureCoordinator.showError("保存失败", error, level: .screenSaver)
            }
        }
    }

    func saveOutput() async throws -> URL {
        let (picture, file) = await output()
        let url = try await ImageOutput.save(picture, pointSize: baseSize, prepared: file,
                                             format: lossless ? .png : AppSettings.imageFormat)
        SavedCopy.apply(url, to: ImageOutput.pasteboard)
        return url
    }

    func closePin() {
        orderOut(nil)
        MainActor.assumeIsolated { PinManager.remove(self) }
    }
}

final class PinView: NSView {
    weak var pinWindow: PinWindow?
    private let zoomLabel = NSTextField(labelWithString: "")
    private var hideLabelWork: DispatchWorkItem?
    private var isHovering = false { didSet { updateBorder() } }
    private func updateBorder() {
        layer?.borderWidth = isHovering ? 2 : 1
        layer?.borderColor = (isHovering ? NSColor.controlAccentColor : NSColor(white: 0.5, alpha: 0.5)).cgColor
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        updateBorder()
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        zoomLabel.textColor = .white
        zoomLabel.alignment = .center
        zoomLabel.wantsLayer = true
        zoomLabel.drawsBackground = true
        zoomLabel.backgroundColor = NSColor(white: 0, alpha: 0.65)
        zoomLabel.layer?.cornerRadius = 5
        zoomLabel.isHidden = true
        addSubview(zoomLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    func flashZoomLabel() {
        guard let w = pinWindow else { return }
        zoomLabel.stringValue = "\(Int((w.zoom * 100).rounded()))%"
        let size = NSSize(width: 56, height: 22)
        zoomLabel.frame = NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                 width: size.width, height: size.height)
        zoomLabel.isHidden = false
        hideLabelWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.zoomLabel.isHidden = true }
        hideLabelWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    // MARK: - 交互

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        if event.clickCount == 2 && !UserDefaults.standard.bool(forKey: "preventDoubleClose") {
            pinWindow?.closePin()
            return
        }
        window?.performDrag(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY
        guard dy != 0 else { return }
        if event.modifierFlags.contains(.command), let window {
            guard event.momentumPhase.isEmpty else { return }
            let step: CGFloat = event.hasPreciseScrollingDeltas ? 0.002 : 0.02
            window.alphaValue = min(1, max(0.15, window.alphaValue + dy * step))
            return
        }
        let factor = exp(dy * (event.hasPreciseScrollingDeltas ? 0.01 : 0.08))
        pinWindow?.zoom(by: factor, anchor: NSEvent.mouseLocation)
    }

    override func magnify(with event: NSEvent) {
        pinWindow?.zoom(by: max(0.1, 1 + event.magnification), anchor: NSEvent.mouseLocation)
    }

    override func keyDown(with event: NSEvent) {
        guard let w = pinWindow else { return }
        let cmd = event.modifierFlags.contains(.command)
        switch (event.keyCode, event.charactersIgnoringModifiers ?? "") {
        case (53, _): w.closePin()                                   // Esc
        case (_, "c") where cmd: w.copyImage()
        case (_, "s") where cmd: w.saveImage()
        case (_, "w") where cmd: w.closePin()
        case (_, "="), (_, "+"): w.zoom(by: 1.25)
        case (_, "-"): w.zoom(by: 0.8)
        case (_, "0"): w.setZoom(1)
        default: super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c", "s", "w", "=", "-", "0":
            keyDown(with: event)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = self
            return i
        }
        menu.addItem(item("复制", #selector(menuCopy), "c"))
        menu.addItem(item("保存", #selector(menuSave), "s"))
        menu.addItem(item("识别文字", #selector(menuOCR)))
        menu.addItem(item("翻译", #selector(menuTranslate)))
        menu.addItem(item("鼠标穿透（从菜单栏恢复）", #selector(menuPassThrough)))
        for percent in [100, 75, 50, 25] {
            let opacity = item("不透明度 \(percent)%", #selector(menuOpacity(_:)))
            opacity.tag = percent
            menu.addItem(opacity)
        }
        menu.addItem(.separator())
        menu.addItem(item("放大", #selector(menuZoomIn), "="))
        menu.addItem(item("缩小", #selector(menuZoomOut), "-"))
        menu.addItem(item("实际大小 100%", #selector(menuZoomReset), "0"))
        menu.addItem(.separator())
        menu.addItem(item("关闭", #selector(menuClose), "w"))
        menu.addItem(item("关闭所有钉图", #selector(menuCloseAll)))
        return menu
    }

    @objc private func menuPassThrough() { pinWindow?.ignoresMouseEvents = true }
    @objc private func menuOpacity(_ item: NSMenuItem) { pinWindow?.alphaValue = CGFloat(item.tag) / 100 }
    @objc private func menuOCR() { if let pinWindow { ImageTextWindow.show(pinWindow.image) } }
    @objc private func menuTranslate() { if let pinWindow { ImageTextWindow.show(pinWindow.image, translate: true) } }
    @objc private func menuCopy() { pinWindow?.copyImage() }
    @objc private func menuSave() { pinWindow?.saveImage() }
    @objc private func menuZoomIn() { pinWindow?.zoom(by: 1.25) }
    @objc private func menuZoomOut() { pinWindow?.zoom(by: 0.8) }
    @objc private func menuZoomReset() { pinWindow?.setZoom(1) }
    @objc private func menuClose() { pinWindow?.closePin() }
    @objc private func menuCloseAll() { MainActor.assumeIsolated { PinManager.closeAll() } }
}
