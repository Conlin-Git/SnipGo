import AppKit
import CoreImage
import CoreText

enum AnnotationTool: Int, CaseIterable, Codable {
    // 原始值会写进历史记录，新工具只能加在最后
    case rect, ellipse, line, arrow, pen, highlighter, mosaic, blur, text, step, spotlight, magnifier, ruler, stamp

    var symbol: String {
        switch self {
        case .rect: return "square"
        case .ellipse: return "circle"
        case .line: return "line.diagonal"
        case .arrow: return "arrow.up.left"
        case .highlighter: return "highlighter"
        case .blur: return "drop.halffull"
        case .pen: return "pencil"
        case .mosaic: return "squareshape.split.3x3"
        case .step: return "1.circle"
        case .text: return "textformat"
        case .spotlight: return "flashlight.on.fill"
        case .magnifier: return "plus.magnifyingglass"
        case .ruler: return "ruler"
        case .stamp: return "face.smiling"
        }
    }

    var title: String {
        switch self {
        case .rect: return "矩形"
        case .ellipse: return "椭圆"
        case .line: return "直线"
        case .arrow: return "箭头"
        case .highlighter: return "荧光笔"
        case .blur: return "高斯模糊"
        case .pen: return "画笔"
        case .mosaic: return "马赛克"
        case .step: return "步骤编号"
        case .text: return "文字"
        case .spotlight: return "聚光灯"
        case .magnifier: return "放大镜"
        case .ruler: return "标尺"
        case .stamp: return "贴纸"
        }
    }

    /// 选中截图后切换工具的单键
    var key: String {
        switch self {
        case .rect: return "r"
        case .ellipse: return "o"
        case .line: return "l"
        case .arrow: return "a"
        case .pen: return "p"
        case .highlighter: return "h"
        case .mosaic: return "m"
        case .blur: return "b"
        case .text: return "t"
        case .step: return "n"
        case .spotlight: return "s"
        case .magnifier: return "z"
        case .ruler: return "u"
        case .stamp: return "e"
        }
    }

    /// 样式行里可切换的画法，第一个是默认；空表示只有一种
    var variants: [(symbol: String, title: String)] {
        switch self {
        case .rect: return [("square", "描边"), ("square.fill", "填充"), ("square.dashed", "虚线")]
        case .ellipse: return [("circle", "描边"), ("circle.fill", "填充"), ("circle.dashed", "虚线")]
        case .line: return [("minus", "实线"), ("ellipsis", "虚线")]
        case .arrow: return [("arrow.right", "单向"), ("arrow.left.and.right", "双向"), ("ellipsis", "虚线")]
        case .mosaic: return [("scribble", "涂抹"), ("rectangle.dashed", "框选"), ("eraser", "擦除：用周围的颜色填平")]
        case .blur: return [("scribble", "涂抹"), ("rectangle.dashed", "框选")]
        case .stamp: return ["👍", "👎", "✅", "❌", "⭐️", "🔥", "❤️", "👀", "❗️", "❓", "🎉", "😂"].map { ($0, $0) }
        case .text: return [("textformat", "无底色"), ("a.square.fill", "带底色")]
        case .spotlight: return [("rectangle", "矩形"), ("circle", "椭圆")]
        case .pen, .highlighter, .step, .magnifier, .ruler: return []
        }
    }

    /// 是否使用颜色
    var usesColor: Bool { ![.mosaic, .blur, .spotlight, .stamp].contains(self) }
    /// 遮住内容的工具
    var hides: Bool { self == .mosaic || self == .blur }
    var brush: Bool { [.pen, .highlighter, .blur, .mosaic].contains(self) }
}

struct Annotation {
    var tool: AnnotationTool
    var color: NSColor
    var width: CGFloat
    var points: [CGPoint]
    var text: String = ""
    var fontSize: CGFloat = 22
    /// 步骤编号；标尺用它记录每 pt 的像素数（百分比）
    var number = 0
    /// 画法，对应 tool.variants 的下标
    var variant = 0

    /// 沿轨迹涂抹；框选的马赛克和模糊按两个对角点处理
    var brush: Bool { tool.brush && !isArea }
    var isArea: Bool { tool.hides && variant >= 1 }
    var isErase: Bool { tool == .mosaic && variant == 2 }
    private var isDashed: Bool { [.rect, .ellipse, .arrow].contains(tool) && variant == 2 || tool == .line && variant == 1 }
    var isFilled: Bool { [.rect, .ellipse].contains(tool) && variant == 1 }
    /// 虚线的线段和间隔，实线为空
    var dash: [CGFloat] { isDashed ? [width * 2.5 + 3, width * 2 + 4] : [] }

