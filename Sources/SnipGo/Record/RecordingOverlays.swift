import AppKit
import AVFoundation
import Carbon.HIToolbox

/// 录屏时在选区底部显示刚按下的快捷键。只显示组合键和功能键，不显示普通输入，避免录下密码。
@MainActor
final class KeystrokeOverlay {
    private let panel: FloatingPanel
    private let label = NSTextField(labelWithString: "")
    private let region: CGRect
    private var monitors: [Any] = []
    private var hideTask: Task<Void, Never>?

    static func requestAccess() {
        guard !AXIsProcessTrusted() else { return }
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    init(region: CGRect) {
        self.region = region
        panel = FloatingPanel(rect: CGRect(x: region.midX - 40, y: region.minY + 28, width: 80, height: 44), level: .statusBar)
        panel.ignoresMouseEvents = true
        panel.canHide = false
        panel.alphaValue = 0
        label.font = .systemFont(ofSize: 22, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        let background = HUDBackgroundView(frame: CGRect(origin: .zero, size: panel.frame.size))
        background.addSubview(label)
        panel.contentView = background
        panel.orderFrontRegardless()
        let show: (NSEvent) -> Void = { [weak self] event in
            guard let text = Self.text(for: event) else { return }
            MainActor.assumeIsolated { self?.show(text) }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: show) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { show($0); return $0 }) { monitors.append(local) }
    }

    func close() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        hideTask?.cancel()
        panel.close()
    }

    /// 需要显示的按键文字；普通字符返回 nil
    nonisolated static func text(for event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let special: [Int: String] = [kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "esc",
                                      kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
                                      kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟"]
        let name = special[Int(event.keyCode)] ?? (event.keyCode == kVK_Space ? "空格" : Shortcut.keyName(for: event))
        // ⌥ 加字母是输入特殊字符，只有和 ⌘ 或 ⌃ 一起按才算快捷键
        let combined = !flags.intersection([.command, .control]).isEmpty
        guard combined || special[Int(event.keyCode)] != nil || Shortcut.isFunctionKey(event.keyCode) else { return nil }
        return Shortcut(keyCode: UInt32(event.keyCode), modifiers: flags, key: name).displayString
    }

    private func show(_ text: String) {
        label.stringValue = text
        label.sizeToFit()
        let size = CGSize(width: max(56, label.frame.width + 32), height: 44)
        panel.setFrame(CGRect(x: region.midX - size.width / 2, y: region.minY + 28, width: size.width, height: size.height), display: false)
        label.setFrameOrigin(CGPoint(x: (size.width - label.frame.width) / 2, y: (size.height - label.frame.height) / 2))
        panel.alphaValue = 1
        panel.displayIfNeeded()
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { self?.panel.alphaValue = 0 }
        }
    }
}

enum Camera {
    /// 可用的摄像头，包括附近的 iPhone；列出名称不会打开摄像头
    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external, .deskViewCamera], mediaType: .video, position: .unspecified).devices
    }

    /// 用户选的摄像头；没选或已断开时用系统默认
    static var selected: AVCaptureDevice? {
        AppSettings.recordCameraID.flatMap { id in devices.first { $0.uniqueID == id } } ?? AVCaptureDevice.default(for: .video)
    }
}

/// 录屏时叠加的圆形摄像头画面，默认在选区右下角，可以拖动。
/// 单独录制时它只给自己看，不会录进画面，剪辑时按最后停留的位置叠上去。
@MainActor
final class CameraOverlay {
    static var makeFeed: (_ separate: Bool) -> CameraFeed? = { DeviceCameraFeed(separate: $0) }
    let panel: NSPanel
    let recorder: CameraRecorder?
    private let feed: CameraFeed

    /// separateFile：单独录制时写到哪里
    init?(region: CGRect, separateFile: URL? = nil) {
        guard let feed = Self.makeFeed(separateFile != nil) else { return nil }
        self.feed = feed
        recorder = separateFile.map(CameraRecorder.init)
        let side = min(200, max(80, min(region.width, region.height) * 0.28))
        let panel = FloatingPanel(rect: CGRect(x: region.maxX - side - 20, y: region.minY + 20, width: side, height: side), level: .statusBar)
        self.panel = panel
        panel.isMovableByWindowBackground = true
        panel.canHide = false
        let view = NSView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        feed.layer.frame = view.bounds
        view.wantsLayer = true
        view.layer?.addSublayer(feed.layer)
        view.layer?.cornerRadius = side / 2
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = .black
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
        view.layer?.borderWidth = 2
        panel.contentView = view
        panel.orderFrontRegardless()
        feed.start()
    }

    /// 倒计时里只预览，开始采集屏幕前才写文件；要比屏幕早一点，录像开头才不会缺摄像头画面
    func startRecording() {
        if let recorder { feed.onFrame = { recorder.append($0, at: $1) } }
    }

    /// 现在的位置和大小换算成剪辑方案
    func placement(in region: CGRect) -> RecordingProject.Camera {
        var camera = RecordingProject.Camera()
        guard region.width > 0, region.height > 0 else { return camera }
        camera.x = min(max((panel.frame.midX - region.minX) / region.width, 0), 1)
        camera.y = min(max((panel.frame.midY - region.minY) / region.height, 0), 1)
        camera.size = min(max(panel.frame.height / min(region.width, region.height), 0.08), 1)
        return camera
    }

    func close() {
        feed.onFrame = nil
        feed.stop()
        panel.close()
    }
}
