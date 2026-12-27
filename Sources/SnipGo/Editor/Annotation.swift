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
        case .rect: return [("square", "描边"), ("square.fill", "填充"), ("square.dashed", "虚线"), ("app", "圆角")]
        case .ellipse: return [("circle", "描边"), ("circle.fill", "填充"), ("circle.dashed", "虚线")]
        case .line: return [("minus", "实线"), ("ellipsis", "虚线")]
        case .arrow: return [("arrow.right", "单向"), ("arrow.left.and.right", "双向"), ("ellipsis", "虚线"), ("arrow.turn.up.right", "弯曲")]
        case .mosaic: return [("scribble", "涂抹"), ("rectangle.dashed", "框选"), ("eraser", "擦除：用周围的颜色填平")]
        case .blur: return [("scribble", "涂抹"), ("rectangle.dashed", "框选")]
        case .stamp: return ["👍", "👎", "✅", "❌", "⭐️", "🔥", "❤️", "👀", "❗️", "❓", "🎉", "😂"].map { ($0, $0) }
        case .text: return [("a.square", "无底色"), ("a.square.fill", "带底色")]
        case .spotlight: return [("rectangle", "矩形"), ("circle", "椭圆")]
        case .highlighter: return [("text.line.first.and.arrowtriangle.forward", "贴合文字行"), ("scribble", "自由涂抹")]
        case .pen, .step, .magnifier, .ruler: return []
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
    /// 绕自身中心的旋转角（弧度，逆时针）
    var rotation: CGFloat = 0
    /// 图片贴纸；nil 时贴的是 text 里的表情
    var picture: StickerImage?
    var textStyle: TextStyle = []
    var alignment = Alignment.left
    /// 斜框、椭圆被剪开后仍是一个可编辑的色块。各片的轮廓用旋转前外框内的相对坐标表示。
    var clippedFill: [[CGPoint]]?

    /// 默认是粗体，所以记的是「常规粗细」
    struct TextStyle: OptionSet {
        let rawValue: Int
        static let regular = TextStyle(rawValue: 1), italic = TextStyle(rawValue: 2)
    }

    enum Alignment: Int, CaseIterable {
        case left, center, right

        var symbol: String { ["text.alignleft", "text.aligncenter", "text.alignright"][rawValue] }
        var title: String { ["左对齐", "居中", "右对齐"][rawValue] }
        var next: Alignment { Alignment(rawValue: (rawValue + 1) % 3)! }
        var paragraph: NSTextAlignment { [.left, .center, .right][rawValue] }
    }

    /// 中文字体没有斜体，用倾斜变换代替，中英文看起来一致
    static func textFont(size: CGFloat, style: TextStyle) -> NSFont {
        let font = NSFont.systemFont(ofSize: size, weight: style.contains(.regular) ? .regular : .semibold)
        guard style.contains(.italic) else { return font }
        let slant = AffineTransform(m11: 1, m12: 0, m21: 0.21, m22: 1, tX: 0, tY: 0)
        return NSFont(descriptor: font.fontDescriptor.withMatrix(slant), size: size) ?? font
    }

    /// 沿轨迹涂抹；框选的马赛克和模糊按两个对角点处理
    var brush: Bool { tool.brush && !isArea }
    var isArea: Bool { tool.hides && variant >= 1 }
    var isErase: Bool { tool == .mosaic && variant == 2 }
    private var isDashed: Bool { [.rect, .ellipse, .arrow].contains(tool) && variant == 2 || tool == .line && variant == 1 }
    var isFilled: Bool { [.rect, .ellipse].contains(tool) && variant == 1 }
    var coversSource: Bool { tool.hides || isFilled }

    var fillPath: CGPath {
        let box = frameBox
        guard let clippedFill else {
            return tool == .ellipse ? CGPath(ellipseIn: box, transform: nil) : CGPath(rect: box, transform: nil)
        }
        let path = CGMutablePath()
        for polygon in clippedFill where polygon.count >= 3 {
            path.addLines(between: polygon.map { CGPoint(x: box.minX + $0.x * box.width, y: box.minY + $0.y * box.height) })
            path.closeSubpath()
        }
        return path
    }
    /// 圆角矩形的半径，随粗细变化
    var cornerRadius: CGFloat {
        guard tool == .rect, variant == 3, let a = points.first, let b = points.last else { return 0 }
        return min(width * 3 + 4, abs(a.x - b.x) / 2, abs(a.y - b.y) / 2)
    }

    /// 编号指向的位置；离编号太近时没有箭头
    var pointer: CGPoint? {
        guard tool == .step, points.count > 1, let c = points.first, let p = points.last, hypot(p.x - c.x, p.y - c.y) > stepDiameter / 2 + 8 else { return nil }
        return p
    }

    /// 编号的箭头：从圆边指向目标
    var pointerArrow: Annotation? {
        guard let p = pointer, let c = points.first else { return nil }
        let length = hypot(p.x - c.x, p.y - c.y), k = (stepDiameter / 2 - 1) / length
        return Annotation(tool: .arrow, color: color, width: max(2, fontSize * 0.15), points: [CGPoint(x: c.x + (p.x - c.x) * k, y: c.y + (p.y - c.y) * k), p])
    }

    /// 虚线的线段和间隔，实线为空
    var dash: [CGFloat] { isDashed ? [width * 2.5 + 3, width * 2 + 4] : [] }

    /// 贴纸的内容
    var stamp: StampChoice {
        get { picture.map(StampChoice.picture) ?? .emoji(text) }
        set {
            switch newValue {
            case .emoji(let emoji): text = emoji; picture = nil
            case .picture(let image): text = ""; picture = image
            }
        }
    }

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

    // MARK: 旋转和弯曲

    /// 线条类拖两端就能转向，圆形和按画面取样的工具不需要旋转
    var canRotate: Bool { [.rect, .ellipse, .text, .stamp].contains(tool) }

    /// 旋转前的外框
    var frameBox: CGRect {
        switch tool {
        case .text: return labelBounds
        case .stamp: return stampBounds
        default: return AnnotationRenderer.rect(points.first ?? .zero, points.last ?? .zero)
        }
    }

    /// 绕外框中心旋转的变换；没有旋转时为 nil
    var spin: CGAffineTransform? {
        guard canRotate, rotation != 0 else { return nil }
        let c = CGPoint(x: frameBox.midX, y: frameBox.midY)
        return CGAffineTransform(translationX: c.x, y: c.y).rotated(by: rotation).translatedBy(x: -c.x, y: -c.y)
    }

    /// 旋转后的外框四角，用来画选中框
    var outline: [CGPoint] {
        let r = frameBox.insetBy(dx: -4, dy: -4)
        let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        return spin.map { t in corners.map { $0.applying(t) } } ?? corners
    }

    /// 旋转手柄：在外框上方；上方出了选区就放到下方
    func rotationHandle(in area: CGRect, distance: CGFloat = 24) -> CGPoint? {
        guard canRotate else { return nil }
        let r = frameBox
        let spots = [CGPoint(x: r.midX, y: r.maxY + distance), CGPoint(x: r.midX, y: r.minY - distance)].map { p in spin.map(p.applying) ?? p }
        return spots.first(where: area.contains) ?? spots[0]
    }

    /// 把手柄拖到 p 时的角度；靠近水平和竖直时吸附，stepped 为每 15° 一档
    func rotated(to p: CGPoint, handle: CGPoint, stepped: Bool) -> Annotation {
        let c = CGPoint(x: frameBox.midX, y: frameBox.midY)
        var angle = rotation + atan2(p.y - c.y, p.x - c.x) - atan2(handle.y - c.y, handle.x - c.x)
        angle = atan2(sin(angle), cos(angle))
        let quarter = CGFloat.pi / 2, nearest = (angle / quarter).rounded() * quarter
        if stepped { angle = (angle / (.pi / 12)).rounded() * (.pi / 12) } else if abs(angle - nearest) < 0.035 { angle = nearest }
        var result = self
        result.rotation = abs(angle) < 0.0001 ? 0 : angle
        return result
    }

    /// 弯曲的直线和箭头：曲线经过的中间点；nil 为直的
    var bend: CGPoint? {
        guard tool == .arrow || tool == .line, let a = points.first, let b = points.last else { return nil }
        if points.count > 2 { return points[1] }
        guard tool == .arrow, variant == 3 else { return nil }
        return CGPoint(x: (a.x + b.x) / 2 - (b.y - a.y) * 0.18, y: (a.y + b.y) / 2 + (b.x - a.x) * 0.18)
    }

    var curve: QuadCurve? {
        guard let bend, let a = points.first, let b = points.last else { return nil }
        return QuadCurve(from: a, through: bend, to: b)
    }

    /// 选中后可拖动的控制点：矩形和椭圆是四角（左下、右下、右上、左上），直线和箭头是两端和中间（拖中间会弯曲）
    var handles: [CGPoint] {
        guard let a = points.first, let b = points.last else { return [] }
        switch tool {
        case .rect, .ellipse, .stamp:
            let r = frameBox
            let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
            return spin.map { t in corners.map { $0.applying(t) } } ?? corners
        case .line, .arrow: return [a, b, bend ?? CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)]
        case .spotlight, .magnifier,
             .mosaic where isArea, .blur where isArea:
            let r = AnnotationRenderer.rect(a, b)
            return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                    CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        case .ruler: return [a, b]
        case .step:
            // 还没有箭头时，手柄在右下角，拖出去就有了
            let r = stepDiameter / 2 * 0.72 + 5
            return [pointer ?? CGPoint(x: a.x + r, y: a.y - r)]
        default: return []
        }
    }

    /// 拖动控制点时保持不动的那一点
    func anchor(forHandle i: Int) -> CGPoint {
        let h = handles
        if tool == .step { return points[0] }
        return h.count == 4 ? h[(i + 2) % 4] : i == 2 ? h[0] : h[1 - i]
    }

    func resized(handle i: Int, to p: CGPoint) -> Annotation {
        var result = self
        let fixed = anchor(forHandle: i)
        if tool == .step {
            result.points = [points[0], p]
            if result.pointer == nil { result.points = [points[0]] }   // 拖回编号上就去掉箭头
            return result
        }
        if tool == .stamp, let c = points.first {
            // 贴纸以中心为准等比缩放
            let old = hypot(handles[i].x - c.x, handles[i].y - c.y)
            result.fontSize = min(max(fontSize * hypot(p.x - c.x, p.y - c.y) / max(old, 1), 8), 800)
            return result
        }
        if tool == .line || tool == .arrow {
            let a = points[0], b = points[points.count - 1]
            if i == 2 {
                // 拖回两端连线附近时恢复成直线
                let length = max(hypot(b.x - a.x, b.y - a.y), 1)
                let away = abs((b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)) / length
                result.points = away < 5 && variant != 3 ? [a, b] : [a, p, b]
                return result
            }
            let ends = i == 0 ? (p, b) : (a, p)
            result.points = [ends.0, ends.1]
            // 已经弯曲的跟着两端一起缩放和转向，弧度不变
            if points.count > 2 { result.points.insert(Self.follow(points[1], from: (a, b), to: ends), at: 1) }
            return result
        }
        if spin != nil {
            // 旋转后中心会变：先按新的对角线求中心，再转回未旋转的坐标
            let c = CGPoint(x: (fixed.x + p.x) / 2, y: (fixed.y + p.y) / 2)
            let back = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: -rotation).translatedBy(x: -c.x, y: -c.y)
            result.points = [fixed.applying(back), p.applying(back)]
            return result
        }
        result.points = handles.count == 2 && i == 0 ? [p, fixed] : [fixed, p]
        return result
    }

    private static func follow(_ m: CGPoint, from old: (CGPoint, CGPoint), to new: (CGPoint, CGPoint)) -> CGPoint {
        let v = CGPoint(x: old.1.x - old.0.x, y: old.1.y - old.0.y), w = CGPoint(x: new.1.x - new.0.x, y: new.1.y - new.0.y)
        let d = CGPoint(x: m.x - old.0.x, y: m.y - old.0.y), n = max(v.x * v.x + v.y * v.y, 1)
        let along = (d.x * v.x + d.y * v.y) / n, across = (v.x * d.y - v.y * d.x) / n
        return CGPoint(x: new.0.x + along * w.x - across * w.y, y: new.0.y + along * w.y + across * w.x)
    }

    var hitPath: CGPath {
        guard var spin else { return plainHitPath }
        return plainHitPath.copy(using: &spin) ?? plainHitPath
    }

    /// 只命中空心图形的轮廓，让用户仍能在圈内继续标注。
    private var plainHitPath: CGPath {
        guard let a = points.first, let b = points.last else { return CGMutablePath() }
        let tolerance: CGFloat = 4
        let box = AnnotationRenderer.rect(a, b)
        let path: CGPath
        // 填充、框选和放大镜整块都能点中；聚光灯只认边缘，亮区里还要继续标注
        if isArea || isFilled || tool == .magnifier {
            if isFilled, clippedFill != nil {
                // 拖动吸附会从命中框扣掉容差。沿剪后的轮廓外扩，保留两片之间的空隙。
                let shape = fillPath
                let edge = shape.copy(strokingWithWidth: 2 * tolerance, lineCap: .round, lineJoin: .round, miterLimit: 10)
                return shape.union(edge)
            }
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
            let circle = CGPath(ellipseIn: CGRect(x: a.x - radius, y: a.y - radius, width: 2 * radius, height: 2 * radius), transform: nil)
            return pointerArrow.map { circle.union($0.hitPath) } ?? circle
        case .rect: path = CGPath(roundedRect: box, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        case .ellipse, .magnifier: path = CGPath(ellipseIn: box, transform: nil)
        case .spotlight: path = AnnotationRenderer.spotlightShape(self)
        case .pen, .mosaic, .blur, .highlighter: path = AnnotationRenderer.smoothPath(points)
        case .line where curve != nil, .arrow where curve != nil:
            path = curve!.path
        case .line, .arrow, .ruler:
            let line = CGMutablePath()
            line.move(to: a)
            line.addLine(to: b)
            path = line
        }
        let stroke = path.copy(strokingWithWidth: (tool == .spotlight ? 2 : width) + 2 * tolerance, lineCap: .round, lineJoin: .round, miterLimit: 10)
        if tool == .arrow { return AnnotationRenderer.arrowParts(self).heads.reduce(stroke) { $0.union($1) } }
        return stroke
    }

    /// 带底色的文字比文字本身多出的边距
    var labelBounds: CGRect {
        variant == 1 ? textBounds.insetBy(dx: -fontSize * 0.36, dy: -fontSize * 0.16) : textBounds
    }

    /// 贴纸以点击位置为中心
    var stampBounds: CGRect {
        let side = fontSize * 1.3, center = points.first ?? .zero
        if let picture {
            // 图片按面积取大小，横图竖图看起来差不多大
            let w = fontSize * 2.4 * sqrt(picture.aspect), h = fontSize * 2.4 / sqrt(picture.aspect)
            return CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
        }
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
        let attributes = textAttributes(color)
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
                                attributes: textAttributes(variant == 1 ? Self.ink(on: color) : color))
    }

    private func textAttributes(_ color: NSColor) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment.paragraph
        return [.font: Self.textFont(size: fontSize, style: textStyle), .foregroundColor: color, .paragraphStyle: paragraph]
    }
}

