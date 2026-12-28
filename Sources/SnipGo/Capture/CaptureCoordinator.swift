import AppKit
import ScreenCaptureKit
import SnipCore

/// 截图快捷键的后续动作
enum CaptureIntent {
    case select
    case scroll        // 选好区域直接开始长截图
    case recognize     // 选好区域直接提取文字
    case fullScreen    // 不选区域，复制鼠标所在的整个屏幕
    case currentWindow // 不选区域，复制当前应用最前面的窗口
    case repeatLast    // 恢复上次的选区
    case livePin       // 选窗口，贴出它的实时画面
    case liveTranslate // 选区域，持续翻译里面的文字
}

/// 截图 / 录屏选区流程的调度中心
@MainActor
final class CaptureCoordinator: SelectionViewDelegate {
    static let shared = CaptureCoordinator()

    static let activityChanged = Notification.Name("SnipGo.captureActivityChanged")
    private(set) var isActive = false {
        didSet { NotificationCenter.default.post(name: Self.activityChanged, object: self) }
    }
    var isPreparingSelection: Bool { isActive && overlays.isEmpty }
    private var snapshotTask: Task<Void, Never>?
    private var overlays: [OverlayWindow] = []
    private var contents: [OverlayContentView] = []
    private var previousApp: NSRunningApplication?
    private var scrollSession: ScrollCaptureSession?
    private var isOutputInProgress = false
    /// 正在往剪贴板放的上一张。这时可以开始下一张，画面当场冻结，但等它放完才交给用户操作，剪贴板里总是最后一次的结果
    private var delivery: Task<Void, Never>?
    private var deliveries = 0
    private var mode: CaptureMode = .screenshot
    private var canvas: CaptureCanvas?
    private var intent = CaptureIntent.select
    /// 每次剪掉一条之前的样子，供撤销
    private var beforeCuts: [BeforeCut] = []
    /// 测试时用来代替真实截屏，不需要录屏权限
    var takeScreens: (() async throws -> [ScreenSnapshot])?

