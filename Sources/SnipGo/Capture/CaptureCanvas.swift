import AppKit
import SnipCore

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
            cancelTranslation()
            if let translation, translation.rect != selection { self.translation = nil }   // 译文只对应原来的选区
            // 拖动时每次都会走到这里，只重画变化的地方；操作提示和临时提示跟着选区出现或换屏幕，要整屏重画
            guard let oldValue, let selection, message == nil else { redraw(); return }
            views.forEach { $0.updateMagnifier(); $0.redrawSelection(from: oldValue, to: selection) }
        }
    }
    /// 选区里各行文字的位置，供荧光笔贴合；选区变了就作废
    private var lines: (selection: CGRect, rects: [CGRect])?
    func textLines(in selection: CGRect?) -> [CGRect]? { lines?.selection == selection ? lines?.rects : nil }
    func setTextLines(_ rects: [CGRect], in selection: CGRect) { lines = (selection, rects) }
    /// 正在认的各行文字。反复开关荧光笔时同一个选区只认一次，截图结束就停下，不拖慢之后的识字
    var lineSearch: (selection: CGRect, task: Task<Void, Never>)? { didSet { oldValue?.task.cancel() } }

    /// 盖在原图上的译文，位于标注之下
    var translation: (rect: CGRect, image: CGImage)? {
        didSet {
            // 放大镜也会取用译文层，开关或更换译文时不能沿用之前的标注位图。
            revision &+= 1
            redraw()
        }
    }

    /// 各屏共用一份译文。任务随选区失效，收起文字卡片后仍能完成最后一次排版。
    private actor CoverRenderer {
        func render(_ units: [RecognizedText.Unit], on image: CGImage) -> CGImage? {
            guard !Task.isCancelled else { return nil }
            return TranslationOverlay.render(units, on: image)
        }
    }
    private let coverRenderer = CoverRenderer()
    private(set) var pendingTranslation: Task<Void, Never>?
    private var pendingAction: (() -> Void)?

    /// 输出等候译文时，用户可能已经撤销了打码或挪动了标注。不能把改动后的画面自动送出。
    private func invalidatePendingAction() {
        guard pendingAction != nil else { return }
        pendingAction = nil
        flash("画面已更改，请重新操作")
    }

    private func cancelTranslation() {
        pendingTranslation?.cancel()
        pendingTranslation = nil
        invalidatePendingAction()
    }

    func cover(_ units: [RecognizedText.Unit]?, on image: CGImage, at rect: CGRect) {
        guard selection == rect else { return }
        cancelTranslation()
        guard let units, !units.isEmpty else { translation = nil; return }
        // 小选区的短文本可直接显示。大图或长文本始终在串行后台任务中绘制。
        if image.width <= 512, image.height <= 512, units.count <= 4,
           units.allSatisfy({ $0.lines.count <= 2 && $0.text.utf8.count <= 128 }) {
            translation = TranslationOverlay.render(units, on: image).map { (rect, $0) }
            return
        }
        pendingTranslation = Task { [weak self, coverRenderer] in
            do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
            let layer = await coverRenderer.render(units, on: image)
            guard !Task.isCancelled, let self, self.selection == rect else { return }
            let action = self.pendingAction
            self.pendingAction = nil
            self.pendingTranslation = nil
            guard let layer else {
                self.translation = nil
                self.flash("译文绘制失败，请重试")
                return
            }
            self.translation = (rect, layer)
            if self.views.contains(where: \.hasBackdropCard) { self.refreshBars() }
            action?()
        }
    }

    /// 预览和输出复用同一张图。编辑优先于输出，不能让排队的复制跳过新请求的打码。
    func whenTranslationReady(editing: Bool = false, _ action: @escaping () -> Void) {
        guard pendingTranslation != nil else { action(); return }
        guard pendingAction == nil || editing else { flash("正在绘制译文，请稍候"); return }
        pendingAction = action
    }
    /// 单击时鼠标下的窗口。叠在一起的窗口，只看选区中心会认成盖在它上面的那个
    var clickedWindow: CapturableWindow?
    /// 选区对应的窗口：单击的就是那一个，拖出的区域取中心所在的
    var windowForSelection: CapturableWindow? {
        guard let selection else { return nil }
        return clickedWindow ?? windows.first { $0.rect.contains(CGPoint(x: selection.midX, y: selection.midY)) }
    }

    /// 单击选中的窗口及其轮廓；选区一旦移动或调整就按普通矩形处理
    private var window: (rect: CGRect, selection: CGRect, mask: Task<CGImage?, Never>)?

    func markWindow(_ target: CapturableWindow, scale: CGFloat) {
        guard mode == .screenshot, AppSettings.windowStyle != .plain, let selection else { return }
        window?.mask.cancel()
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

    // MARK: - 正在做的事

    /// 互斥，同一时刻只有一个，所有屏幕共用。要换就走 begin(_:)，由它收掉不能同时存在的东西
    enum Activity: Equatable {
        /// 没选工具：选区和标注都可以直接拖动
        case arranging
        case annotating(AnnotationTool)
        /// 挑选要剪掉的一条，带着拖出的范围
        case cutting(StripCut?)
        /// 长截图正在采集，选区和标注都不能再动
        case scrolling
    }
    private(set) var activity = Activity.arranging
    var isScrolling: Bool { activity == .scrolling }
    var isCutting: Bool { if case .cutting = activity { return true } else { return false } }
    var cut: StripCut? {
        get { if case .cutting(let cut) = activity { return cut } else { return nil } }
        set { if isCutting, newValue != cut { activity = .cutting(newValue); redrawInside() } }
    }
    var tool: AnnotationTool? {
        get { if case .annotating(let tool) = activity { return tool } else { return nil } }
        set { if let newValue { begin(.annotating(newValue)) } else if tool != nil { begin(.arranging) } }
    }

    func begin(_ next: Activity) {
        guard !isScrolling else { return }   // 采集开始后只能结束整个截图
        switch next {
        case .cutting, .scrolling:
            commitPendingText()
            closeCard()
            views.forEach { $0.closeStampPicker(); $0.resetMagnification() }
            dropDrag()
        case .arranging, .annotating:
            if isCutting { dropDrag() }   // 剪到一半取消，松开鼠标时不能再剪
        }
        let old = tool
        activity = next
        if old != tool || isCutting { invalidatePendingAction() }
        refreshActiveItem()
        redraw()
    }

    /// 贴在选区旁的卡片，同一时刻只有一张
    struct Card {
        enum Kind {
            /// 图上的文字可以直接拖选，由 LiveTextView 负责
            case text(TextResultCard, LiveTextView?, translate: Bool)
            case backdrop(BackdropCard)
        }
        let kind: Kind
        private(set) weak var owner: SelectionView?
    }
    private(set) var card: Card? { didSet { refreshActiveItem() } }

    func show(_ next: Card) {
        if isCutting { begin(.arranging) }
        closeCard()
        views.forEach { $0.resetMagnification() }   // 卡片和图上选字按原位置摆放
        card = next
    }
    /// 识别和翻译在同一张卡片里切换
    func switchCard(translate: Bool) {
        guard let card, let owner = card.owner, case .text(let view, let live, _) = card.kind else { return }
        self.card = Card(kind: .text(view, live, translate: translate), owner: owner)
    }
    /// 卡片所在的视图撤下它之后调用
    func removeCard() { card = nil }
    private func closeCard() { views.forEach { $0.closeTextCard(); $0.closeBackdropCard() } }

    /// 文字工具条上应当高亮的按钮，由上面两个状态决定，不单独记
    var activeItem: TextToolBarView.Item? {
        if isCutting { return .strip }
        switch card?.kind {
        case .text(_, _, let translate): return translate ? .translate : .recognize
        case .backdrop: return .backdrop
        case nil: return nil
        }
    }
    private func refreshActiveItem() { views.forEach { $0.showActiveItem() } }

    /// 正在输入的文字；index 为正在改的那个标注，新建时没有
    struct Typing {
        let editor: AnnotationTextEditor
        private(set) weak var view: SelectionView?
        let index: Int?
    }
    // 新建和改完文字都算画面有变化，等着译文的复制要作废。
    var typing: Typing? { didSet { invalidatePendingAction(); redraw() } }
    var hasPendingText: Bool { typing != nil }
    var editingTextIndex: Int? { typing?.index }
    func commitPendingText() { typing?.view?.commitPendingText() }

    /// 鼠标按着时正在拖的东西。鼠标只有一个，不管从哪块屏幕按下
    enum Drag {
        case none
        case creating(start: CGPoint)
        case moving(start: CGPoint, original: CGRect)
        case resizing(handle: Int, start: CGPoint, original: CGRect)
        case movingAnnotations(index: Int, start: CGPoint, originals: [Int: Annotation], extent: CGRect, others: [CGRect])
        case resizingAnnotation(index: Int, handle: Int, original: Annotation)
        case rotatingAnnotation(index: Int, handle: CGPoint, original: Annotation)
        case drawing
        case cutting(start: CGPoint)

        /// 正在新建或调整选区，此时也显示取色放大镜
        var adjusts: Bool {
            switch self {
            case .creating, .resizing: return true
            default: return false
            }
        }
    }
    var drag = Drag.none { didSet { if oldValue.adjusts != drag.adjusts { redraw() } } }
    var isDragging: Bool { if case .none = drag { return false } else { return true } }
    var isAdjusting: Bool { drag.adjusts }

    /// 放弃正在拖的东西，还没松手的改动都不算
    func dropDrag() {
        guard isDragging else { return }
        drag = .none
        if current != nil { current = nil }
        if !previews.isEmpty { previews = [:] }
        guides = []
    }

    /// 剪掉过一条，撤销到底时可以恢复剪之前的样子
    var canRestoreCut = false

    enum RecordArea {
        case region
        case fullScreen
        /// 先进入挑选状态，单击后记下窗口
        case window(CapturableWindow?)
    }
    var recordArea = RecordArea.region
    var recordFullScreen: Bool { if case .fullScreen = recordArea { return true } else { return false } }
    var recordPicksWindow: Bool { if case .window = recordArea { return true } else { return false } }
    var recordWindow: CapturableWindow? { if case .window(let window) = recordArea { return window } else { return nil } }
    /// 整屏和窗口的范围固定，不能拖动或调整
    var recordAreaIsFixed: Bool { recordFullScreen || recordPicksWindow }
    var lastRecordSelection: CGRect?
    var hoverRect: CGRect? { didSet { if oldValue != hoverRect { redraw() } } }
    private var undoHistory: [[Annotation]] = []
    private var redoHistory: [[Annotation]] = []
    /// 主要选中的标注，样式行显示它的样式
    var selectedIndex: Int? {
        didSet {
            guard oldValue != selectedIndex else { return }
            alsoSelected = []
            redraw()
        }
    }
    /// 与主选中项一起选中的其他标注
    private var alsoSelected: Set<Int> = []
    /// 全部选中项，从下层到上层
    var selectedIndices: [Int] {
        guard let selectedIndex else { return [] }
        return alsoSelected.union([selectedIndex]).filter(annotations.indices.contains).sorted()
    }

    func select(_ indices: [Int], primary: Int? = nil) {
        selectedIndex = primary ?? indices.last
        alsoSelected = Set(indices).subtracting([selectedIndex].compactMap { $0 })
        redraw()
    }

    /// ⇧ 单击：加入或移出选中
    func toggleSelection(_ index: Int) {
        var list = selectedIndices
        if let i = list.firstIndex(of: index) { list.remove(at: i); select(list) } else { select(list + [index], primary: index) }
    }
    private(set) var revision = 0
    private var hitPaths: [CGPath]?
    private(set) var annotations: [Annotation] = [] {
        didSet {
            invalidatePendingAction()
            hitPaths = nil
            selectedIndex = nil
            revision &+= 1
            views.forEach { $0.closeTextCard() }
            redraw()
        }
    }
    /// 正在移动、缩放或旋转的标注，松手后才写入
    var previews: [Int: Annotation] = [:] { didSet { invalidatePendingAction(); redrawInside() } }
    /// 移动标注时吸附到的对齐线
    var guides: [AlignmentGuide] = [] { didSet { if oldValue != guides { redrawInside() } } }
    var visibleAnnotations: [Annotation] {
        if let index = editingTextIndex { return annotations.enumerated().compactMap { $0.offset == index ? nil : $0.element } }
        guard !previews.isEmpty else { return annotations }
        var visible = annotations
        for (index, preview) in previews where visible.indices.contains(index) { visible[index] = preview }
        return visible
    }

    /// 按着鼠标也能按快捷键导出。成图和编辑记录都要带上正在移动的标注和还没松手的这一笔。
    var outputAnnotations: [Annotation] {
        guard let current, current.isMeaningful else { return visibleAnnotations }
        return visibleAnnotations + [current]
    }

    /// 各标注可以点中的范围
    var hitBounds: [CGRect] { preparedPaths.map(\.boundingBoxOfPath) }
    private var preparedPaths: [CGPath] {
        if let hitPaths { return hitPaths }
        let paths = annotations.map(\.hitPath)
        hitPaths = paths
        return paths
    }

    func annotationIndex(at point: CGPoint) -> Int? {
        preparedPaths.lastIndex { $0.boundingBoxOfPath.contains(point) && $0.contains(point) }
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

    /// 上一次连续调整（如拖动取色盘）结束时的 revision 和标注；期间没有其他改动、改的又是同样几个标注，才并入同一步撤销
    private var continuous: (revision: Int, indices: [Int])?

    /// 修改选中的全部标注并保持选中
    func restyleSelected(continuous merges: Bool = false, _ change: (inout Annotation) -> Void) {
        guard let index = selectedIndex, annotations.indices.contains(index) else { return }
        let chosen = selectedIndices
        var next = annotations
        for i in chosen { change(&next[i]) }
        guard zip(next, annotations).contains(where: { $0.size != $1.size || $0.color != $1.color || $0.variant != $1.variant || $0.text != $1.text || $0.picture != $1.picture
            || $0.textStyle != $1.textStyle || $0.alignment != $1.alignment }) else { return }
        if merges, let continuous, continuous == (revision, chosen) { annotations = next }
        else { changeAnnotations { $0 = next } }
        continuous = merges ? (revision, chosen) : nil
        select(chosen, primary: index)
    }

    /// 松手时写入预览，移动或变形后保持选中
    func commitPreviews() {
        let moved = previews.filter { annotations.indices.contains($0.key) && $0.value.isMeaningful && !annotations[$0.key].sameShape(as: $0.value) }
        let chosen = selectedIndices, primary = selectedIndex
        previews = [:]
        guard !moved.isEmpty else { return }
        changeAnnotations { list in for (i, item) in moved { list[i] = item } }
        select(chosen, primary: primary)
    }

    var canUndo: Bool { !undoHistory.isEmpty }

    func undoAnnotationChange() {
        guard previews.isEmpty, editingTextIndex == nil, let previous = undoHistory.popLast() else { return }
        redoHistory.append(annotations)
        annotations = previous
    }

    func redoAnnotationChange() {
        guard previews.isEmpty, editingTextIndex == nil, let next = redoHistory.popLast() else { return }
        undoHistory.append(annotations)
        annotations = next
    }

    /// 复制选中的标注，错开一点放在选区内，并选中新的一份
    func duplicateSelected() { insert(selectedIndices.map { annotations[$0] }) }

    /// 复制的标注，可以粘贴到另一张截图；坐标以选区左下角为原点
    static var clipboard: [Annotation] = []
    private static var pastes = 0

    func copySelected() {
        let origin = (selection ?? unionRect).origin
        Self.clipboard = selectedIndices.map { annotations[$0].mapped(offset: CGPoint(x: -origin.x, y: -origin.y), scale: 1) }
        Self.pastes = 0
    }

    func paste() {
        guard let area = selection, !Self.clipboard.isEmpty else { return }
        var list = Self.clipboard.map { $0.mapped(offset: area.origin, scale: 1) }
        let box = Self.bounds(of: list)
        // 换了一张截图、原位置放不下时放到中间
        if !area.insetBy(dx: -1, dy: -1).contains(box) {
            list = list.map { $0.mapped(offset: CGPoint(x: area.midX - box.midX, y: area.midY - box.midY), scale: 1) }
        }
        Self.pastes += 1
        insert(list, steps: Self.pastes)
    }

    static func bounds(of list: [Annotation]) -> CGRect { list.reduce(CGRect.null) { $0.union($1.hitPath.boundingBoxOfPath) } }

    private func insert(_ list: [Annotation], steps: Int = 1) {
        guard !list.isEmpty, previews.isEmpty, editingTextIndex == nil else { return }
        let box = Self.bounds(of: list), area = selection ?? unionRect, away = CGFloat(14 * steps)
        var dx = box.maxX + away <= area.maxX ? away : -away, dy = box.minY - away >= area.minY ? -away : away
        // 放得下时不超出选区
        if box.width <= area.width { dx = min(max(dx, area.minX - box.minX), area.maxX - box.maxX) }
        if box.height <= area.height { dy = min(max(dy, area.minY - box.minY), area.maxY - box.maxY) }
        let count = annotations.count
        changeAnnotations { all in
            // 新加的编号接在已有的后面
            let last = all.filter { $0.tool == .step }.map(\.number).max() ?? 0
            for item in list {
                var copy = item.mapped(offset: CGPoint(x: dx, y: dy), scale: 1)
                if copy.tool == .step { copy.number += last }
                all.append(copy)
            }
            Self.renumber(&all)
        }
        select(Array(count..<annotations.count))
    }

    /// 补上空缺的编号，先后不变；图层可能调过，不能按图层顺序编
    nonisolated static func renumber(_ list: inout [Annotation]) {
        let steps = list.indices.filter { list[$0].tool == .step }.sorted { (list[$0].number, $0) < (list[$1].number, $1) }
        for (i, index) in steps.enumerated() { list[index].number = i + 1 }
    }

    func deleteSelected() {
        let chosen = Set(selectedIndices)
        guard !chosen.isEmpty, previews.isEmpty, editingTextIndex == nil else { return }
        changeAnnotations { list in
            list = list.indices.filter { !chosen.contains($0) }.map { list[$0] }
            Self.renumber(&list)
        }
    }

    enum Layer { case front, forward, backward, back }

    /// 调整选中标注的前后顺序，彼此之间的次序不变
    func moveSelected(_ layer: Layer) {
        let chosen = Set(selectedIndices)
        guard !chosen.isEmpty, previews.isEmpty, editingTextIndex == nil else { return }
        var order = Array(annotations.indices)
        switch layer {
        case .front: order = order.filter { !chosen.contains($0) } + order.filter(chosen.contains)
        case .back: order = order.filter(chosen.contains) + order.filter { !chosen.contains($0) }
        case .forward:
            for i in order.indices.dropLast().reversed() where chosen.contains(order[i]) && !chosen.contains(order[i + 1]) { order.swapAt(i, i + 1) }
        case .backward:
            for i in order.indices.dropFirst() where chosen.contains(order[i]) && !chosen.contains(order[i - 1]) { order.swapAt(i, i - 1) }
        }
        guard order != Array(annotations.indices) else { return }
        let primary = selectedIndex.flatMap(order.firstIndex(of:))
        changeAnnotations { list in list = order.map { list[$0] } }
        select(order.indices.filter { chosen.contains(order[$0]) }, primary: primary)
    }

    var current: Annotation? {
        didSet {
            if current != nil || oldValue != nil { invalidatePendingAction() }
            let area = selection ?? unionRect
            for view in views where view.bounds.intersects(area) { view.setNeedsDisplay(view.toView(area)) }
        }
    }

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
    var backdrop: Backdrop? { didSet { if oldValue != backdrop { invalidatePendingAction() } } }

    /// 载入已有的标注，不计入撤销；undo 为换底图之前留下的撤销步骤
    func load(_ list: [Annotation], undo: [[Annotation]] = []) {
        annotations = list
        undoHistory = undo
        redoHistory.removeAll()
    }

    /// 还能撤销的各步，换算到另一套坐标，换底图时带过去
    func undoSteps(_ change: (Annotation) -> Annotation) -> [[Annotation]] { undoHistory.map { $0.map(change) } }

    func add(_ view: SelectionView) { views.append(view) }

    func detachViews() {
        pendingAction = nil
        cancelTranslation()
        lineSearch = nil
        picker.stop()
        messageTask?.cancel()
        card = nil
        views.removeAll()
    }

    func redraw() { views.forEach { $0.updateMagnifier(); $0.needsDisplay = true } }

    /// 只有选区里面的画面变了
    private func redrawInside() {
        guard let selection else { redraw(); return }
        views.forEach { $0.updateMagnifier(); $0.redrawSelection(from: selection, to: selection) }
    }

    /// 所有屏幕的外接矩形，供选区跨屏移动和调整
    var unionRect: CGRect { views.reduce(CGRect.null) { $0.union($1.imageRect) } }

    func view(containing p: CGPoint) -> SelectionView? {
        // 鼠标顶到最上沿时正好落在上边界，见 NSScreen.hasMouse
        views.first { NSMouseInRect(p, $0.bounds, false) } ?? views.first { $0.bounds.contains(p) }
    }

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

    /// 退掉一层：剪取、贴纸面板、卡片。都没有时返回 false，由调用方退出截图
    func closeTextCard() -> Bool {
        if isCutting { begin(.arranging); refreshBars(); return true }
        if let view = views.first(where: \.hasStampPicker) { view.closeStampPicker(); return true }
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