/// 二次曲线，弯曲的箭头和直线用
struct QuadCurve {
    var a: CGPoint, control: CGPoint, b: CGPoint

    init(a: CGPoint, control: CGPoint, b: CGPoint) { self.a = a; self.control = control; self.b = b }

    /// 正中间经过 m
    init(from a: CGPoint, through m: CGPoint, to b: CGPoint) {
        self.init(a: a, control: CGPoint(x: 2 * m.x - (a.x + b.x) / 2, y: 2 * m.y - (a.y + b.y) / 2), b: b)
    }

    var reversed: QuadCurve { QuadCurve(a: b, control: control, b: a) }

    func point(_ t: CGFloat) -> CGPoint {
        let u = 1 - t
        return CGPoint(x: u * u * a.x + 2 * u * t * control.x + t * t * b.x, y: u * u * a.y + 2 * u * t * control.y + t * t * b.y)
    }

    /// 从末端往回找，离末端 distance 的位置
    func parameter(from end: CGPoint, distance: CGFloat) -> CGFloat {
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<24 {
            let mid = (low + high) / 2, p = point(mid)
            if hypot(p.x - end.x, p.y - end.y) > distance { low = mid } else { high = mid }
        }
        return low
    }

    func part(_ t0: CGFloat, _ t1: CGFloat) -> QuadCurve {
        let k0 = (1 - t0) * (1 - t1), k1 = t0 * (1 - t1) + t1 * (1 - t0), k2 = t0 * t1
        return QuadCurve(a: point(t0), control: CGPoint(x: k0 * a.x + k1 * control.x + k2 * b.x, y: k0 * a.y + k1 * control.y + k2 * b.y), b: point(t1))
    }

