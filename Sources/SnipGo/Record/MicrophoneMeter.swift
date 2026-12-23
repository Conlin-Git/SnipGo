import AppKit
import AVFoundation
import os

enum Microphone {
    /// 可用的麦克风；第一项通常是系统默认
    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    /// 用户选的麦克风；没选或已拔掉时用系统默认
    static var selected: AVCaptureDevice? {
        AppSettings.recordMicrophoneID.flatMap { id in devices.first { $0.uniqueID == id } } ?? AVCaptureDevice.default(for: .audio)
    }

    /// 分贝换成 0...1 的刻度，-50 dB 以下视为安静
    static func level(_ decibels: Float) -> CGFloat { CGFloat(min(max((decibels + 50) / 50, 0), 1)) }
}

/// 录制前显示麦克风音量，确认选对了设备、有声音
final class MicrophoneMeter: NSView {
    private final class Source: @unchecked Sendable {
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        let queue = DispatchQueue(label: "snipgo.mic-meter")
        private let latest = OSAllocatedUnfairLock(initialState: Float(-160))
        /// 上次读到的音量（分贝）
        var loudest: Float { latest.withLock { $0 } }

        /// 换设备时会在 queue 上重新接线，读音量也放在同一个队列，不会读到接了一半的
        func measure() {
            queue.async { [self] in
                let value = output.connections.flatMap(\.audioChannels).map(\.averagePowerLevel).max() ?? -160
                latest.withLock { $0 = value }
            }
        }

        func start(_ device: AVCaptureDevice?) {
            queue.async { [self] in
                session.beginConfiguration()
                session.inputs.forEach(session.removeInput)
                if let device, let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) { session.addInput(input) }
                if session.outputs.isEmpty, session.canAddOutput(output) { session.addOutput(output) }
                session.commitConfiguration()
                if !session.isRunning { session.startRunning() }
            }
        }

        func stop() {
            queue.async { [self] in
                if session.isRunning { session.stopRunning() }
                latest.withLock { $0 = -160 }
            }
        }
    }

    private let source = Source()
    private var timer: Timer?
    private var level: CGFloat = 0
    private var device: String?
    private var hiding: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "麦克风音量"
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel("麦克风音量")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 34, height: 18) }

    /// 开着麦克风且已授权时才采集
    func refresh() {
        isHidden = !AppSettings.recordMicrophone
        let on = AppSettings.recordMicrophone && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && window != nil && !isHiddenOrHasHiddenAncestor
        guard on, let mic = Microphone.selected else { stop(); return }
        if device != mic.uniqueID { device = mic.uniqueID; source.start(mic) }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1 / 20, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        device = nil
        level = 0
        source.stop()
        needsDisplay = true
    }

    private func tick() {
        source.measure()
        level = max(Microphone.level(source.loudest), level * 0.82)   // 回落慢一点，看得清
        setAccessibilityValue(Int(level * 100))
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stop() }
    }

    /// 控制条收起后（比如选区移到了另一块屏幕）不再占用麦克风。拖选区时也会收起，松手一秒后还收着才停，免得反复开关
    override func viewDidHide() {
        super.viewDidHide()
        hiding?.cancel()
        hiding = Task { [weak self] in
            repeat { try? await Task.sleep(for: .seconds(1)) } while NSEvent.pressedMouseButtons != 0 && !Task.isCancelled
            if !Task.isCancelled, let self, isHiddenOrHasHiddenAncestor { stop() }
        }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        hiding?.cancel()
        if timer == nil { refresh() }
    }

    deinit {
        timer?.invalidate()
        hiding?.cancel()
        source.stop()
    }

    override func draw(_ dirtyRect: NSRect) {
        let count = 7, w = (bounds.width - CGFloat(count - 1) * 2) / CGFloat(count)
        for i in 0..<count {
            let on = level * CGFloat(count) > CGFloat(i) + 0.15
            (on ? (i >= count - 1 ? NSColor.systemRed : i >= count - 3 ? .systemYellow : .systemGreen) : NSColor(white: 1, alpha: 0.22)).setFill()
            NSBezierPath(roundedRect: NSRect(x: CGFloat(i) * (w + 2), y: 2, width: w, height: bounds.height - 4), xRadius: 1, yRadius: 1).fill()
        }
    }
}
