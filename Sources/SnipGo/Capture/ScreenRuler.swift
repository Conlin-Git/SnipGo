import AppKit
import SnipCore

/// 屏幕标尺：冻结画面，鼠标指到哪里就量出那里的间距；拖一个框会自动收紧到内容
@MainActor
final class ScreenRuler {
    static var current: ScreenRuler?
    private var windows: [OverlayWindow] = []
    private var previousApp: NSRunningApplication?
    /// 截屏还没返回时可能已经被关掉，之后不能再显示
    private var closed = false

    static func toggle() {
        if let current { current.close(); return }
        guard !CaptureCoordinator.shared.isActive, !CaptureCoordinator.dialogIsOpen(), Permissions.ensureScreenCapture() else { return }
        let ruler = ScreenRuler()
        current = ruler
        Task {
            do { ruler.show(try await ScreenSnapshotter.captureAll()) } catch {
                guard !ruler.closed else { return }
                current = nil
                CaptureCoordinator.showError("无法打开屏幕标尺", error)
            }
        }
    }

    func show(_ snapshots: [ScreenSnapshot]) {
        guard !closed else { return }
        guard !snapshots.isEmpty else {   // 合盖或插拔显示器的瞬间；不关掉的话下次按快捷键只会“关闭”一个看不见的标尺
            close()
            CopyToast.show("没有可用的显示器", success: false, near: NSEvent.mouseLocation)
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        let mouse = NSEvent.mouseLocation
        for shot in snapshots {
            let window = OverlayWindow(screen: shot.screen), view = RulerView(image: shot.image, frame: NSRect(origin: .zero, size: shot.screen.frame.size))
            view.onClose = { [weak self] in self?.close() }
            window.contentView = view
            windows.append(window)
            window.orderFrontRegardless()
        }
        NSApp.activate(ignoringOtherApps: true)
        let key = windows.first { NSMouseInRect(mouse, $0.frame, false) } ?? windows.first
        key?.makeKeyAndOrderFront(nil)
        key?.makeFirstResponder(key?.contentView)
    }

    func close() {
        closed = true
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows.removeAll()
        Self.current = nil
        previousApp?.activate()
    }
}

final class RulerView: NSView {
    struct Measure: Equatable {
        /// 视图坐标
        var rect: CGRect
        /// 量的是空隙（画十字线）还是内容（画框）
        var isGap: Bool
        /// 十字线的交点
        var center: CGPoint
        var pixels: CGSize
    }

    var onClose: (() -> Void)?
    var pasteboard = NSPasteboard.general
    private let image: CGImage
    private let scale: CGFloat
    private var finder: EdgeFinder?
    private var preparing: Task<EdgeFinder?, Never>?
    private(set) var live: Measure?
    private(set) var kept: [Measure] = []
    private var tolerance = 10
    private var dragStart: CGPoint?
    private var dragRect: CGRect?
    private var message: String?
    private static let ink = NSColor(srgbRed: 1, green: 0.2, blue: 0.45, alpha: 1)

    init(image: CGImage, frame: NSRect) {
        self.image = image
        scale = CGFloat(image.width) / max(frame.width, 1)
        super.init(frame: frame)
        wantsLayer = true
        layer?.contents = image
        layer?.contentsGravity = .resize
        let canvas = Canvas(frame: bounds)
        canvas.owner = self
        canvas.autoresizingMask = [.width, .height]
        addSubview(canvas)
        // 整屏像素取出来要几十毫秒，放到后台
        let work = Task.detached(priority: .userInitiated) { Task.isCancelled ? nil : EdgeFinder(image) }
        preparing = work
        Task { [weak self] in
            let finder = await work.value
            self?.finder = finder
            self?.refresh()
        }
    }

    deinit { preparing?.cancel() }

    required init?(coder: NSCoder) { fatalError() }

    /// 底图放在图层里，线条画在上面这一层，移动鼠标时不用重画底图
    private final class Canvas: NSView {
        weak var owner: RulerView?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) { owner?.drawMeasures() }
    }

