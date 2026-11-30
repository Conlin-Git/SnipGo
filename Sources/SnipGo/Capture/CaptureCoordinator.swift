import AppKit
import ScreenCaptureKit

/// 截图 / 录屏选区流程的调度中心
@MainActor
final class CaptureCoordinator: SelectionViewDelegate {
    static let shared = CaptureCoordinator()

    private(set) var isActive = false
    private var overlays: [OverlayWindow] = []
    private var contents: [OverlayContentView] = []
    private var previousApp: NSRunningApplication?
    private var scrollSession: ScrollCaptureSession?
    private var mode: CaptureMode = .screenshot
    private var canvas: CaptureCanvas?

    func start(mode: CaptureMode) {
        guard !isActive else { return }
        guard Permissions.ensureScreenCapture() else { return }
        RecentCaptures.shared.dismissThumbnail()
        isActive = true
        self.mode = mode
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front

        Task { @MainActor in
            do {
                let snapshots = try await ScreenSnapshotter.captureAll()
                guard !snapshots.isEmpty else { throw NSError(domain: "SnipGo", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可用的显示器"]) }
                self.present(snapshots)
            } catch {
                self.isActive = false
                Self.showError("截屏失败", error)
            }
        }
    }

    private func present(_ snapshots: [ScreenSnapshot]) {
        let mouse = NSEvent.mouseLocation
        var keyWindow: OverlayWindow?
        // 所有屏幕共享一个画布：选区可跨屏移动，跨屏选区导出为一张图
        let canvas = CaptureCanvas(mode: mode, windowRects: ScreenSnapshotter.orderedWindowRects())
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
        NSCursor.crosshair.set()

        // 录屏：QuickTime 风格，直接预选上次（或默认）区域并显示底部控制条
        if mode == .record, let w = kw, let v = (w.contentView as? OverlayContentView)?.selectionView {
            selectionViewDidBegin(v)
            let previous = Self.lastRecordRegions[v.snapshot.display.displayID]?
                .offsetBy(dx: v.bounds.minX, dy: v.bounds.minY).intersection(v.bounds)
            v.preselect(previous.flatMap { $0.isEmpty ? nil : $0 } ?? SelectionView.defaultRegion(in: v.bounds))
        }
    }

    /// 本次运行内记住每块屏幕上次的录制区域
    private static var lastRecordRegions: [CGDirectDisplayID: CGRect] = [:]

    func cancel() {
        scrollSession?.cancel()
        scrollSession = nil
        finish()
    }

    private func finish() {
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
        let otherVisible = NSApp.windows.contains { $0.isVisible && !($0 is OverlayWindow) && !($0 is FloatingPanel) && !($0 is RecentThumbnailPanel) && $0.className != "NSStatusBarWindow" }
        if !otherVisible {
            if let app = previousApp { app.activate() } else { NSApp.hide(nil) }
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
            ImageOutput.copyToPasteboard(img, pointSize: view.selection?.size)
            if let size = view.selection?.size { RecentCaptures.shared.add(img, size: size) }
            ImageOutput.playCaptureSound()
            finish()
        case .save:
            guard let img = view.renderResult() else { return }
            if SaveLocationGuide.isNeeded {
                // 首次保存：先关闭遮罩（它在最上层会挡住引导窗口），再引导选择保存位置
                finish()
                SaveLocationGuide.runIfNeeded()
                if ImageOutput.save(img) == nil {
                    Self.showError("保存失败", NSError(domain: "SnipGo", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法写入 \(AppSettings.saveDirectory.path)"]))
                } else {
                    if let size = view.selection?.size { RecentCaptures.shared.add(img, size: size) }
                    ImageOutput.playCaptureSound()
                }
                return
            }
            if ImageOutput.save(img) == nil {
                Self.showError("保存失败", NSError(domain: "SnipGo", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法写入 \(AppSettings.saveDirectory.path)"]))
                return
            }
            if let size = view.selection?.size { RecentCaptures.shared.add(img, size: size) }
            ImageOutput.playCaptureSound()
            finish()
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
        session.onFinish = { [weak self] image, action in
            guard let self else { return }
            self.scrollSession = nil
            if let image {
                let pointSize = NSSize(width: CGFloat(image.width) / view.snapshot.screen.backingScaleFactor,
                                       height: CGFloat(image.height) / view.snapshot.screen.backingScaleFactor)
                switch action {
                case .copy:
                    RecentCaptures.shared.add(image, size: pointSize)
                    ImageOutput.copyToPasteboard(image, pointSize: pointSize)
                    ImageOutput.playCaptureSound()
                case .save:
                    if SaveLocationGuide.isNeeded {
                        // 首次保存：先关闭遮罩，再引导选择保存位置
                        self.finish()
                        SaveLocationGuide.runIfNeeded()
                        if let url = ImageOutput.save(image) {
                            RecentCaptures.shared.add(image, size: pointSize)
                            ImageOutput.playCaptureSound()
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                        return
                    }
                    if let url = ImageOutput.save(image) {
                        RecentCaptures.shared.add(image, size: pointSize)
                        ImageOutput.playCaptureSound()
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                case .pin:
                    self.finish()
                    PinManager.pin(image, frame: sel, pointSize: pointSize)
                    return
                case .cancel:
                    break
                }
            }
            self.finish()
        }
        scrollSession = session
        session.start()
    }

    // MARK: - 录屏

    private func startRecording() {
        guard let canvas else { return }
        guard let target = canvas.recordingTarget else {
            canvas.flash("请将录屏选区移到屏幕内")
            return
        }
        let snapshot = target.view.snapshot
        if !canvas.recordFullScreen {
            Self.lastRecordRegions[snapshot.display.displayID] = target.localRect
        }
        finish()
        RecordingSession.start(snapshot: snapshot, rect: target.localRect)
    }

    static func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