    var path: CGPath {
        let path = CGMutablePath()
        path.move(to: a)
        path.addQuadCurve(to: b, control: control)
        return path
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
        var patch: (CGRect) -> (image: CGImage, isDraft: Bool)? = { _ in nil }
    }

    /// 按先后顺序绘制全部标注
    static func draw(_ list: [Annotation], in ctx: CGContext, selection: CGRect, base: Base) {
        // 聚光灯合成一层压暗。放在最后一块马赛克之后，暗处的马赛克不会显得更亮
        let lights = list.filter { $0.tool == .spotlight }
        let position = max(list.firstIndex { $0.tool == .spotlight } ?? -1, list.lastIndex { $0.tool.hides } ?? -1)
        let masks = list.filter(\.coversSource)
        for (i, a) in list.enumerated() {
            if a.tool != .spotlight { draw(a, in: ctx, masks: masks, base: base) }
            if i == position, !lights.isEmpty { drawSpotlights(lights, in: ctx, selection: selection) }
        }
    }

    private static func draw(_ a: Annotation, in ctx: CGContext, masks: [Annotation], base: Base) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        if let spin = a.spin { ctx.concatenate(spin) }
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
        case .rect where a.isFilled, .ellipse where a.isFilled:
            ctx.addPath(a.fillPath)
            ctx.fillPath()
        case .rect:
            if a.cornerRadius > 0 {
                ctx.addPath(CGPath(roundedRect: rect(p0, p1), cornerWidth: a.cornerRadius, cornerHeight: a.cornerRadius, transform: nil))
                ctx.strokePath()
            } else { ctx.stroke(rect(p0, p1)) }
        case .ellipse:
            ctx.strokeEllipse(in: rect(p0, p1))
        case .line:
            if let curve = a.curve { ctx.addPath(curve.path) } else {
                ctx.move(to: p0)
                ctx.addLine(to: p1)
            }
            ctx.strokePath()
        case .arrow:
            let parts = arrowParts(a)
            guard !parts.heads.isEmpty else { return }
            ctx.addPath(parts.shaft)
            ctx.strokePath()
            parts.heads.forEach(ctx.addPath)
            ctx.fillPath()
        case .pen, .highlighter:
            if a.tool == .highlighter { ctx.setAlpha(0.36) }
            ctx.addPath(smoothPath(a.points))
            ctx.strokePath()
        case .mosaic where a.isErase:
            let area = rect(p0, p1)
            // 透明补丁也要替换底图像素。整图擦除取不到边缘时用实心遮挡兜底。
            ctx.setBlendMode(.copy)
            guard let patch = base.patch(area) else { ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(area); return }
            ctx.interpolationQuality = patch.isDraft ? .medium : .none
            ctx.draw(patch.image, in: area)
        case .mosaic, .blur:
            if a.isArea {
                ctx.clip(to: rect(p0, p1))
            } else {
                ctx.addPath(smoothPath(a.points))
                ctx.setLineWidth(a.width)
                ctx.replacePathWithStrokedPath()
                ctx.clip()
            }
            ctx.setBlendMode(.copy)
            guard let texture = base.texture(a.tool) else { ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(base.rect); return }
            ctx.interpolationQuality = a.tool == .blur ? .high : .none
            ctx.draw(texture, in: base.rect)
        case .step:
            if var arrow = a.pointerArrow {
                arrow.color = stepColor(a)
                draw(arrow, in: ctx, masks: [], base: base)
            }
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
            if let picture = a.picture {
                ctx.interpolationQuality = .high
                ctx.draw(picture.image, in: a.stampBounds)
            } else { withAppKit(ctx) { a.drawStamp() } }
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