    var stepDiameter: CGFloat {
        let width = (String(number) as NSString).size(withAttributes: [.font: stepFont]).width
        return ceil(max(fontSize * 1.55, width + 9))
    }

    var stepFont: NSFont { .monospacedDigitSystemFont(ofSize: fontSize, weight: .heavy) }

    var isMeaningful: Bool {
        switch tool {
        case .step, .stamp: return !points.isEmpty
        case .pen, .highlighter: return points.count > 1
        case .mosaic where !isArea, .blur where !isArea: return points.count > 1
        case .text: return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            guard let a = points.first, let b = points.last else { return false }
            return hypot(a.x - b.x, a.y - b.y) > 3
        }
    }

    /// 粗细或字号，按工具取对应的字段
    var size: CGFloat {
        get { [.text, .step, .stamp].contains(tool) ? fontSize : width }
        set { if [.text, .step, .stamp].contains(tool) { fontSize = newValue } else { width = newValue } }
    }

    /// 选中后可拖动的控制点：矩形和椭圆是四角（左下、右下、右上、左上），直线和箭头是两端
    var handles: [CGPoint] {
        guard let a = points.first, let b = points.last else { return [] }
        switch tool {
        case .rect, .ellipse, .spotlight, .magnifier, .mosaic where isArea, .blur where isArea:
            let r = AnnotationRenderer.rect(a, b)
            return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                    CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        case .line, .arrow, .ruler: return [a, b]
        default: return []
        }
    }

    /// 拖动控制点时保持不动的那一点
    func anchor(forHandle i: Int) -> CGPoint {
        let h = handles
        return h.count == 4 ? h[(i + 2) % 4] : h[1 - i]
    }

    func resized(handle i: Int, to p: CGPoint) -> Annotation {
        var result = self
        let fixed = anchor(forHandle: i)
        result.points = handles.count == 2 && i == 0 ? [p, fixed] : [fixed, p]
        return result
    }

    /// 只命中空心图形的轮廓，让用户仍能在圈内继续标注。
    var hitPath: CGPath {
        guard let a = points.first, let b = points.last else { return CGMutablePath() }
        let tolerance: CGFloat = 4
        let box = AnnotationRenderer.rect(a, b)
        let path: CGPath
        // 填充、框选和放大镜整块都能点中；聚光灯只认边缘，亮区里还要继续标注
        if isArea || isFilled || tool == .magnifier {
            let area = box.insetBy(dx: -tolerance, dy: -tolerance)
            return tool == .ellipse || tool == .magnifier ? CGPath(ellipseIn: area, transform: nil) : CGPath(rect: area, transform: nil)
        }
        switch tool {
        case .text:
            return CGPath(rect: labelBounds.insetBy(dx: -tolerance, dy: -tolerance), transform: nil)
        case .stamp:
            return CGPath(rect: stampBounds, transform: nil)
        case .step:
            let radius = stepDiameter / 2 + tolerance
            return CGPath(ellipseIn: CGRect(x: a.x - radius, y: a.y - radius, width: 2 * radius, height: 2 * radius), transform: nil)
        case .rect: path = CGPath(rect: box, transform: nil)
        case .ellipse, .magnifier: path = CGPath(ellipseIn: box, transform: nil)
        case .spotlight: path = AnnotationRenderer.spotlightShape(self)
        case .pen, .mosaic, .blur, .highlighter: path = AnnotationRenderer.smoothPath(points)
        case .line, .arrow, .ruler:
            let line = CGMutablePath()
            line.move(to: a)
            line.addLine(to: b)
            path = line
        }
        let stroke = path.copy(strokingWithWidth: (tool == .spotlight ? 2 : width) + 2 * tolerance, lineCap: .round, lineJoin: .round, miterLimit: 10)
        if tool == .arrow, let head = AnnotationRenderer.arrowHead(from: a, to: b, width: width) {
            let tail = variant == 1 ? AnnotationRenderer.arrowHead(from: b, to: a, width: width) : nil
            return [head, tail].compactMap { $0?.path }.reduce(stroke) { $0.union($1) }
        }
        return stroke
    }

    /// 带底色的文字比文字本身多出的边距
    var labelBounds: CGRect {
        variant == 1 ? textBounds.insetBy(dx: -fontSize * 0.36, dy: -fontSize * 0.16) : textBounds
    }

    /// 贴纸以点击位置为中心
    var stampBounds: CGRect {
        let side = fontSize * 1.3, center = points.first ?? .zero
        return CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
    }

