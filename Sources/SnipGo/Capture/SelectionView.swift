import AppKit
import SnipCore

@MainActor
protocol SelectionViewDelegate: AnyObject {
    func selectionViewDidBegin(_ view: SelectionView)
    /// 新建选区完成（松开鼠标）
    func selectionViewDidSelect(_ view: SelectionView)
    func selectionView(_ view: SelectionView, perform command: ToolbarCommand)
}

/// 遮罩窗口的内容：底层显示冻结的截图，上层绘制遮罩、选区、标注
final class OverlayContentView: NSView {
    let selectionView: SelectionView
    private var picture: CALayer?
    static let editorBackground = CGColor(gray: 0.16, alpha: 1)

    init(snapshot: ScreenSnapshot, canvas: CaptureCanvas) {
        selectionView = SelectionView(snapshot: snapshot, canvas: canvas)
        super.init(frame: NSRect(origin: .zero, size: snapshot.screen.frame.size))
        wantsLayer = true
        picture = snapshot.area == nil ? layer : CALayer()
        if let area = snapshot.area, let picture {
            layer?.backgroundColor = Self.editorBackground
            picture.frame = area.offsetBy(dx: -snapshot.screen.frame.minX, dy: -snapshot.screen.frame.minY)
            picture.minificationFilter = .trilinear   // 长图缩得很小时仍清楚
            layer?.addSublayer(picture)
        }
        picture?.contents = snapshot.image
        picture?.contentsGravity = .resize
        picture?.magnificationFilter = .nearest
        selectionView.frame = bounds
        // 选区视图的坐标系 = 全局坐标：所有屏幕共用同一套选区 / 标注坐标，选区可以跨屏
        selectionView.setBoundsOrigin(snapshot.screen.frame.origin)
        addSubview(selectionView)
    }

    required init?(coder: NSCoder) { fatalError() }

    func showFrozenImage(_ show: Bool) {
        picture?.contents = show ? selectionView.snapshot.image : nil
    }

    /// 放大或平移后，底图跟着选区视图一起变
    func placePicture() {
        guard let picture else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let shown = selectionView.toView(selectionView.imageRect), screen = selectionView.bounds
        if picture === layer {
            // 实时截图的底图就是本视图的图层，用显示范围实现放大
            picture.contentsRect = CGRect(x: (screen.minX - shown.minX) / shown.width, y: (screen.minY - shown.minY) / shown.height,
                                          width: screen.width / shown.width, height: screen.height / shown.height)
        } else {
            picture.frame = shown.offsetBy(dx: -screen.minX, dy: -screen.minY)
        }
        CATransaction.commit()
    }
}

/// 单块屏幕上的选区视图。选区、标注、当前工具等状态保存在共享的 CaptureCanvas 中，
/// 本视图的 bounds 即该屏幕的全局矩形。
final class SelectionView: NSView {
    weak var delegate: SelectionViewDelegate?

    let snapshot: ScreenSnapshot
    let canvas: CaptureCanvas
    var mode: CaptureMode { canvas.mode }

    private(set) var selection: CGRect? {
        get { canvas.selection }
        set { canvas.selection = newValue }
    }
    private var hoverRect: CGRect? {
        get { canvas.hoverRect }
        set { canvas.hoverRect = newValue }
    }
    private var tool: AnnotationTool? {
        get { canvas.tool }
        set { canvas.tool = newValue }
    }
    var annotations: [Annotation] { canvas.annotations }
    private var current: Annotation? {
        get { canvas.current }
        set { canvas.current = newValue }
    }

    private(set) var isScrolling = false
    private final class Samples {
        let selection: CGRect
        let covers: [AnnotationRenderer.Cover]
        let image: CGImage
        let rect: CGRect
        var mosaic: CGImage?
        var blur: CGImage?
        let patches = NSCache<NSString, CGImage>()