    var isReady: Bool { finder != nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    // MARK: 测量

    private var cursor: CGPoint?

    private func measure(at p: CGPoint) -> Measure? {
        guard let finder, NSMouseInRect(p, bounds, false) else { return nil }
        let x = Int(p.x * scale), y = Int((bounds.height - p.y) * scale), gap = finder.gap(atX: x, y: y, tolerance: tolerance)
        return Measure(rect: view(CGRect(x: gap.x.lowerBound, y: gap.y.lowerBound, width: gap.x.count, height: gap.y.count)), isGap: true, center: p,
                       pixels: CGSize(width: gap.x.count, height: gap.y.count))
    }

    private func measure(in rect: CGRect) -> Measure? {
        let raw = CGRect(x: rect.minX * scale, y: (bounds.height - rect.maxY) * scale, width: rect.width * scale, height: rect.height * scale).integral
        guard raw.width > 1, raw.height > 1 else { return nil }
        let fitted = finder?.content(in: raw, tolerance: tolerance) ?? raw
        let shown = view(fitted)
        return Measure(rect: shown, isGap: false, center: CGPoint(x: shown.midX, y: shown.midY), pixels: fitted.size)
    }

    /// 像素（左上角为原点）→ 视图坐标
    private func view(_ r: CGRect) -> CGRect { CGRect(x: r.minX / scale, y: bounds.height - r.maxY / scale, width: r.width / scale, height: r.height / scale) }

    private func refresh() {
        live = dragRect.map { measure(in: $0) } ?? cursor.flatMap(measure(at:))
        subviews.first?.needsDisplay = true
    }

    func text(_ m: Measure) -> String {
        let inPixels = UserDefaults.standard.bool(forKey: "pixelLabels"), k = inPixels ? 1 : scale
        func number(_ v: CGFloat) -> String { let n = v / k; return n == n.rounded() ? "\(Int(n))" : String(format: "%.1f", n) }
        return "\(number(m.pixels.width)) × \(number(m.pixels.height)) \(inPixels ? "px" : "pt")"
    }

    // MARK: 事件

    override func mouseMoved(with event: NSEvent) {
        cursor = convert(event.locationInWindow, from: nil)
        refresh()
    }

    /// 按键跟着鼠标走：移到另一块屏幕后不用先点一下
    override func mouseEntered(with event: NSEvent) {
        guard dragStart == nil, let window, !window.isKeyWindow else { return }
        window.makeKey()
        window.makeFirstResponder(self)
    }

    override func mouseExited(with event: NSEvent) { cursor = nil; refresh() }

    override func mouseDown(with event: NSEvent) {
        dragStart = convert(event.locationInWindow, from: nil)
        window?.makeKey()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard dragRect != nil || hypot(p.x - start.x, p.y - start.y) >= 4 else { return }
        dragRect = CGRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y)).intersection(bounds)
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let result = dragRect.map { measure(in: $0) } ?? measure(at: p)
        dragStart = nil
        dragRect = nil
        cursor = p
        if let result { keep(result) }
        refresh()
    }

    override func rightMouseDown(with event: NSEvent) { onClose?() }

    private func keep(_ m: Measure) {
        kept.append(m)
        copy(m)
    }

    private func copy(_ m: Measure) {
        pasteboard.clearContents()
        pasteboard.setString(text(m), forType: .string)
        message = "已复制 \(text(m))"
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: onClose?()
        case 51, 117: if !kept.isEmpty { kept.removeLast(); message = nil; refresh() }
        case 126, 125:
            tolerance = min(max(tolerance + (event.keyCode == 126 ? -4 : 4), 2), 60)
            message = "灵敏度 \(tolerance <= 6 ? "高" : tolerance <= 18 ? "中" : "低")"
            refresh()
        default:
            // 按字符判断，其他键盘布局的 C 不在同一个位置；俄文这类布局没有拉丁字母，仍按键位
            let text = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if text == "c" || event.keyCode == 8 && !text.allSatisfy(\.isASCII) { if let m = live { copy(m); refresh() } } else { super.keyDown(with: event) }
        }
    }

    // MARK: 绘制

    fileprivate func drawMeasures() {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        for m in kept { draw(m, in: ctx, strong: false) }
        if let live { draw(live, in: ctx, strong: true) }
        let hint = message ?? "移动鼠标量间距 · 拖一个框量内容 · 单击固定并复制 · ↑↓ 调灵敏度 · Esc 退出"
        let string = NSAttributedString(string: hint, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white]), size = string.size()
        let box = CGRect(x: bounds.midX - size.width / 2 - 14, y: bounds.maxY - 90, width: size.width + 28, height: size.height + 14)
        NSColor(white: 0.1, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        string.draw(at: CGPoint(x: box.minX + 14, y: box.minY + 7))
    }

    private func draw(_ m: Measure, in ctx: CGContext, strong: Bool) {
        let color = strong ? Self.ink : Self.ink.withAlphaComponent(0.75), r = m.rect
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1)
        if m.isGap {
            // 两端带短线的十字
            let tick: CGFloat = 4
            ctx.strokeLineSegments(between: [CGPoint(x: r.minX, y: m.center.y), CGPoint(x: r.maxX, y: m.center.y), CGPoint(x: m.center.x, y: r.minY), CGPoint(x: m.center.x, y: r.maxY),
                                             CGPoint(x: r.minX + 0.5, y: m.center.y - tick), CGPoint(x: r.minX + 0.5, y: m.center.y + tick), CGPoint(x: r.maxX - 0.5, y: m.center.y - tick), CGPoint(x: r.maxX - 0.5, y: m.center.y + tick),
                                             CGPoint(x: m.center.x - tick, y: r.minY + 0.5), CGPoint(x: m.center.x + tick, y: r.minY + 0.5), CGPoint(x: m.center.x - tick, y: r.maxY - 0.5), CGPoint(x: m.center.x + tick, y: r.maxY - 0.5)])
        } else { ctx.stroke(r.insetBy(dx: -0.5, dy: -0.5)) }
        let label = NSAttributedString(string: text(m), attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]), size = label.size()
        var box = CGRect(x: m.center.x + 12, y: m.center.y + 10, width: size.width + 12, height: size.height + 6)
        if !m.isGap { box.origin = CGPoint(x: r.midX - box.width / 2, y: r.minY - box.height - 6) }
        box.origin.x = min(max(box.minX, bounds.minX + 4), bounds.maxX - box.width - 4)
        box.origin.y = min(max(box.minY, bounds.minY + 4), bounds.maxY - box.height - 4)
        color.setFill()
        NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        label.draw(at: CGPoint(x: box.minX + 6, y: box.minY + 3))
    }
}
