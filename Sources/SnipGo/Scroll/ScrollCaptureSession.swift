import AppKit
import CoreImage
import ScreenCaptureKit
import SnipCore

enum ScrollFinishAction: Equatable {
    case copy
    case save
    case pin
    case cancel
}

struct ScrollCaptureRegion {
    let sourceRect: CGRect
    let pixelWidth: Int
    let pixelHeight: Int

    init?(selection: CGRect, screenSize: CGSize, scale: CGFloat) {
        guard scale.isFinite, scale > 0 else { return nil }
        let toPixels = CGAffineTransform(scaleX: scale, y: scale)
        let displayPixels = CGRect(origin: .zero, size: screenSize).applying(toPixels).integral
        let source = ScreenSnapshotter.sourceRect(forLocal: selection, screenHeight: screenSize.height)
        let pixels = source.applying(toPixels).integral.intersection(displayPixels)
        guard !pixels.isEmpty, !pixels.isNull else { return nil }
        // 让选区的原点和两条边落在像素边界，采集区域与输出尺寸一一对应。
        sourceRect = pixels.applying(toPixels.inverted())
        pixelWidth = Int(pixels.width)
        pixelHeight = Int(pixels.height)
    }
}

/// 在后台串行队列上接收 SCStream 帧并拼接
final class ScrollFrameProcessor: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "snipgo.scroll", qos: .userInitiated)
    var previewScale: CGFloat = 0.25
    var previewMaxHeight: CGFloat = 1600
    var sidewaysScale: CGFloat = 0.25
    /// 采集画面每 pt 的像素数
    var pixelScale: CGFloat = 2
    var onResult: ((ScrollStitcher.Result, Int) -> Void)?
    var onPreview: ((Int, Int, CGImage) -> Void)?
    private var previewPending = false
    /// 判断出横向滚动时回调一次
    var onHorizontal: (() -> Void)?
    var onError: ((Error) -> Void)?

    private var stitcher: ScrollStitcher?
    /// 还没分清方向时，同一画面翻转后也试着拼；哪个方向先接上就用哪个
    private var sideways: ScrollStitcher?
    private var horizontal = false
    private var lastPreview = Date.distantPast
    private var reachedLimit = false
    private var wheel: (horizontal: Bool, direction: ScrollStitcher.Direction, time: TimeInterval)?
    private var travel = ScrollTravel()
    private var frames = 0
    /// 没接上、等着停下来再核对的那一帧
    private var waiting: StitchFrame?

    init(stitcher: ScrollStitcher = ScrollStitcher()) {
        self.stitcher = stitcher
        sideways = ScrollStitcher(maxHeight: stitcher.maxHeight)
    }

    /// 仅在采帧队列上记录最近的滚动方向，停滚后尽快失效，以免影响键盘滚动和滚动条拖拽。
    /// precise：触控板这类按像素给出的距离；普通鼠标滚轮给的是格数，页面滚多少由应用决定
    func noteScroll(dx: CGFloat, dy: CGFloat, at time: TimeInterval, precise: Bool = false) {
        travel.note(dx: dx, dy: dy, at: time, precise: precise)
        let horizontal = abs(dx) > abs(dy)
        let delta = horizontal ? dx : dy
        guard delta != 0 else { return }
        wheel = (horizontal, delta > 0 ? .backward : .forward, time)
    }

    func direction(horizontal: Bool, at time: TimeInterval) -> ScrollStitcher.Direction {
        guard let wheel, wheel.horizontal == horizontal, (0...0.25).contains(time - wheel.time) else { return .unknown }
        return wheel.direction
    }

    private func stitch(_ frame: StitchFrame, at captureTime: TimeInterval) -> ScrollStitcher.Result {
        guard let stitcher else { return .unchanged }
        let acrossDirection = direction(horizontal: true, at: captureTime)
        let distance = travel.distance(at: captureTime, scale: pixelScale)
        if horizontal {
            let result = stitcher.process(TransposedFrame(frame, colorSpace: frameSpace), direction: acrossDirection, travel: distance)
            travel.settle(result, position: stitcher.position, at: captureTime, scale: pixelScale)
            return result
        }
        let result = stitcher.process(frame, direction: direction(horizontal: false, at: captureTime), travel: distance)
        travel.settle(result, position: stitcher.position, at: captureTime, scale: pixelScale)
        guard let other = sideways else { return result }
        switch result {
        case .appended, .limitReached:
            sideways = nil
        case .unchanged where stitcher.isStill && !other.isEmpty: break   // 画面没动，横向也不会有新内容
        default:
            let across = other.process(TransposedFrame(frame, colorSpace: frameSpace), direction: acrossDirection)
            // 至少横移几个像素才算数，免得被页面里的小动画误判
            guard other.totalHeight >= frame.width + 4 else { break }
            switch across {
            case .appended, .limitReached: break
            default: return result
            }
            publishedHeight = 0   // 初始高度可能恰好等于横向拼接后的宽度
            self.stitcher = other
            sideways = nil
            horizontal = true
            travel = ScrollTravel(horizontal: true)   // 之前记的是竖向的，从下一帧重新对
            DispatchQueue.main.async { [weak self] in self?.onHorizontal?() }
            return across
        }
        return result
    }

    private var frameSpace: CGColorSpace?

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, stitcher != nil, !reachedLimit, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = sampleBuffer.imageBuffer else { return }

        frameSpace = CVImageBufferGetColorSpace(pb)?.takeUnretainedValue()
        guard let frame = PixelBufferFrame(buffer: pb, makeImage: { buffer in
            let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
            return CIContext().createCGImage(CIImage(cvPixelBuffer: buffer), from: rect)
        }) else { return }
        // 采集后用户可能已经换了方向，排队期间到达的滚轮事件不能给这帧提供方向。
        process(frame, at: sampleBuffer.presentationTimeStamp.seconds)
    }

    /// 仅在采帧队列上调用。
    func process(_ frame: StitchFrame, at captureTime: TimeInterval = ProcessInfo.processInfo.systemUptime, isRetry: Bool = false) {
        guard stitcher != nil, !reachedLimit else { return }
        let result = autoreleasepool { stitch(frame, at: captureTime) }
        frames += 1
        waiting = result == .rejected && !isRetry ? frame : nil   // 只留最新的一帧，多占着缓冲系统会丢帧
        if waiting != nil {
            // 停下来以后屏幕不再送新画面，而这时滚轮的距离才最准，用同一帧再核对一次
            let count = frames, wait = ScrollTravel.delay + 0.03
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, self.frames == count, let frame = self.waiting else { return }
                self.process(frame, at: captureTime + wait, isRetry: true)
            }
        }
        if isRetry, result == .rejected { return }
        let total = stitcher?.totalHeight ?? 0
        if result == .limitReached {
            reachedLimit = true
            publishPreview()
        }
        DispatchQueue.main.async { [weak self] in self?.onResult?(result, total) }
        switch result {
        case .first, .appended:
            guard !previewPending, total != publishedHeight else { return }
            let delay = max(0, 0.2 - Date().timeIntervalSince(lastPreview))
            if delay == 0 { publishPreview(); return }
            previewPending = true
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.publishPreview() }
        default: break
        }
    }

    private var publishedHeight = 0
    private func publishPreview() {
        previewPending = false
        guard let stitcher else { return }
        let total = stitcher.totalHeight
        guard total > 0, total != publishedHeight,
              let image = stitcher.preview(scale: horizontal ? sidewaysScale : previewScale, maxHeight: previewMaxHeight, transposed: horizontal) else { return }
        lastPreview = Date()
        publishedHeight = total
        let footer = stitcher.fixedBottom
        DispatchQueue.main.async { [weak self] in self?.onPreview?(total, footer, image) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            guard let self, self.stitcher != nil, !self.reachedLimit else { return }
            DispatchQueue.main.async { [weak self] in self?.onError?(error) }
        }
    }

    /// 停止接收并合成（在处理队列上执行，保证在途帧已处理完）
    func stopAndCompose(_ compose: Bool, completion: @escaping (CGImage?) -> Void) {
        queue.async { [self] in
            let img = compose ? autoreleasepool { stitcher?.compose(transposed: horizontal) } : nil
            stitcher = nil
            sideways = nil
            waiting = nil
            DispatchQueue.main.async { completion(img) }
        }
    }
}

