import AppKit

/// 所有屏幕共享的截图状态。坐标统一为全局 Cocoa 坐标（左下角原点，pt），
/// 每块屏幕的 SelectionView 把自己的 bounds 原点设为该屏幕的全局位置，因此可以直接使用这些坐标绘制。
@MainActor
final class CaptureCanvas {
    let mode: CaptureMode
    /// 前后顺序的普通窗口矩形（全局坐标，最前在前）
    let windowRects: [CGRect]
    private(set) var views: [SelectionView] = []

    var selection: CGRect? { didSet { if oldValue != selection { redraw() } } }
    var recordFullScreen = false
    var lastRecordSelection: CGRect?
    var hoverRect: CGRect? { didSet { if oldValue != hoverRect { redraw() } } }
    var tool: AnnotationTool? { didSet { redraw() } }
    private var undoHistory: [[Annotation]] = []
    private var redoHistory: [[Annotation]] = []
    var selectedIndex: Int? { didSet { if oldValue != selectedIndex { redraw() } } }
    private(set) var revision = 0
    private var hitPaths: [CGPath]?
    private(set) var annotations: [Annotation] = [] {
        didSet {
            hitPaths = nil
            selectedIndex = nil
            revision &+= 1
            views.forEach { $0.closeTextCard() }
            redraw()
        }
    }
    var movingAnnotation: (index: Int, preview: Annotation)? { didSet { redraw() } }
    var editingTextIndex: Int? { didSet { redraw() } }
    var visibleAnnotations: [Annotation] {
        if let index = editingTextIndex { return annotations.enumerated().compactMap { $0.offset == index ? nil : $0.element } }
        guard let move = movingAnnotation else { return annotations }
        var visible = annotations
        visible[move.index] = move.preview
        return visible
    }

    func annotationIndex(at point: CGPoint) -> Int? {
        if hitPaths == nil { hitPaths = annotations.map(\.hitPath) }
        return hitPaths?.lastIndex { $0.boundingBoxOfPath.contains(point) && $0.contains(point) }
    }

    func changeAnnotations(_ change: (inout [Annotation]) -> Void) {
        undoHistory.append(annotations)
        if undoHistory.count > 50 { undoHistory.removeFirst() }
        redoHistory.removeAll()
        change(&annotations)
    }

    var canUndo: Bool { !undoHistory.isEmpty }

    func undoAnnotationChange() {
        guard movingAnnotation == nil, editingTextIndex == nil, let previous = undoHistory.popLast() else { return }
        redoHistory.append(annotations)
        annotations = previous
    }

    func redoAnnotationChange() {
        guard movingAnnotation == nil, editingTextIndex == nil, let next = redoHistory.popLast() else { return }
        undoHistory.append(annotations)
        annotations = next
    }

    func deleteSelected() {
        guard let index = selectedIndex, annotations.indices.contains(index), movingAnnotation == nil, editingTextIndex == nil else { return }
        changeAnnotations { list in
            list.remove(at: index)
            var number = 1
            for i in list.indices where list[i].tool == .step {
                list[i].number = number
                number += 1
            }
        }
    }

    var current: Annotation? {
        didSet {
            let area = selection ?? unionRect
            for view in views where view.bounds.intersects(area) { view.setNeedsDisplay(area) }
        }
    }

    /// 正在新建 / 调整选区（此时也显示取色放大镜）
    var isAdjusting = false { didSet { if oldValue != isAdjusting { redraw() } } }
    /// 取色放大镜跟随的鼠标位置
    var cursor: CGPoint? {
        didSet {
            guard oldValue != cursor else { return }
            views.forEach { $0.updateMagnifier() }
        }
    }
    /// 取色器显示格式：true = HEX，false = RGB（本次运行内记住）
    static var colorAsHex = true

    /// 临时提示（如「长截图不支持跨屏」）
    private(set) var message: String?
    private var messageTask: Task<Void, Never>?

    init(mode: CaptureMode, windowRects: [CGRect]) {
        self.mode = mode
        self.windowRects = windowRects
        cursor = NSEvent.mouseLocation
    }

    func add(_ view: SelectionView) { views.append(view) }

    func detachViews() { views.removeAll() }

    func redraw() { views.forEach { $0.updateMagnifier(); $0.needsDisplay = true } }

    /// 所有屏幕的外接矩形，供选区跨屏移动和调整
    var unionRect: CGRect { views.reduce(CGRect.null) { $0.union($1.bounds) } }

    func view(containing p: CGPoint) -> SelectionView? { views.first { $0.bounds.contains(p) } }

    /// 选区涉及的屏幕
    func views(intersecting r: CGRect) -> [SelectionView] {
        views.filter { let i = $0.bounds.intersection(r); return !i.isNull && i.width > 0 && i.height > 0 }
    }

    /// 选区完全落在其中的那块屏幕（跨屏时为 nil）
    func singleScreenView(for r: CGRect) -> SelectionView? {
        views.first { $0.bounds.insetBy(dx: -0.5, dy: -0.5).contains(r) }
    }

    /// 宽度占比的分母都是选区宽度，可直接比较相交宽度。等宽时比较高度，再按屏幕顺序。
    var recordingTarget: (view: SelectionView, localRect: CGRect)? {
        guard let selection else { return nil }
        var best: (view: SelectionView, localRect: CGRect)?
        for view in views {
            let overlap = view.bounds.intersection(selection)
            guard !overlap.isEmpty else { continue }
            if let previous = best?.localRect,
               (overlap.width, overlap.height) <= (previous.width, previous.height) { continue }
            best = (view, overlap.offsetBy(dx: -view.bounds.minX, dy: -view.bounds.minY))
        }
        return best
    }

    /// 录屏控制条跟随录制目标，截图工具栏优先显示在选区底边中点所在的屏幕。
    var barOwner: SelectionView? {
        if mode == .record {
            return recordingTarget?.view ?? cursor.flatMap { view(containing: $0) } ?? views.first
        }
        guard let sel = selection else { return nil }
        if let v = view(containing: CGPoint(x: sel.midX, y: sel.minY + 1)) { return v }
        return largestOverlap(sel)
    }

    /// 显示尺寸标签的屏幕：选区左上角所在的屏幕
    var labelOwner: SelectionView? {
        guard let sel = selection else { return nil }
        return view(containing: CGPoint(x: sel.minX + 1, y: sel.maxY - 1)) ?? barOwner
    }

    private func largestOverlap(_ r: CGRect) -> SelectionView? {
        views.max { a, b in
            let ia = a.bounds.intersection(r), ib = b.bounds.intersection(r)
            return (ia.isNull ? 0 : ia.width * ia.height) < (ib.isNull ? 0 : ib.width * ib.height)
        }
    }

    // MARK: - 跨屏操作

    func refreshBars() { views.forEach { $0.updateOwnBars() } }
    func hideBars() { views.forEach { $0.hideOwnBars() } }

    var hasPendingText: Bool { views.contains { $0.hasPendingText } }
    func commitPendingText() { views.forEach { $0.commitPendingText() } }
    func closeTextCard() -> Bool {
        guard let view = views.first(where: \.hasTextCard) else { return false }
        view.closeTextCard()
        return true
    }

    func flash(_ text: String) {
        message = text
        redraw()
        messageTask?.cancel()
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.message = nil
            self?.redraw()
        }
    }
}
