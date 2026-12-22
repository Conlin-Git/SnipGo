import AppKit
import ScreenCaptureKit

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
    private var mode: CaptureMode = .screenshot
    private var canvas: CaptureCanvas?

    func start(mode: CaptureMode) {
        guard !isActive, !isOutputInProgress else { return }
        guard Permissions.ensureScreenCapture() else { return }
        RecentCaptures.shared.dismissThumbnail()
        isActive = true
        self.mode = mode
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front

        snapshotTask = Task { @MainActor in
            do {
                async let captured = ScreenSnapshotter.captureAll()
                let windows = ScreenSnapshotter.orderedWindowRects()
                let snapshots = try await captured
                guard !Task.isCancelled else { return }
                guard !snapshots.isEmpty else { throw NSError(domain: "SnipGo", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可用的显示器"]) }
                self.present(snapshots, windows: windows)
            } catch {
                guard !Task.isCancelled else { return }
                self.isActive = false
                Self.showError("截屏失败", error)
            }
        }
    }

    private func present(_ snapshots: [ScreenSnapshot], windows: [CGRect]) {
        let mouse = NSEvent.mouseLocation
        var keyWindow: OverlayWindow?
        // 所有屏幕共享一个画布：选区可跨屏移动，跨屏选区导出为一张图
        let canvas = CaptureCanvas(mode: mode, windowRects: windows)
        self.canvas = canvas
        for snap in snapshots {
            let w = OverlayWindow(screen: snap.screen)
            let content = OverlayContentView(snapshot: snap, canvas: canvas)
            content.selectionView.delegate = self
            w.contentView = content
            overlays.append(w)
            contents.append(content)
            w.orderFrontRegardless()
            if snap.screen.frame.contains(mouse) { keyWindow = w }
        }
        NSApp.activate(ignoringOtherApps: true)
        let kw = keyWindow ?? overlays.first
        kw?.makeKeyAndOrderFront(nil)
        if let v = (kw?.contentView as? OverlayContentView)?.selectionView {
            kw?.makeFirstResponder(v)
        }
        NotificationCenter.default.post(name: Self.activityChanged, object: self)
        NSCursor.crosshair.set()

        // 每次唤起录屏，都在鼠标所在屏幕初始化选区。
        if mode == .record, let w = kw, let v = (w.contentView as? OverlayContentView)?.selectionView {
            selectionViewDidBegin(v)
            v.preselectDefaultRecordRegion()
        }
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
        overlays.forEach { $0.orderOut(nil) }
        overlays.forEach { $0.close() }
        overlays.removeAll()
        canvas?.detachViews()
        contents.removeAll()
        canvas = nil
        isActive = false
        NSCursor.arrow.set()
        restoreFocus()
    }

    func restoreFocus() {
        let otherVisible = NSApp.windows.contains { $0.isVisible && !($0 is OverlayWindow) && !($0 is RecordingBoundary) && !($0 is FloatingPanel) && !($0 is RecentThumbnailPanel) && $0.className != "NSStatusBarWindow" }
        if !otherVisible {
            if let app = previousApp {
                app.activate()
            } else if RecordingSession.isRecording {
                NSApp.deactivate()
            } else {
                NSApp.hide(nil)
            }
        }
        previousApp = nil
    }

    // MARK: - SelectionViewDelegate

    func selectionViewDidBegin(_ view: SelectionView) {
        if let w = view.window, !w.isKeyWindow {
            w.makeKeyAndOrderFront(nil)
        }
        view.window?.makeFirstResponder(view)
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
        switch command {
        case .cancel:
            cancel()
        case .copy:
            guard let img = view.renderResult() else { return }
            let size = view.selection?.size ?? NSSize(width: img.width, height: img.height)
            isOutputInProgress = true
            finish()
            Task {
                defer { isOutputInProgress = false }
                let file = try? await ImageOutput.prepare(img, pointSize: size)
                do {
                    try await ImageOutput.copy(img, pointSize: size, prepared: file)
                    outputSucceeded(file)
                } catch {
                    if let file { RecentCaptures.shared.add(file) }
                    Self.showError("复制失败", error)
                }
            }
        case .save:
            guard let img = view.renderResult() else { return }
            let size = view.selection?.size ?? NSSize(width: img.width, height: img.height)
            let needsGuide = SaveLocationGuide.isNeeded
            isOutputInProgress = true
            if needsGuide { finish() }
            else { canvas?.flash("正在保存截图…") }
            Task {
                defer { isOutputInProgress = false }
                if needsGuide { SaveLocationGuide.runIfNeeded() }
                let file = try? await ImageOutput.prepare(img, pointSize: size)
                let directory = AppSettings.saveDirectory
                do {
                    _ = try await ImageOutput.save(img, pointSize: size, prepared: file, directory: directory)
                    outputSucceeded(file)
                    if !needsGuide { finish() }
                } catch {
                    if needsGuide, let file { RecentCaptures.shared.add(file) }
                    Self.showError("保存失败", error, level: .screenSaver)
                }
            }
        case .pin:
            guard let img = view.renderResult(), let sel = view.selection else { return }   // 选区已是全局坐标
            finish()
            PinManager.pin(img, frame: sel, pointSize: sel.size)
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
        var directory = AppSettings.saveDirectory
        var shouldCopy = action == .copy
        while true {
            do {
                if shouldCopy {
                    try await ImageOutput.copy(image, pointSize: pointSize, prepared: file)
                    outputSucceeded(file)
                } else {
                    let url = try await ImageOutput.save(image, pointSize: pointSize, prepared: file,
                                                         directory: directory, jpg: false)
                    outputSucceeded(file)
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

    private func outputSucceeded(_ file: CaptureFile?) {
        if let file { RecentCaptures.shared.add(file) }
        ImageOutput.playCaptureSound()
    }

    // MARK: - 录屏

    private func startRecording() {
        guard let canvas else { return }
        guard let target = canvas.recordingTarget else {
            canvas.flash("请将录屏选区移到屏幕内")
            return
        }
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