@MainActor
final class ScrollCaptureSession {
    var onFinish: ((CGImage?, ScrollFinishAction, CGFloat) -> Void)?

    private let snapshot: ScreenSnapshot
    private let selection: CGRect           // 屏幕本地坐标
    private var pixelScale: CGFloat
    private var stream: SCStream?
    private var wheelMonitor: Any?
    private let processor = ScrollFrameProcessor()
    private var finished = false
    private var reachedLimit = false

    private var hud: FloatingPanel?
    private var toolbar: ToolbarView?
    private lazy var autoScroller: AutoScroller = {
        let scroller = AutoScroller(viewHeight: selection.height, viewWidth: selection.width, environment: AutoScroller.live(in: globalSelection))
        scroller.onStop = { [weak self] in self?.autoScrollStopped($0) }
        return scroller
    }()
    private var previewPanel: FloatingPanel?
    private var missedFrames = 0
    private var horizontal = false
    private var displayedHeight = 0
    private var hintPanel: FloatingPanel?
    private let edge = CALayer()
    private let previewView = NSImageView()

    init(snapshot: ScreenSnapshot, selection: CGRect) {
        self.snapshot = snapshot
        self.selection = selection
        pixelScale = snapshot.screen.backingScaleFactor
    }

    private var globalSelection: CGRect {
        selection.offsetBy(dx: snapshot.screen.frame.minX, dy: snapshot.screen.frame.minY)
    }