    func drawStamp() {
        let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: fontSize)])
        let size = string.size(), box = stampBounds
        string.draw(at: CGPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2))
    }

    /// 压在 color 上看得清的文字颜色
    static func ink(on color: NSColor) -> NSColor {
        (color.usingColorSpace(.genericGray)?.whiteComponent ?? 0) < 0.62 ? .white : .black
    }

    private static let textDrawingOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]

    /// 以首行左上角定位，增加行数不会挪动第一行。
    var textBounds: CGRect {
        guard let anchor = points.first else { return .zero }
        let attributes = Self.textAttributes(fontSize: fontSize, color: color)
        let measured = (text as NSString).boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                                                       options: Self.textDrawingOptions, attributes: attributes)
        return CGRect(x: anchor.x, y: anchor.y - ceil(measured.height), width: ceil(measured.width), height: ceil(measured.height))
    }

    func drawText() {
        if variant == 1 {
            color.setFill()
            NSBezierPath(roundedRect: labelBounds, xRadius: fontSize * 0.25, yRadius: fontSize * 0.25).fill()
        }
        (text as NSString).draw(with: textBounds, options: Self.textDrawingOptions,
                                attributes: Self.textAttributes(fontSize: fontSize, color: variant == 1 ? Self.ink(on: color) : color))
    }

    static func textAttributes(fontSize: CGFloat, color: NSColor) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: fontSize, weight: .semibold), .foregroundColor: color]
    }
}

/// 屏幕绘制与导出共用的渲染器（坐标系：非翻转，单位 pt）
enum AnnotationRenderer {
    /// 一块屏幕的底图，马赛克、模糊和放大镜从这里取画面
    struct Base {
        let image: CGImage
        let rect: CGRect
        /// 盖在底图上的译文
        var overlay: (rect: CGRect, image: CGImage)?
        let texture: (AnnotationTool) -> CGImage?
        /// 用周围颜色填平某个区域后的画面
        var patch: (CGRect) -> CGImage? = { _ in nil }
    }

    /// 按先后顺序绘制全部标注
    static func draw(_ list: [Annotation], in ctx: CGContext, selection: CGRect, base: Base) {
        // 聚光灯合成一层压暗。放在最后一块马赛克之后，暗处的马赛克不会显得更亮
        let lights = list.filter { $0.tool == .spotlight }
        let position = max(list.firstIndex { $0.tool == .spotlight } ?? -1, list.lastIndex { $0.tool.hides } ?? -1)
        for (i, a) in list.enumerated() {
            if a.tool != .spotlight { draw(a, in: ctx, masks: list.filter { $0.tool.hides }, base: base) }
            if i == position, !lights.isEmpty { drawSpotlights(lights, in: ctx, selection: selection) }
        }
    }

    private static func draw(_ a: Annotation, in ctx: CGContext, masks: [Annotation], base: Base) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setStrokeColor(a.color.cgColor)
        ctx.setFillColor(a.color.cgColor)
        ctx.setLineWidth(a.width)
        if !a.dash.isEmpty {
            ctx.setLineCap(.butt)
            ctx.setLineDash(phase: 0, lengths: a.dash)
        }

