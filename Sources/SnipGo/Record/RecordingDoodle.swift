import AppKit
import CoreImage

/// 录制时在画面上画标注。画布和工具条都不会被直接录到，画的内容由写入器叠加到视频里，
/// 所以录整屏、区域和单个窗口都能用。
@MainActor
final class RecordingDoodle {
    static let tools: [AnnotationTool] = [.pen, .highlighter, .arrow, .rect]
    static let colors = [0, 2, 3, 4]   // 红、黄、绿、蓝

    /// 完全透明的窗口可能不在系统的窗口列表里，就没法排除在录像之外，所以留一点点
    private static let hidden: CGFloat = 0.01

    private let canvas: FloatingPanel
    private let bar: FloatingPanel
    private let view: DoodleView
    private let controls: DoodleBar
    private(set) var isActive = false
    /// 画面有变化时交出叠加层（输出像素坐标，左下角为原点）；没有内容时为 nil
    private let onChange: (CIImage?) -> Void
    var onClose: (() -> Void)?

    /// scale：输出像素与屏幕 pt 之比
    init(region: CGRect, scale: CGFloat, onChange: @escaping (CIImage?) -> Void) {
        self.onChange = onChange
        canvas = FloatingPanel(rect: region, level: .statusBar)
        canvas.hasShadow = false
        canvas.canHide = false
        canvas.ignoresMouseEvents = true
        view = DoodleView(frame: CGRect(origin: .zero, size: region.size), scale: scale)
        canvas.contentView = view
        controls = DoodleBar()
        bar = FloatingPanel(rect: CGRect(origin: .zero, size: controls.frame.size), level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1))
        bar.canHide = false
        bar.alphaValue = Self.hidden
        bar.ignoresMouseEvents = true
        bar.contentView = controls
        view.onChange = { [weak self] in self?.publish() }
        view.onStyle = { [weak self] in self?.refresh() }
        controls.onCommand = { [weak self] in self?.handle($0) }
        place(region)
        canvas.orderFrontRegardless()
        bar.orderFrontRegardless()
        refresh()
    }

    var windows: [NSWindow] { [canvas, bar] }
    /// 输出像素与屏幕 pt 之比
    var scale: CGFloat { get { view.scale } set { view.scale = newValue } }
    var strokes: [Annotation] { view.strokes }
    /// 供测试直接送入鼠标事件
    var surface: NSView { view }

    func move(to region: CGRect) {
        canvas.setFrame(region, display: true)
        place(region)
    }

    /// 工具条放在区域下方，放不下时放到上方或区域内底部
    private func place(_ region: CGRect) {
        let size = controls.frame.size, screen = (NSScreen.screens.first { $0.frame.intersects(region) } ?? NSScreen.main)?.visibleFrame ?? region
        var y = region.minY - size.height - 10
        if y < screen.minY + 4 { y = region.maxY + 10 }
        if y + size.height > screen.maxY - 4 { y = region.minY + 16 }
        bar.setFrameOrigin(CGPoint(x: min(max(region.midX - size.width / 2, screen.minX + 6), screen.maxX - size.width - 6), y: y))
    }

    func toggle() { isActive ? stop() : start() }

    func start() {
        guard !isActive else { return }
        isActive = true
        canvas.ignoresMouseEvents = false
        bar.ignoresMouseEvents = false
        bar.alphaValue = 1
        canvas.makeKeyAndOrderFront(nil)
        canvas.makeFirstResponder(view)
        bar.orderFrontRegardless()
    }

    /// 退出并擦掉画过的内容，鼠标重新交给下面的应用
    func stop() {
        guard isActive else { return }
        isActive = false
        canvas.ignoresMouseEvents = true
        bar.ignoresMouseEvents = true
        bar.alphaValue = Self.hidden
        view.clear()
    }

    func close() {
        canvas.close()
        bar.close()
    }

    private func handle(_ command: DoodleBar.Command) {
        switch command {
        case .tool(let tool): view.tool = tool
        case .color(let index): view.colorIndex = index
        case .undo: view.undo()
        case .clear: view.clear()
        case .close: stop(); onClose?()
        }
        refresh()
    }

    private func refresh() { controls.refresh(tool: view.tool, color: view.colorIndex, canUndo: !view.strokes.isEmpty) }

    private func publish() {
        refresh()
        onChange(view.overlay())
    }
}

final class DoodleView: NSView {
    private(set) var strokes: [Annotation] = []
    private var current: Annotation?
    var tool = AnnotationTool.pen
    var colorIndex = 0
    var onChange: (() -> Void)?
    var onStyle: (() -> Void)?
    var scale: CGFloat
    private var published = Date.distantPast
    private static let blank = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    private static let base = AnnotationRenderer.Base(image: blank, rect: .zero, texture: { _ in nil })