    func start() {
        buildHUD()
        buildPreview()
        let scale = snapshot.screen.backingScaleFactor
        processor.previewScale = min(1, 220 / selection.width)
        processor.sidewaysScale = min(1, 140 / selection.height)
        processor.onHorizontal = { [weak self] in
            guard let self, !self.finished else { return }
            self.horizontal = true
            self.displayedHeight = 0   // 总长改从选区宽度算起，和之前的高度没有可比性
            self.autoScroller.confirmDirection(horizontal: true)
            self.showHint("正在横向拼接，继续左右滚动即可")
        }
        processor.previewMaxHeight = snapshot.screen.visibleFrame.height * scale
        processor.onResult = { [weak self] result, total in self?.updateStatus(result, total: total) }
        processor.onPreview = { [weak self] total, footer, image in self?.updatePreview(total: total, footer: footer, preview: image) }
        processor.onError = { [weak self] error in
            guard let self, !self.finished, !self.reachedLimit else { return }
            self.autoScroller.stop()   // 对话框开着时不能还在滚别人的窗口
            self.stopStream()
            let alert = NSAlert()
            alert.messageText = "长截图中断，如何处理已截取的内容？"
            alert.informativeText = error.localizedDescription
            for title in ["保存", "复制", "放弃"] { alert.addButton(withTitle: title) }
            let response = alert.runModal()
            self.finish(response == .alertFirstButtonReturn ? .save : response == .alertSecondButtonReturn ? .copy : .cancel)
        }
        Task { @MainActor in
            do {
                try await startStream()
            } catch {
                guard !self.finished, !self.reachedLimit else { return }
                self.autoScroller.stop()
                self.finished = true
                self.closePanels()
                CaptureCoordinator.showError("无法开始长截图", error)
                self.onFinish?(nil, .cancel, self.pixelScale)
            }
        }
    }

