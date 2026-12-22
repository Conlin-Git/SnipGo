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

/// 录屏时叠加的圆形摄像头画面，默认在选区右下角，可以拖动
@MainActor
final class CameraOverlay {
    private let panel: FloatingPanel
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "snipgo.camera")

    init?(region: CGRect) {
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return nil }
        session.addInput(input)
        let side = min(200, max(80, min(region.width, region.height) * 0.28))
        panel = FloatingPanel(rect: CGRect(x: region.maxX - side - 20, y: region.minY + 20, width: side, height: side), level: .statusBar)
        panel.isMovableByWindowBackground = true
        panel.canHide = false
        let view = NSView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        // 和照镜子一样左右翻转，指向屏幕内容时方向才对
        if let connection = preview.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        view.wantsLayer = true
        view.layer?.addSublayer(preview)
        view.layer?.cornerRadius = side / 2
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = .black
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
        view.layer?.borderWidth = 2
        panel.contentView = view
        panel.orderFrontRegardless()
        queue.async { [session] in session.startRunning() }
    }

    func close() {
        panel.close()
        queue.async { [session] in session.stopRunning() }
    }
}
