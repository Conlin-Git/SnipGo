import AppKit
import AVFoundation
import ScreenCaptureKit

extension Notification.Name {
    static let recordingTick = Notification.Name("SnipGo.recordingTick")
    static let recordingStateChanged = Notification.Name("SnipGo.recordingStateChanged")
}

@MainActor
final class RecordingSession: NSObject, SCStreamDelegate {
    static private(set) var current: RecordingSession?

    static var isRecording: Bool { current != nil }

    private let snapshot: ScreenSnapshot
    private let display: SCDisplay
    private let rect: CGRect          // 屏幕本地坐标
    private var outputURL: URL?
    private var monitors = [Any]()
    private var info = RecordingInfo()
    private var pauseDate: Date?
    private var excluded: TimeInterval = 0
    private var countdown = 0
    private var progress = 0
    var paused: Bool { pauseDate != nil }
    var status: String {
        if isSaving { return progress == 0 ? "正在保存录屏…" : "正在混音 \(progress)%" }
        if countdown > 0 { return " \(countdown)…" }
        return (paused ? " 已暂停 " : " ") + Self.format(elapsed)
    }
    func togglePause() {
        guard startDate != nil, !stopping else { return }
        if let pauseDate {
            excluded += Date().timeIntervalSince(pauseDate)
            self.pauseDate = nil
        } else { pauseDate = Date() }
        recorder?.pause(paused, at: CMClockGetTime(CMClockGetHostTimeClock()))
        tick()
    }
    private var boundaries: [RecordingBoundary] = []
    private var keys: KeystrokeOverlay?
    private var camera: CameraOverlay?
    private var region: CGRect { rect.offsetBy(dx: snapshot.screen.frame.minX, dy: snapshot.screen.frame.minY) }
    private var stream: SCStream?
    private let rawURL: URL
    private var recorder: RecordingWriter?
    private var mixAudio = false
    private var streamEnded = false
    private var stopError: Error?
    private var stopTime: CMTime?
    private(set) var isSaving = false
    private var timer: Timer?
    private(set) var startDate: Date?
    private var stopping = false

    static func start(snapshot: ScreenSnapshot, rect: CGRect) {
        guard current == nil, let display = snapshot.display else { return }
        let session = RecordingSession(snapshot: snapshot, display: display, rect: rect)
        current = session
        session.showBoundaries()
        NotificationCenter.default.post(name: .recordingStateChanged, object: nil)
        Task { @MainActor in
            do {
                try await session.begin()
            } catch {
                guard current === session else { return }
                session.recorder?.cancel()
                try? FileManager.default.removeItem(at: session.rawURL)
                session.hideBoundaries()
                current = nil
                NotificationCenter.default.post(name: .recordingStateChanged, object: nil)
                if let reason = session.stopError { CaptureCoordinator.showError("无法开始录制", reason) }
                else if !session.stopping { CaptureCoordinator.showError("无法开始录制", error) }
            }
        }
    }

    static func stopCurrent() {
        current?.stop()
    }

    /// 退出应用前停止录制并等视频写完。没有收尾的 mp4 无法播放，直接退出会丢掉整段录屏。
    static func finishBeforeExit(timeout: TimeInterval = 120) {
        guard current != nil else { return }
        stopCurrent()
        let deadline = Date().addingTimeInterval(timeout)
        while current != nil, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    private init(snapshot: ScreenSnapshot, display: SCDisplay, rect: CGRect) {
        self.snapshot = snapshot
        self.display = display
        self.rect = rect
        let directory = AppSettings.saveDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.rawURL = directory.appendingPathComponent(".snipgo-\(UUID().uuidString).mp4")
        super.init()
    }

    var elapsed: TimeInterval { startDate.map { (pauseDate ?? Date()).timeIntervalSince($0) - excluded } ?? 0 }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }

    private var isFullScreen: Bool {
        let b = CGRect(origin: .zero, size: snapshot.screen.frame.size)
        return abs(rect.width - b.width) < 1 && abs(rect.height - b.height) < 1
    }