    init(frame: NSRect, scale: CGFloat) {
        self.scale = scale
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = CGColor(gray: 0, alpha: 0.004)
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private var all: [Annotation] { strokes + [current].compactMap { $0 } }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        AnnotationRenderer.draw(all, in: ctx, selection: bounds, base: Self.base)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        let p = convert(event.locationInWindow, from: nil)
        current = Annotation(tool: tool, color: AnnotationPalette.colors[colorIndex], width: tool == .highlighter ? 22 : 5, points: [p, p])
        changed(force: false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard var c = current else { return }
        let p = convert(event.locationInWindow, from: nil), q = CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
        if c.brush { if let last = c.points.last, hypot(last.x - q.x, last.y - q.y) >= 1.5 { c.points.append(q) } } else { c.points[c.points.count - 1] = q }
        current = c
        changed(force: false)
    }

    override func mouseUp(with event: NSEvent) {
        if let c = current, c.isMeaningful, c.hitPath.boundingBoxOfPath.width + c.hitPath.boundingBoxOfPath.height > c.width * 2 + 14 { strokes.append(c) }
        current = nil
        changed(force: true)
    }

    func undo() {
        guard !strokes.isEmpty else { return }
        strokes.removeLast()
        changed(force: true)
    }

    func clear() {
        guard current != nil || !strokes.isEmpty else { return }   // 正在画的第一笔也已经送进视频了
        current = nil
        strokes.removeAll()
        changed(force: true)
    }

    override func keyDown(with event: NSEvent) {
        if let i = Int(event.charactersIgnoringModifiers ?? ""), RecordingDoodle.tools.indices.contains(i - 1) { tool = RecordingDoodle.tools[i - 1]; onStyle?(); return }
        if event.keyCode == 51 || event.keyCode == 117 { clear(); return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, event.charactersIgnoringModifiers == "z" else { return super.performKeyEquivalent(with: event) }
        undo()
        return true
    }

    /// 画的过程中最多每秒更新 30 次视频里的叠加层
    private func changed(force: Bool) {
        needsDisplay = true
        guard force || Date().timeIntervalSince(published) >= 1 / 30 else { return }
        published = Date()
        onChange?()
    }

    /// 只画有内容的那一块，按输出像素摆放
    func overlay() -> CIImage? {
        let list = all
        guard !list.isEmpty else { return nil }
        let box = list.reduce(CGRect.null) { $0.union($1.hitPath.boundingBoxOfPath) }.insetBy(dx: -8, dy: -8).intersection(bounds)
        guard !box.isEmpty else { return nil }
        let pixels = CGRect(x: (box.minX * scale).rounded(.down), y: (box.minY * scale).rounded(.down), width: ceil(box.width * scale) + 1, height: ceil(box.height * scale) + 1)
        guard let ctx = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: -pixels.minX, y: -pixels.minY)
        ctx.scaleBy(x: scale, y: scale)
        AnnotationRenderer.draw(list, in: ctx, selection: bounds, base: Self.base)
        return ctx.makeImage().map { CIImage(cgImage: $0).transformed(by: CGAffineTransform(translationX: pixels.minX, y: pixels.minY)) }
    }
}

/// 画标注时的小工具条
final class DoodleBar: HUDBackgroundView {
    enum Command { case tool(AnnotationTool), color(Int), undo, clear, close }

    var onCommand: ((Command) -> Void)?
    private var commands: [Command] = []
    private var toolButtons: [HoverButton] = [], colorButtons: [HoverButton] = []
    private var undoButton: HoverButton!

    init() {
        super.init(frame: .zero)
        let stack = NSStackView()
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)])
        func add(_ symbol: String, _ tip: String, _ command: Command, tint: NSColor = ToolbarStyle.icon) -> HoverButton {
            let b = HoverButton(title: "", target: self, action: #selector(clicked(_:)))
            b.isBordered = false
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
            b.imagePosition = .imageOnly
            b.toolTip = tip
            b.contentTintColor = tint
            b.tag = commands.count
            commands.append(command)
            b.wantsLayer = true
            b.layer?.cornerRadius = 7
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 34).isActive = true
            b.heightAnchor.constraint(equalToConstant: 32).isActive = true
            stack.addArrangedSubview(b)
            return b
        }
        toolButtons = RecordingDoodle.tools.enumerated().map { add($1.symbol, "\($1.title) \($0 + 1)", .tool($1)) }
        colorButtons = RecordingDoodle.colors.map { add("circle.fill", "颜色", .color($0), tint: AnnotationPalette.colors[$0]) }
        undoButton = add("arrow.uturn.backward", "撤销 ⌘Z", .undo)
        _ = add("trash", "全部擦掉 ⌫", .clear)
        _ = add("xmark", "结束画标注 Esc", .close, tint: ToolbarStyle.cancel)
        setFrameSize(stack.fittingSize)
        layer?.cornerRadius = frame.height / 2
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func clicked(_ b: NSButton) { onCommand?(commands[b.tag]) }

    func refresh(tool: AnnotationTool, color: Int, canUndo: Bool) {
        for (b, t) in zip(toolButtons, RecordingDoodle.tools) { b.isActive = t == tool; b.contentTintColor = t == tool ? ToolbarStyle.active : ToolbarStyle.icon }
        for (b, i) in zip(colorButtons, RecordingDoodle.colors) { b.isActive = i == color }
        undoButton.alphaValue = canUndo ? 1 : ToolbarStyle.disabledAlpha
    }
}
