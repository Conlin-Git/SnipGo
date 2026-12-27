import AppKit
import AVFoundation
import ScreenCaptureKit

/// 实时贴窗：把某个窗口（或其中一块）的实时画面钉在桌面上，原窗口被挡住也照常更新。
/// 适合盯着日志、进度或视频会议。
@MainActor
final class LiveWindowPin: NSObject {
    private static var pins: [LiveWindowPin] = []

    /// region 为要显示的范围（全局 Cocoa 坐标），应落在窗口内
    static func open(_ window: CapturableWindow, region: CGRect) {
        let region = region.intersection(window.rect)   // 不相交时宽高为 0，后面按比例缩放会算出无穷大
        guard region.width >= 1, region.height >= 1,
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(region) }) ?? NSScreen.main ?? NSScreen.screens.first else {
            CopyToast.show("这里没有可以贴出的窗口", success: false, near: NSEvent.mouseLocation)
            return
        }
        let pin = LiveWindowPin(window: window, region: region, on: screen)
        pins.append(pin)
        Task {
            do { try await pin.start() } catch {
                pin.close()
                CaptureCoordinator.showError("无法贴出这个窗口", error)
            }
        }
    }

    static func closeAll() { pins.forEach { $0.close() } }

    /// 窗口内的采集范围：左上角为原点
    static func sourceRect(region: CGRect, in window: CGRect) -> CGRect {
        CGRect(x: region.minX - window.minX, y: window.maxY - region.maxY, width: region.width, height: region.height)
    }

    /// 初始大小不超过屏幕的四成，放在右下角
    static func initialFrame(for size: CGSize, on visible: CGRect) -> CGRect {
        let k = min(1, visible.width * 0.4 / size.width, visible.height * 0.4 / size.height)
        let w = max(1, (size.width * k).rounded()), h = max(1, (size.height * k).rounded())
        return CGRect(x: visible.maxX - w - 24, y: visible.minY + 24, width: w, height: h)
    }

    private let window: CapturableWindow
    private let region: CGRect
    private let panel: LivePinPanel
    private let output: Output
    private var stream: SCStream?
    private var closed = false
    private(set) var paused = false

    /// 采集回调在后台队列，直接把画面交给显示层
    private final class Output: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        let renderer: AVSampleBufferVideoRenderer

        @MainActor init(layer: AVSampleBufferDisplayLayer) {
            renderer = layer.sampleBufferRenderer
            super.init()
        }
        let queue = DispatchQueue(label: "snipgo.live-pin", qos: .userInteractive)
        var onStop: (@Sendable () -> Void)?
        private let lock = NSLock()
        private var hold = false
        private var count = 0
        var paused: Bool { get { lock.withLock { hold } } set { lock.withLock { hold = newValue } } }
        var frames: Int { lock.withLock { count } }

        func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, !paused, sample.isValid,
                  let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
            if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 {
                let entry = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(entry, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            if renderer.status == .failed { renderer.flush() }
            renderer.enqueue(sample)
            lock.withLock { count += 1 }
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) { onStop?() }
    }

    private init(window: CapturableWindow, region: CGRect, on screen: NSScreen) {
        self.window = window
        self.region = region
        let layer = AVSampleBufferDisplayLayer()
        output = Output(layer: layer)
        panel = LivePinPanel(frame: Self.initialFrame(for: region.size, on: screen.visibleFrame), layer: layer)
        super.init()
        panel.owner = self
        output.onStop = { [weak self] in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                let point = CGPoint(x: self.panel.frame.midX, y: self.panel.frame.midY)
                self.close()
                CopyToast.show("原窗口已关闭，实时贴窗结束", success: false, near: point)
            }
        }
    }

    private func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.windows.first(where: { $0.windowID == window.id }) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "窗口已经关闭。"])
        }
        guard !closed else { return }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        if region.size != window.rect.size { config.sourceRect = Self.sourceRect(region: region, in: window.rect) }
        config.width = max(2, Int(region.width * scale))
        config.height = max(2, Int(region.height * scale))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.queueDepth = 4
        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
        try await stream.startCapture()
        if closed { try? await stream.stopCapture(); return }
        self.stream = stream
        panel.orderFrontRegardless()
    }

    var frames: Int { output.frames }

    func togglePause() {
        paused.toggle()
        output.paused = paused
    }

    func showSource() { NSRunningApplication(processIdentifier: window.pid)?.activate() }

    func close() {
        guard !closed else { return }
        closed = true
        let stream = stream
        self.stream = nil
        output.paused = true   // 采集停下之前还会来几帧，不再显示
        output.renderer.flush()
        Task { try? await stream?.stopCapture() }
        panel.close()
        Self.pins.removeAll { $0 === self }
    }
}

final class LivePinPanel: NSPanel {
    weak var owner: LiveWindowPin?
    private let ratio: CGFloat

    init(frame: CGRect, layer: AVSampleBufferDisplayLayer) {
        ratio = frame.width / max(frame.height, 1)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        canHide = false
        animationBehavior = .none
        let view = LivePinView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.videoGravity = .resize
        view.layer?.addSublayer(layer)
        view.layer?.cornerRadius = 8
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = .black
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor(white: 0.5, alpha: 0.5).cgColor
        contentView = view
    }

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { owner?.close() } else { super.keyDown(with: event) }
    }

    /// 宽和高都不超过屏幕，竖长的窗口也一样；一般不小于 120 pt
    static func width(_ wanted: CGFloat, ratio: CGFloat, on screen: CGSize) -> CGFloat {
        let limit = min(screen.width, screen.height * ratio)
        return min(max(wanted, min(120, limit)), limit)
    }

    func zoom(by factor: CGFloat, at point: CGPoint) {
        let area = screen?.frame.size ?? CGSize(width: 4000, height: 4000)
        let width = Self.width(frame.width * factor, ratio: ratio, on: area), height = width / ratio
        let x = (point.x - frame.minX) / frame.width, y = (point.y - frame.minY) / frame.height
        setFrame(CGRect(x: point.x - width * x, y: point.y - height * y, width: width, height: height), display: true)
    }
}

private final class LivePinView: NSView {
    private var panel: LivePinPanel? { window as? LivePinPanel }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        if event.clickCount == 2, !UserDefaults.standard.bool(forKey: "preventDoubleClose") { panel?.owner?.close(); return }
        window?.performDrag(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY
        if dy != 0 { panel?.zoom(by: exp(dy * (event.hasPreciseScrollingDeltas ? 0.01 : 0.08)), at: NSEvent.mouseLocation) }
    }

    override func magnify(with event: NSEvent) { panel?.zoom(by: max(0.1, 1 + event.magnification), at: NSEvent.mouseLocation) }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ tag: Int = 0) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = tag
        }
        add(panel?.owner?.paused == true ? "继续更新" : "暂停更新", #selector(pause))
        add("切换到原窗口", #selector(source))
        for percent in [100, 75, 50] { add("不透明度 \(percent)%", #selector(opacity(_:)), percent) }
        menu.addItem(.separator())
        add("关闭", #selector(close))
        return menu
    }

    @objc private func pause() { panel?.owner?.togglePause() }
    @objc private func source() { panel?.owner?.showSource() }
    @objc private func opacity(_ item: NSMenuItem) { window?.alphaValue = CGFloat(item.tag) / 100 }
    @objc private func close() { panel?.owner?.close() }
}