    private func startStream() async throws {
        guard let display = snapshot.display else { throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "没有可采集的显示器。"]) }
        let filter = try await ScreenSnapshotter.filterExcludingSelf(display: display)
        guard !finished else { return }
        let scale = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : pixelScale
        guard let region = ScrollCaptureRegion(selection: selection, screenSize: snapshot.screen.frame.size, scale: scale)
        else { throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "没有可采集的选区。"]) }
        pixelScale = scale
        processor.queue.async { [processor] in processor.pixelScale = scale }
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = region.sourceRect
        cfg.width = region.pixelWidth
        cfg.height = region.pixelHeight
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        cfg.captureResolution = .best
        cfg.queueDepth = 4   // 默认 3，等待核对的那一帧要多占一块
        let s = SCStream(filter: filter, configuration: cfg, delegate: processor)
        try s.addStreamOutput(processor, type: .screen, sampleHandlerQueue: processor.queue)
        try await s.startCapture()
        if finished || reachedLimit {
            try? await s.stopCapture()
            return
        }
        stream = s
        // 只在长截图采集期间观察选区内的滚轮，不拦截事件，也不保留位置或事件对象。
        wheelMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, !self.finished, self.globalSelection.contains(NSEvent.mouseLocation) else { return }
                let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY, time = event.timestamp, precise = event.hasPreciseScrollingDeltas
                self.processor.queue.async { [processor = self.processor] in
                    processor.noteScroll(dx: dx, dy: dy, at: time, precise: precise)
                }
            }
        }
    }

    private func updateStatus(_ result: ScrollStitcher.Result, total: Int) {
        guard !finished, !reachedLimit else { return }
        autoScroller.totalHeight = total
        switch result {
        case .limitReached:
            reachedLimit = true
            autoScroller.reachedLimit = true
            stopStream()
            showHint("已到上限（\(total) 像素），已停止采集。可保存本段，再开始下一段。")
        case .rejected:
            missedFrames += 1
            autoScroller.missedFrames = missedFrames
            if missedFrames == 4 { showHint(horizontal ? "请稍往回滚，回到上一段内容" : "请稍向上回滚，回到上一段内容") }
        default:
            if case .appended = result { autoScroller.confirmDirection(horizontal: horizontal) }
            missedFrames = 0
            autoScroller.missedFrames = 0
            hintPanel?.orderOut(nil)
        }
    }

    // MARK: - 自动滚动

    private func toggleAutoScroll() {
        if autoScroller.isRunning { autoScroller.stop(); return }
        guard !reachedLimit else { return }
        guard AutoScroller.requestAccess() else {
            showHint("自动滚动需要「辅助功能」权限。请在系统设置中允许 SnipGo 后再试，也可以继续手动滚动。")
            AutoScroller.openAccessSettings()
            return
        }
        AutoScroller.movePointer(into: globalSelection)
        toolbar?.setAutoScrolling(true)
        autoScroller.start()
        showHint("正在自动滚动 · 鼠标移出选区可暂停")
    }

    private func autoScrollStopped(_ reason: AutoScroller.Stop) {
        toolbar?.setAutoScrolling(false)
        guard !finished else { return }
        switch reason {
        case .bottom: showHint(horizontal ? "已滚动到头，可以保存或复制" : "已滚动到底，可以保存或复制")
        case .lost: showHint("画面没有接上，请稍往回滚，再继续滚动")
        case .user, .limit: break
        }
    }

    private func updatePreview(total: Int, footer: Int, preview: CGImage) {
        guard !finished else { return }
        let previous = displayedHeight
        displayedHeight = total
        previewView.image = NSImage(cgImage: preview, size: NSSize(width: preview.width, height: preview.height))
        layoutPreview(imageSize: NSSize(width: preview.width, height: preview.height))
        guard previous > 0, total > previous, let layer = previewView.layer else { return }
        let added = CGFloat(total - previous + footer) / CGFloat(total)
        let y = layer.bounds.height * added
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edge.frame = horizontal ? CGRect(x: max(0, layer.bounds.width * (1 - added) - 2), y: 0, width: 2, height: layer.bounds.height)
            : CGRect(x: 0, y: min(y, layer.bounds.height - 2), width: layer.bounds.width, height: 2)
        CATransaction.commit()
        let flash = CABasicAnimation(keyPath: "opacity")
        flash.fromValue = 1
        flash.toValue = 0
        flash.duration = 0.45
        edge.add(flash, forKey: "newRows")
    }

    private func showHint(_ message: String) {
        let label = NSTextField(wrappingLabelWithString: message)
        label.sizeToFit()
        let frame = previewPanel?.frame ?? globalSelection
        let screen = snapshot.screen.visibleFrame
        label.frame.size.width = min(label.frame.width, screen.width - 28)
        label.frame.size.height = label.fittingSize.height
        let width = label.frame.width + 20, height = label.frame.height + 12
        let x = min(max(frame.minX, screen.minX + 4), screen.maxX - width - 4)
        let y = max(screen.minY + 4, min(frame.minY - height - 4, screen.maxY - height - 4))
        let rect = CGRect(x: x, y: y, width: width, height: height)
        let panel = hintPanel ?? FloatingPanel(rect: rect)
        panel.setFrame(rect, display: false)
        panel.ignoresMouseEvents = true
        panel.backgroundColor = .windowBackgroundColor
        let container = NSView(frame: CGRect(origin: .zero, size: rect.size))
        label.setFrameOrigin(CGPoint(x: 10, y: 6))
        container.addSubview(label)
        panel.contentView = container
        panel.orderFrontRegardless()
        hintPanel = panel
    }

    func finish(_ action: ScrollFinishAction) {
        guard !finished else { return }
        finished = true
        autoScroller.stop()
        stopStream()
        processor.stopAndCompose(action != .cancel) { [weak self] img in
            guard let self else { return }
            self.closePanels()
            self.onFinish?(img, action, self.pixelScale)
        }
    }

    /// 被外部取消：静默停止，不回调
    func cancel() {
        guard !finished else { return }
        finished = true
        autoScroller.stop()
        stopStream()
        processor.stopAndCompose(false) { _ in }
        closePanels()
    }

    private func stopStream() {
        if let wheelMonitor {
            NSEvent.removeMonitor(wheelMonitor)
            self.wheelMonitor = nil
        }
        guard let s = stream else { return }
        stream = nil
        Task { try? await s.stopCapture() }
    }

    // MARK: - 面板

    /// 选区下方居中的图标工具栏（取消 / 钉图 / 保存 / 完成）
    private func buildHUD() {
        let g = globalSelection
        let screen = snapshot.screen.frame
        let toolbar = ToolbarView(kind: .scrolling)
        toolbar.onCommand = { [weak self] cmd in
            guard let self else { return }
            switch cmd {
            case .cancel: CaptureCoordinator.shared.cancel()
            case .pin: self.finish(.pin)
            case .save: self.finish(.save)
            case .copy: self.finish(.copy)
            case .autoScroll: self.toggleAutoScroll()
            default: break
            }
        }
        self.toolbar = toolbar
        let size = toolbar.frame.size
        var origin = NSPoint(x: g.midX - size.width / 2, y: g.minY - size.height - 12)
        if origin.y < screen.minY + 6 { origin.y = g.maxY + 12 }
        if origin.y + size.height > screen.maxY - 6 { origin.y = g.minY + 12 }
        origin.x = min(max(origin.x, screen.minX + 6), screen.maxX - size.width - 6)

        let panel = FloatingPanel(rect: NSRect(origin: origin, size: size))
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        toolbar.setFrameOrigin(.zero)
        container.addSubview(toolbar)
        panel.contentView = container
        panel.orderFrontRegardless()
        hud = panel
    }

    /// 选区右侧的长图实时预览（与选区顶部对齐，随长图增长）
    private func buildPreview() {
        let panel = FloatingPanel(rect: NSRect(x: 0, y: 0, width: 10, height: 10))
        previewView.imageScaling = .scaleProportionallyUpOrDown
        previewView.imageAlignment = .alignTop
        previewView.wantsLayer = true
        previewView.layer?.backgroundColor = NSColor.white.cgColor
        previewView.layer?.borderColor = NSColor(white: 0, alpha: 0.15).cgColor
        previewView.layer?.borderWidth = 0.5
        previewView.autoresizingMask = [.width, .height]
        panel.ignoresMouseEvents = true
        edge.backgroundColor = NSColor.systemGreen.cgColor
        edge.opacity = 0
        previewView.layer?.addSublayer(edge)
        panel.contentView = previewView
        previewPanel = panel
    }

    private func layoutPreview(imageSize: NSSize) {
        guard let panel = previewPanel, imageSize.width > 0, imageSize.height > 0 else { return }
        let g = globalSelection
        let screen = snapshot.screen.frame
        if horizontal {
            // 横向长图放在选区上方，放不下就放到工具栏下方，都放不下时盖在选区顶部
            var h = min(140, g.height * 0.45), w = h * imageSize.width / imageSize.height
            if w > screen.width - 40 { w = screen.width - 40; h = w * imageSize.height / imageSize.width }
            let bar = hud?.frame ?? g
            let y = g.maxY + 14 + h <= snapshot.screen.visibleFrame.maxY - 6 ? g.maxY + 14 : min(bar.minY, g.minY) - 14 - h >= screen.minY + 6 ? min(bar.minY, g.minY) - 14 - h : g.maxY - h - 10
            panel.setFrame(NSRect(x: min(max(g.minX, screen.minX + 20), screen.maxX - w - 20), y: y, width: w, height: h), display: true)
            if !panel.isVisible { panel.orderFrontRegardless() }
            return
        }
        let maxW: CGFloat = 220
        let maxH = max(40, g.maxY - (screen.minY + 20))
        var w = min(maxW, g.width * 0.45)
        var h = w * imageSize.height / imageSize.width
        if h > maxH { h = maxH; w = h * imageSize.width / imageSize.height }
        var x = g.maxX + 14
        if x + w > screen.maxX - 6 { x = g.minX - 14 - w }
        if x < screen.minX + 6 { x = screen.maxX - w - 6 }
        let frame = NSRect(x: x, y: g.maxY - h, width: w, height: h)
        panel.setFrame(frame, display: true)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func closePanels() {
        hintPanel?.close()
        hintPanel = nil
        hud?.orderOut(nil)
        hud?.close()
        hud = nil
        previewPanel?.orderOut(nil)
        previewPanel?.close()
        previewPanel = nil
    }

}