    private func begin() async throws {
        guard !stopping else { complete(saved: false); return }
        var useMic = AppSettings.recordMicrophone
        if useMic, !(await Permissions.ensureMicrophone()) {
            let alert = NSAlert()
            alert.messageText = "无法使用麦克风"
            alert.informativeText = "请在系统设置中允许 SnipGo 访问麦克风，或继续录制且不使用麦克风。"
            alert.addButton(withTitle: "不使用麦克风继续")
            alert.addButton(withTitle: "前往系统设置")
            alert.addButton(withTitle: "取消")
            let choice = alert.runModal()
            if choice == .alertSecondButtonReturn {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            }
            guard choice == .alertFirstButtonReturn else { complete(saved: false); return }
            useMic = false
        }

        guard !stopping else { complete(saved: false); return }
        // 摄像头和按键提示是普通浮窗，和桌面一起被录进去，要在开始采集前显示
        if AppSettings.recordCamera {
            if await Permissions.ensureCamera(), let overlay = CameraOverlay(region: region) {
                camera = overlay
            } else {
                CopyToast.show("无法使用摄像头，将只录制屏幕", success: false, near: CGPoint(x: region.midX, y: region.midY))
            }
        }
        if AppSettings.recordShowKeys { keys = KeystrokeOverlay(region: region) }
        guard !stopping else { complete(saved: false); return }
        if UserDefaults.standard.bool(forKey: "recordCountdown") {
            for seconds in [3, 2, 1] {
                guard !stopping else { complete(saved: false); return }
                countdown = seconds
                tick()
                try await Task.sleep(for: .seconds(1))
            }
            countdown = 0
            guard !stopping else { complete(saved: false); return }
        }
        let screens = NSScreen.screens
        guard screens.contains(where: { ScreenSnapshotter.displayID(of: $0) == display.displayID }) else {
            throw NSError(domain: "SnipGo", code: 4, userInfo: [NSLocalizedDescriptionKey: "录制屏幕已断开，请重新选择屏幕。"])
        }
        let filter = try await RecordingBoundary.captureFilter(for: display, excluding: boundaries)
        guard !stopping else { complete(saved: false); return }
        let scale = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : snapshot.screen.backingScaleFactor
        let refresh = snapshot.screen.maximumFramesPerSecond
        let fps = refresh > 0 ? min(60, refresh) : 60
        let cfg = SCStreamConfiguration()
        if !isFullScreen {
            cfg.sourceRect = ScreenSnapshotter.sourceRect(forLocal: rect, screenHeight: snapshot.screen.frame.height)
        }
        let size = AppSettings.recordResolution.outputSize(for: CGSize(width: rect.width * scale, height: rect.height * scale))
        cfg.width = Int(size.width)
        cfg.height = Int(size.height)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        var pointer: RecordingPointer?
        if AppSettings.recordShowClicks {
            pointer = RecordingPointer(region: region)
        }
        let color: RecordingColor = snapshot.screen.colorSpace?.cgColorSpace?.isWideGamutRGB == true ? .displayP3 : .rec709
        cfg.colorSpaceName = color.name
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = AppSettings.recordShowCursor
        cfg.showMouseClicks = false
        cfg.queueDepth = 6
        cfg.captureResolution = .best
        cfg.capturesAudio = AppSettings.recordSystemAudio
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 2
        cfg.captureMicrophone = useMic

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        let recorder = try RecordingWriter(url: rawURL, width: cfg.width, height: cfg.height, fps: fps, color: color,
                                           pointer: pointer, systemAudio: cfg.capturesAudio, microphone: useMic) { [weak self] error in
            Task { @MainActor in self?.requestStop(error: error) }
        }
        self.recorder = recorder
        mixAudio = cfg.capturesAudio && useMic
        try s.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: recorder.queue)
        if cfg.capturesAudio { try s.addStreamOutput(recorder, type: .audio, sampleHandlerQueue: recorder.queue) }
        if useMic { try s.addStreamOutput(recorder, type: .microphone, sampleHandlerQueue: recorder.queue) }
        stream = s
        try await s.startCapture()
        guard Self.current === self else { try? await s.stopCapture(); return }
        startDate = Date()
        if stopping { finishRecording(); return }
        // 记下点击位置，剪辑时可以据此自动放大
        info.density = CGFloat(cfg.width) / max(rect.width, 1)
        let note: (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.noteClick(NSEvent.mouseLocation) } }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: note) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown, handler: { note($0); return $0 }) { monitors.append(local) }
        if pointer != nil {
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            let handle: (NSEvent) -> Void = { [weak recorder] event in
                let up = [NSEvent.EventType.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(event.type)
                recorder?.click(at: NSEvent.mouseLocation, released: up)
            }
            if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handle) { monitors.append(global) }
            if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { handle($0); return $0 }) { monitors.append(local) }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    private func noteClick(_ point: CGPoint) {
        guard !paused, !stopping, region.contains(point) else { return }
        info.clicks.append(RecordedClick(time: elapsed, point: CGPoint(x: (point.x - region.minX) / region.width, y: (point.y - region.minY) / region.height)))
    }

    @objc private func screenChanged() {
        if !NSScreen.screens.contains(where: { ScreenSnapshotter.displayID(of: $0) == display.displayID }) {
            requestStop(error: RecordingWriter.error("录制的显示器已断开。"))
        }
    }

    private func tick() {
        NotificationCenter.default.post(name: .recordingTick, object: self)
    }

    func stop() { requestStop(error: nil) }

    private func requestStop(error: Error?) {
        guard Self.current === self, !isSaving else { return }
        if let error { stopError = error }
        if stopTime == nil { stopTime = CMClockGetTime(CMClockGetHostTimeClock()) }
        stopping = true
        timer?.invalidate()
        timer = nil
        if startDate != nil { finishRecording() }
    }

    private func finishRecording() {
        guard !isSaving, let stream, let recorder else { return }
        isSaving = true
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        NotificationCenter.default.removeObserver(self)
        NotificationCenter.default.post(name: .recordingStateChanged, object: nil)
        let end = stopTime ?? CMClockGetTime(CMClockGetHostTimeClock())
        Task {
            if !streamEnded {
                do { try await stream.stopCapture() } catch { stopError = stopError ?? error }
            }
            hideBoundaries()
            do {
                try await recorder.finish(at: end)
            } catch {
                try? FileManager.default.removeItem(at: rawURL)
                complete(saved: false)
                CaptureCoordinator.showError("无法完成录屏", error)
                return
            }
            var mixError: Error?
            if mixAudio {
                do { try await RecordingAudio.mixTracks(in: rawURL) { [self] value in
                    Task { @MainActor in
                        guard Self.current === self else { return }
                        self.progress = value
                        self.tick()
                    }
                } } catch { mixError = error }
            }
            do {
                while true {
                    let target = ImageOutput.uniqueURL(ext: "mp4")
                    do {
                        try FileManager.default.moveItem(at: rawURL, to: target)
                        outputURL = target
                        break
                    } catch let error as CocoaError where error.code == .fileWriteFileExists { continue }
                }
                complete(saved: true)
                if let error = mixError { CaptureCoordinator.showError("混音失败，已保存独立音轨", error) }
                else if let error = stopError { CaptureCoordinator.showError("录制中断，已保存收到的画面", error) }
            } catch {
                complete(saved: false)
                CaptureCoordinator.showError("录屏已保留在 \(rawURL.path)", error)
            }
        }
    }

    private func showBoundaries() {
        boundaries = NSScreen.screens.map { screen in
            let recordingHere = ScreenSnapshotter.displayID(of: screen) == display.displayID
            let panel = RecordingBoundary(screen: screen, localRect: recordingHere ? rect : nil)
            panel.displayIfNeeded()
            panel.orderFrontRegardless()
            return panel
        }
    }

    private func hideBoundaries() {
        keys?.close()
        keys = nil
        camera?.close()
        camera = nil
        for panel in boundaries {
            panel.orderOut(nil)
            panel.close()
        }
        boundaries.removeAll()
    }

    private func complete(saved: Bool) {
        guard Self.current === self else { return }
        hideBoundaries()
        timer?.invalidate()
        stream = nil
        recorder = nil
        Self.current = nil
        NotificationCenter.default.post(name: .recordingStateChanged, object: nil)
        if saved, let outputURL {
            ImageOutput.playCaptureSound()
            if AppSettings.recordsGIF { GIFExportPanel.run(outputURL, removesSource: true) }
            else if AppSettings.recordOpensEditor { RecordingEditor.show(outputURL, info: info) }
            else { NSWorkspace.shared.activateFileViewerSelecting([outputURL]) }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            self.streamEnded = true
            self.requestStop(error: error)
        }
    }
}