    /// 遮罩铺在哪些显示器上
    private var usedScreens: [ScreenPlace] = []
    private var screensTask: Task<Void, Never>?

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
    }

    private func screensChanged() {
        guard !overlays.isEmpty else { return }
        screensTask?.cancel()
        screensTask = Task {
            // 插拔、唤醒时会连着变好几次，停下来再看；正在拖动、开着菜单或对话框时等用户做完
            repeat {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            } while canvas?.pendingTranslation != nil || NSEvent.pressedMouseButtons != 0 ||
                NSApp.modalWindow != nil || RunLoop.main.currentMode == .eventTracking
            adapt(to: NSScreen.screens.map(ScreenPlace.init))
        }
    }

    /// 遮罩所在的显示器没了或变了位置、大小，遮罩就对不上了。画过标注的换到现有的屏幕上接着改，没有的退出截图
    func adapt(to screens: [ScreenPlace]) {
        guard !overlays.isEmpty, !screens.isEmpty, !usedScreens.allSatisfy(screens.contains), scrollSession == nil, !isOutputInProgress, let canvas else { return }
        AnnotationColorPicker.shared.close()
        canvas.commitPendingText()
        let worked = canvas.isEditing || !canvas.annotations.isEmpty || canvas.backdrop != nil || canvas.translation != nil || canvas.views.contains(where: \.hasTextCard)
        if canvas.isEditing, canvas.selection == nil { canvas.selection = canvas.unionRect }
        guard worked else {
            cancel()
            CopyToast.show("显示器有变化，已退出截图", success: false, near: NSEvent.mouseLocation)
            return
        }
        guard let view = canvas.views.first, let sel = canvas.selection, let base = view.renderResult(annotated: false), keepLastCut(in: view) else { return }
        let zoom = view.snapshot.zoom, size = CGSize(width: sel.width / zoom, height: sel.height / zoom)
        let annotations = canvas.annotations.map { $0.mapped(offset: CGPoint(x: -sel.minX, y: -sel.minY), scale: 1 / zoom) }
        let undo = canvas.undoSteps { $0.mapped(offset: CGPoint(x: -sel.minX, y: -sel.minY), scale: 1 / zoom) }
        reopen(EditSource(base: base, record: EditRecord(size: size, annotations: annotations, backdrop: canvas.backdrop)), undo: undo)
        self.canvas?.flash("显示器有变化，在这里接着改")
    }

    func start(mode: CaptureMode, intent: CaptureIntent = .select, delay: Int = 0) {
        guard !isActive, !isOutputInProgress else { return }
        // 全屏和当前窗口不铺遮罩，不受对话框影响
        guard intent == .fullScreen || intent == .currentWindow || !Self.dialogIsOpen() else { return }
        guard takeScreens != nil || Permissions.ensureScreenCapture() else { return }
        ScreenRuler.current?.close()
        RecentCaptures.shared.dismissThumbnail()
        isActive = true
        self.mode = mode
        self.intent = intent
        rememberFrontApp()

        snapshotTask = Task { @MainActor in
            do {
                if delay > 0 {
                    try await CaptureCountdown.run(seconds: delay)
                    rememberFrontApp()
                }
                let windows = ScreenSnapshotter.orderedWindows()
                if intent == .currentWindow {
                    let result = try await Self.captureWindow(Self.currentWindow(windows, front: previousApp?.processIdentifier), style: AppSettings.windowStyle)
                    await delivery?.value
                    guard !Task.isCancelled else { return }
                    self.isActive = false
                    self.deliver(result.image, pointSize: result.size)
                    return
                }
                let snapshots = try await (takeScreens ?? ScreenSnapshotter.captureAll)()
                await delivery?.value
                guard !Task.isCancelled else { return }
                guard !snapshots.isEmpty else { throw NSError(domain: "SnipGo", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可用的显示器"]) }
                if intent == .fullScreen {
                    let mouse = NSEvent.mouseLocation
                    let shot = snapshots.first { $0.screen.hasMouse(at: mouse) } ?? snapshots[0]
                    self.isActive = false
                    self.deliver(shot.image, pointSize: shot.screen.frame.size)
                    return
                }
                self.present(snapshots, windows: windows)
            } catch {
                guard !Task.isCancelled else { return }
                self.isActive = false
                Self.showError("截屏失败", error)
            }
        }
    }

    /// 当前应用最前面的窗口；它没有窗口时取屏幕上最前面的
    static func currentWindow(_ windows: [CapturableWindow], front: pid_t?) -> CapturableWindow? {
        windows.first { $0.pid == front } ?? windows.first
    }

    /// 单独截取一个窗口，被其他窗口挡住也完整；圆角和阴影与单击窗口截图一致
    static func captureWindow(_ window: CapturableWindow?, style: WindowStyle) async throws -> (image: CGImage, size: NSSize) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let window, let target = content.windows.first(where: { $0.windowID == window.id }) else {
            throw NSError(domain: "SnipGo", code: 5, userInfo: [NSLocalizedDescriptionKey: "没有可以截取的窗口。"])
        }
        let filter = SCContentFilter(desktopIndependentWindow: target), config = SCStreamConfiguration(), scale = CGFloat(filter.pointPixelScale)
        let size = NSSize(width: target.frame.width, height: target.frame.height)
        config.width = Int((size.width * scale).rounded())
        config.height = Int((size.height * scale).rounded())
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = style == .plain
        config.captureResolution = .best
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard style != .plain, let mask = WindowShape.mask(from: image) else { return (image, size) }
        return WindowShape.apply(mask, windowRect: CGRect(origin: .zero, size: size), to: image, pointSize: size, style: style) ?? (image, size)
    }

    /// 有对话框开着时，其他窗口收不到鼠标，铺上遮罩会点不动；把对话框提到前面并提示
    static func dialogIsOpen() -> Bool {
        guard let dialog = NSApp.modalWindow else { return false }
        NSApp.activate(ignoringOtherApps: true)
        dialog.makeKeyAndOrderFront(nil)
        CopyToast.show("请先处理 SnipGo 打开的对话框", success: false, near: NSEvent.mouseLocation)
        return true
    }

    private func rememberFrontApp() {
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        AppSettings.captureApp = previousApp?.localizedName
    }

    /// 重新打开一张历史截图，标注都可以接着改
    func edit(_ file: CaptureFile) { edit { await ImageOutput.editable(file) } }

    /// 标注磁盘上已有的图片；原文件不会改动，结果按截图保存
    func edit(imageAt url: URL) {
        edit {
            await Task.detached(priority: .userInitiated) {
                FileOpener.load(url).map { EditSource(base: $0.image, record: EditRecord(size: $0.size, annotations: [], backdrop: nil)) }
            }.value
        }
    }

    private func edit(_ load: @escaping @MainActor () async -> EditSource?) {
        guard !isActive, !isOutputInProgress, deliveries == 0, !Self.dialogIsOpen() else { return }
        ScreenRuler.current?.close()
        RecentCaptures.shared.dismissThumbnail()
        isActive = true
        mode = .screenshot
        intent = .select
        rememberFrontApp()
        snapshotTask = Task { @MainActor in
            let source = await load()
            guard !Task.isCancelled else { return }
            guard let source else {
                isActive = false
                CopyToast.show("无法打开这张图片", success: false, near: NSEvent.mouseLocation)
                return
            }
            guard let screen = Self.mouseScreen else { isActive = false; return }
            presentEditor(source, on: screen)
        }
    }

    /// 鼠标所在的屏幕；合盖、插拔显示器的瞬间可能一块都没有
    private static var mouseScreen: NSScreen? {
        NSScreen.with(NSEvent.mouseLocation) ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// 图片在屏幕上的显示范围：四周留出工具栏，放不下时缩小；原点对齐像素，导出时不重采样
    static func editorArea(image: CGSize, size: CGSize, visible: CGRect) -> (area: CGRect, zoom: CGFloat) {
        let room = CGSize(width: max(200, visible.width - 80), height: max(200, visible.height - 210))
        let size = CGSize(width: size.width >= 1 ? size.width : max(1, image.width), height: size.height >= 1 ? size.height : max(1, image.height))   // 编辑记录损坏时尺寸可能是 0
        let zoom = min(1, room.width / size.width, room.height / size.height)
        let density = image.width / (size.width * zoom)
        let shown = CGSize(width: image.width / density, height: image.height / density)
        let x = visible.midX - shown.width / 2, y = visible.midY - shown.height / 2 + 40
        return (CGRect(x: (x * density).rounded() / density, y: (y * density).rounded() / density, width: shown.width, height: shown.height), zoom)
    }

    /// 剪掉选区中间的一条，在编辑界面里接着改
    private func cut(_ strip: StripCut, in view: SelectionView) {
        guard let canvas, let sel = view.selection, let base = view.renderResult(annotated: false) else { return }
        let zoom = view.snapshot.zoom, size = CGSize(width: sel.width / zoom, height: sel.height / zoom)
        let annotations = canvas.annotations.map { $0.mapped(offset: CGPoint(x: -sel.minX, y: -sel.minY), scale: 1 / zoom) }
        var original = strip
        original.low /= zoom
        original.high /= zoom
        guard let result = original.apply(to: base, size: size) else { canvas.flash("这一条剪不了，请换个范围"); return }
        guard keepLastCut(in: view), var before = BeforeCut(base, pixels: result.pixels, rows: strip.rows, record: EditRecord(size: size, annotations: annotations, backdrop: nil))
        else { canvas.flash("这一条剪不了，请换个范围"); return }
        before.undo = canvas.undoSteps { $0.mapped(offset: CGPoint(x: -sel.minX, y: -sel.minY), scale: 1 / zoom) }
        beforeCuts.append(before)
        if beforeCuts.count > 10 { beforeCuts.removeFirst() }
        reopen(EditSource(base: result.image, record: EditRecord(size: result.size, annotations: result.cut.shift(annotations), backdrop: nil)))
    }

    /// 上一次剪完之后又裁过选区或盖了译文，换底图后就拼不回去了，先留整张
    private func keepLastCut(in view: SelectionView) -> Bool {
        guard let last = beforeCuts.last, view.selection != view.imageRect || view.canvas.translation != nil else { return true }
        guard let whole = last.whole(after: view.snapshot.image) else { return false }
        beforeCuts[beforeCuts.count - 1] = whole
        return true
    }

    /// 换一张底图继续编辑：先铺好新的再撤下旧的，中间不露出桌面。undo 为换图之前还能撤销的各步，坐标与 source 一致
    private func reopen(_ source: EditSource, undo: [[Annotation]] = []) {
        guard let screen = Self.mouseScreen else { return }   // 原来的画面还在，屏幕回来后接着改
        let old = overlays, oldCanvas = canvas
        overlays.removeAll()
        contents.removeAll()
        intent = .select
        presentEditor(source, on: screen, undo: undo)
        canvas?.canRestoreCut = !beforeCuts.isEmpty
        canvas?.refreshBars()
        old.forEach { $0.orderOut(nil); $0.close() }
        oldCanvas?.detachViews()
    }

    private func presentEditor(_ source: EditSource, on screen: NSScreen, undo: [[Annotation]] = []) {
        let (area, zoom) = Self.editorArea(image: CGSize(width: source.base.width, height: source.base.height), size: source.record.size, visible: screen.visibleFrame)
        let canvas = CaptureCanvas(mode: .screenshot)
        canvas.isShaped = source.base.hasTransparentCorner
        show([ScreenSnapshot(screen: screen, image: source.base, area: area, zoom: zoom)], on: canvas)
        canvas.selection = area
        func placed(_ list: [Annotation]) -> [Annotation] { list.map { $0.mapped(offset: .zero, scale: zoom).mapped(offset: area.origin, scale: 1) } }
        canvas.load(placed(source.record.annotations), undo: undo.map(placed))
        if let backdrop = source.record.backdrop {
            Backdrop.saved = backdrop
            contents.first?.selectionView.toggleBackdrop()
        }
        canvas.refreshBars()
    }

    private func present(_ snapshots: [ScreenSnapshot], windows: [CapturableWindow]) {
        // 所有屏幕共享一个画布：选区可跨屏移动，跨屏选区导出为一张图
        let canvas = CaptureCanvas(mode: mode, windows: windows)
        switch intent {
        case .scroll: canvas.hint = "拖拽选择要长截图的区域，松开后开始 · 单击选择窗口 · Esc 取消"
        case .recognize: canvas.hint = "拖拽选择要提取文字的区域 · 单击选择窗口 · Esc 取消"
        case .livePin: canvas.hint = "单击要实时贴出的窗口，或在窗口里拖出一块区域 · Esc 取消"
        case .liveTranslate: canvas.hint = "拖拽选择要持续翻译的区域 · 单击选择窗口 · Esc 取消"
        default: break
        }
        let key = show(snapshots, on: canvas)
        // 鼠标还没动也先标出它下面的窗口，直接单击就能选中
        if mode == .screenshot, let p = canvas.cursor { canvas.view(containing: p)?.updateHover(at: p) }
        // 每次唤起录屏，都在鼠标所在屏幕初始化选区。
        if mode == .record, let v = key {
            selectionViewDidBegin(v)
            v.preselectDefaultRecordRegion(last: AppSettings.lastRecording)
        }
        if intent == .repeatLast, let v = contents.first?.selectionView {
            if let last = AppSettings.lastSelection, v.restore(last) { return }
            canvas.flash("没有可用的上次区域，请重新选择")
        }
    }

    /// 铺好遮罩窗口，返回鼠标所在屏幕的选区视图
    @discardableResult
    private func show(_ snapshots: [ScreenSnapshot], on canvas: CaptureCanvas) -> SelectionView? {
        let mouse = NSEvent.mouseLocation
        var keyWindow: OverlayWindow?
        self.canvas = canvas
        usedScreens = snapshots.map { ScreenPlace($0.screen) }
        for snap in snapshots {
            let w = OverlayWindow(screen: snap.screen)
            let content = OverlayContentView(snapshot: snap, canvas: canvas)
            content.selectionView.delegate = self
            w.contentView = content
            overlays.append(w)
            contents.append(content)
            w.orderFrontRegardless()
            if snap.screen.hasMouse(at: mouse) { keyWindow = w }
        }
        NSApp.activate(ignoringOtherApps: true)
        let kw = keyWindow ?? overlays.first
        kw?.makeKeyAndOrderFront(nil)
        if let v = (kw?.contentView as? OverlayContentView)?.selectionView {
            kw?.makeFirstResponder(v)
        }
        NotificationCenter.default.post(name: Self.activityChanged, object: self)
        NSCursor.crosshair.set()

        return (kw?.contentView as? OverlayContentView)?.selectionView
    }

    /// 关闭识别 / 翻译结果卡片；没有卡片时返回 false
    func closeTextCard() -> Bool { canvas?.closeTextCard() ?? false }

    func cancel() {
        guard !isOutputInProgress else { return }
        scrollSession?.cancel()
        scrollSession = nil
        finish()
    }

    private func finish() {
        snapshotTask?.cancel()
        snapshotTask = nil
        screensTask?.cancel()
        screensTask = nil
        AnnotationColorPicker.shared.close()
        if mode == .screenshot, let canvas, !canvas.isEditing, let selection = canvas.selection { AppSettings.lastSelection = selection }
        overlays.forEach { $0.orderOut(nil) }
        overlays.forEach { $0.close() }
        overlays.removeAll()
        canvas?.detachViews()
        contents.removeAll()
        canvas = nil
        beforeCuts.removeAll()
        isActive = false
        NSCursor.arrow.set()
        restoreFocus()
    }

    /// 把焦点还给之前的应用；测试时替换
    var activate: (NSRunningApplication) -> Void = { $0.activate() }

    func restoreFocus() {
        if let app = previousApp {
            // 原来在用别的应用，就算 SnipGo 还开着钉图、设置或剪辑窗口也要还回去，否则截完图键盘还在 SnipGo 手里
            activate(app)
        } else if !Self.hasOwnWindows {
            // 录屏、钉图和屏幕翻译还浮在桌面上时只让出焦点，隐藏应用会把它们一起收走
            let floats = RecordingSession.isRecording || LiveTranslation.current != nil || NSApp.windows.contains { $0.isVisible && ($0 is PinWindow || $0 is LivePinPanel) }
            if floats { NSApp.deactivate() } else { NSApp.hide(nil) }
        }
        previousApp = nil
    }

    /// 设置、剪辑这类要用键盘的窗口。遮罩、提示和钉图只是浮在上面，不算
    private static var hasOwnWindows: Bool {
        NSApp.windows.contains { window in
            window.isVisible && window.className != "NSStatusBarWindow" && !(window is OverlayWindow || window is RecordingBoundary || window is FloatingPanel
                || window is RecentThumbnailPanel || window is PinWindow || window is LivePinPanel)
        }
    }

    // MARK: - SelectionViewDelegate

    func selectionViewDidBegin(_ view: SelectionView) {
        if let w = view.window, !w.isKeyWindow {
            w.makeKeyAndOrderFront(nil)
        }
        view.window?.makeFirstResponder(view)
    }

    func selectionViewDidSelect(_ view: SelectionView) {
        let next = intent
        intent = .select   // 只对第一次选区生效，之后按普通截图操作
        switch next {
        case .scroll: startScroll(view)
        case .livePin:
            guard let canvas, let sel = canvas.selection else { return }
            guard let window = canvas.windowForSelection else {
                canvas.selection = nil
                intent = .livePin
                canvas.flash("这里没有窗口，请重新选择")
                return
            }
            finish()
            LiveWindowPin.open(window, region: sel)
        case .liveTranslate:
            guard let canvas, let sel = canvas.selection else { return }
            guard let owner = canvas.singleScreenView(for: sel) else {
                canvas.selection = nil
                intent = .liveTranslate
                canvas.flash("请把区域放在同一块屏幕内")
                return
            }
            let screen = owner.snapshot.screen
            finish()
            LiveTranslation.open(region: sel, on: screen)
        case .recognize:
            if AppSettings.recognizeCopies {
                view.canvas.whenTranslationReady { [weak self, weak view] in
                    if let view { self?.recognizeAndCopy(view) }
                }
            } else { canvas?.barOwner?.recognizeText() }
        default: break
        }
    }

    /// 撤下选区前先取好的画面和标注
    private struct Shot: @unchecked Sendable {
        let image: CGImage
        /// 没有标注的底图，只在有标注或背景时保留，供历史记录继续编辑
        let base: CGImage?
        let size: NSSize
        let selection: CGRect
        let annotations: [Annotation]
        let backdrop: Backdrop?
        let canvas: CaptureCanvas
    }

    private typealias Output = (image: CGImage, size: NSSize, edit: EditSource?)

    private func takeShot(_ view: SelectionView) -> Shot? {
        guard let canvas, let image = view.renderResult(), let sel = view.selection else { return nil }
        let zoom = view.snapshot.zoom
        let annotations = canvas.outputAnnotations.map { $0.mapped(offset: CGPoint(x: -sel.minX, y: -sel.minY), scale: 1 / zoom) }
        let base = annotations.isEmpty && canvas.backdrop == nil ? nil : view.renderResult(annotated: false)
        return Shot(image: image, base: base, size: NSSize(width: sel.width / zoom, height: sel.height / zoom), selection: sel,
                    annotations: annotations, backdrop: canvas.backdrop, canvas: canvas)
    }

    /// 单击窗口得到的选区按偏好设置裁出圆角、加阴影，再按需加上背景
    private func finished(_ shot: Shot, forPin: Bool = false) async -> Output {
        let shape = await shot.canvas.windowShape()
        let style = shot.backdrop == nil ? AppSettings.windowStyle : .rounded   // 有背景时由背景统一加阴影
        let isShaped = shape != nil || shot.canvas.isShaped
        // 整屏大小的阴影、背景和缩放要几百毫秒，不能占着主线程
        return await Task.detached(priority: .userInitiated) {
            Self.compose(shot, shape: shape, style: style, isShaped: isShaped, forPin: forPin)
        }.value
    }

    nonisolated private static func compose(_ shot: Shot, shape: (rect: CGRect, mask: CGImage)?, style: WindowStyle, isShaped: Bool, forPin: Bool) -> Output {
        func shaped(_ image: CGImage) -> (image: CGImage, size: NSSize) {
            guard let shape else { return (image, shot.size) }
            let rect = shape.rect.offsetBy(dx: -shot.selection.minX, dy: -shot.selection.minY)
            return WindowShape.apply(shape.mask, windowRect: rect, to: image, pointSize: shot.size, style: style) ?? (image, shot.size)
        }
        let (image, size) = shaped(shot.image)
        let edit = shot.base.map { base -> EditSource in
            let (base, baseSize) = shaped(base)
            let inset = (baseSize.width - shot.size.width) / 2   // 阴影占去的边距
            return EditSource(base: base, record: EditRecord(size: baseSize, annotations: shot.annotations.map {
                $0.mapped(offset: CGPoint(x: inset, y: inset), scale: 1)
            }, backdrop: shot.backdrop))
        }
        let output = renderOutput(image, size: size, backdrop: shot.backdrop, isShaped: isShaped, forPin: forPin)
        return (output.image, output.size, edit)
    }

    nonisolated static func renderOutput(_ image: CGImage, size: NSSize, backdrop: Backdrop?, isShaped: Bool, forPin: Bool) -> (image: CGImage, size: NSSize) {
        let (image, size) = backdrop?.render(image, size: size, shaped: isShaped) ?? (image, size)
        // 带背景的钉图也保留原像素，复制和保存时再读取当时的输出设置。
        return (forPin ? image : scaled(image, size: size), size)
    }

    /// 偏好设置要求时把 Retina 截图缩小到 1 倍；历史记录里的底图仍是原尺寸
    nonisolated static func scaled(_ image: CGImage, size: NSSize) -> CGImage {
        let scale = size.width / CGFloat(max(image.width, 1))
        guard AppSettings.saveAt1x, scale < 0.99 else { return image }
        return AnnotationRenderer.resized(image, scale: scale) ?? image
    }

    /// 复制到剪贴板，按偏好设置同时存文件。`content` 在后台准备最终图片，`toast` 在真正放进剪贴板之后才提示。
    private func deliver(toast: String? = nil, _ content: @escaping @MainActor () async -> Output) {
        // 第一次保存要弹窗选位置，这时不接受下一张
        let asks = AppSettings.saveOnCopy && SaveLocationGuide.isNeeded
        if asks { isOutputInProgress = true }
        let previous = delivery, prefix = AppSettings.filePrefix   // 开始下一张后，前缀里的应用名会变
        deliveries += 1
        delivery = Task {
            defer {
                deliveries -= 1
                if asks { isOutputInProgress = false }
            }
            await previous?.value
            let (image, size, edit) = await content()
            let file = try? await ImageOutput.prepare(image, pointSize: size)
            do {
                try await ImageOutput.copy(image, pointSize: size, prepared: file)
                // 下一张可能正在截屏，缩略图不能进画面
                outputSucceeded(file, edit: edit, showsThumbnail: !isActive)
                if let toast, !isActive { CopyToast.show(toast, near: NSEvent.mouseLocation) }
            } catch {
                if let file { RecentCaptures.shared.add(file, edit: edit, showsThumbnail: !isActive) }
                Self.showError("复制失败", error)
                return
            }
            await saveAfterCopy(image, pointSize: size, file: file, prefix: prefix)
        }
    }

    private func deliver(_ image: CGImage, pointSize: NSSize, toast: String? = nil) {
        deliver(toast: toast) { (await Task.detached(priority: .userInitiated) { Self.scaled(image, size: pointSize) }.value, pointSize, nil) }
    }

    private func saveAfterCopy(_ image: CGImage, pointSize: NSSize, file: CaptureFile?,
                               format: ImageFormat = AppSettings.imageFormat, prefix: String = AppSettings.filePrefix) async {
        guard AppSettings.saveOnCopy else { return }
        SaveLocationGuide.runIfNeeded()
        do {
            _ = try await ImageOutput.save(image, pointSize: pointSize, prepared: file, directory: AppSettings.outputDirectory, format: format, prefix: prefix)
        } catch {
            Self.showError("已复制到剪贴板，但保存文件失败", error)
        }
    }

    func selectionView(_ view: SelectionView, perform command: ToolbarCommand) {
        guard !isOutputInProgress else { return }
        if let session = scrollSession {
            switch command {
            case .copy: session.finish(.copy)
            case .save: session.finish(.save)
            case .pin: session.finish(.pin)
            case .cancel: cancel()
            default: break
            }
            return
        }
        if case .cancel = command { cancel(); return }
        let editing: Bool
        switch command {
        case .cutStrip, .restoreCut: editing = true
        default: editing = false
        }
        view.canvas.whenTranslationReady(editing: editing) { [weak self, weak view] in
            guard let self, let view, self.canvas === view.canvas, !self.isOutputInProgress else { return }
            self.perform(command, in: view)
        }
    }

    private func perform(_ command: ToolbarCommand, in view: SelectionView) {
        switch command {
        case .copy:
            guard let shot = takeShot(view) else { return }
            finish()
            deliver { await self.finished(shot) }
        case .save:
            guard let canvas, let shot = takeShot(view) else { return }
            let needsGuide = SaveLocationGuide.isNeeded
            isOutputInProgress = true
            if needsGuide { finish() }
            else { canvas.flash("正在保存截图…") }
            Task {
                defer { isOutputInProgress = false }
                let (img, size, edit) = await finished(shot)
                if needsGuide { SaveLocationGuide.runIfNeeded() }
                let file = try? await ImageOutput.prepare(img, pointSize: size)
                let directory = AppSettings.outputDirectory
                do {
                    let url = try await ImageOutput.save(img, pointSize: size, prepared: file, directory: directory)
                    outputSucceeded(file, edit: edit)
                    if !needsGuide { finish() }
                    if let done = SavedCopy.apply(url) { CopyToast.show(done, near: NSEvent.mouseLocation) }
                } catch {
                    if needsGuide, let file { RecentCaptures.shared.add(file, edit: edit) }
                    Self.showError("保存失败", error, level: .screenSaver)
                }
            }
        case .pin:
            guard let shot = takeShot(view) else { return }
            finish()
            let sel = shot.selection   // 选区已是全局坐标
            guard let backdrop = shot.backdrop else {
                // 钉在原处，保持画面原样，不裁窗口圆角
                let edit = shot.base.map { EditSource(base: $0, record: EditRecord(size: shot.size, annotations: shot.annotations, backdrop: nil)) }
                PinManager.pin(shot.image, frame: sel, pointSize: shot.size, edit: edit)
                return
            }
            let pending = RecentCaptures.shared.pendingPins
            isOutputInProgress = true
            Task {
                defer { isOutputInProgress = false }
                let (image, size, edit) = await finished(shot, forPin: true)
                let content = backdrop.layout(for: shot.size).content
                // 合成背景期间清空过历史，仍然显示钉图，但不把旧内容重新写回。
                let frame = CGRect(origin: CGPoint(x: sel.minX - content.minX, y: sel.minY - content.minY), size: size)
                PinManager.pin(image, frame: frame, pointSize: size, remember: pending === RecentCaptures.shared.pendingPins, edit: edit)
            }
        case .cutout:
            guard let canvas, let image = view.renderResult(), let sel = view.selection else { return }
            let size = CGSize(width: sel.width / view.snapshot.zoom, height: sel.height / view.snapshot.zoom)
            isOutputInProgress = true
            Task {
                let subject = try? await ImageCompose.cutout(image)
                isOutputInProgress = false
                guard self.canvas === canvas else { return }
                guard let subject else { canvas.flash("没有识别到主体，换个范围再试"); return }
                finish()
                let scale = size.width / CGFloat(image.width)
                deliver(subject, pointSize: NSSize(width: CGFloat(subject.width) * scale, height: CGFloat(subject.height) * scale), toast: "已抠图并复制")
            }
        case .cutStrip(let strip): cut(strip, in: view)
        case .restoreCut:
            guard let last = beforeCuts.last, let base = last.image(after: view.snapshot.image) else { return }
            beforeCuts.removeLast()
            reopen(EditSource(base: base, record: last.record), undo: last.undo)
        case .scroll:
            startScroll(view)
        case .startRecord:
            startRecording()
        default:
            break
        }
    }

    // MARK: - 长图

    private func startScroll(_ view: SelectionView) {
        guard let sel = view.selection, sel.height >= 40, sel.width >= 40 else { NSSound.beep(); return }
        // 长截图按显示器采帧，选区必须在同一块屏幕内
        guard let owner = canvas?.singleScreenView(for: sel) else {
            NSSound.beep()
            canvas?.flash("长截图不支持跨屏选区，请把选区放在同一块屏幕内")
            return
        }
        let view = owner
        let local = sel.offsetBy(dx: -view.bounds.minX, dy: -view.bounds.minY)
        for c in contents {
            c.showFrozenImage(false)
            c.selectionView.enterScrollingMode()
        }
        overlays.forEach { $0.ignoresMouseEvents = true }
        let session = ScrollCaptureSession(snapshot: view.snapshot, selection: local)
        session.onFinish = { [weak self] image, action, scale in
            guard let self else { return }
            self.scrollSession = nil
            self.isOutputInProgress = action == .copy || action == .save
            self.finish()
            guard action != .cancel, let image else {
                self.isOutputInProgress = false
                if action != .cancel {
                    Self.showError("无法合成长截图", NSError(domain: "SnipGo", code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "没有可用的长截图，请重新开始采集。"]))
                }
                return
            }
            let pointSize = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
            if action == .pin {
                PinManager.pin(image, frame: sel, pointSize: pointSize, lossless: true)
            } else {
                Task {
                    defer { self.isOutputInProgress = false }
                    await self.completeLongCapture(image, pointSize: pointSize, action: action)
                }
            }
        }
        scrollSession = session
        session.start()
    }

    private func completeLongCapture(_ image: CGImage, pointSize: NSSize, action: ScrollFinishAction) async {
        if action == .save { SaveLocationGuide.runIfNeeded() }
        let file = try? await ImageOutput.prepare(image, pointSize: pointSize)
        var directory = AppSettings.outputDirectory
        var shouldCopy = action == .copy
        while true {
            do {
                if shouldCopy {
                    try await ImageOutput.copy(image, pointSize: pointSize, prepared: file)
                    outputSucceeded(file)
                    await saveAfterCopy(image, pointSize: pointSize, file: file, format: .png)
                } else {
                    let url = try await ImageOutput.save(image, pointSize: pointSize, prepared: file,
                                                         directory: directory, format: .png)
                    outputSucceeded(file)
                    if let done = SavedCopy.apply(url) { CopyToast.show(done, near: NSEvent.mouseLocation) }
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                return
            } catch {
                let title = shouldCopy ? "无法复制长截图" : "无法保存长截图"
                let detail = shouldCopy ? error.localizedDescription
                    : "无法写入 \(directory.path)。\n\(error.localizedDescription)"
                switch recoverLongCapture(title: title, detail: detail, directory: directory) {
                case .save(let nextDirectory):
                    directory = nextDirectory
                    shouldCopy = false
                case .copy:
                    shouldCopy = true
                case .discard:
                    return
                }
            }
        }
    }

    private enum LongCaptureRecovery {
        case save(URL)
        case copy
        case discard
    }

    private func recoverLongCapture(title: String, detail: String, directory: URL) -> LongCaptureRecovery {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = "\(detail)\n\n长截图仍保留。你可以换一个文件夹保存，也可以复制到剪贴板。"
        alert.addButton(withTitle: "选择其他文件夹…")
        alert.addButton(withTitle: "复制长截图")
        alert.addButton(withTitle: "丢弃长截图").keyEquivalent = ""
        alert.layout()
        alert.window.level = .screenSaver
        while true {
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if let chosen = SaveLocationGuide.chooseDirectory(startingAt: directory) { return .save(chosen) }
            case .alertSecondButtonReturn:
                return .copy
            case .alertThirdButtonReturn:
                return .discard
            default:
                break
            }
        }
    }

    /// 识别选区里的文字和二维码，直接放进剪贴板
    private func recognizeAndCopy(_ view: SelectionView) {
        guard let image = view.renderResult() else { return }
        let point = NSEvent.mouseLocation
        finish()
        isOutputInProgress = true
        Task {
            defer { isOutputInProgress = false }
            async let codes = TextRecognizer.codes(in: image)
            let text = (try? await TextRecognizer.recognize(image)).map(TextLayout.compose) ?? ""
            let result = ([text] + (await codes)).filter { !$0.isEmpty }.joined(separator: "\n")
            guard !result.isEmpty else { CopyToast.show("没有识别到文字", success: false, near: point); return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(result, forType: .string)
            CopyToast.show("已复制 \(result.filter { !$0.isWhitespace }.count) 个字", near: point)
        }
    }

    private func outputSucceeded(_ file: CaptureFile?, edit: EditSource? = nil, showsThumbnail: Bool = true) {
        if let file { RecentCaptures.shared.add(file, edit: edit, showsThumbnail: showsThumbnail) }
        ImageOutput.playCaptureSound()
    }

    // MARK: - 录屏

    private func startRecording() {
        guard let canvas else { return }
        guard let target = canvas.recordingTarget else {
            canvas.flash("请将录屏选区移到屏幕内")
            return
        }
        if let window = canvas.recordWindow {
            RecordingSession.start(snapshot: target.view.snapshot, rect: target.localRect, window: window)
            finish()
            return
        }
        AppSettings.lastRecording = canvas.recordFullScreen ? .full : .region(target.localRect)
        // 先铺好实时蒙层，再撤下冻结的选区窗口，切换过程中保持选区外变暗。
        RecordingSession.start(snapshot: target.view.snapshot, rect: target.localRect)
        finish()
    }

    static func showError(_ title: String, _ error: Error, level: NSWindow.Level? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        if let level {
            alert.layout()
            alert.window.level = level
        }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
