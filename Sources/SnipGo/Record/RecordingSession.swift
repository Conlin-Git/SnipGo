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
        if isSaving { return progress == 0 ? "正在保存录屏…" : "\(rendering ? "正在合成" : "正在混音") \(progress)%" }
        if countdown > 0 { return " \(countdown)…" }
        return (paused ? " 已暂停 " : " ") + Self.format(elapsed)
    }
    func togglePause() {
        guard startDate != nil, !stopping else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if let pauseDate {
            excluded += Date().timeIntervalSince(pauseDate)
            skipped += now.seconds - (pauseClock ?? now.seconds)
            pauseClock = nil
            self.pauseDate = nil
        } else {
            pauseDate = Date()
            pauseClock = now.seconds
        }
        recorder?.pause(paused, at: now)
        camera?.recorder?.pause(paused, at: now)
        tick()
    }
    /// 与视频时间戳同一个时钟，扣除暂停；暂停或停止后为 nil
    private var clock: Double? {
        paused || stopping ? nil : CMClockGetTime(CMClockGetHostTimeClock()).seconds - skipped
    }
    private var skipped = 0.0
    private var pauseClock: Double?
    /// 指针和摄像头单独记录，录完再合成
    private let editsCursor: Bool
    private let editsCamera: Bool
    /// 录完要不要保留多条音轨，供剪辑时分别调音量
    private let opensEditor: Bool
    private let recordsGIF: Bool
    private let showClicks: Bool
    private let plan: Plan?
    private var cursor: CursorRecorder?
    private var package: RecordingPackage?
    private var rendering = false
    private var leaving = false
    private var bake: Task<URL, Error>?
    private var renderPanel: RenderPanel?
    private var skipsRendering = false
    private var boundaries: [RecordingBoundary] = []
    private var keys: KeystrokeOverlay?
    private var camera: CameraOverlay?
    private var doodle: RecordingDoodle?
    var isDrawing: Bool { doodle?.isActive == true }
    /// 开始或结束在画面上画标注
    func toggleDrawing() {
        guard startDate != nil, !stopping else { return }
        guard let doodle else { NSSound.beep(); return }
        doodle.toggle()
    }
    private var region: CGRect { windowFrame ?? rect.offsetBy(dx: snapshot.screen.frame.minX, dy: snapshot.screen.frame.minY) }
    /// 只录这个窗口；被挡住、移动都不影响
    private let window: CapturableWindow?
    private var windowFrame: CGRect?
    /// 窗口改变比例后，画面四周有留白时才有值
    private var placement: WindowPlacement?
    private var tracker: Timer?
    private var stream: SCStream?
    private let rawURL: URL
    private var cameraURL: URL { rawURL.deletingPathExtension().appendingPathExtension("camera.mp4") }
    private var recorder: RecordingWriter?
    private var draft: RecordingDraft?
    private var mixAudio = false
    private var streamEnded = false
    private var stopError: Error?
    private var stopTime: CMTime?
    private(set) var isSaving = false
    private var timer: Timer?
    private(set) var startDate: Date?
    private var stopping = false

    /// 命令行发起的录制：到时间自动停，结果交回调用方，不弹窗口。摄像头、按键提示和倒计时都不用，麦克风由调用方指定。
    struct Plan {
        var seconds: Double
        var microphone: Bool
        var done: (Result<URL, Error>) -> Void
    }

    static func start(snapshot: ScreenSnapshot, rect: CGRect, window: CapturableWindow? = nil, plan: Plan? = nil) {
        guard current == nil, let display = snapshot.display else { plan?.done(.failure(RecordingWriter.error("无法开始录制。"))); return }
        let session = RecordingSession(snapshot: snapshot, display: display, rect: rect, window: window, plan: plan)
        current = session
        session.showBoundaries()
        NotificationCenter.default.post(name: .recordingStateChanged, object: nil)
        Task { @MainActor in
            do {
                try await session.begin()
            } catch {
                guard current === session else { return }
                session.recorder?.cancel()
                session.camera?.recorder?.cancel()
                try? FileManager.default.removeItem(at: session.rawURL)
                session.draft?.close()
                session.hideBoundaries()
                current = nil
                NotificationCenter.default.post(name: .recordingStateChanged, object: nil)
                if let plan { plan.done(.failure(session.stopError ?? error)) }
                else if let reason = session.stopError { CaptureCoordinator.showError("无法开始录制", reason) }
                else if !session.stopping { CaptureCoordinator.showError("无法开始录制", error) }
            }
        }
    }

    static func stopCurrent() {
        current?.stop()
    }

    /// 退出应用前停止录制并等视频写完。没有收尾的 mp4 无法播放，直接退出会丢掉整段录屏。
    static func finishBeforeExit(timeout: TimeInterval = 120) {
        guard let session = current else { return }
        session.leaving = true   // 合成鼠标可能很久，退出时先保住录像，下次打开剪辑再合成
        session.bake?.cancel()
        stopCurrent()
        let deadline = Date().addingTimeInterval(timeout)
        while current != nil, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    private init(snapshot: ScreenSnapshot, display: SCDisplay, rect: CGRect, window: CapturableWindow?, plan: Plan?) {
        self.window = window
        self.plan = plan
        // 录制中调整偏好只影响下一段，分轨收尾必须和开始时的采集方式一致。
        recordsGIF = plan == nil && AppSettings.recordsGIF
        opensEditor = plan == nil && AppSettings.recordOpensEditor && !recordsGIF
        showClicks = AppSettings.recordShowClicks
        let layered = opensEditor && AppSettings.recordEditableCursor
        editsCursor = layered && AppSettings.recordShowCursor
        editsCamera = layered && AppSettings.recordCamera
        windowFrame = window?.rect
        self.snapshot = snapshot
        self.display = display
        self.rect = window == nil ? RecordingResolution.evenRegion(rect, scale: snapshot.screen.backingScaleFactor) : rect
        let directory = plan == nil ? AppSettings.saveDirectory : FileManager.default.temporaryDirectory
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
        var useMic = plan?.microphone ?? AppSettings.recordMicrophone
        if plan != nil, useMic, !(await Permissions.ensureMicrophone()) { throw RecordingWriter.error("SnipGo 没有麦克风权限。") }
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
        // 摄像头和按键提示是普通浮窗，和桌面一起被录进去，要在开始采集前显示；只录窗口时录不到
        if window != nil, plan == nil, (AppSettings.recordCamera && !editsCamera) || AppSettings.recordShowKeys {
            CopyToast.show(editsCamera ? "录制窗口时不含按键提示" : AppSettings.recordCamera ? "录制窗口时不含摄像头和按键提示，打开「录完可调整鼠标和摄像头」后可以录到摄像头" : "录制窗口时不含按键提示", success: false, near: CGPoint(x: region.midX, y: region.midY))
        }
        if AppSettings.recordCamera, window == nil || editsCamera, plan == nil {
            if await Permissions.ensureCamera(), let overlay = CameraOverlay(region: region, separateFile: editsCamera ? cameraURL : nil) {
                camera = overlay
            } else {
                CopyToast.show("无法使用摄像头，将只录制屏幕", success: false, near: CGPoint(x: region.midX, y: region.midY))
            }
        }
        if AppSettings.recordShowKeys, window == nil, plan == nil { keys = KeystrokeOverlay(region: region) }
        guard !stopping else { complete(saved: false); return }
        if plan == nil, UserDefaults.standard.bool(forKey: "recordCountdown") {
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
        var overlayScale: CGFloat?
        if plan == nil {
            // 画布也要在开始采集前铺好，才能排除在画面之外
            let k = AppSettings.recordResolution.outputSize(for: CGSize(width: region.width * snapshot.screen.backingScaleFactor, height: region.height * snapshot.screen.backingScaleFactor)).width / max(region.width, 1)
            overlayScale = k
            doodle = RecordingDoodle(region: region, scale: k) { [weak self] in self?.recorder?.setOverlay($0) }
            // 排除不掉的话宁可不提供画标注，也不能让工具条入镜，或连累按键提示录不进去
            if window == nil, let panels = doodle?.windows, !(await RecordingBoundary.canExclude(panels)) {
                doodle?.close()
                doodle = nil
            }
        }
        let filter: SCContentFilter
        if let window {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let target = content.windows.first(where: { $0.windowID == window.id }) else { throw RecordingWriter.error("窗口已经关闭。") }
            filter = SCContentFilter(desktopIndependentWindow: target)
        } else {
            filter = try await RecordingBoundary.captureFilter(for: display, excluding: boundaries + (editsCamera ? [camera?.panel].compactMap { $0 } : []) + (doodle?.windows ?? []))
        }
        guard !stopping else { complete(saved: false); return }
        let scale = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : snapshot.screen.backingScaleFactor
        let refresh = snapshot.screen.maximumFramesPerSecond
        let fps = min(AppSettings.recordFPS, refresh > 0 ? refresh : 60)
        let cfg = SCStreamConfiguration()
        let extent = window?.rect.size ?? rect.size
        if window != nil {
            cfg.ignoreShadowsSingleWindow = true
            cfg.scalesToFit = true   // 录制中改变窗口大小时缩放到同一画面
        } else if !isFullScreen {
            cfg.sourceRect = ScreenSnapshotter.sourceRect(forLocal: rect, screenHeight: snapshot.screen.frame.height)
        }
        let size = AppSettings.recordResolution.outputSize(for: CGSize(width: extent.width * scale, height: extent.height * scale))
        cfg.width = Int(size.width)
        cfg.height = Int(size.height)
        // 画布先按选区所在屏幕的倍率建好；窗口这时可能在另一种倍率的屏幕上，以实际输出为准
        if let doodle {
            let k = size.width / max(extent.width, 1)
            overlayScale = k
            doodle.scale = k
        }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        var pointer: RecordingPointer?
        if showClicks, !editsCursor {
            pointer = RecordingPointer(region: region)
        }
        let color: RecordingColor = snapshot.screen.colorSpace?.cgColorSpace?.isWideGamutRGB == true ? .displayP3 : .rec709
        cfg.colorSpaceName = color.name
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = AppSettings.recordShowCursor && !editsCursor
        cfg.showMouseClicks = false
        cfg.queueDepth = fps > 60 ? 8 : 6
        cfg.captureResolution = .best
        cfg.capturesAudio = AppSettings.recordSystemAudio
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 2
        cfg.captureMicrophone = useMic
        if useMic, let id = AppSettings.recordMicrophoneID, Microphone.devices.contains(where: { $0.uniqueID == id }) { cfg.microphoneCaptureDeviceID = id }

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        let recorder = try RecordingWriter(url: rawURL, width: cfg.width, height: cfg.height, fps: fps, color: color,
                                           pointer: pointer, systemAudio: cfg.capturesAudio, microphone: useMic, fillsCorners: window != nil, overlayScale: overlayScale) { [weak self] error in
            Task { @MainActor in self?.requestStop(error: error) }
        }
        self.recorder = recorder
        if plan == nil { draft = RecordingDraft(rawURL) }
        recorder.onPlacement = { [weak self] value in Task { @MainActor in self?.placement = value } }
        mixAudio = cfg.capturesAudio && useMic
        try s.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: recorder.queue)
        if cfg.capturesAudio { try s.addStreamOutput(recorder, type: .audio, sampleHandlerQueue: recorder.queue) }
        if useMic { try s.addStreamOutput(recorder, type: .microphone, sampleHandlerQueue: recorder.queue) }
        stream = s
        if editsCursor {
            cursor = CursorRecorder(region: { [weak self] in self?.region ?? .zero }, isOver: { [weak self] in self?.isOver($0) ?? false }, place: { [weak self] in self?.placement?.place($0) ?? $0 }) { [weak self] in self?.clock }
        }
        if window != nil { followWindow() }
        camera?.startRecording()
        try await s.startCapture()
        guard Self.current === self else { try? await s.stopCapture(); return }
        // 刚开始就停下，一帧画面都还没来：当作取消，不报「没有收到画面」
        if stopping, stopError == nil, recorder.origin == nil {
            if !streamEnded { try? await s.stopCapture() }
            recorder.cancel()
            try? FileManager.default.removeItem(at: rawURL)
            complete(saved: false)
            return
        }
        startDate = Date()
        if stopping { finishRecording(); return }
        // 记下点击位置，剪辑时可以据此自动放大
        info.density = CGFloat(cfg.width) / max(extent.width, 1)
        info.rate = fps
        let note: (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.noteClick(NSEvent.mouseLocation) } }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: note) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown, handler: { note($0); return $0 }) { monitors.append(local) }
        if pointer != nil {
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            let handle: (NSEvent) -> Void = { [weak recorder, weak self] event in
                let up = [NSEvent.EventType.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(event.type)
                guard up || MainActor.assumeIsolated({ self?.isOver(NSEvent.mouseLocation) == true && self?.isDrawing == false }) else { return }
                recorder?.click(at: NSEvent.mouseLocation, released: up)
            }
            if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handle) { monitors.append(global) }
            if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { handle($0); return $0 }) { monitors.append(local) }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if let plan {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(plan.seconds))
                self?.stop()
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    private func noteClick(_ point: CGPoint) {
        guard let clock, !isDrawing, NSMouseInRect(point, region, false), isOver(point) else { return }
        let at = CGPoint(x: (point.x - region.minX) / region.width, y: (point.y - region.minY) / region.height)
        info.clicks.append(RecordedClick(time: clock, point: placement?.place(at) ?? at))
    }

    /// 鼠标下面确实是录制的窗口，而不是挡在上面的其他窗口
    private func isOver(_ point: CGPoint) -> Bool {
        guard let window else { return true }
        return NSMouseInRect(point, region, false) && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == Int(window.id)
    }

    /// 窗口移动后，点击和指针的位置要跟着换算
    private func followWindow() {
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else { return }
                guard let frame = Self.frame(of: window.id) else { self.windowClosed(); return }   // 系统不一定通知，自己检查
                guard frame != self.windowFrame else { return }
                self.windowFrame = frame
                self.recorder?.move(to: frame)
                self.doodle?.move(to: frame)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tracker = timer
    }

    private func windowClosed() {
        guard !stopping else { return }
        CopyToast.show("窗口已关闭，录制结束", near: CGPoint(x: region.midX, y: region.midY))
        requestStop(error: nil)
    }

    /// 窗口现在的位置（Cocoa 全局坐标）；已关闭时为 nil
    static func frame(of id: CGWindowID) -> CGRect? {
        guard let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[CFString: Any]])?.first,
              let bounds = info[kCGWindowBounds] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds), let main = NSScreen.screens.first else { return nil }
        return CGRect(x: rect.minX, y: main.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    @objc private func screenChanged() {
        if window == nil, !NSScreen.screens.contains(where: { ScreenSnapshotter.displayID(of: $0) == display.displayID }) {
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
        stopTracking()
        NotificationCenter.default.removeObserver(self)
        NotificationCenter.default.post(name: .recordingStateChanged, object: nil)
        let end = stopTime ?? CMClockGetTime(CMClockGetHostTimeClock())
        let face = editsCamera ? camera : nil, placement = face?.placement(in: region)
        Task {
            if !streamEnded {
                do { try await stream.stopCapture() } catch { stopError = stopError ?? error }
            }
            hideBoundaries()
            do {
                try await recorder.finish(at: end)
            } catch {
                // 磁盘写满等情况下，前面写好的部分通常还能打开，留下来当成正常录屏
                let usable = plan == nil ? await RecordingDraft.isPlayable(rawURL) : false
                guard usable else {
                    try? FileManager.default.removeItem(at: rawURL)
                    face?.recorder?.cancel()
                    complete(saved: false, error: error)
                    if plan == nil { CaptureCoordinator.showError("无法完成录屏", error) }
                    return
                }
                stopError = stopError ?? error
            }
            let origin = recorder.origin?.seconds ?? 0
            info.clicks = info.clicks.map { RecordedClick(time: max(0, $0.time - origin), point: $0.point) }
            info.cursor = cursor?.track.starting(at: origin)
            info.sounds = recorder.sounds
            if let time = await face?.recorder?.finish() { info.camera = time.seconds - origin }
            defer {
                // 工程创建失败时保留已经写完的独立摄像头文件，让下次启动也能恢复。
                if info.camera != nil && package == nil {
                    RecordingDraft(cameraURL).close()
                } else {
                    try? FileManager.default.removeItem(at: cameraURL)
                }
            }
            var video = rawURL, renderError: Error?
            if opensEditor, info.needsRendering || mixAudio {
                // 混音前先留一份原始录像，音轨、鼠标和摄像头都还是分开的
                let rings = showClicks
                do {
                    package = try await RecordingStore.create(from: rawURL, camera: cameraURL, info: info) {
                        $0.cursor.showsClicks = rings
                        if let placement { $0.camera = placement }
                    }
                    if info.needsRendering { video = try await renderLayers() }
                } catch { if !leaving, !skipsRendering, info.needsRendering { renderError = error } }
            }
            var mixError: Error?
            if mixAudio, video == rawURL {
                do { try await RecordingAudio.mixTracks(in: rawURL) { [self] value in
                    Task { @MainActor in
                        guard Self.current === self else { return }
                        self.progress = value
                        self.tick()
                    }
                } } catch { mixError = error }
            }
            if plan != nil {
                outputURL = rawURL
                complete(saved: true)
                return
            }
            do {
                while true {
                    let target = ImageOutput.uniqueURL(ext: "mp4")
                    do {
                        try FileManager.default.moveItem(at: video, to: target)
                        if video != rawURL { try? FileManager.default.removeItem(at: rawURL) }
                        if let package { RecordingStore.link(target, to: package.id) }
                        outputURL = target
                        break
                    } catch let error as CocoaError where error.code == .fileWriteFileExists { continue }
                }
                complete(saved: true)
                if let error = renderError, package == nil {
                    let detail = info.camera == nil ? "" : "，摄像头文件保留在 \(cameraURL.path)"
                    CaptureCoordinator.showError("录屏已保存，无法创建剪辑工程\(detail)", error)
                } else if let error = renderError { CaptureCoordinator.showError("鼠标和摄像头没有合成进视频，可以在剪辑窗口里重新存储", error) }
                else if let error = mixError { CaptureCoordinator.showError("混音失败，已保存独立音轨", error) }
                else if let error = stopError { CaptureCoordinator.showError("录制中断，已保存收到的画面", error) }
            } catch {
                complete(saved: false)
                CaptureCoordinator.showError("录屏已保留在 \(video.path)", error)
            }
        }
    }

    /// 先按默认样子合成一份带鼠标和摄像头的视频，不剪辑也能直接用
    private func renderLayers() async throws -> URL {
        guard var package else { return rawURL }
        rendering = true
        progress = 0
        if leaving { throw CancellationError() }
        let created = package, target = rawURL
        let task = Task { try await RecordingExporter.export(created, nextTo: target) { [weak self] value in
            Task { @MainActor in
                guard let self, Self.current === self else { return }
                self.progress = max(1, Int(value * 100))
                self.renderPanel?.progress = value
                self.tick()
            }
        } }
        bake = task
        // 短录屏一下就好，不必闪一下窗口
        let delay = Task { [weak self] in
            try await Task.sleep(for: .seconds(1))
            try Task.checkCancellation()   // 刚好同时完成时不再打开
            self?.renderPanel = RenderPanel { self?.skipRendering() }
        }
        defer {
            delay.cancel()
            renderPanel?.close()
            renderPanel = nil
        }
        let video = try await task.value
        package.rendered = package.project
        try? RecordingStore.save(package)
        self.package = package
        return video
    }

    /// 不等合成：原始录像直接作为成片，工程保留，剪辑窗口里随时可以再合成
    private func skipRendering() {
        skipsRendering = true
        rendering = false
        progress = 0
        bake?.cancel()
    }

    private func showBoundaries() {
        guard window == nil else { return }   // 录窗口时照常使用其他应用，不变暗
        boundaries = NSScreen.screens.map { screen in
            let recordingHere = ScreenSnapshotter.displayID(of: screen) == display.displayID
            let panel = RecordingBoundary(screen: screen, localRect: recordingHere ? rect : nil)
            panel.displayIfNeeded()
            panel.orderFrontRegardless()
            return panel
        }
    }

    /// 开始失败、停止和取消都会走到这里，定时器不能留着空转
    private func stopTracking() {
        cursor?.stop()
        tracker?.invalidate()
        tracker = nil
    }

    private func hideBoundaries() {
        stopTracking()
        doodle?.close()
        doodle = nil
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

    private func complete(saved: Bool, error: Error? = nil) {
        guard Self.current === self else { return }
        if !saved { camera?.recorder?.cancel() }   // 没录成时不留下摄像头的临时文件
        hideBoundaries()
        timer?.invalidate()
        stream = nil
        recorder = nil
        draft?.close()
        draft = nil
        Self.current = nil
        NotificationCenter.default.post(name: .recordingStateChanged, object: nil)
        if let plan {
            plan.done(saved && outputURL != nil ? .success(outputURL!) : .failure(error ?? stopError ?? RecordingWriter.error("录制已取消。")))
            return
        }
        if saved, let outputURL {
            if !recordsGIF { RecentRecordings.enqueue(outputURL) }
            ImageOutput.playCaptureSound()
            if recordsGIF { GIFExportPanel.run(outputURL, removesSource: true) }
            else if opensEditor { RecordingEditor.show(outputURL, info: info) }
            else { NSWorkspace.shared.activateFileViewerSelecting([outputURL]) }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            self.streamEnded = true
            if let window = self.window, Self.frame(of: window.id) == nil { self.windowClosed() } else { self.requestStop(error: error) }
        }
    }
}