        guard let p0 = a.points.first, let p1 = a.points.last else { return }
        switch a.tool {
        case .rect:
            if a.isFilled { ctx.fill(rect(p0, p1)) } else { ctx.stroke(rect(p0, p1)) }
        case .ellipse:
            if a.isFilled { ctx.fillEllipse(in: rect(p0, p1)) } else { ctx.strokeEllipse(in: rect(p0, p1)) }
        case .line:
            ctx.move(to: p0)
            ctx.addLine(to: p1)
            ctx.strokePath()
        case .arrow:
            drawArrow(from: p0, to: p1, width: a.width, both: a.variant == 1, in: ctx)
        case .pen, .highlighter:
            if a.tool == .highlighter { ctx.setAlpha(0.36) }
            ctx.addPath(smoothPath(a.points))
            ctx.strokePath()
        case .mosaic where a.isErase:
            let area = rect(p0, p1)
            if let patch = base.patch(area) { ctx.interpolationQuality = .none; ctx.draw(patch, in: area) }
        case .mosaic, .blur:
            guard let texture = base.texture(a.tool) else { return }
            if a.isArea {
                ctx.clip(to: rect(p0, p1))
            } else {
                ctx.addPath(smoothPath(a.points))
                ctx.setLineWidth(a.width)
                ctx.replacePathWithStrokedPath()
                ctx.clip()
            }
            ctx.interpolationQuality = a.tool == .blur ? .high : .none
            ctx.draw(texture, in: base.rect)
        case .step:
            drawStep(a, at: p0, in: ctx)
        case .magnifier:
            drawMagnifier(a, in: ctx, masks: masks, base: base)
        case .ruler:
            drawRuler(a, from: p0, to: p1, in: ctx)
        case .spotlight:
            break   // 所有聚光灯合并绘制
        case .text:
            withAppKit(ctx) { a.drawText() }
        case .stamp:
            withAppKit(ctx) { a.drawStamp() }
        }
    }

    private static func withAppKit(_ ctx: CGContext, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    static func spotlightShape(_ a: Annotation) -> CGPath {
        let box = rect(a.points.first ?? .zero, a.points.last ?? .zero)
        if a.variant == 1 { return CGPath(ellipseIn: box, transform: nil) }
        let radius = min(8, box.width / 2, box.height / 2)
        return CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private static func drawSpotlights(_ lights: [Annotation], in ctx: CGContext, selection: CGRect) {
        let bright = lights.map(spotlightShape).reduce(CGMutablePath() as CGPath) { $0.union($1) }
        ctx.saveGState()
        ctx.addPath(CGPath(rect: selection, transform: nil).subtracting(bright))
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.55))
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// 圆内显示中心处放大后的画面。被马赛克或模糊遮住的内容放大后仍然遮住。
    private static func drawMagnifier(_ a: Annotation, in ctx: CGContext, masks: [Annotation], base: Base) {
        let box = rect(a.points[0], a.points[a.points.count - 1])
        guard box.width > 1, box.height > 1 else { return }
        ctx.saveGState()
        ctx.addEllipse(in: box)
        ctx.clip()
        ctx.translateBy(x: box.midX, y: box.midY)
        ctx.scaleBy(x: a.width, y: a.width)
        ctx.translateBy(x: -box.midX, y: -box.midY)
        ctx.interpolationQuality = .high
        ctx.draw(base.image, in: base.rect)
        if let overlay = base.overlay { ctx.draw(overlay.image, in: overlay.rect) }
        for mask in masks { draw(mask, in: ctx, masks: [], base: base) }
        ctx.restoreGState()
        ctx.setLineWidth(3)
        ctx.setShadow(offset: .zero, blur: 6, color: CGColor(gray: 0, alpha: 0.5))
        ctx.strokeEllipse(in: box.insetBy(dx: 1.5, dy: 1.5))
    }

    /// 两端带短线，中间标出像素长度
    private static func drawRuler(_ a: Annotation, from s: CGPoint, to e: CGPoint, in ctx: CGContext) {
        let length = hypot(e.x - s.x, e.y - s.y)
        guard length > 0.5 else { return }
        let normal = CGPoint(x: -(e.y - s.y) / length, y: (e.x - s.x) / length)
        let tick = 4 + a.width
        ctx.setLineCap(.butt)
        ctx.move(to: s)
        ctx.addLine(to: e)
        for p in [s, e] {
            ctx.move(to: CGPoint(x: p.x + normal.x * tick, y: p.y + normal.y * tick))
            ctx.addLine(to: CGPoint(x: p.x - normal.x * tick, y: p.y - normal.y * tick))
        }
        ctx.strokePath()
        let text = "\(Int((length * CGFloat(max(a.number, 1)) / 100).rounded())) px"
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9 + a.width * 1.4, weight: .semibold)
        let label = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: Annotation.ink(on: a.color)])
        let size = label.size()
        let box = CGRect(x: (s.x + e.x - size.width) / 2 - 5, y: (s.y + e.y - size.height) / 2 - 2, width: size.width + 10, height: size.height + 4)
        // 线太短时标签放到旁边，不遮住两端
        let clearance = abs(normal.x) * box.width / 2 + abs(normal.y) * box.height / 2 + tick + 2
        let along = abs(normal.y) * box.width + abs(normal.x) * box.height
        let shift = along + 12 > length ? clearance : 0
        let placed = box.offsetBy(dx: normal.x * shift, dy: normal.y * shift)
        withAppKit(ctx) {
            a.color.setFill()
            NSBezierPath(roundedRect: placed, xRadius: 4, yRadius: 4).fill()
            label.draw(at: CGPoint(x: placed.minX + 5, y: placed.minY + 2))
        }
    }

    private static func drawStep(_ a: Annotation, at point: CGPoint, in ctx: CGContext) {
        let diameter = a.stepDiameter
        let bounds = CGRect(x: point.x - diameter / 2, y: point.y - diameter / 2,
                            width: diameter, height: diameter)
        ctx.setFillColor(NSColor(white: 0, alpha: 0.62).cgColor)
        ctx.fillEllipse(in: bounds)
        let isRed = a.color == AnnotationPalette.colors[0]
        let fill = isRed ? NSColor(srgbRed: 0.79, green: 0.12, blue: 0.16, alpha: 1) : a.color
        ctx.setFillColor(fill.cgColor)
        ctx.fillEllipse(in: bounds.insetBy(dx: 0.75, dy: 0.75))

        let brightness = fill.usingColorSpace(.genericGray)?.whiteComponent ?? 0
        let ink: NSColor = isRed || brightness < 0.58 ? .white : .black
        let label = NSAttributedString(string: String(a.number), attributes: [.font: a.stepFont, .foregroundColor: ink])
        let line = CTLineCreateWithAttributedString(label)
        // Center the actual numeral outline, which excludes ascender and descender padding.
        let glyphs = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: point.x - glyphs.midX, y: point.y - glyphs.midY)
        CTLineDraw(line, ctx)
    }

    static func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    static func smoothPath(_ pts: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = pts.first else { return path }
        path.move(to: first)
        if pts.count == 1 {
            path.addLine(to: first)
            return path
        }
        for i in 1..<pts.count {
            let prev = pts[i - 1], cur = pts[i]
            let mid = CGPoint(x: (prev.x + cur.x) / 2, y: (prev.y + cur.y) / 2)
            path.addQuadCurve(to: mid, control: prev)
        }
        path.addLine(to: pts[pts.count - 1])
        return path
    }

    static func arrowHead(from s: CGPoint, to e: CGPoint, width: CGFloat) -> (base: CGPoint, path: CGPath)? {
        let len = hypot(e.x - s.x, e.y - s.y)
        guard len > 0.5 else { return nil }
        let angle = atan2(e.y - s.y, e.x - s.x)
        let headLen = min(max(14, width * 4.5), len * 0.8)
        let headW = headLen * 0.8
        let base = CGPoint(x: e.x - cos(angle) * headLen * 0.85, y: e.y - sin(angle) * headLen * 0.85)
        let back = CGPoint(x: e.x - cos(angle) * headLen, y: e.y - sin(angle) * headLen)
        let perp = CGPoint(x: -sin(angle), y: cos(angle))
        let path = CGMutablePath()
        path.move(to: e)
        path.addLine(to: CGPoint(x: back.x + perp.x * headW / 2, y: back.y + perp.y * headW / 2))
        path.addLine(to: CGPoint(x: back.x - perp.x * headW / 2, y: back.y - perp.y * headW / 2))
        path.closeSubpath()
        return (base, path)
    }

    static func drawArrow(from s: CGPoint, to e: CGPoint, width: CGFloat, both: Bool = false, in ctx: CGContext) {
        guard let head = arrowHead(from: s, to: e, width: width) else { return }
        let tail = both ? arrowHead(from: e, to: s, width: width) : nil
        ctx.move(to: tail?.base ?? s)
        ctx.addLine(to: head.base)
        ctx.strokePath()
        ctx.addPath(head.path)
        if let tail { ctx.addPath(tail.path) }
        ctx.fillPath()
    }

    static func textureColorSpace(_ image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb { return space }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    private static let blurContext = CIContext(options: [.cacheIntermediates: false])
    static func makeBlur(from image: CGImage, radius: CGFloat) -> CGImage? {
        // 先缩小再模糊，画笔和导出都按原图边界插值还原，避免缓存整张 5K 纹理。
        let divisor: CGFloat = radius >= 8 ? 4 : 2
        let width = ceil(CGFloat(image.width) / divisor)
        let height = ceil(CGFloat(image.height) / divisor)
        let scale = CGAffineTransform(scaleX: width / CGFloat(image.width), y: height / CGFloat(image.height))
        let ci = CIImage(cgImage: image).transformed(by: scale, highQualityDownsample: true)
        let result = ci.clampedToExtent().applyingGaussianBlur(sigma: Double(radius / divisor))
        return blurContext.createCGImage(result, from: CGRect(x: 0, y: 0, width: width, height: height),
                                         format: .RGBA8, colorSpace: textureColorSpace(image))
    }

    static func resized(_ image: CGImage, scale: CGFloat) -> CGImage? {
        let w = max(1, Int((CGFloat(image.width) * scale).rounded())), h = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: textureColorSpace(image),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    static func makeMosaic(from image: CGImage, blockPixels: CGFloat) -> CGImage? {
        let w = max(1, Int(ceil(CGFloat(image.width) / max(1, blockPixels))))
        let h = max(1, Int(ceil(CGFloat(image.height) / max(1, blockPixels))))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: textureColorSpace(image), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