        init?(image: CGImage, frame: CGRect, selection: CGRect, covers: [AnnotationRenderer.Cover]) {
            guard let source = AnnotationRenderer.samplingImage(image, in: frame, selection: selection, covers: covers) else { return nil }
            self.selection = selection
            self.covers = covers
            (self.image, rect) = source
            patches.totalCostLimit = 256 * 1_024 * 1_024
        }
    }
    private var samples: Samples?
    private var cache: (revision: Int, frame: CGRect, scale: CGFloat, image: CGImage)?
    /// 上一次画已有标注时的版本和范围
    private var drawn: (revision: Int, frame: CGRect, selection: CGRect)?
    private final class Lens: NSView {
        weak var owner: SelectionView?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let owner, let point = owner.canvas.cursor, let ctx = NSGraphicsContext.current?.cgContext else { return }
            owner.drawMagnifier(at: point, in: ctx)
        }
    }
    private let lens = Lens(frame: .zero)
    private lazy var sampleContext = CGContext(data: nil, width: Self.magGrid, height: Self.magGrid,
        bitsPerComponent: 8, bytesPerRow: Self.magGrid * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)

    private enum Drag {
        case none
        case creating(start: CGPoint)
        case moving(start: CGPoint, original: CGRect)
        case resizing(handle: Int, start: CGPoint, original: CGRect)
        case movingAnnotations(index: Int, start: CGPoint, originals: [Int: Annotation], extent: CGRect, others: [CGRect])
        case resizingAnnotation(index: Int, handle: Int, original: Annotation)
        case rotatingAnnotation(index: Int, handle: CGPoint, original: Annotation)
        case drawing
        case cutting(start: CGPoint)
    }

    private var drag: Drag = .none
    private var didDrag = false
    private var lastDragPoint = CGPoint.zero
    private var wheel: CGFloat = 0
    private var shiftDown = false

    private var toolbar: ToolbarView?
    private var styleBar: StyleBarView?
    /// 主工具栏下方的文字工具条（提取文字 / 翻译）
    private var textBar: TextToolBarView?
    /// 识别 / 翻译结果卡片（内嵌在遮罩里，贴在选区旁）
    private var textCard: TextResultCard?
    /// 打开文字卡片时，图上的文字可以直接拖选
    private var liveText: LiveTextView?
    private var backdropCard: BackdropCard?
    private var pinButton: PinCornerButton?
    private var stampPicker: StampPicker?
    private var edges: EdgeFinder?
    private var edgeTask: Task<EdgeFinder?, Never>?
    /// 录屏模式：底部控制条
    private var recordBar: RecordControlBar?
    private var textEditor: AnnotationTextEditor?

    private let accent = NSColor(srgbRed: 0.16, green: 0.5, blue: 1, alpha: 1)

    init(snapshot: ScreenSnapshot, canvas: CaptureCanvas) {
        self.snapshot = snapshot
        self.canvas = canvas
        super.init(frame: .zero)
        canvas.add(self)
        lens.owner = self
        lens.isHidden = true
        lens.wantsLayer = true
        addSubview(lens)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }

    // MARK: - 放大和平移

    /// 只影响显示：选区和标注的坐标不变，画的时候放大，鼠标位置换算回来，导出不受影响
    private(set) var magnification: CGFloat = 1
    private var pan = CGPoint.zero
    static let maximumMagnification: CGFloat = 16

    func toView(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * magnification + pan.x, y: p.y * magnification + pan.y) }
    func toView(_ r: CGRect) -> CGRect {
        magnification == 1 ? r : CGRect(origin: toView(r.origin), size: CGSize(width: r.width * magnification, height: r.height * magnification))
    }
    func toCanvas(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - pan.x) / magnification, y: (p.y - pan.y) / magnification) }
    /// 屏幕上看得见的范围
    private var visibleCanvas: CGRect {
        magnification == 1 ? bounds : CGRect(origin: toCanvas(bounds.origin), size: CGSize(width: bounds.width / magnification, height: bounds.height / magnification))
    }
    /// 鼠标在画布中的位置
    private func location(_ event: NSEvent) -> CGPoint { toCanvas(convert(event.locationInWindow, from: nil)) }

    private var canMagnify: Bool {
        guard mode == .screenshot, !isScrolling, !canvas.hasPendingText, textCard == nil, backdropCard == nil, case .none = drag, let selection else { return false }
        return imageRect.insetBy(dx: -1, dy: -1).contains(selection)
    }

    /// 放大到 value 倍，anchor（视图坐标）处的画面不动
    func magnify(to value: CGFloat, at anchor: CGPoint) {
        guard canMagnify else { return }
        let next = min(max(value, 1), Self.maximumMagnification), fixed = toCanvas(anchor)
        place(next, CGPoint(x: anchor.x - fixed.x * next, y: anchor.y - fixed.y * next))
        canvas.flash("\(Int((next * 100).rounded()))%" + (next > 1 ? " · 双指滑动平移 · ⌘0 还原" : ""))
    }

    func resetMagnification() { if magnification != 1 { place(1, .zero) } }

    private func panBy(_ dx: CGFloat, _ dy: CGFloat) { place(magnification, CGPoint(x: pan.x + dx, y: pan.y + dy)) }

    private func place(_ scale: CGFloat, _ offset: CGPoint) {
        magnification = scale < 1.001 ? 1 : scale
        pan = magnification == 1 ? .zero : offset
        if magnification > 1 {
            // 画面比屏幕大时不露出边缘，比屏幕小时居中
            let r = toView(imageRect)
            if r.width <= bounds.width { pan.x += bounds.midX - r.midX } else { pan.x += min(0, bounds.minX - r.minX) + max(0, bounds.maxX - r.maxX) }
            if r.height <= bounds.height { pan.y += bounds.midY - r.midY } else { pan.y += min(0, bounds.minY - r.minY) + max(0, bounds.maxY - r.maxY) }
        }
        (superview as? OverlayContentView)?.placePicture()
        showBars()
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) { magnify(to: magnification * (1 + event.magnification), at: convert(event.locationInWindow, from: nil)) }

    /// 底图在全局坐标中的位置
    var imageRect: CGRect { snapshot.area ?? bounds }

    var pixelScale: CGFloat {
        imageRect.width > 0 ? CGFloat(snapshot.image.width) / imageRect.width : snapshot.screen.backingScaleFactor
    }

    private func samples(for selection: CGRect, covers: [AnnotationRenderer.Cover]) -> Samples? {
        if let samples, samples.selection == selection, samples.covers == covers { return samples }
        samples = nil
        samples = Samples(image: snapshot.image, frame: imageRect, selection: selection, covers: covers)
        return samples
    }

    private func texture(_ tool: AnnotationTool, from source: Samples) -> CGImage? {
        if tool == .blur {
            if source.blur == nil { source.blur = AnnotationRenderer.makeBlur(from: source.image, radius: 9 * pixelScale * snapshot.zoom) }
            return source.blur
        }
        guard tool == .mosaic else { return nil }
        if source.mosaic == nil {
            source.mosaic = AnnotationRenderer.makeMosaic(from: source.image, blockPixels: 9 * pixelScale * snapshot.zoom)
        }
        return source.mosaic
    }

    /// 选中模糊工具时先在后台做好，画第一笔不用等
    private func prepareBlur() {
        guard let selection, let source = samples(for: selection, covers: canvas.visibleAnnotations.compactMap(AnnotationRenderer.Cover.init)),
              source.blur == nil else { return }
        let image = source.image, radius = 9 * pixelScale * snapshot.zoom
        Task { [weak source] in
            let blur = await Task.detached(priority: .userInitiated) { AnnotationRenderer.makeBlur(from: image, radius: radius) }.value
            if let source, source.blur == nil { source.blur = blur }
        }
    }

    private func base(for selection: CGRect, covers: [AnnotationRenderer.Cover], exact: Bool, translated: Bool) -> AnnotationRenderer.Base {
        guard let source = samples(for: selection, covers: covers) else {
            // 取不到受保护的底图时，放大镜跳过此屏，打码工具用不透明色块兜底。
            return .init(image: snapshot.image, rect: .zero, texture: { _ in nil })
        }
        return .init(image: source.image, rect: source.rect, overlay: translated ? canvas.translation : nil,
                     texture: { [unowned self] in texture($0, from: source) },
                     patch: { [unowned self] in patch($0, from: source, exact: exact) },
                     previewBackground: !exact && snapshot.area != nil ? OverlayContentView.editorBackground : nil)
    }

    /// 擦除区域的填充画面，按像素位置缓存。正在拖的框每一帧大小都不同，先用缩小的画面，也不占缓存，松手后再按原尺寸算
    private func patch(_ area: CGRect, from source: Samples, exact: Bool) -> (image: CGImage, isDraft: Bool)? {
        let s = pixelScale
        let pixels = CGRect(x: (area.minX - source.rect.minX) * s, y: (source.rect.maxY - area.maxY) * s, width: area.width * s, height: area.height * s).integral
        let key = "\(pixels)" as NSString
        if let cached = source.patches.object(forKey: key) { return (cached, false) }
        var reduce = 1
        if case .none = drag {} else if !exact, !annotations.contains(where: { $0.isErase && AnnotationRenderer.rect($0.points.first ?? .zero, $0.points.last ?? .zero) == area }) {
            reduce = max(1, Int((pixels.width * pixels.height / 500_000).squareRoot().rounded(.up)))
        }
        guard let image = ImageCompose.fill(source.image, area: pixels, reduce: reduce) else { return nil }
        if case .none = drag { source.patches.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
        return (image, reduce > 1)
    }

    /// exact：导出时始终按原尺寸，哪怕正拖到一半
    private func draw(_ list: [Annotation], in ctx: CGContext, selection: CGRect, exact: Bool = false, translated: Bool = true) {
        guard list.contains(where: { $0.tool.hides || $0.tool == .magnifier }) else {
            AnnotationRenderer.draw(list, in: ctx, selection: selection, base: .init(image: snapshot.image, rect: imageRect, texture: { _ in nil }))
            return
        }
        let covers = list.compactMap(AnnotationRenderer.Cover.init)
        var source = base(for: selection, covers: covers, exact: exact, translated: translated)
        if canvas.views.count > 1, list.contains(where: { $0.tool == .magnifier }) {
            source.neighbors = canvas.views(intersecting: selection).filter { $0 !== self }.map {
                $0.base(for: selection, covers: covers, exact: exact, translated: translated)
            }
        }
        AnnotationRenderer.draw(list, in: ctx, selection: selection, base: source)
    }

    // MARK: - 绘制

    /// 上次画尺寸标签的位置，选区变了要擦掉
    private var drawnLabel = CGRect.null

    func redrawSelection(from old: CGRect, to new: CGRect) {
        let area = changedArea(from: old, to: new)
        if !area.isNull { setNeedsDisplay(area) }
    }

    /// 选区变化影响到的范围：新旧选区和尺寸标签附近；都不在这块屏幕上时为空
    func changedArea(from old: CGRect, to new: CGRect) -> CGRect {
        var area = drawnLabel
        for r in [old, new] {
            let shown = toView(r).insetBy(dx: -8, dy: -8)   // 边框和节点比选区大一圈
            if shown.intersects(bounds) { area = area.union(shown) }
        }
        if canvas.labelOwner === self { area = area.union(sizeLabel(new).box) }
        return area.isNull ? area : area.insetBy(dx: -1, dy: -1).integral
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawnLabel = .null
        let hole: CGRect? = (selection ?? (isScrolling ? nil : hoverRect)).map(toView)

        // 遮罩
        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0, alpha: isScrolling ? 0.28 : 0.4).cgColor)
        ctx.addRect(bounds)
        if let hole { ctx.addRect(hole) }
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        if let sel = selection, !isScrolling {
            ctx.saveGState()
            ctx.translateBy(x: pan.x, y: pan.y)
            ctx.scaleBy(x: magnification, y: magnification)
            let unit = 1 / magnification   // 手柄和辅助线在屏幕上保持原来的粗细
            ctx.clip(to: sel)
            if let translation = canvas.translation { ctx.draw(translation.image, in: translation.rect) }
            // 聚光灯会压暗整个选区，放大镜要重画马赛克，都不能单独叠加
            let together = current.map { current in
                current.tool == .spotlight || annotations.contains {
                    $0.tool == .spotlight || current.tool == .magnifier && $0.coversSource || current.coversSource && $0.tool == .magnifier
                        || current.tool.hides && $0.isFilled || current.isFilled && $0.tool.hides
                }
            } ?? false
            if let current, together { draw(canvas.visibleAnnotations + [current], in: ctx, selection: sel) }
            else if dirtyRect.intersects(toView(sel)) { drawCommitted(in: ctx, selection: sel) }
            let shown = canvas.visibleAnnotations
            for i in canvas.selectedIndices where canvas.editingTextIndex == nil {
                let item = shown[i], primary = i == canvas.selectedIndex && canvas.selectedIndices.count == 1
                ctx.saveGState()
                ctx.setStrokeColor(accent.cgColor)
                ctx.setLineWidth(unit)
                ctx.setLineDash(phase: 0, lengths: [4 * unit, 3 * unit])
                if item.canRotate { ctx.addLines(between: item.outline); ctx.closePath(); ctx.strokePath() }
                else { ctx.stroke(item.hitPath.boundingBoxOfPath.insetBy(dx: -2, dy: -2)) }
                ctx.setLineDash(phase: 0, lengths: [])
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.setLineWidth(1.5 * unit)
                func dot(_ p: CGPoint) {
                    let r = CGRect(x: p.x - 4 * unit, y: p.y - 4 * unit, width: 8 * unit, height: 8 * unit)
                    ctx.fillEllipse(in: r)
                    ctx.strokeEllipse(in: r)
                }
                if primary {
                    item.handles.forEach(dot)
                    if let top = item.rotationHandle(in: sel, distance: 24 * unit) {
                        let center = CGPoint(x: item.frameBox.midX, y: item.frameBox.midY), k = max(0, 1 - 24 * unit / max(hypot(top.x - center.x, top.y - center.y), 1))
                        ctx.strokeLineSegments(between: [CGPoint(x: center.x + (top.x - center.x) * k, y: center.y + (top.y - center.y) * k), top])
                        ctx.setFillColor(accent.cgColor)
                        dot(top)
                    }
                }
                ctx.restoreGState()
            }
            if let current, !together { draw([current], in: ctx, selection: sel) }
            if let cut = canvas.cut {
                let band = cut.band(in: sel)
                ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.32).cgColor)
                ctx.fill(band)
                ctx.setStrokeColor(NSColor.systemRed.cgColor)
                ctx.setLineWidth(1.5 * unit)
                ctx.strokeLineSegments(between: cut.rows ? [CGPoint(x: band.minX, y: band.minY), CGPoint(x: band.maxX, y: band.minY), CGPoint(x: band.minX, y: band.maxY), CGPoint(x: band.maxX, y: band.maxY)]
                    : [CGPoint(x: band.minX, y: band.minY), CGPoint(x: band.minX, y: band.maxY), CGPoint(x: band.maxX, y: band.minY), CGPoint(x: band.maxX, y: band.maxY)])
            }
            for guide in canvas.guides {
                ctx.setStrokeColor(NSColor.systemPink.cgColor)
                ctx.setLineWidth(unit)
                ctx.strokeLineSegments(between: guide.vertical ? [CGPoint(x: guide.position, y: sel.minY), CGPoint(x: guide.position, y: sel.maxY)]
                    : [CGPoint(x: sel.minX, y: guide.position), CGPoint(x: sel.maxX, y: guide.position)])
            }
            ctx.restoreGState()
        }

        if let hole {
            ctx.saveGState()
            let isSelection = selection != nil
            let outline = hole.insetBy(dx: -0.75, dy: -0.75)
            if mode == .record && isSelection {
                RecordingBoundary.drawOutline(outline, in: ctx)
            } else {
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(isSelection ? 1.5 : 2.5)
                ctx.stroke(outline)
            }
            ctx.restoreGState()
        }

        if let sel = selection, !isScrolling {
            if tool == nil, !(mode == .record && canvas.recordAreaIsFixed) { drawHandles(toView(sel), in: ctx) }
            if !(mode == .record && canvas.recordAreaIsFixed), canvas.labelOwner === self { drawSizeLabel(sel) }
        } else if selection == nil, mode == .screenshot || canvas.recordPicksWindow, !isScrolling, case .none = drag {
            drawHint()
        }

        if let message = canvas.message, (canvas.barOwner ?? self) === self { drawBanner(message) }

    }

    private func drawCommitted(in ctx: CGContext, selection: CGRect) {
        let area = selection.intersection(visibleCanvas)
        guard !annotations.isEmpty, !area.isEmpty else { cache = nil; return }
        guard canvas.previews.isEmpty, canvas.editingTextIndex == nil else {
            draw(canvas.visibleAnnotations, in: ctx, selection: selection)
            return
        }
        let scale = magnification == 1 ? pixelScale : max(pixelScale, snapshot.screen.backingScaleFactor * magnification)
        // 放大后平移、移动选区时每一帧的范围都不同，存成图反而更慢；范围停下来、再画一次时才存
        // 跨屏时，即使当前屏的可见部分没变，另一屏的选区也可能改变放大镜的取样。
        if drawn?.revision != canvas.revision || drawn?.frame != area || drawn?.selection != selection {
            (drawn, cache) = ((canvas.revision, area, selection), nil)
            draw(annotations, in: ctx, selection: selection)
            return
        }
        if cache?.revision != canvas.revision || cache?.frame != area || cache?.scale != scale {
            guard let bitmap = CGContext(data: nil, width: Int(ceil(area.width * scale)), height: Int(ceil(area.height * scale)),
                bitsPerComponent: 8, bytesPerRow: 0, space: AnnotationRenderer.textureColorSpace(snapshot.image),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                draw(annotations, in: ctx, selection: selection)
                return
            }
            bitmap.scaleBy(x: scale, y: scale)
            bitmap.translateBy(x: -area.minX, y: -area.minY)
            draw(annotations, in: bitmap, selection: selection)
            if let image = bitmap.makeImage() { cache = (canvas.revision, area, scale, image) }
        }
        if let cache, cache.revision == canvas.revision && cache.frame == area {
            // 位图的宽高向上取整过，按它实际对应的大小画，直接画和用位图画才不会错开
            ctx.draw(cache.image, in: CGRect(origin: area.origin, size: CGSize(width: CGFloat(cache.image.width) / scale, height: CGFloat(cache.image.height) / scale)))
        } else {
            draw(annotations, in: ctx, selection: selection)
        }
    }

    private func handleRects(_ r: CGRect) -> [CGRect] {
        let pts = [
            CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
            CGPoint(x: r.maxX, y: r.midY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY),
            CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.minX, y: r.midY),
        ]
        return pts.map { CGRect(x: $0.x - 4, y: $0.y - 4, width: 8, height: 8) }
    }

    private func drawHandles(_ r: CGRect, in ctx: CGContext) {
        for h in handleRects(r) {
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: h)
            ctx.setStrokeColor(NSColor(white: 0.3, alpha: 1).cgColor)   // 白底灰边，白色选区框上也看得清
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: h)
        }
    }

    /// 尺寸标签的单位：每 pt 对应多少显示单位。历史截图缩小显示时仍按原尺寸计算
    private func labelUnit(_ sel: CGRect) -> (scale: CGFloat, name: String) {
        let pixels = UserDefaults.standard.bool(forKey: "pixelLabels")
        return pixels ? (canvas.views(intersecting: sel).map(\.pixelScale).max() ?? pixelScale, "px") : (1 / snapshot.zoom, "pt")
    }

    private func sizeLabel(_ sel: CGRect) -> (box: CGRect, text: String, attributes: [NSAttributedString.Key: Any]) {
        let unit = labelUnit(sel)
        var text = "\(Int((sel.width * unit.scale).rounded())) × \(Int((sel.height * unit.scale).rounded())) \(unit.name)"
        if let ratio = SelectionShape.title(of: CaptureCanvas.ratio) { text += " · \(ratio)" }
        if !(mode == .record && canvas.recordAreaIsFixed) { text += " ▾" }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: mode == .record ? NSColor.white : NSColor(white: 0.1, alpha: 1),
        ]
        let size = (text as NSString).size(withAttributes: attrs), sel = toView(sel)
        var box = CGRect(x: sel.minX, y: sel.maxY + 6, width: size.width + 12, height: size.height + 6)
        if box.maxY > bounds.maxY - 2 { box.origin.y = sel.maxY - box.height - 6; box.origin.x = sel.minX + 6 }
        box.origin.x = min(max(box.minX, bounds.minX + 2), bounds.maxX - box.width - 2)
        box.origin.y = min(max(box.minY, bounds.minY + 2), bounds.maxY - box.height - 2)
        return (box, text, attrs)
    }

    private func drawSizeLabel(_ sel: CGRect) {
        let (box, text, attrs) = sizeLabel(sel)
        drawnLabel = box
        (mode == .record ? NSColor(white: 0.15, alpha: 0.85) : NSColor(white: 1, alpha: 0.95)).setFill()   // 截图：白底深色字
        NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        (text as NSString).draw(at: CGPoint(x: box.minX + 6, y: box.minY + 3), withAttributes: attrs)
    }

    /// 点击尺寸标签：锁定比例或直接指定尺寸
    private func showSizeMenu(at box: CGRect) {
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: "锁定比例"))
        for (i, ratio) in SelectionShape.ratios.enumerated() {
            let item = menu.addItem(withTitle: ratio.title, action: #selector(pickRatio(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = ratio.value == CaptureCanvas.ratio ? .on : .off
        }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "固定尺寸（像素）"))
        for (i, size) in SelectionShape.sizes.enumerated() {
            let item = menu.addItem(withTitle: "\(size.0) × \(size.1)", action: #selector(pickSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
        }
        let custom = menu.addItem(withTitle: "自定义…", action: #selector(typeSize), keyEquivalent: "")
        custom.target = self
        menu.popUp(positioning: nil, at: CGPoint(x: box.minX, y: box.minY - 4), in: self)
    }

    private func resizeSelection(to size: CGSize) {
        guard let sel = selection else { return }
        selection = snapped(SelectionShape.resized(sel, to: size, in: canvas.unionRect))
        showBars()
    }

    /// 改尺寸可能让原本跨屏的选区退到单屏，或刚好进入另一块屏幕。以新范围实际覆盖的屏幕核对像素密度。
    private func resizeSelection(toPixels size: CGSize) {
        guard let sel = selection else { return }
        for scale in Set(canvas.views.map(\.pixelScale)).sorted(by: >) {
            let points = CGSize(width: size.width / scale, height: size.height / scale)
            let candidate = snapped(SelectionShape.resized(sel, to: points, in: canvas.unionRect), scale: scale)
            guard canvas.views(intersecting: candidate).map(\.pixelScale).max() == scale,
                  (candidate.width * scale).rounded() == size.width.rounded(), (candidate.height * scale).rounded() == size.height.rounded()
            else { continue }
            selection = candidate
            showBars()
            return
        }
        // 保持原来的左上角时，可能不存在符合指定像素数的范围。
        let scale = canvas.views(intersecting: sel).map(\.pixelScale).max() ?? pixelScale
        resizeSelection(to: CGSize(width: size.width / scale, height: size.height / scale))
        canvas.flash("当前屏幕范围无法匹配指定像素尺寸，请检查选区大小")
    }

    @objc private func pickRatio(_ item: NSMenuItem) {
        CaptureCanvas.ratio = SelectionShape.ratios[item.tag].value
        guard let ratio = CaptureCanvas.ratio, let sel = selection else { needsDisplay = true; return }
        resizeSelection(to: CGSize(width: sel.width, height: sel.width / ratio))
        needsDisplay = true
    }

    @objc private func pickSize(_ item: NSMenuItem) {
        CaptureCanvas.ratio = nil
        let size = SelectionShape.sizes[item.tag]
        resizeSelection(toPixels: CGSize(width: size.0, height: size.1))
    }

    @objc private func typeSize() {
        guard let sel = selection else { return }
        let unit = labelUnit(sel)
        let size = SelectionShape.askSize(current: CGSize(width: sel.width * unit.scale, height: sel.height * unit.scale), unit: unit.name)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        guard let size else { return }
        CaptureCanvas.ratio = nil
        if unit.name == "px" { resizeSelection(toPixels: size) }
        else { resizeSelection(to: CGSize(width: size.width / unit.scale, height: size.height / unit.scale)) }
    }

    private func drawHint() {
        guard canvas.message == nil else { return }
        let text = canvas.hint ?? (mode == .record
            ? "单击要录制的窗口，被其他窗口挡住也能录到 · Esc 取消"
            : AppSettings.picksElements ? "拖拽选择区域 · 单击选择控件，滚轮切换范围 · Tab 改选窗口 · R 上次区域 · C 复制颜色 · Esc 取消"
            : "拖拽选择区域（可跨屏） · 单击选择窗口 · Tab 改选控件 · R 上次区域 · ⌘A 选中所有屏幕 · C 复制颜色 · Esc 取消")
        drawBanner(text)
    }

    private func drawBanner(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let box = CGRect(x: bounds.midX - size.width / 2 - 14, y: bounds.maxY - 90, width: size.width + 28, height: size.height + 14)
        NSColor(white: 0.1, alpha: 0.8).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        (text as NSString).draw(at: CGPoint(x: box.minX + 14, y: box.minY + 7), withAttributes: attrs)
    }

    // MARK: - 取色器（放大镜）

    private static let magGrid = 17                // 放大显示 17×17 个像素
    private static let magCell: CGFloat = 8        // 每个像素放大成 8pt
    private static var magSide: CGFloat { CGFloat(magGrid) * magCell }
    private static let magInfoHeight: CGFloat = 58

    /// 新建 / 调整选区前后显示放大镜
    var showsMagnifier: Bool {
        mode == .screenshot && !isScrolling && !canvas.hasPendingText
            && (canvas.selection == nil || canvas.isAdjusting)
    }

    private func magnifierFrame(at p: CGPoint) -> CGRect? {
        guard showsMagnifier, NSMouseInRect(p, bounds, false) else { return nil }
        let w = Self.magSide, h = Self.magSide + Self.magInfoHeight
        var x = p.x + 20, y = p.y - 20 - h
        if x + w > bounds.maxX - 4 { x = p.x - 20 - w }
        if y < bounds.minY + 4 { y = p.y + 20 }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    func updateMagnifier() {
        guard let p = canvas.cursor, let f = magnifierFrame(at: toView(p)) else { lens.isHidden = true; return }
        lens.frame = f.insetBy(dx: -5, dy: -5)
        lens.setBoundsOrigin(lens.frame.origin)
        lens.isHidden = false
        lens.needsDisplay = true
    }

    /// 取鼠标所在像素周围 17×17 的区域（sRGB）和中心像素颜色
    func sample(at p: CGPoint) -> (image: CGImage, color: PixelColor)? {
        let img = snapshot.image
        let s = pixelScale
        let n = Self.magGrid, half = n / 2
        let px = min(max(Int(((p.x - imageRect.minX) * s).rounded(.down)), 0), img.width - 1)
        let py = min(max(Int(((imageRect.maxY - p.y) * s).rounded(.down)), 0), img.height - 1)   // 图像坐标：左上角原点
        let want = CGRect(x: px - half, y: py - half, width: n, height: n)
        let crop = want.intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        guard !crop.isNull, let part = img.cropping(to: crop),
              let ctx = sampleContext else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: n, height: n))
        ctx.interpolationQuality = .none
        // 位图上下文左下角为原点；裁剪区域贴边时按偏移放置，保持中心像素位置不变
        let dx = crop.minX - want.minX, dyTop = crop.minY - want.minY
        ctx.draw(part, in: CGRect(x: dx, y: CGFloat(n) - dyTop - crop.height, width: crop.width, height: crop.height))
        guard let data = ctx.data?.assumingMemoryBound(to: UInt8.self), let out = ctx.makeImage() else { return nil }
        let o = half * ctx.bytesPerRow + half * 4          // 内存第一行是图像顶部
        return (out, PixelColor(premultipliedR: data[o], g: data[o + 1], b: data[o + 2], a: data[o + 3]))
    }

    private func drawMagnifier(at p: CGPoint, in ctx: CGContext) {
        guard let f = magnifierFrame(at: toView(p)), let picked = sample(at: p) else { return }
        let image = picked.image, color = picked.color
        let side = Self.magSide
        let mag = CGRect(x: f.minX, y: f.maxY - side, width: side, height: side)

        ctx.saveGState()
        NSColor(white: 0.08, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: f, xRadius: 6, yRadius: 6).fill()

        ctx.saveGState()
        NSBezierPath(roundedRect: mag, xRadius: 6, yRadius: 6).addClip()
        ctx.interpolationQuality = .none
        ctx.draw(image, in: mag)
        // 像素网格
        ctx.setStrokeColor(NSColor(white: 0.5, alpha: 0.18).cgColor)
        ctx.setLineWidth(0.5)
        for i in 1..<Self.magGrid {
            let d = CGFloat(i) * Self.magCell
            ctx.move(to: CGPoint(x: mag.minX + d, y: mag.minY)); ctx.addLine(to: CGPoint(x: mag.minX + d, y: mag.maxY))
            ctx.move(to: CGPoint(x: mag.minX, y: mag.minY + d)); ctx.addLine(to: CGPoint(x: mag.maxX, y: mag.minY + d))
        }
        ctx.strokePath()
        // 中心十字线 + 中心像素框
        let c = CGFloat(Self.magGrid / 2) * Self.magCell
        let center = CGRect(x: mag.minX + c, y: mag.minY + c, width: Self.magCell, height: Self.magCell)
        ctx.setFillColor(accent.withAlphaComponent(0.25).cgColor)
        ctx.fill(CGRect(x: mag.minX, y: center.minY, width: side, height: Self.magCell))
        ctx.fill(CGRect(x: center.minX, y: mag.minY, width: Self.magCell, height: side))
        ctx.setStrokeColor((color.isLight ? NSColor.black : NSColor.white).cgColor)
        ctx.setLineWidth(1)
        ctx.stroke(center.insetBy(dx: 0.5, dy: 0.5))
        ctx.restoreGState()

        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.25).cgColor)
        ctx.setLineWidth(1)
        NSBezierPath(roundedRect: f.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6).stroke()

        // 文字：坐标 / 颜色 / 操作提示
        let mono = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let white: [NSAttributedString.Key: Any] = [.font: mono, .foregroundColor: NSColor.white]
        let gray: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 1, alpha: 0.6)]
        let x = Int((p.x - bounds.minX).rounded(.down)), y = Int((bounds.maxY - p.y).rounded(.down))
        ("(\(x), \(y))" as NSString).draw(at: CGPoint(x: f.minX + 8, y: mag.minY - 20), withAttributes: white)
        let swatch = CGRect(x: f.minX + 8, y: mag.minY - 37, width: 12, height: 12)
        ctx.setFillColor(NSColor(srgbRed: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255, blue: CGFloat(color.b) / 255, alpha: 1).cgColor)
        ctx.fill(swatch)
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.6).cgColor)
        ctx.stroke(swatch.insetBy(dx: 0.5, dy: 0.5))
        (color.string(hex: CaptureCanvas.colorAsHex) as NSString).draw(at: CGPoint(x: swatch.maxX + 6, y: swatch.minY - 2), withAttributes: white)
        ("C 复制颜色 · ⇧ 切换格式" as NSString).draw(at: CGPoint(x: f.minX + 8, y: f.minY + 5), withAttributes: gray)
        ctx.restoreGState()
    }

    /// C 键：复制鼠标处的颜色并结束截图
    private func copyColorUnderCursor() -> Bool {
        guard let p = canvas.cursor, let v = canvas.view(containing: p), v.showsMagnifier,
              let color = v.sample(at: p)?.color else { return false }
        let text = color.string(hex: CaptureCanvas.colorAsHex)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        let swatch = NSColor(srgbRed: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255, blue: CGFloat(color.b) / 255, alpha: 1)
        CopyToast.show("已复制 \(text)", swatch: swatch, near: p)
        delegate?.selectionView(self, perform: .cancel)
        return true
    }

    // MARK: - 鼠标

    override func mouseMoved(with event: NSEvent) {
        let p = location(event), inView = toView(p)
        canvas.cursor = p
        if selection == nil, !isScrolling {
            updateHover(at: p)
            NSCursor.crosshair.set()
        } else if let sel = selection {
            // 鼠标在工具栏、按钮、结果卡片等子视图上时，光标交给子视图（按钮显示手形）
            if let live = liveText, live.hasText(at: live.convert(p, from: self)) { NSCursor.iBeam.set(); return }
            if subviews.contains(where: { !$0.isHidden && $0 !== liveText && $0.frame.contains(inView) }) { return }
            if canvas.recordAreaIsFixed { NSCursor.arrow.set(); return }
            if canvas.hasPendingText { return }
            if canvas.labelOwner === self, drawnLabel.contains(inView) {
                NSCursor.pointingHand.set()
            } else if annotationHandle(at: p) != nil || isOnRotationHandle(p) {
                NSCursor.crosshair.set()
            } else if tool == nil, let h = handleIndex(at: p, in: sel) {
                Self.resizeCursor(forHandle: h).set()
            } else if mode == .screenshot, tool == nil, sel.contains(p), canvas.annotationIndex(at: p) != nil {
                NSCursor.openHand.set()
            } else if tool != nil, sel.contains(p) {
                (tool == .text ? NSCursor.iBeam : NSCursor.crosshair).set()
            } else if tool == nil, sel.contains(p) {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    /// 找出鼠标下的窗口或控件，单击时选中它
    func updateHover(at p: CGPoint) {
        let target = canvas.windows.first(where: { $0.rect.contains(p) })
        if mode == .screenshot, AppSettings.picksElements, let target, ElementPicker.isTrusted {
            // 结果稍后返回，先沿用仍包含鼠标的范围，避免闪回整个窗口
            if hoverRect.map({ !$0.contains(p) }) ?? true { hoverRect = target.rect.intersection(canvas.unionRect) }
            canvas.picker.onChange = { [weak self] in self?.showElements($0) }
            canvas.picker.look(at: p, in: target)
        } else {
            canvas.picker.stop()   // 还没返回的查询结果已经过时，不能再盖回来
            canvas.elements = []
            hoverRect = target?.rect.intersection(canvas.unionRect) ?? (canvas.recordPicksWindow ? nil : imageRect)
        }
    }

    private func showElements(_ rects: [CGRect]) {
        guard selection == nil, case .none = drag else { return }
        canvas.elements = rects
        if let rect = rects.indices.contains(canvas.elementLevel) ? rects[canvas.elementLevel] : rects.last {
            hoverRect = rect.intersection(canvas.unionRect)
        }
    }

    /// 有选区时平移放大后的画面，按住 ⌘ 缩放；还没选区时，滚轮在控件和它的上级之间切换
    override func scrollWheel(with event: NSEvent) {
        if selection != nil, mode == .screenshot, !isScrolling {
            let k: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
            if event.modifierFlags.contains(.command) {
                magnify(to: magnification * exp(event.scrollingDeltaY * k * 0.005), at: convert(event.locationInWindow, from: nil))
            } else if magnification > 1, canMagnify { panBy(event.scrollingDeltaX * k, -event.scrollingDeltaY * k) }
            return
        }
        guard selection == nil, !isScrolling, canvas.elements.count > 1, abs(event.scrollingDeltaY) > 0.5, event.momentumPhase.isEmpty else {
            return super.scrollWheel(with: event)
        }
        wheel += event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 24 : 1)
        guard abs(wheel) >= 1 else { return }
        canvas.elementLevel = min(max(canvas.elementLevel + (wheel > 0 ? 1 : -1), 0), canvas.elements.count - 1)
        wheel = 0
        hoverRect = canvas.elements[canvas.elementLevel].intersection(canvas.unionRect)
    }

    private func toggleElements() {
        if !AppSettings.picksElements, !ElementPicker.isTrusted {
            // 系统授权窗口会被遮罩挡住，先退出截图
            delegate?.selectionView(self, perform: .cancel)
            CopyToast.show("选择控件需要「辅助功能」权限，允许后再试", success: false, near: NSEvent.mouseLocation)
            AppSettings.picksElements = true
            ElementPicker.requestAccess()
            return
        }
        AppSettings.picksElements.toggle()
        canvas.picker.stop()
        canvas.elements = []
        hoverRect = canvas.cursor.flatMap { p in canvas.windows.first { $0.rect.contains(p) }?.rect.intersection(canvas.unionRect) }
        canvas.redraw()
    }

    override func mouseExited(with event: NSEvent) {
        if let c = canvas.cursor, NSMouseInRect(c, bounds, false), case .none = drag { canvas.cursor = nil }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !isScrolling, case .none = drag else { return }   // 左键还按着时误触右键，不能打断正在做的
        let point = location(event)
        if tool == .step, let index = stepIndex(at: point) {
            canvas.commitPendingText()
            let menu = NSMenu()
            let remove = menu.addItem(withTitle: "删除步骤 \(annotations[index].number)", action: #selector(removeStep(_:)), keyEquivalent: "")
            remove.target = self
            remove.tag = index
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        if mode == .screenshot, tool == nil, !canvas.hasPendingText, !isScrolling, let index = canvas.annotationIndex(at: point) {
            if !canvas.selectedIndices.contains(index) { canvas.selectedIndex = index; showBars() }
            NSMenu.popUpContextMenu(annotationMenu(), with: event, for: self)
            return
        }
        if canvas.hasPendingText || tool != nil || canvas.selectedIndex != nil {
            canvas.selectedIndex = nil
            setTool(nil)
        } else if canvas.closeTextCard() {
            return   // 正在剪掉一段，或开着卡片：先退出这一步
        } else if !annotations.isEmpty {
            canvas.flash("已保留标注，按 Esc 取消截图")
        } else { delegate?.selectionView(self, perform: .cancel) }
    }

    private static let layerItems: [(title: String, key: String, flags: NSEvent.ModifierFlags, layer: CaptureCanvas.Layer)] = [
        ("移到最前", "]", [.command, .option], .front), ("上移一层", "]", .command, .forward),
        ("下移一层", "[", .command, .backward), ("移到最后", "[", [.command, .option], .back)]

    private func annotationMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String, _ flags: NSEvent.ModifierFlags = .command, tag: Int = 0) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = flags
            item.target = self
            item.tag = tag
        }
        add("拷贝标注", #selector(copyAnnotations), "c", [.command, .shift])
        if !CaptureCanvas.clipboard.isEmpty { add("粘贴标注", #selector(pasteAnnotations), "v") }
        add("复制一份", #selector(duplicateAnnotations), "d")
        menu.addItem(.separator())
        for (i, item) in Self.layerItems.enumerated() { add(item.title, #selector(moveLayer(_:)), item.key, item.flags, tag: i) }
        menu.addItem(.separator())
        add("删除", #selector(deleteAnnotations), "\u{8}", [])
        return menu
    }

    @objc private func copyAnnotations() {
        canvas.copySelected()
        canvas.flash("已拷贝 \(CaptureCanvas.clipboard.count) 个标注，⌘V 粘贴，也可以粘贴到另一张截图")
    }
    @objc private func pasteAnnotations() { setTool(nil); canvas.paste(); showBars() }
    @objc private func duplicateAnnotations() { canvas.duplicateSelected(); showBars() }
    @objc private func deleteAnnotations() { canvas.deleteSelected(); showBars() }
    @objc private func moveLayer(_ item: NSMenuItem) { canvas.moveSelected(Self.layerItems[item.tag].layer); showBars() }

    @objc private func removeStep(_ sender: NSMenuItem) {
        var updated = annotations
        guard updated.indices.contains(sender.tag), updated[sender.tag].tool == .step else { return }
        updated.remove(at: sender.tag)
        CaptureCanvas.renumber(&updated)
        canvas.changeAnnotations { $0 = updated }
        showBars()
    }

    override func mouseDown(with event: NSEvent) {
        guard !isScrolling else { return }
        let p = location(event)
        didDrag = false

        if let sel = selection, !(mode == .record && canvas.recordAreaIsFixed), canvas.labelOwner === self, tool == nil || !sel.contains(p) {
            let box = sizeLabel(sel).box
            if box.contains(toView(p)) { canvas.commitPendingText(); showSizeMenu(at: box); return }
        }
        if event.clickCount == 1, let hit = annotationHandle(at: p) {
            drag = .resizingAnnotation(index: hit.index, handle: hit.handle, original: annotations[hit.index])
            return
        }
        if event.clickCount == 1, isOnRotationHandle(p), let index = canvas.selectedIndex {
            drag = .rotatingAnnotation(index: index, handle: p, original: annotations[index])
            return
        }
        let grabbed = mode == .screenshot && tool == nil && !canvas.hasPendingText && selection?.contains(p) == true ? canvas.annotationIndex(at: p) : nil
        if event.modifierFlags.contains(.shift), let grabbed {
            canvas.toggleSelection(grabbed)
            showBars()
            return
        }
        // 点在已选中的几个标注上时保持多选，可以一起拖动
        if canvas.selectedIndex != nil, grabbed.map({ !canvas.selectedIndices.contains($0) }) ?? true {
            canvas.selectedIndex = nil
            showBars()
        }
        let finishedText = canvas.hasPendingText
        if finishedText { canvas.commitPendingText() }
        if canvas.isCutting {
            if selection?.contains(p) == true { drag = .cutting(start: p); hideBars() } else { endCutting() }
            return
        }

        if mode == .record, canvas.recordPicksWindow {
            if event.clickCount == 2, canvas.recordWindow?.rect.contains(p) == true { delegate?.selectionView(self, perform: .startRecord); return }
            guard let window = canvas.windows.first(where: { $0.rect.contains(p) }) else { return }
            canvas.recordWindow = window
            hoverRect = nil
            selection = window.rect.intersection(canvas.unionRect)
            showBars()
            return
        }
        if mode == .record, canvas.recordFullScreen {
            if event.clickCount == 2, selection?.contains(p) == true { delegate?.selectionView(self, perform: .startRecord) }
            return
        }

        if let sel = selection {
            if event.clickCount == 2, sel.contains(p), tool == nil {
                delegate?.selectionView(self, perform: mode == .record ? .startRecord : .copy)
                return
            }
            if tool == nil, let h = handleIndex(at: p, in: sel) {
                Self.resizeCursor(forHandle: h).set()
                drag = .resizing(handle: h, start: p, original: sel)
                canvas.isAdjusting = true
                canvas.cursor = p
                hideBars()
                return
            }
            if mode == .screenshot, tool == nil, sel.contains(p), let index = canvas.annotationIndex(at: p) {
                if !canvas.selectedIndices.contains(index) { canvas.selectedIndex = index }
                let originals = Dictionary(uniqueKeysWithValues: canvas.selectedIndices.map { ($0, annotations[$0]) })
                // 拖动途中其他标注不会变，可以吸附的边只算一次
                let boxes = canvas.hitBounds, others = annotations.indices.filter { originals[$0] == nil && annotations[$0].tool != .spotlight }.map { boxes[$0].insetBy(dx: 4, dy: 4) }
                drag = .movingAnnotations(index: index, start: p, originals: originals, extent: CaptureCanvas.bounds(of: Array(originals.values)), others: others)
                NSCursor.closedHand.set()
                return
            }
            if finishedText { return }
            if let tool, sel.contains(p) {
                if tool == .step {
                    beginStep(at: p)
                    return
                }
                if tool == .stamp {
                    placeStamp(at: p)
                    return
                }
                if tool == .text {
                    // 点在已有文字上接着改它，不在上面再叠一个空输入框
                    let index = canvas.annotationIndex(at: p).flatMap { annotations[$0].tool == .text ? $0 : nil }
                    beginText(at: p, editing: index)
                    return
                }
                let size = AppSettings.annotationSize
                let width = AnnotationPalette.sizes(for: tool)[size]
                current = Annotation(tool: tool, color: AnnotationPalette.color(AppSettings.annotationColorIndex),
                                     width: width, points: [p, p], number: tool == .ruler ? Int((pixelScale * 100).rounded()) : 0,
                                     variant: AppSettings.annotationVariant(tool))
                drag = .drawing
                lastDragPoint = p
                hideBars()
                return
            }
            if tool == nil, sel.contains(p) {
                drag = .moving(start: p, original: sel)
                NSCursor.closedHand.set()
                hideBars()
                return
            }
            if tool == nil, annotations.isEmpty {
                // 在选区外拖拽：重新选择（可以在另一块屏幕上）
                selection = nil
                if mode == .screenshot {
                    // 有选区时没有跟踪鼠标，记着的可能还是之前的窗口
                    if let old = hoverRect, canvas.windows.first(where: { $0.rect.contains(p) })?.rect.contains(old) != true { hoverRect = nil }
                    updateHover(at: p)
                }
                drag = .creating(start: p)
                canvas.isAdjusting = true
                hideBars()
                needsDisplay = true
            }
            return
        }

        drag = .creating(start: p)
        canvas.isAdjusting = true
    }

    private func stepIndex(at point: CGPoint) -> Int? {
        annotations.lastIndex {
            guard $0.tool == .step, let center = $0.points.first else { return false }
            return hypot(center.x - point.x, center.y - point.y) <= $0.stepDiameter / 2
        }
    }

    /// 单击放一个编号，按住拖出去则带上指向的箭头
    private func beginStep(at point: CGPoint) {
        guard stepIndex(at: point) == nil else { return }
        let number = annotations.filter { $0.tool == .step }.count + 1
        let font = AnnotationPalette.stepFontSizes[AppSettings.annotationSize]
        current = Annotation(tool: .step, color: AnnotationPalette.color(AppSettings.annotationColorIndex),
                             width: 1, points: [point, point], fontSize: font, number: number)
        drag = .drawing
        lastDragPoint = point
    }

    private func placeStamp(at point: CGPoint) {
        var stamp = Annotation(tool: .stamp, color: .black, width: 1, points: [point], fontSize: AnnotationPalette.stampSizes[AppSettings.annotationSize])
        stamp.stamp = AppSettings.stamp
        canvas.changeAnnotations { $0.append(stamp) }
        showBars()
    }

    static func snappedEndpoint(from start: CGPoint, to point: CGPoint, in rect: CGRect) -> CGPoint {
        let dx = point.x - start.x, dy = point.y - start.y
        let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
        // 轴向射线与平行边没有交点，即使起点恰好落在这条边上。
        let x = abs(cos(angle)) < 1e-6 ? 0 : cos(angle)
        let y = abs(sin(angle)) < 1e-6 ? 0 : sin(angle)
        let limitX = x == 0 ? .infinity : ((x > 0 ? rect.maxX : rect.minX) - start.x) / x
        let limitY = y == 0 ? .infinity : ((y > 0 ? rect.maxY : rect.minY) - start.y) / y
        let length = min(hypot(dx, dy), limitX, limitY)
        return CGPoint(x: start.x + length * x, y: start.y + length * y)
    }

    override func mouseDragged(with event: NSEvent) {
        // 拖到其他屏幕时事件仍发给本视图，坐标超出本屏 bounds，正好是全局坐标
        let p = location(event)
        let lim = canvas.unionRect
        switch drag {
        case .none:
            return
        case .creating(let origin):
            // 继续编辑时也能从图片外的灰色区域重新框选，起点和终点都要限制在底图内。
            func clamp(_ point: CGPoint) -> CGPoint {
                CGPoint(x: min(max(point.x, lim.minX), lim.maxX), y: min(max(point.y, lim.minY), lim.maxY))
            }
            let start = clamp(origin)
            var clamped = clamp(p)
            canvas.cursor = clamped
            defer { lastDragPoint = p }
            if didDrag, CGEventSource.keyState(.combinedSessionState, key: 49), let sel = selection {
                // 按住空格平移整个选区，和系统截图一致
                let dx = min(max(p.x - lastDragPoint.x, lim.minX - sel.minX), lim.maxX - sel.maxX)
                let dy = min(max(p.y - lastDragPoint.y, lim.minY - sel.minY), lim.maxY - sel.maxY)
                drag = .creating(start: CGPoint(x: start.x + dx, y: start.y + dy))
                selection = sel.offsetBy(dx: dx, dy: dy)
                return
            }
            if !didDrag, hypot(p.x - origin.x, p.y - origin.y) < 3 { return }
            if !didDrag { delegate?.selectionViewDidBegin(self) }
            didDrag = true
            if let ratio = event.modifierFlags.contains(.shift) ? 1 : CaptureCanvas.ratio {
                clamped = SelectionShape.corner(from: start, to: clamped, ratio: ratio, in: lim)
            }
            let drawn = AnnotationRenderer.rect(start, clamped), free = event.modifierFlags.contains(.shift) || CaptureCanvas.ratio != nil
            selection = free || event.modifierFlags.contains(.command) ? drawn : fitted(drawn)
        case .moving(let start, let original):
            didDrag = true
            var r = original.offsetBy(dx: p.x - start.x, dy: p.y - start.y)
            r.origin.x = min(max(r.minX, lim.minX), lim.maxX - r.width)
            r.origin.y = min(max(r.minY, lim.minY), lim.maxY - r.height)
            selection = r
        case .resizing(let h, let start, let o):
            didDrag = true
            canvas.cursor = p
            let dx = p.x - start.x, dy = p.y - start.y
            var minX = o.minX, maxX = o.maxX, minY = o.minY, maxY = o.maxY
            if [0, 6, 7].contains(h) { minX += dx }
            if [2, 3, 4].contains(h) { maxX += dx }
            if [0, 1, 2].contains(h) { minY += dy }
            if [4, 5, 6].contains(h) { maxY += dy }
            let r = AnnotationRenderer.rect(CGPoint(x: minX, y: minY), CGPoint(x: maxX, y: maxY))
            let fitted = r.intersection(lim)
            let next: CGRect
            if let ratio = CaptureCanvas.ratio { next = SelectionShape.locked(fitted, ratio: ratio, handle: h, in: lim) }
            else { next = event.modifierFlags.contains(.command) ? fitted : self.fitted(fitted, moving: h) }
            // 拖到对边时保留最后一个可用范围，继续越过对边仍然可以反向调整。
            if next.width >= min(o.width, 4), next.height >= min(o.height, 4) { selection = next }
        case .movingAnnotations(_, let start, let originals, let extent, let others):
            guard let sel = selection, didDrag || hypot(p.x - start.x, p.y - start.y) >= 3 else { return }
            if !didDrag { hideBars() }
            didDrag = true
            // 已经超出选区的部分允许移回来，开始拖动时仍保持原来的抓取位置。
            let dx = min(max(p.x - start.x, min(0, sel.minX - extent.minX)), max(0, sel.maxX - extent.maxX))
            let dy = min(max(p.y - start.y, min(0, sel.minY - extent.minY)), max(0, sel.maxY - extent.maxY))
            // 靠近选区或其他标注的边缘、中线时吸附，按住 ⌘ 不吸附
            var shift = CGPoint(x: dx, y: dy)
            if event.modifierFlags.contains(.command) { canvas.guides = [] } else {
                let snap = AlignmentGuide.snap(extent.insetBy(dx: 4, dy: 4).offsetBy(dx: dx, dy: dy), to: [sel] + others)
                shift.x += snap.offset.x
                shift.y += snap.offset.y
                canvas.guides = snap.guides
            }
            canvas.previews = originals.mapValues { $0.mapped(offset: shift, scale: 1) }
        case .resizingAnnotation(let index, let handle, let original):
            guard let sel = selection else { return }
            if !didDrag { hideBars() }
            didDrag = true
            // 弯曲的中间点、贴纸和转过角度的图形没有等宽高或 45° 的约束
            let free = original.tool == .stamp || original.rotation != 0 || handle == 2 && original.handles.count == 3
            let q = endpoint(for: original.tool, from: original.anchor(forHandle: handle), to: p, in: sel,
                             constrained: event.modifierFlags.contains(.shift) && !free)
            canvas.previews = [index: original.resized(handle: handle, to: q)]
        case .cutting(let start):
            didDrag = true
            guard let sel = selection else { return }
            canvas.cut = StripCut(from: start, to: p, in: sel)
        case .rotatingAnnotation(let index, let handle, let original):
            if !didDrag { hideBars() }
            didDrag = true
            canvas.previews = [index: original.rotated(to: p, handle: handle, stepped: event.modifierFlags.contains(.shift))]
        case .drawing:
            didDrag = true
            guard var c = current, let sel = selection else { return }
            defer { lastDragPoint = p }
            if CGEventSource.keyState(.combinedSessionState, key: 49), !c.brush {
                // 按住空格平移正在画的图形
                let box = c.points.dropFirst().reduce(CGRect(origin: c.points[0], size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
                let dx = min(max(p.x - lastDragPoint.x, sel.minX - box.minX), sel.maxX - box.maxX)
                let dy = min(max(p.y - lastDragPoint.y, sel.minY - box.minY), sel.maxY - box.maxY)
                c.points = c.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                current = c
                return
            }
            let q = endpoint(for: c.tool, from: c.points.first ?? p, to: p, in: sel,
                             constrained: event.modifierFlags.contains(.shift) && !c.brush)
            if c.brush {
                if let last = c.points.last, hypot(last.x - q.x, last.y - q.y) >= 1.5 { c.points.append(q) }
            } else {
                c.points[c.points.count - 1] = q
            }
            current = c
        }
    }

    /// 把终点限制在选区内；按住 ⇧ 时方框类等宽高，线条类吸附 45°
    private func endpoint(for tool: AnnotationTool, from start: CGPoint, to p: CGPoint, in sel: CGRect, constrained: Bool) -> CGPoint {
        let q = CGPoint(x: min(max(p.x, sel.minX), sel.maxX), y: min(max(p.y, sel.minY), sel.maxY))
        guard constrained || tool == .magnifier else { return q }   // 放大镜始终是正圆
        guard [.rect, .ellipse, .spotlight, .magnifier, .mosaic, .blur].contains(tool) else { return Self.snappedEndpoint(from: start, to: q, in: sel) }
        let dx = q.x - start.x, dy = q.y - start.y
        let side = min(abs(dx), abs(dy))
        return CGPoint(x: start.x + copysign(side, dx), y: start.y + copysign(side, dy))
    }

    /// 鼠标下选中标注的控制点
    private func annotationHandle(at p: CGPoint) -> (index: Int, handle: Int)? {
        guard mode == .screenshot, tool == nil, !canvas.hasPendingText,
              let index = canvas.selectedIndex, let item = canvas.selectedAnnotation,
              canvas.selectedIndices.count == 1,
              let handle = item.handles.firstIndex(where: { hypot($0.x - p.x, $0.y - p.y) <= 8 / magnification }) else { return nil }
        return (index, handle)
    }

    private func isOnRotationHandle(_ p: CGPoint) -> Bool {
        guard mode == .screenshot, tool == nil, !canvas.hasPendingText, canvas.selectedIndices.count == 1, let sel = selection,
              let top = canvas.selectedAnnotation?.rotationHandle(in: sel, distance: 24 / magnification) else { return false }
        return hypot(top.x - p.x, top.y - p.y) <= 8 / magnification
    }

    override func mouseUp(with event: NSEvent) {
        var created = false
        var clicked: CapturableWindow?
        let revealTools: Bool
        switch drag {
        case .creating, .moving, .resizing: revealTools = true
        default: revealTools = false
        }
        switch drag {
        case .none:
            return
        case .creating(let start):
            created = true
            canvas.clickedWindow = didDrag ? nil : canvas.windows.first { $0.rect.contains(start) }
            if !didDrag {
                // 单击：选择鼠标下的窗口（无窗口则整屏）
                delegate?.selectionViewDidBegin(self)
                selection = (hoverRect ?? imageRect).intersection(canvas.unionRect)
                clicked = canvas.windows.first { $0.rect.intersection(canvas.unionRect) == selection }
            } else if let s = selection, s.width < 4 || s.height < 4 {
                selection = nil
            }
        case .drawing:
            if var c = current, c.isMeaningful {
                if c.tool == .highlighter, c.variant == 0, !event.modifierFlags.contains(.command), let lines = canvas.textLines(in: selection),
                   let snapped = HighlighterSnap.snap(c.points, to: lines) { (c.points, c.width) = snapped }
                if c.tool == .step, c.pointer == nil { c.points = [c.points[0]] }
                canvas.changeAnnotations { $0.append(c) }
            }
            current = nil
        case .movingAnnotations(let index, let start, let originals, _, _):
            if !didDrag, originals.count == 1, originals[index]?.tool == .text, !event.modifierFlags.contains(.option) {
                drag = .none
                beginText(at: start, editing: index)
                return
            }
            if didDrag { mouseDragged(with: event) } else if originals.count > 1 { canvas.select([index]) }   // 单击多选中的一个，只留下它
            canvas.guides = []
            canvas.commitPreviews()
            NSCursor.openHand.set()
        case .cutting:
            drag = .none
            let cut = canvas.cut
            endCutting()
            if let cut { delegate?.selectionView(self, perform: .cutStrip(cut)) }
            return
        case .resizingAnnotation, .rotatingAnnotation:
            canvas.commitPreviews()
        case .moving, .resizing:
            if mode == .record, didDrag { mouseDragged(with: event) }
        }
        drag = .none
        canvas.isAdjusting = false
        if let s = selection { selection = snapped(s) }
        if let clicked { canvas.markWindow(clicked, scale: pixelScale) }
        needsDisplay = true
        showBars()
        defer { if created, selection != nil { delegate?.selectionViewDidSelect(self) } }
        if revealTools, mode == .screenshot, let owner = canvas.barOwner {
            // 只动画呈现层。按钮与回车路径从第一帧就处于最终位置。
            for bar in [owner.toolbar as NSView?, owner.textBar, owner.styleBar].compactMap({ $0 }) where !bar.isHidden {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.15
                fade.toValue = 1
                fade.duration = 0.12
                bar.layer?.add(fade, forKey: "selectionFade")
                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    let slide = CABasicAnimation(keyPath: "transform.translation.y")
                    slide.fromValue = bar.frame.midY < (selection?.midY ?? 0) ? 3 : -3
                    slide.toValue = 0
                    slide.duration = 0.12
                    bar.layer?.add(slide, forKey: "selectionSlide")
                }
            }
        }
        window?.invalidateCursorRects(for: self)
    }

    /// 选区节点的调整光标：四边为上下 / 左右箭头，四角为斜向箭头
    /// 节点顺序：0 左下、1 下、2 右下、3 右、4 右上、5 上、6 左上、7 左
    private static func resizeCursor(forHandle h: Int) -> NSCursor {
        let positions: [NSCursor.FrameResizePosition] = [.bottomLeft, .bottom, .bottomRight, .right, .topRight, .top, .topLeft, .left]
        guard positions.indices.contains(h) else { return .crosshair }
        return .frameResize(position: positions[h], directions: .all)
    }

    private func handleIndex(at p: CGPoint, in sel: CGRect) -> Int? {
        handleRects(toView(sel)).firstIndex { $0.insetBy(dx: -4, dy: -4).contains(toView(p)) }
    }

    // MARK: - 贴合界面边缘

    func endCutting() {
        canvas.isCutting = false
        textBar?.setActive(nil)
        showBars()
    }

    /// 挑到一半改用别的功能：先退出剪取，否则之后在图上一拖又会剪掉一段
    private func leaveCutting() {
        guard canvas.isCutting else { return }
        canvas.isCutting = false
        canvas.views.forEach { $0.textBar?.setActive(nil) }
    }

    /// 整屏像素，拖选区时用来找边界；第一次按下鼠标前在后台准备好
    private func prepareEdges() {
        guard edges == nil, edgeTask == nil, AppSettings.snapsSelection else { return }
        let image = snapshot.image
        // 每块 5K 屏要占近 60 MB，还没开始就关掉的不必再算
        let work = Task.detached(priority: .userInitiated) { Task.isCancelled ? nil : EdgeFinder(image) }
        edgeTask = work
        Task { [weak self] in
            let finder = await work.value
            self?.edges = finder
        }
    }

    deinit { edgeTask?.cancel() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { prepareEdges() }
    }

    /// 选区的边离明显的边界不到 4 pt 时贴上去；moving 为正在拖的节点，nil 表示四条边都可以动
    func fitted(_ r: CGRect, moving handle: Int? = nil) -> CGRect {
        guard let edges, AppSettings.snapsSelection, r.width > 24, r.height > 24, imageRect.insetBy(dx: -1, dy: -1).contains(r) else { return r }
        let s = pixelScale, reach = max(2, Int((4 * s / magnification).rounded()))
        func x(_ v: CGFloat) -> Int { Int(((v - imageRect.minX) * s).rounded()) }
        func y(_ v: CGFloat) -> Int { Int(((imageRect.maxY - v) * s).rounded()) }   // 像素以左上角为原点
        let rows = y(r.maxY)..<max(y(r.maxY) + 1, y(r.minY)), columns = x(r.minX)..<max(x(r.minX) + 1, x(r.maxX))
        func across(_ v: CGFloat) -> CGFloat { edges.edge(near: x(v), vertical: true, span: rows, reach: reach).map { imageRect.minX + CGFloat($0) / s } ?? v }
        func along(_ v: CGFloat) -> CGFloat { edges.edge(near: y(v), vertical: false, span: columns, reach: reach).map { imageRect.maxY - CGFloat($0) / s } ?? v }
        func moves(_ list: [Int]) -> Bool { handle.map(list.contains) ?? true }
        let minX = moves([0, 6, 7]) ? across(r.minX) : r.minX, maxX = moves([2, 3, 4]) ? across(r.maxX) : r.maxX
        let minY = moves([0, 1, 2]) ? along(r.minY) : r.minY, maxY = moves([4, 5, 6]) ? along(r.maxY) : r.maxY
        return maxX - minX > 8 && maxY - minY > 8 ? CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY) : r
    }

    /// 对齐到像素网格
    private func snapped(_ r: CGRect, scale: CGFloat? = nil) -> CGRect {
        let s = scale ?? pixelScale
        let minX = (r.minX * s).rounded() / s, minY = (r.minY * s).rounded() / s
        let maxX = (r.maxX * s).rounded() / s, maxY = (r.maxY * s).rounded() / s
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    // MARK: - 键盘

    override func keyDown(with event: NSEvent) {
        let noCmd = event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        if mode == .screenshot, noCmd, event.charactersIgnoringModifiers?.lowercased() == "c", copyColorUnderCursor() {
            return
        }
        if mode == .screenshot, noCmd, selection == nil, !canvas.isEditing, case .none = drag, event.charactersIgnoringModifiers?.lowercased() == "r" {
            if let last = AppSettings.lastSelection, restore(last) { delegate?.selectionViewDidSelect(self) }
            else { canvas.flash("没有可用的上次区域") }
            return
        }
        if mode == .screenshot, noCmd, !canvas.hasPendingText, !isScrolling, selection != nil, case .none = drag {
            if event.keyCode == 51 || event.keyCode == 117 { canvas.deleteSelected(); showBars(); return }
            if let key = event.charactersIgnoringModifiers?.lowercased(), let selected = AnnotationTool.allCases.first(where: { $0.key == key }) {
                setTool(tool == selected ? nil : selected)
                return
            }
        }
        switch Int(event.keyCode) {
        case 53: // Esc：有贴纸面板、结果卡片或背景卡片时先关闭它们，不管开在哪块屏幕上
            if !canvas.closeTextCard() { delegate?.selectionView(self, perform: .cancel) }
        case 36, 76: // Enter
            if selection != nil { delegate?.selectionView(self, perform: mode == .record ? .startRecord : .copy) }
        case 123, 124, 125, 126: // 方向键微调
            guard !isScrolling, var s = selection, tool == nil, !canvas.recordAreaIsFixed else { return }
            let lim = canvas.unionRect
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            switch Int(event.keyCode) {
            case 123: s.origin.x -= step
            case 124: s.origin.x += step
            case 125: s.origin.y -= step
            default: s.origin.y += step
            }
            s.origin.x = min(max(s.minX, lim.minX), lim.maxX - s.width)
            s.origin.y = min(max(s.minY, lim.minY), lim.maxY - s.height)
            selection = s
            showBars()
        case 48 where selection == nil && mode == .screenshot && snapshot.area == nil: // Tab
            toggleElements()
        case 49: // 空格：绘制时用来平移图形
            break
        default:
            super.keyDown(with: event)
        }
    }

    /// 缩放、多选、拷贝粘贴和图层顺序
    private func handleEditKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control]), center = CGPoint(x: bounds.midX, y: bounds.midY)
        let anchor = canvas.cursor.map(toView).flatMap { bounds.contains($0) ? $0 : nil } ?? center
        switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
        case ("=", .command), ("+", .command), ("+", [.command, .shift]), ("=", [.command, .shift]): magnify(to: magnification * 1.5, at: anchor)
        case ("-", .command): magnify(to: magnification / 1.5, at: anchor)
        case ("0", .command): resetMagnification()
        case ("a", .command) where !annotations.isEmpty && textCard == nil: setTool(nil); canvas.select(Array(annotations.indices)); showBars()
        case ("c", [.command, .shift]):
            // 没选中标注时不能当成 ⌘C，那会复制整张图并退出截图
            if canvas.selectedIndex != nil { copyAnnotations() } else { canvas.flash("请先选中要拷贝的标注") }
        case ("v", .command) where !CaptureCanvas.clipboard.isEmpty && textCard == nil: pasteAnnotations()
        case ("]", .command) where canvas.selectedIndex != nil: canvas.moveSelected(.forward)
        case ("[", .command) where canvas.selectedIndex != nil: canvas.moveSelected(.backward)
        // 按住 ⌥ 时有的键盘布局会给出其他字符，按键位判断
        case (_, [.command, .option]) where canvas.selectedIndex != nil && event.keyCode == 30: canvas.moveSelected(.front)
        case (_, [.command, .option]) where canvas.selectedIndex != nil && event.keyCode == 33: canvas.moveSelected(.back)
        default: return false
        }
        return true
    }

    /// 按下 ⇧ 切换取色器的 HEX / RGB 显示
    override func flagsChanged(with event: NSEvent) {
        let shift = event.modifierFlags.contains(.shift)
        if shift, !shiftDown, showsMagnifier {
            CaptureCanvas.colorAsHex.toggle()
            canvas.views.forEach { $0.updateMagnifier() }
        }
        shiftDown = shift
        super.flagsChanged(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 焦点在结果卡片内：⌘C 复制文字，其余（⌘A / ⌘V / ⌘Z 等）交给文本框
        if let card = textCard, !card.isHidden, card.containsFirstResponder {
            if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "c" {
                card.copyText()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
        // ⌘A：选中所有屏幕（同时截取多块屏幕）
        if mode == .screenshot, !isScrolling, !canvas.hasPendingText, annotations.isEmpty, magnification == 1,
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            delegate?.selectionViewDidBegin(self)
            selection = canvas.unionRect
            showBars()
            delegate?.selectionViewDidSelect(self)
            return true
        }
        guard !canvas.hasPendingText, event.modifierFlags.contains(.command), selection != nil else {
            return super.performKeyEquivalent(with: event)
        }
        // 长图采集范围已经固定，只接受交付快捷键，避免操作隐藏的标注或选区。
        if isScrolling {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": delegate?.selectionView(self, perform: .copy); return true
            case "s": delegate?.selectionView(self, perform: .save); return true
            default: return super.performKeyEquivalent(with: event)
            }
        }
        if mode == .screenshot, case .none = drag, handleEditKey(event) { return true }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "z":
            guard case .none = drag else { return true }
            if event.modifierFlags.contains(.shift) { canvas.redoAnnotationChange(); showBars() } else { undo() }
            return true
        case "c" where mode == .screenshot && liveText?.selectedText.isEmpty == false:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(liveText?.selectedText ?? "", forType: .string)
            CopyToast.show("已复制选中的文字", near: canvas.cursor ?? NSEvent.mouseLocation)
            return true
        case "d" where mode == .screenshot && canvas.selectedAnnotation != nil:
            canvas.duplicateSelected()
            showBars()
            return true
        case "c" where mode == .screenshot: delegate?.selectionView(self, perform: .copy); return true
        case "s" where mode == .screenshot: delegate?.selectionView(self, perform: .save); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    // MARK: - 工具栏

    /// 每次选区调整后，各屏幕重新判断是否显示工具栏
    private func showBars() { canvas.refreshBars() }
    private func hideBars() { canvas.hideBars() }

    func updateOwnBars() {
        guard canvas.barOwner === self else { hideOwnBars(); return }
        if mode == .record {
            if window?.isKeyWindow == false { delegate?.selectionViewDidBegin(self) }
            showRecordBar()
            return
        }
        guard let sel = selection, !isScrolling, !canvas.hasPendingText, sel.width >= 4 else { hideOwnBars(); return }
        // 选区移到另一块屏幕时工具栏跟过来；把这块屏幕的窗口设为 key，按钮第一下点击就能响应
        if let w = window, !w.isKeyWindow, case .none = drag {
            w.makeKeyAndOrderFront(nil)
            w.makeFirstResponder(self)
        }
        if toolbar == nil {
            let tb = ToolbarView(kind: .screenshot)
            if snapshot.area != nil { tb.hideScroll() }
            tb.onCommand = { [weak self] in self?.handle($0) }
            addSubview(tb)
            toolbar = tb
        }
        toolbar?.isHidden = false
        if pinButton == nil {
            let pb = PinCornerButton(target: self, action: #selector(pinClicked))
            addSubview(pb)
            pinButton = pb
        }
        pinButton?.isHidden = false
        toolbar?.setActiveTool(tool)
        toolbar?.setUndoEnabled(canvas.canUndo || canvas.canRestoreCut)
        if mode == .screenshot {
            if textBar == nil {
                let bar = TextToolBarView(frame: .zero)
                bar.onCommand = { [weak self] in self?.handle($0) }
                addSubview(bar)
                textBar = bar
            }
            textBar?.isHidden = false
        }
        if let card = textCard {
            // 选区移动 / 调整后识别结果失效，关闭卡片；只是画了标注则继续显示
            if card.anchor != sel { closeTextCard() } else { card.isHidden = false }
        }
        if let card = backdropCard { card.isHidden = false; refreshBackdrop(card) }
        if textCard != nil || backdropCard != nil { pinButton?.isHidden = true }   // 卡片在选区右侧，钉图按钮会被它挡住
        let selected = canvas.selectedAnnotation
        if let tool = tool ?? selected?.tool, StyleBarView.isUseful(tool: tool, selected: selected) {
            if styleBar == nil {
                let sb = StyleBarView(frame: .zero)
                sb.onCommand = { [weak self] in self?.handle($0) }
                addSubview(sb)
                styleBar = sb
            }
            styleBar?.refresh(tool: tool, selected: selected)
            styleBar?.isHidden = false
        } else {
            styleBar?.isHidden = true
            AnnotationColorPicker.shared.close()
        }
        if (tool ?? selected?.tool) != .stamp { closeStampPicker() }
        layoutBars()
    }

    var hasStampPicker: Bool { stampPicker != nil }

    func closeStampPicker() {
        guard let picker = stampPicker else { return }
        picker.removeFromSuperview()
        stampPicker = nil
        window?.makeFirstResponder(self)
    }

    func hideOwnBars() {
        closeStampPicker()
        recordBar?.isHidden = true
        toolbar?.isHidden = true
        styleBar?.isHidden = true
        textBar?.isHidden = true
        pinButton?.isHidden = true
        if canvas.barOwner === self || canvas.selection == nil { backdropCard?.isHidden = true } else { closeBackdropCard() }
        if let card = textCard {
            if card.anchor != selection { closeTextCard() } else { card.isHidden = true }
        }
    }

    // MARK: - 提取文字 / 翻译

    private func showTextCard(translate: Bool) {
        guard let sel = selection else { return }
        leaveCutting()
        resetMagnification()   // 卡片和图上选字按原位置摆放
        if let card = textCard, card.anchor == sel {
            // 同一选区：复用已识别的文字，只切换显示内容
            if translate { card.model.startTranslation() } else { card.model.showRecognition() }
        } else {
            closeTextCard()
            closeBackdropCard()
            guard let img = renderResult(translated: false) else { return }
            let card = TextResultCard(image: img, anchor: sel, translate: translate)
            card.model.onCover = { [weak self] in self?.canvas.cover($0, on: img, at: sel) }
            card.onClose = { [weak self] in self?.closeTextCard() }
            card.onOpen = { [weak self] url in
                guard let self else { return }
                self.delegate?.selectionView(self, perform: .cancel)   // 先撤下遮罩，浏览器才看得见
                NSWorkspace.shared.open(url)
            }
            if LiveTextView.isSupported {
                let live = LiveTextView(image: img, frame: sel)
                addSubview(live)
                liveText = live
                card.model.onRecognized = { [weak live] in live?.setText($0) }
            }
            addSubview(card)
            textCard = card
        }
        textBar?.setActive(translate ? .translate : .recognize)
        updateOwnBars()
    }

    // MARK: - 自动打码

    private func redact(_ target: TextRecognizer.Redaction) {
        guard let sel = selection, let image = renderResult() else { return }
        canvas.flash("正在查找需要打码的内容…")
        let revision = canvas.revision
        Task { [weak self] in
            let found = try? await TextRecognizer.redactions(in: image, target)
            guard let self, self.selection == sel, self.canvas.revision == revision else { return }
            guard let found, !found.rects.isEmpty else {
                self.canvas.flash(found == nil ? "识别失败，请手动打码" : target == .faces ? "没有找到人脸" : target == .people ? "没有找到人物" : "没有找到需要打码的内容，请自行检查")
                return
            }
            let scale = sel.width / CGFloat(image.width)
            let boxes = found.rects.map { r in
                Annotation(tool: .mosaic, color: .black, width: 0,
                           points: [CGPoint(x: sel.minX + r.minX * scale, y: sel.maxY - r.minY * scale),
                                    CGPoint(x: sel.minX + r.maxX * scale, y: sel.maxY - r.maxY * scale)], variant: 1)
            }
            self.setTool(nil)
            self.canvas.changeAnnotations { $0 += boxes }
            self.showBars()
            let kinds = found.kinds.isEmpty ? "" : "（\(found.kinds.joined(separator: "、"))）"
            self.canvas.flash("已打码 \(boxes.count) 处\(kinds)，请检查有无遗漏 · ⌘Z 撤销")
        }
    }

    // MARK: - 背景美化

    var hasBackdropCard: Bool { backdropCard != nil }

    /// 打开背景卡片；已经打开时关闭并去掉背景
    func toggleBackdrop() {
        if backdropCard != nil { closeBackdropCard(); return }
        guard selection != nil else { return }
        leaveCutting()
        resetMagnification()
        closeTextCard()
        let card = BackdropCard()
        card.onClose = { [weak self] in self?.closeBackdropCard() }
        card.onCopy = { [weak self] in self?.handle(.copy) }
        card.model.onChange = { [weak self] in self?.canvas.backdrop = $0 }
        canvas.backdrop = card.model.value
        addSubview(card)
        backdropCard = card
        textBar?.setActive(.backdrop)
        showBars()
    }

    func closeBackdropCard() {
        guard let card = backdropCard else { return }
        card.model.onChange = nil   // 还在取的壁纸晚到时，不能把背景又加回来
        card.removeFromSuperview()
        backdropCard = nil
        canvas.backdrop = nil
        textBar?.setActive(nil)
        window?.makeFirstResponder(self)
        if canvas.barOwner === self, selection != nil, !isScrolling { pinButton?.isHidden = false; layoutBars() }
    }

    private func refreshBackdrop(_ card: BackdropCard) {
        guard let sel = selection, card.shown.map({ $0 != (canvas.revision, sel) }) ?? true, let full = renderResult() else { return }
        card.shown = (canvas.revision, sel)
        // 预览只有几百像素宽，先缩小再反复合成，拖动滑杆才跟手
        let scale = min(1, 640 / CGFloat(max(full.width, full.height)))
        let small = scale < 1 ? AnnotationRenderer.resized(full, scale: scale) ?? full : full
        card.model.update(small, size: CGSize(width: sel.width / snapshot.zoom, height: sel.height / snapshot.zoom), shaped: canvas.isShaped)
    }

    var hasTextCard: Bool { textCard != nil }

    func closeTextCard() {
        guard let card = textCard else { return }
        let hadFocus = card.containsFirstResponder
        card.model.onCover = nil   // 仍在翻译的旧卡片不能再撤下或覆盖后续译文
        card.removeFromSuperview()
        textCard = nil
        liveText?.removeFromSuperview()
        liveText = nil
        textBar?.setActive(nil)
        if hadFocus || window?.firstResponder == nil || window?.firstResponder === window { window?.makeFirstResponder(self) }
        if canvas.barOwner === self, selection != nil, !isScrolling { pinButton?.isHidden = false; layoutBars() }
    }

    @objc private func pinClicked() {
        canvas.commitPendingText()
        delegate?.selectionView(self, perform: .pin)
    }

    private func layoutBars() {
        guard let sel = selection.map(toView), let tb = toolbar else { return }
        let gap: CGFloat = 14
        let barGap: CGFloat = 8
        let size = tb.frame.size
        // 主工具栏之外的条，按离主工具栏由近到远排列：文字工具条紧贴主工具栏（参考样式），样式行在其后
        let extras: [NSView] = [textBar, styleBar].compactMap { $0?.isHidden == false ? $0 : nil }
        let extrasH = extras.reduce(CGFloat(0)) { $0 + $1.frame.height + barGap }
        let needed = size.height + extrasH + gap
        var y: CGFloat
        let stackDown: Bool   // 其他条是否排在主工具栏下方
        if sel.minY - needed >= bounds.minY + 4 {
            // 选区下方
            y = sel.minY - gap - size.height
            stackDown = true
        } else if sel.maxY + 34 + needed <= bounds.maxY - 4 {
            // 选区上方（让出尺寸标签）
            y = sel.maxY + 34 + gap
            stackDown = false
        } else {
            // 选区内部底部
            y = sel.minY + gap + extrasH
            stackDown = true
        }
        var ys: [CGFloat] = []
        var edge = stackDown ? y : y + size.height
        for v in extras {
            if stackDown {
                edge -= barGap + v.frame.height
                ys.append(edge)
            } else {
                edge += barGap
                ys.append(edge)
                edge += v.frame.height
            }
        }
        // 跨屏时选区可能超出本屏：工具栏和其他条整体平移，始终留在本屏内
        var lo = y, hi = y + size.height
        for (v, vy) in zip(extras, ys) { lo = min(lo, vy); hi = max(hi, vy + v.frame.height) }
        var shift: CGFloat = 0
        if hi + shift > bounds.maxY - 4 { shift = bounds.maxY - 4 - hi }
        if lo + shift < bounds.minY + 4 { shift = bounds.minY + 4 - lo }
        y += shift
        // 参考样式：工具栏在选区下方居中
        let x = min(max(sel.midX - size.width / 2, bounds.minX + 6), bounds.maxX - size.width - 6)
        tb.setFrameOrigin(CGPoint(x: x, y: y))
        for (v, vy) in zip(extras, ys) {
            // 文字工具条与主工具栏左对齐；样式行在选区下方居中
            let vx = v === textBar ? x : min(max(sel.midX - v.frame.width / 2, bounds.minX + 6), bounds.maxX - v.frame.width - 6)
            v.setFrameOrigin(CGPoint(x: vx, y: vy + shift))
        }
        if let picker = stampPicker, let bar = styleBar {
            // 贴着样式行，下方放不下就放到上方
            let h = picker.frame.height
            let below = bar.frame.minY - 8 - h, y = below >= bounds.minY + 6 ? below : min(bar.frame.maxY + 8, bounds.maxY - h - 6)
            picker.setFrameOrigin(CGPoint(x: min(max(bar.frame.midX - picker.frame.width / 2, bounds.minX + 6), bounds.maxX - picker.frame.width - 6), y: y))
        }
        if let pb = pinButton {
            // 选区右上角外侧；右边放不下时放进选区内的右上角
            let d = PinCornerButton.diameter
            var px = sel.maxX + 10
            var py = sel.maxY - d - 2
            if px + d > bounds.maxX - 4 { px = sel.maxX - d - 8; py = sel.maxY - d - 8 }
            px = min(max(px, bounds.minX + 4), bounds.maxX - d - 4)
            py = min(max(py, bounds.minY + 4), bounds.maxY - d - 4)
            pb.setFrameOrigin(CGPoint(x: px, y: py))
        }
        if let card = (textCard as NSView?) ?? backdropCard, !card.isHidden {
            // 结果卡片：选区右侧，底边与选区底边对齐；右侧放不下放左侧，都放不下放进选区内右下角
            let w = card.frame.width, h = card.frame.height, g: CGFloat = 12
            var cx: CGFloat
            var cy = sel.minY
            if sel.maxX + g + w <= bounds.maxX - 6 {
                cx = sel.maxX + g
            } else if sel.minX - g - w >= bounds.minX + 6 {
                cx = sel.minX - g - w
            } else {
                cx = sel.maxX - g - w
                cy = sel.minY + g
            }
            cx = min(max(cx, bounds.minX + 6), bounds.maxX - w - 6)
            cy = min(max(cy, bounds.minY + 6), bounds.maxY - h - 6)
            card.setFrameOrigin(CGPoint(x: cx, y: cy))
        }
    }

    private func handle(_ command: ToolbarCommand) {
        switch command {
        case .tool(let t):
            setTool(tool == t ? nil : t)
        case .undo:
            undo()
        case .color(let i):
            applyColor(AnnotationPalette.color(i), index: i, continuous: i == AnnotationPalette.customIndex)
            if i == AnnotationPalette.customIndex {
                AnnotationColorPicker.shared.show(AppSettings.customColor, near: styleBar.flatMap { window?.convertToScreen($0.convert($0.bounds, to: nil)) }) { [weak self] color in
                    AppSettings.customColor = color
                    self?.applyColor(color, index: AnnotationPalette.customIndex, continuous: true)
                }
            } else {
                AnnotationColorPicker.shared.close()
            }
        case .size(let i) where canvas.selectedAnnotation != nil:
            canvas.restyleSelected { $0.size = AnnotationPalette.sizes(for: $0.tool)[i] }
            showBars()
        case .size(let i):
            AppSettings.annotationSize = i
            for view in canvas.views {
                view.textEditor?.fontSize = AnnotationPalette.fontSizes[i] * view.magnification
            }
            styleBar?.refresh(tool: activeStyleTool)
            layoutBars()
        case .variant(let i):
            if let selected = canvas.selectedAnnotation {
                canvas.restyleSelected { if $0.tool == selected.tool { $0.variant = i } }   // 画法各工具不同，只改同一种
            } else if let tool = activeStyleTool {
                AppSettings.setAnnotationVariant(i, for: tool)
                canvas.views.forEach { $0.textEditor?.variant = i }
            }
            styleBar?.refresh(tool: activeStyleTool, selected: canvas.selectedAnnotation)
            layoutBars()
        case .textStyle(let style):
            if canvas.selectedAnnotation != nil { canvas.restyleSelected { if $0.tool == .text { $0.textStyle.formSymmetricDifference(style) } } }
            else {
                // 正在改已有的文字时，以它现在的样式为准
                let editors = canvas.views.compactMap(\.textEditor), now = editors.first?.textStyle ?? AppSettings.textStyle
                AppSettings.textStyle = now.symmetricDifference(style)
                editors.forEach { $0.textStyle = AppSettings.textStyle }
            }
            styleBar?.refresh(tool: activeStyleTool, selected: canvas.selectedAnnotation)
            layoutBars()
        case .textAlignment:
            if let now = canvas.selectedAnnotation?.alignment { canvas.restyleSelected { if $0.tool == .text { $0.alignment = now.next } } }
            else {
                let editors = canvas.views.compactMap(\.textEditor), now = editors.first?.alignment ?? AppSettings.textAlignment
                AppSettings.textAlignment = now.next
                editors.forEach { $0.alignment = AppSettings.textAlignment }
            }
            styleBar?.refresh(tool: activeStyleTool, selected: canvas.selectedAnnotation)
            layoutBars()
        case .stamp(let choice):
            if canvas.selectedAnnotation != nil { canvas.restyleSelected { if $0.tool == .stamp { $0.stamp = choice } } }
            AppSettings.stamp = choice
            styleBar?.refresh(tool: activeStyleTool, selected: canvas.selectedAnnotation)
            layoutBars()
        case .moreStamps:
            if stampPicker != nil { closeStampPicker(); break }
            let picker = StampPicker(onPick: { [weak self] in self?.closeStampPicker(); self?.handle(.stamp($0)) }, onClose: { [weak self] in self?.closeStampPicker() })
            addSubview(picker)
            stampPicker = picker
            layoutBars()
        case .backdrop:
            canvas.commitPendingText()
            toggleBackdrop()
        case .strip:
            if canvas.isCutting { endCutting(); break }
            setTool(nil)
            closeTextCard()
            closeBackdropCard()
            resetMagnification()
            canvas.isCutting = true
            textBar?.setActive(.strip)
            canvas.flash("上下拖过要剪掉的几行，或左右拖过要剪掉的几列 · Esc 取消")
        case .cutout:
            canvas.commitPendingText()
            canvas.flash("正在抠图…")
            delegate?.selectionView(self, perform: .cutout)
        case .redact(let target):
            canvas.commitPendingText()
            canvas.whenTranslationReady(editing: true) { [weak self] in self?.redact(target) }
        case .recognizeText, .translate:
            canvas.commitPendingText()
            var translate = false
            if case .translate = command { translate = true }
            showTextCard(translate: translate)
        default:
            canvas.commitPendingText()
            if case .scroll = command { resetMagnification() }
            delegate?.selectionView(self, perform: command)
        }
    }

    /// 样式行当前对应的工具；从选中状态进入文字编辑时没有激活的工具
    private var activeStyleTool: AnnotationTool? { canvas.hasPendingText ? .text : tool }

    /// 有选中的标注时只改它，否则作为下一笔（或正在输入的文字）的颜色
    private func applyColor(_ color: NSColor, index: Int, continuous: Bool = false) {
        if canvas.selectedAnnotation != nil {
            canvas.restyleSelected(continuous: continuous) { $0.color = color }
        } else {
            AppSettings.annotationColorIndex = index
            canvas.views.forEach { $0.textEditor?.input.textColor = color }
        }
        for view in canvas.views {
            view.styleBar?.refresh(tool: activeStyleTool, selected: canvas.selectedAnnotation)
            view.toolbar?.setUndoEnabled(canvas.canUndo || canvas.canRestoreCut)
        }
    }

    /// 荧光笔要贴合文字，选中工具时先在后台认出各行的位置
    private func findTextLines() {
        guard let sel = selection, canvas.textLines(in: sel) == nil, canvas.lineSearch?.selection != sel,
              let image = renderResult(translated: false, annotated: false) else { return }
        canvas.lineSearch = (sel, Task { [weak canvas] in
            let fragments = try? await TextRecognizer.recognize(image)
            guard !Task.isCancelled, let canvas else { return }
            let k = sel.width / CGFloat(image.width)
            if let fragments {
                canvas.setTextLines(fragments.map { CGRect(x: sel.minX + $0.minX * k, y: sel.maxY - $0.maxY * k, width: ($0.maxX - $0.minX) * k, height: ($0.maxY - $0.minY) * k) }, in: sel)
            }
            canvas.lineSearch = nil   // 没认出来时，下次选荧光笔再试
        })
    }

    private func setTool(_ t: AnnotationTool?) {
        if t == .highlighter { findTextLines() }
        if t == .blur { canvas.views.forEach { $0.prepareBlur() } }
        leaveCutting()
        canvas.commitPendingText()
        canvas.selectedIndex = nil
        tool = t
        showBars()
    }

    func undo() {
        guard case .none = drag else { return }
        if !canvas.canUndo, canvas.canRestoreCut { delegate?.selectionView(self, perform: .restoreCut); return }
        canvas.undoAnnotationChange()
        showBars()
    }

    /// 选区就绪后直接提取文字（「截图识字」快捷键）
    func recognizeText() { handle(.recognizeText) }

    /// 恢复指定选区；完全不在屏幕上时返回 false
    func restore(_ rect: CGRect) -> Bool {
        let visible = rect.intersection(canvas.unionRect)
        guard !visible.isNull, visible.width >= 4, visible.height >= 4 else { return false }
        selection = snapped(visible)
        showBars()
        return true
    }

    // MARK: - 录屏控制条

    /// 进入录屏时预先选中一块区域（QuickTime 风格）；录过的话沿用上次的范围，放不进这块屏幕时用默认大小
    func preselectDefaultRecordRegion(last: LastRecording? = nil) {
        var region = Self.defaultRegion(in: bounds)
        switch last {
        case .full:
            canvas.lastRecordSelection = snapped(region.intersection(bounds))
            canvas.recordFullScreen = true
            region = bounds
        case .region(let rect):
            let moved = rect.offsetBy(dx: bounds.minX, dy: bounds.minY)
            if bounds.insetBy(dx: -0.5, dy: -0.5).contains(moved) { region = moved }
        case nil: break
        }
        selection = snapped(region.intersection(bounds))
        showBars()
        needsDisplay = true
    }

    private func showRecordBar() {
        if recordBar == nil {
            let bar = RecordControlBar()
            bar.onCommand = { [weak self] in self?.handleRecordBar($0) }
            addSubview(bar)
            recordBar = bar
        }
        guard let bar = recordBar else { return }
        bar.setMode(canvas.recordFullScreen ? .fullScreen : canvas.recordPicksWindow ? .window : .region)
        bar.setFrameOrigin(NSPoint(x: bounds.midX - bar.frame.width / 2, y: bounds.minY + 64))
        bar.isHidden = false
    }

    private func handleRecordBar(_ cmd: RecordControlBar.Command) {
        switch cmd {
        case .close:
            delegate?.selectionView(self, perform: .cancel)
        case .fullScreen:
            if !canvas.recordAreaIsFixed, let s = selection { canvas.lastRecordSelection = s }
            canvas.recordFullScreen = true
            leaveWindowMode()
            selection = bounds
        case .region:
            if canvas.recordAreaIsFixed { selection = canvas.lastRecordSelection ?? Self.defaultRegion(in: bounds) }
            canvas.recordFullScreen = false
            leaveWindowMode()
        case .window:
            guard !canvas.recordPicksWindow else { break }
            if !canvas.recordFullScreen, let s = selection { canvas.lastRecordSelection = s }
            canvas.recordFullScreen = false
            canvas.recordPicksWindow = true
            selection = nil
        case .record:
            if canvas.recordPicksWindow, canvas.recordWindow == nil { canvas.flash("请先单击要录制的窗口"); return }
            if selection == nil { selection = bounds }
            delegate?.selectionView(self, perform: .startRecord)
            return
        }
        showBars()
        needsDisplay = true
    }

    private func leaveWindowMode() {
        canvas.recordPicksWindow = false
        canvas.recordWindow = nil
        hoverRect = nil
    }

    static func defaultRegion(in bounds: CGRect) -> CGRect {
        let w = (bounds.width * 0.6).rounded(), h = (bounds.height * 0.6).rounded()
        return CGRect(x: bounds.minX + (bounds.width - w) / 2, y: bounds.minY + (bounds.height - h) / 2 + 30, width: w, height: h)
    }

    // MARK: - 文字

    var hasPendingText: Bool { textEditor != nil }
    func commitPendingText() { finishText(save: true) }

    private func beginText(at point: CGPoint, editing index: Int? = nil) {
        guard let selection, let window else { return }
        let annotation = index.map { annotations[$0] } ?? Annotation(
            tool: .text, color: AnnotationPalette.color(AppSettings.annotationColorIndex), width: 0,
            points: [point], fontSize: AnnotationPalette.fontSizes[AppSettings.annotationSize],
            variant: AppSettings.annotationVariant(.text), textStyle: AppSettings.textStyle, alignment: AppSettings.textAlignment)
        // 输入框按屏幕坐标摆放，写回时再换算
        let editor = AnnotationTextEditor(annotation: magnification == 1 ? annotation : annotation.mapped(offset: CGPoint(x: pan.x / magnification, y: pan.y / magnification), scale: magnification),
                                          at: toView(annotation.points[0]), in: toView(selection).intersection(bounds), isNew: index == nil)
        editor.onFinish = { [weak self] save in self?.finishText(save: save) }
        textEditor = editor
        canvas.editingTextIndex = index
        canvas.selectedIndex = nil   // 编辑期间颜色和字号作用于输入框，不走选中标注的改样式
        hideBars()
        if let owner = canvas.barOwner, owner.toolbar != nil {
            if owner.styleBar == nil {
                let bar = StyleBarView(frame: .zero)
                bar.onCommand = { [weak owner] in owner?.handle($0) }
                owner.addSubview(bar)
                owner.styleBar = bar
            }
            owner.styleBar?.refresh(tool: .text, selected: index.map { annotations[$0] })
            owner.styleBar?.isHidden = false
            owner.layoutBars()
        }
        addSubview(editor)
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        window.makeFirstResponder(editor.input)
        if index != nil { editor.placeCaret(at: toView(point)) }
    }

    private func finishText(save: Bool) {
        guard let editor = textEditor else { return }
        let index = canvas.editingTextIndex
        if save {
            var result = editor.result()
            if magnification != 1 { result = result.mapped(offset: CGPoint(x: -pan.x, y: -pan.y), scale: 1 / magnification) }
            if let index {
                if !result.isMeaningful {
                    canvas.changeAnnotations { $0.remove(at: index) }
                } else if annotations[index].text != result.text || annotations[index].color != result.color || annotations[index].fontSize != result.fontSize
                            || annotations[index].variant != result.variant || annotations[index].textStyle != result.textStyle || annotations[index].alignment != result.alignment {
                    canvas.changeAnnotations { $0[index] = result }
                }
            } else if result.isMeaningful {
                canvas.changeAnnotations { $0.append(result) }
            }
        }
        textEditor = nil
        canvas.editingTextIndex = nil
        window?.makeFirstResponder(self)
        editor.removeFromSuperview()
        showBars()
    }

    // MARK: - 长图模式

    func enterScrollingMode() {
        commitPendingText()
        isScrolling = true
        tool = nil
        AnnotationColorPicker.shared.close()
        closeTextCard()
        hideOwnBars()
        needsDisplay = true
    }

    // MARK: - 导出

    /// 渲染选区 + 标注为像素图；选区跨屏时把各屏的冻结图拼在一起，按最高的像素密度输出
    func renderResult(translated: Bool = true, annotated: Bool = true) -> CGImage? {
        guard let sel = selection else { return nil }
        guard !translated || canvas.pendingTranslation == nil else { return nil }
        let parts = canvas.views(intersecting: sel)
        guard let first = parts.first else { return nil }
        let s = parts.map(\.pixelScale).max() ?? pixelScale
        let w = Int((sel.width * s).rounded()), h = Int((sel.height * s).rounded())
        guard w > 0, h > 0 else { return nil }
        let space = first.snapshot.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
            ?? CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)
        else { return nil }
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: -sel.minX, y: -sel.minY)
        for v in parts {
            // 低分屏的内容放大到高分屏密度时用平滑插值，同密度保持像素原样
            ctx.interpolationQuality = v.pixelScale == s ? .none : .high
            ctx.draw(v.snapshot.image, in: v.imageRect)
        }
        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        if translated, let translation = canvas.translation { ctx.draw(translation.image, in: translation.rect) }
        let marks = annotated ? canvas.outputAnnotations : []
        for v in parts where !marks.isEmpty {
            // 马赛克、放大镜的底图按屏取用，逐屏裁剪绘制
            ctx.saveGState()
            if parts.count > 1 { ctx.clip(to: v.bounds) }
            v.draw(marks, in: ctx, selection: sel, exact: true, translated: translated)
            ctx.restoreGState()
        }
        return ctx.makeImage()
    }
}
