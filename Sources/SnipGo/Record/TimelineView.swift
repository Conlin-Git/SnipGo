import AppKit
import Combine

/// 剪辑时间线：时间尺、片段、缩放、文字、字幕五行。横轴是成片时间。
final class TimelineView: NSView {
    static let height: CGFloat = 178
    private let model: RecordingEditorModel
    private var changes: Set<AnyCancellable> = []
    private static let inset: CGFloat = 14
    private enum Row { static let ruler: CGFloat = 20, clips: CGFloat = 54, item: CGFloat = 24, gap: CGFloat = 6 }

    /// 放大倍数和横向滚动
    private var zoomLevel: CGFloat = 1
    private var scroll: CGFloat = 0
    /// 拖动时固定比例，片段变短也不会让整条时间线跟着缩放
    private var frozenScale: CGFloat?

    private enum Drag {
        case none, scrub
        case clip(id: UUID, start: CGFloat, moved: Bool)
        case trim(id: UUID, head: Bool, start: CGFloat, old: RecordingProject)
        case zoom(id: UUID, edge: Int, start: CGFloat, speed: Double, old: RecordingProject)   // edge：-1 头、0 整体、1 尾
        case span(id: UUID, isTitle: Bool, edge: Int, start: CGFloat, speed: Double, old: RecordingProject)
    }
    private var drag = Drag.none
    private var dropIndex: Int?
    private let playhead = Playhead(frame: .zero)

