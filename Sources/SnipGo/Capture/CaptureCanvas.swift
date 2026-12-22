import AppKit

/// 所有屏幕共享的截图状态。坐标统一为全局 Cocoa 坐标（左下角原点，pt），
/// 每块屏幕的 SelectionView 把自己的 bounds 原点设为该屏幕的全局位置，因此可以直接使用这些坐标绘制。
@MainActor
final class CaptureCanvas {
    let mode: CaptureMode
    /// 前后顺序的普通窗口（全局坐标，最前在前）
    let windows: [CapturableWindow]
    private(set) var views: [SelectionView] = []

    var selection: CGRect? {
        didSet {
            guard oldValue != selection else { return }
            if translation?.rect != selection { translation = nil }   // 译文只对应原来的选区
            redraw()
        }
    }
    /// 盖在原图上的译文，位于标注之下
    var translation: (rect: CGRect, image: CGImage)? { didSet { redraw() } }
    /// 单击选中的窗口及其轮廓；选区一旦移动或调整就按普通矩形处理
    private var window: (rect: CGRect, selection: CGRect, mask: Task<CGImage?, Never>)?

    func markWindow(_ target: CapturableWindow, scale: CGFloat) {
        guard mode == .screenshot, AppSettings.windowStyle != .plain, let selection else { return }
        window = (target.rect, selection, Task { await WindowShape.capture(target.id, scale: scale) })
    }

    /// 当前选区仍对应单击选中的窗口时，返回窗口位置和轮廓
    func windowShape() async -> (rect: CGRect, mask: CGImage)? {
        guard let window, window.selection == selection, let mask = await window.mask.value else { return nil }
        return (window.rect, mask)
    }

    /// 锁定的选区宽高比，nil 为自由；本次运行内记住
    static var ratio: CGFloat?
    /// 鼠标下从小到大的控件范围，滚轮切换层级；空表示按窗口选择
    var elements: [CGRect] = [] { didSet { if oldValue != elements { elementLevel = 0 } } }
    var elementLevel = 0
    lazy var picker = ElementPicker()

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
    /// 移动标注时吸附到的对齐线
    var guides: [AlignmentGuide] = [] { didSet { if oldValue != guides { redraw() } } }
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

    var selectedAnnotation: Annotation? {
        selectedIndex.flatMap { annotations.indices.contains($0) ? annotations[$0] : nil }
    }

    /// 上一次连续调整（如拖动取色盘）结束时的 revision 和标注；期间没有其他改动、改的又是同一个标注，才并入同一步撤销
    private var continuous: (revision: Int, index: Int)?

    /// 修改选中的标注并保持选中
    func restyleSelected(continuous merges: Bool = false, _ change: (inout Annotation) -> Void) {
        guard let index = selectedIndex, var item = selectedAnnotation else { return }
        let old = item
        change(&item)
        guard item.size != old.size || item.color != old.color || item.variant != old.variant else { return }
        if merges, let continuous, continuous == (revision, index) { annotations[index] = item }
        else { changeAnnotations { $0[index] = item } }
        continuous = merges ? (revision, index) : nil
        selectedIndex = index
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

    /// 复制选中的标注，错开一点放在选区内，并选中新的一份
    func duplicateSelected() {
        guard var item = selectedAnnotation, movingAnnotation == nil, editingTextIndex == nil else { return }
        let box = item.hitPath.boundingBoxOfPath, area = selection ?? unionRect
        let dx: CGFloat = box.maxX + 14 <= area.maxX ? 14 : -14, dy: CGFloat = box.minY - 14 >= area.minY ? -14 : 14
        item.points = item.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        if item.tool == .step { item.number = annotations.filter { $0.tool == .step }.count + 1 }
        changeAnnotations { $0.append(item) }
        selectedIndex = annotations.count - 1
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

    /// 还没有选区时屏幕上方的操作提示，空则用默认文案
    var hint: String?

    /// 临时提示（如「长截图不支持跨屏」）
    private(set) var message: String?
    private var messageTask: Task<Void, Never>?

    init(mode: CaptureMode, windows: [CapturableWindow] = []) {
        self.mode = mode
        self.windows = windows
        cursor = NSEvent.mouseLocation
    }

    /// 正在编辑历史截图
    var isEditing: Bool { views.contains { $0.snapshot.area != nil } }
    /// 图片自带透明轮廓（窗口截图），加背景时不再裁圆角
    var isShaped = false
    /// 背景美化；背景卡片打开时才有值
    var backdrop: Backdrop?

    /// 载入已有的标注，不计入撤销
    func load(_ list: [Annotation]) { annotations = list }

    func add(_ view: SelectionView) { views.append(view) }

    func detachViews() {
        picker.stop()
        views.removeAll()
    }

    func redraw() { views.forEach { $0.updateMagnifier(); $0.needsDisplay = true } }

    /// 所有屏幕的外接矩形，供选区跨屏移动和调整
    var unionRect: CGRect { views.reduce(CGRect.null) { $0.union($1.imageRect) } }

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
        if let view = views.first(where: \.hasTextCard) { view.closeTextCard(); return true }
        if let view = views.first(where: \.hasBackdropCard) { view.closeBackdropCard(); return true }
        return false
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