    /// 圆内重新取样时也要重画马赛克、模糊和实心色块，以免放大原来遮住的内容。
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

    /// 白色数字压在正红上不够清楚，编号用深一点的红
    private static func stepColor(_ a: Annotation) -> NSColor {
        a.color == AnnotationPalette.colors[0] ? NSColor(srgbRed: 0.79, green: 0.12, blue: 0.16, alpha: 1) : a.color
    }

    private static func drawStep(_ a: Annotation, at point: CGPoint, in ctx: CGContext) {
        let diameter = a.stepDiameter
        let bounds = CGRect(x: point.x - diameter / 2, y: point.y - diameter / 2,
                            width: diameter, height: diameter)
        ctx.setFillColor(NSColor(white: 0, alpha: 0.62).cgColor)
        ctx.fillEllipse(in: bounds)
        let isRed = a.color == AnnotationPalette.colors[0], fill = stepColor(a)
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

    /// length 为整支箭头的长度，弯曲时 s 只是箭头前的一小段
    static func arrowHead(from s: CGPoint, to e: CGPoint, width: CGFloat, length: CGFloat? = nil) -> (base: CGPoint, path: CGPath)? {
        let len = length ?? hypot(e.x - s.x, e.y - s.y)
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

    /// 箭身和箭头的路径；太短画不出箭头时 heads 为空
    static func arrowParts(_ a: Annotation) -> (shaft: CGPath, heads: [CGPath]) {
        let shaft = CGMutablePath()
        guard let s = a.points.first, let e = a.points.last else { return (shaft, []) }
        let both = a.variant == 1
        if let curve = a.curve {
            // 箭头朝向弧线末端的走向
            let length = max(hypot(e.x - s.x, e.y - s.y), hypot(curve.control.x - s.x, curve.control.y - s.y))
            let reach = min(max(14, a.width * 4.5), length * 0.8) * 0.85
            let end = curve.parameter(from: e, distance: reach), start = both ? curve.reversed.parameter(from: s, distance: reach) : 1
            guard let head = arrowHead(from: curve.point(end), to: e, width: a.width, length: length) else { return (shaft, []) }
            let tail = both ? arrowHead(from: curve.point(1 - start), to: s, width: a.width, length: length) : nil
            return (curve.part(both ? 1 - start : 0, end).path, [head.path, tail?.path].compactMap { $0 })
        }
        guard let head = arrowHead(from: s, to: e, width: a.width) else { return (shaft, []) }
        let tail = both ? arrowHead(from: e, to: s, width: a.width) : nil
        shaft.move(to: tail?.base ?? s)
        shaft.addLine(to: head.base)
        return (shaft, [head.path, tail?.path].compactMap { $0 })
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