    /// 播放头单独一层：播放时每秒挪动 30 次，不必连缩略图和字幕一起重画
    private final class Playhead: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.setFill()
            NSRect(x: bounds.midX - 0.75, y: 4, width: 1.5, height: bounds.height - 8).fill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - 5, y: 2, width: 10, height: 10)).fill()
        }
    }

    init(model: RecordingEditorModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: Self.height))
        addSubview(playhead)
        model.$project.map { _ in }.merge(with: model.$selection.map { _ in }, model.$thumbnails.map { _ in })
            .receive(on: RunLoop.main).sink { [weak self] in self?.needsDisplay = true }.store(in: &changes)
        model.$playhead.receive(on: RunLoop.main).sink { [weak self] _ in self?.placePlayhead() }.store(in: &changes)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("剪辑时间线")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    // MARK: 坐标

    private var project: RecordingProject { model.project }
    private var scale: CGFloat { frozenScale ?? (bounds.width - 2 * Self.inset) / CGFloat(max(model.timelineDuration, 0.1)) * zoomLevel }
    func x(at time: Double) -> CGFloat { Self.inset + CGFloat(time) * scale - scroll }
    func time(at x: CGFloat) -> Double { Double((x + scroll - Self.inset) / scale) }
    private var clipsY: CGFloat { Row.ruler + Row.gap }
    private var zoomY: CGFloat { clipsY + Row.clips + Row.gap }
    private var titleY: CGFloat { zoomY + Row.item + 4 }
    private var captionY: CGFloat { titleY + Row.item + 4 }

    func clipRect(_ index: Int) -> NSRect {
        let start = model.clipStarts[index]
        let a = x(at: start), b = x(at: start + project.clips[index].duration)
        return NSRect(x: a, y: clipsY, width: max(2, b - a - 1), height: Row.clips)
    }

    func zoomRects(_ zoom: RecordingProject.Zoom) -> [(clip: Int, rect: NSRect)] { rects(zoom.start, zoom.end, zoomY) }
    func titleRects(_ title: RecordingProject.Title) -> [(clip: Int, rect: NSRect)] { rects(title.start, title.end, titleY) }
    func captionRects(_ caption: RecordingProject.Caption) -> [(clip: Int, rect: NSRect)] { rects(caption.start, caption.end, captionY) }

    private func rects(_ start: Double, _ end: Double, _ y: CGFloat) -> [(clip: Int, rect: NSRect)] {
        project.places(from: start, to: end).map { ($0.clip, NSRect(x: x(at: $0.start), y: y, width: max(3, x(at: $0.end) - x(at: $0.start) - 1), height: Row.item)) }
    }

    // MARK: 绘制

    /// 放大、滚动和改变大小也会挪动播放头，都会引起重画，在这里一并摆好
    override func viewWillDraw() {
        super.viewWillDraw()
        placePlayhead()
    }

    private func placePlayhead() {
        let frame = NSRect(x: x(at: model.playhead) - 6, y: 0, width: 12, height: bounds.height)
        if playhead.frame != frame { playhead.frame = frame }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.11, alpha: 1).setFill()
        bounds.fill()
        drawRuler()
        for i in project.clips.indices { drawClip(i) }
        lane(zoomY, "单击空白处添加缩放", project.zooms.isEmpty)
        for zoom in project.zooms {
            for (_, r) in zoomRects(zoom) { block(r, color: .systemPurple, title: "\((zoom.scale * 10).rounded() / 10)×", selected: model.selection == .zoom(zoom.id)) }
        }
        lane(titleY, "单击空白处添加文字", project.titles.isEmpty)
        for title in project.titles {
            for (_, r) in titleRects(title) { block(r, color: .systemOrange, title: title.text, selected: model.selection == .title(title.id)) }
        }
        lane(captionY, "在右侧生成字幕", project.captions.isEmpty)
        for caption in project.captions {
            for (_, r) in captionRects(caption) { block(r, color: .systemTeal, title: caption.text, selected: model.selection == .caption(caption.id)) }
        }
        if let dropIndex {
            let at = dropIndex < project.clips.count ? model.clipStarts[dropIndex] : model.timelineDuration
            NSColor.controlAccentColor.setFill()
            NSRect(x: x(at: at) - 1.5, y: clipsY - 3, width: 3, height: Row.clips + 6).fill()
        }
    }

    private func drawRuler() {
        guard scale.isFinite, scale > 0 else { return }
        let steps = [0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        // 长时间录屏也保持至少 64 pt 一格，按可见宽度控制绘制次数。
        let step = steps.first { CGFloat($0) * scale >= 64 } ?? ceil(64 / scale / 600) * 600
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: NSColor(white: 1, alpha: 0.5)]
        var t = max(0, (time(at: 0) / step).rounded(.down) * step)
        for _ in 0..<(Int(bounds.width / 64) + 2) {
            guard t <= model.timelineDuration + 0.001, x(at: t) < bounds.width else { break }
            let label = step < 1 ? String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) : RecordingSession.format(t)
            (label as NSString).draw(at: NSPoint(x: x(at: t) + 3, y: 5), withAttributes: attributes)
            NSColor(white: 1, alpha: 0.25).setFill()
            NSRect(x: x(at: t), y: 6, width: 1, height: Row.ruler - 6).fill()
            t += step
        }
    }

    private func drawClip(_ index: Int) {
        let clip = project.clips[index], r = clipRect(index), selected = model.selection == .clip(clip.id)
        guard r.intersects(bounds) else { return }
        let shape = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        NSColor(white: 0.25, alpha: 1).setFill()
        r.fill()
        if let first = model.thumbnails.first {
            let w = Row.clips * CGFloat(first.width) / CGFloat(first.height)
            var left = r.minX
            while left < r.maxX {
                if left + w > 0, left < bounds.width {
                    // 每一格取它中间时刻的画面
let source = clip.start + Double((min(left + w / 2, r.maxX) - r.minX) / scale) * clip.speed
                    let n = min(max(Int(source / project.length * Double(model.thumbnails.count)), 0), model.thumbnails.count - 1)
                    NSImage(cgImage: model.thumbnails[n], size: .zero).draw(in: NSRect(x: left, y: r.minY, width: w, height: Row.clips), from: .zero, operation: .sourceOver,
                                                                             fraction: 1, respectFlipped: true, hints: nil)
                }
                left += w
            }
        }
        if clip.speed != 1 {
            let text = "\(clip.speed.formatted())×" as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor.white]
            NSColor(white: 0, alpha: 0.6).setFill()
            let size = text.size(withAttributes: attributes)
            NSBezierPath(roundedRect: NSRect(x: r.minX + 6, y: r.minY + 5, width: size.width + 8, height: 15), xRadius: 4, yRadius: 4).fill()
            text.draw(at: NSPoint(x: r.minX + 10, y: r.minY + 6), withAttributes: attributes)
        }
        NSGraphicsContext.restoreGraphicsState()
        (selected ? NSColor.systemYellow : NSColor(white: 1, alpha: 0.18)).setStroke()
        shape.lineWidth = selected ? 3 : 1
        shape.stroke()
        if selected, r.width > 24 {
            NSColor.systemYellow.setFill()
            for left in [r.minX, r.maxX - 7] { NSBezierPath(roundedRect: NSRect(x: left, y: r.minY, width: 7, height: r.height), xRadius: 3, yRadius: 3).fill() }
        }
    }

    private func lane(_ y: CGFloat, _ hint: String, _ empty: Bool) {
        let r = NSRect(x: max(Self.inset, x(at: 0)), y: y, width: min(bounds.width - Self.inset, x(at: model.timelineDuration)) - max(Self.inset, x(at: 0)), height: Row.item)
        guard r.width > 0 else { return }
        NSColor(white: 1, alpha: 0.05).setFill()
        NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
        if empty {
            (hint as NSString).draw(at: NSPoint(x: r.minX + 8, y: y + 5), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 1, alpha: 0.35)])
        }
    }

    private func block(_ r: NSRect, color: NSColor, title: String, selected: Bool) {
        guard r.intersects(bounds) else { return }
        let shape = NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5)
        color.withAlphaComponent(selected ? 0.95 : 0.65).setFill()
        shape.fill()
        if selected { NSColor.white.setStroke(); shape.lineWidth = 1.5; shape.stroke() }
        guard r.width > 18 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (title as NSString).draw(in: r.insetBy(dx: 6, dy: 5), withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white, .paragraphStyle: style])
    }

    // MARK: 鼠标

    private func edge(_ p: NSPoint, _ r: NSRect) -> Int {
        let reach = min(8, r.width / 3)
        return p.x < r.minX + reach ? -1 : p.x > r.maxX - reach ? 1 : 0
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard !model.isBusy else { return }
        let p = convert(event.locationInWindow, from: nil)
        frozenScale = scale
        drag = .scrub
        if p.y >= clipsY, p.y < clipsY + Row.clips {
            if let i = project.clips.indices.first(where: { clipRect($0).insetBy(dx: -1, dy: 0).contains(p) }) {
                let clip = project.clips[i], side = edge(p, clipRect(i))
                if model.selection == .clip(clip.id), side != 0 { drag = .trim(id: clip.id, head: side < 0, start: p.x, old: project) }
                else { model.selection = .clip(clip.id); drag = .clip(id: clip.id, start: p.x, moved: false) }
                return
            }
        } else if p.y >= zoomY, p.y < zoomY + Row.item {
            for zoom in project.zooms { for (clip, r) in zoomRects(zoom) where r.insetBy(dx: -2, dy: 0).contains(p) {
                model.selection = .zoom(zoom.id)
                drag = .zoom(id: zoom.id, edge: edge(p, r), start: p.x, speed: project.clips[clip].speed, old: project)
                return
            } }
            if (0...model.timelineDuration).contains(time(at: p.x)) {
                model.seek(to: time(at: p.x))
                model.addZoom()
                drag = .none
                return
            }
        } else if p.y >= titleY, p.y < titleY + Row.item {
            for title in project.titles.reversed() { for (clip, r) in titleRects(title) where r.insetBy(dx: -2, dy: 0).contains(p) {
                model.selection = .title(title.id)
                drag = .span(id: title.id, isTitle: true, edge: edge(p, r), start: p.x, speed: project.clips[clip].speed, old: project)
                return
            } }
            if (0...model.timelineDuration).contains(time(at: p.x)) {
                model.seek(to: time(at: p.x))
                model.addTitle()
                drag = .none
                return
            }
        } else if p.y >= captionY, p.y < captionY + Row.item {
            for caption in project.captions { for (clip, r) in captionRects(caption) where r.contains(p) {
                model.selection = .caption(caption.id)
                drag = .span(id: caption.id, isTitle: false, edge: edge(p, r), start: p.x, speed: project.clips[clip].speed, old: project)
                return
            } }
        }
        model.selection = nil
        model.seek(to: time(at: p.x))
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        func delta(_ start: CGFloat) -> Double { Double((p.x - start) / scale) }
        switch drag {
        case .none: return
        case .scrub: model.seek(to: time(at: p.x))
        case .clip(let id, let start, let moved):
            guard moved || abs(p.x - start) > 5, project.clips.count > 1 else { return }
            drag = .clip(id: id, start: start, moved: true)
            // 过了某个片段的中点就插到它后面
            dropIndex = project.clips.indices.filter { clipRect($0).midX < p.x }.count
            needsDisplay = true
        case .trim(let id, let head, let start, let old):
            guard let clip = old.clips.first(where: { $0.id == id }) else { return }
            var next = old
            let moved = delta(start) * clip.speed
            if head { next.trimClip(id, start: clip.start + moved) } else { next.trimClip(id, end: clip.end + moved) }
            model.drag(to: next)
        case .zoom(let id, let edge, let start, let speed, let old):
            guard let zoom = old.zooms.first(where: { $0.id == id }) else { return }
            var next = old
            let moved = delta(start) * speed
            switch edge {
            case -1: next.setZoom(id, start: min(zoom.start + moved, zoom.end - 0.4), end: zoom.end)
            case 1: next.setZoom(id, start: zoom.start, end: zoom.end + moved)
            default:
                let index = old.zooms.firstIndex { $0.id == id }!, span = zoom.end - zoom.start
                let low = index > 0 ? old.zooms[index - 1].end : 0, high = index + 1 < old.zooms.count ? old.zooms[index + 1].start : old.length
                let a = min(max(zoom.start + moved, low), high - span)
                next.setZoom(id, start: a, end: a + span)
            }
            model.drag(to: next)
        case .span(let id, let isTitle, let edge, let start, let speed, let old):
            var next = old
            let moved = delta(start) * speed
            func shifted(_ a: Double, _ b: Double) -> (Double, Double) {
                switch edge {
                case -1: return (min(max(0, a + moved), b - 0.2), b)
                case 1: return (a, max(min(old.length, b + moved), a + 0.2))
                default: let d = min(max(moved, -a), old.length - b); return (a + d, b + d)
                }
            }
            if isTitle, let i = old.titles.firstIndex(where: { $0.id == id }) { (next.titles[i].start, next.titles[i].end) = shifted(old.titles[i].start, old.titles[i].end) }
            if !isTitle, let i = old.captions.firstIndex(where: { $0.id == id }) { (next.captions[i].start, next.captions[i].end) = shifted(old.captions[i].start, old.captions[i].end) }
            model.drag(to: next)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch drag {
        case .clip(let id, _, let moved):
            if moved, let dropIndex, let from = project.clips.firstIndex(where: { $0.id == id }) {
                model.edit { $0.moveClip(id, to: dropIndex > from ? dropIndex - 1 : dropIndex) }
            } else { model.seek(to: time(at: p.x)) }
        case .trim(_, _, _, let old), .zoom(_, _, _, _, let old), .span(_, _, _, _, _, let old): model.finishDrag(from: old)
        case .none, .scrub: break
        }
        drag = .none
        dropIndex = nil
        frozenScale = nil
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { zoom(by: exp(event.scrollingDeltaY * 0.01), at: convert(event.locationInWindow, from: nil).x); return }
        let dx = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        scrollBy(-dx)
    }

    override func magnify(with event: NSEvent) { zoom(by: 1 + event.magnification, at: x(at: model.playhead)) }

    private func zoom(by factor: CGFloat, at x: CGFloat) {
        let t = time(at: x)
        zoomLevel = min(max(zoomLevel * factor, 1), 30)
        scroll = 0
        scroll = self.x(at: t) - x
        scrollBy(0)
    }

    private func scrollBy(_ dx: CGFloat) {
        let whole = CGFloat(model.timelineDuration) * scale + 2 * Self.inset
        scroll = min(max(scroll + dx, 0), max(0, whole - bounds.width))
        needsDisplay = true
    }
}
