import AppKit
import AVKit

/// 录完后的预览窗口：剪头尾、去掉声音、自动缩放、加背景、变速、转 GIF。文件在打开窗口前已经存好，直接关掉不会丢。
@MainActor
final class RecordingEditor: NSObject, NSWindowDelegate {
    private static var editors: [RecordingEditor] = []

    static func show(_ url: URL, info: RecordingInfo = RecordingInfo()) {
        let editor = RecordingEditor(url: url, info: info)
        editors.append(editor)
        NSApp.activate(ignoringOtherApps: true)
        editor.window.makeKeyAndOrderFront(nil)
    }

    private var url: URL
    private let window: NSWindow
    private let playerView = AVPlayerView()
    private let status = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private var buttons: [NSControl] = []
    private let zoomButton = NSButton(checkboxWithTitle: "自动缩放", target: nil, action: nil)
    private let backdropMenu = NSPopUpButton()
    private let speedMenu = NSPopUpButton()
    private static let speeds = [0.5, 1, 1.25, 1.5, 2, 4]
    private var info: RecordingInfo
    private var effects = RecordingEffects() { didSet { if effects != oldValue { applyPreview() } } }
    private var preview: Task<Void, Never>?
    private var trimButton: NSButton!
    private var saveButton: NSButton!
    private var muteButton: NSButton!
    private var export: Task<Void, Never>?
    private var duration = CMTime.zero
    private var hasAudio = false

    private init(url: URL, info: RecordingInfo) {
        self.url = url
        self.info = info
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = url.lastPathComponent
        window.representedURL = url
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 620, height: 400)
        window.delegate = self
        window.center()

        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = true
        trimButton = button("剪头尾", #selector(trim))
        muteButton = NSButton(checkboxWithTitle: "去掉声音", target: self, action: #selector(muteChanged))
        let gif = button("导出 GIF", #selector(exportGIF))
        let reveal = button("在访达中显示", #selector(revealFile))
        saveButton = button("存储剪辑", #selector(save))
        saveButton.keyEquivalent = "s"
        saveButton.keyEquivalentModifierMask = .command
        saveButton.toolTip = "替换原文件，原文件移到废纸篓"
        saveButton.isEnabled = false
        zoomButton.target = self
        zoomButton.action = #selector(effectsChanged)
        zoomButton.toolTip = "录制时点击过的地方自动放大"
        backdropMenu.addItem(withTitle: "无背景")
        backdropMenu.addItems(withTitles: Backdrop.presets.map(\.name))
        speedMenu.addItems(withTitles: Self.speeds.map { "\($0.formatted()) 倍速" })
        for menu in [backdropMenu, speedMenu] {
            menu.target = self
            menu.action = #selector(effectsChanged)
        }
        buttons = [trimButton, muteButton, zoomButton, backdropMenu, speedMenu, gif, saveButton]
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progress.isIndeterminate = false
        progress.maxValue = 1
        progress.isHidden = true
        progress.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let gap = NSView()
        gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let tools = NSStackView(views: [trimButton, zoomButton, backdropMenu, speedMenu, muteButton, gap])
        tools.spacing = 12
        tools.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 2, right: 14)
        let bar = NSStackView(views: [status, progress, spacer, reveal, gif, saveButton])
        bar.spacing = 10
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 12, right: 14)
        let stack = NSStackView(views: [playerView, tools, bar])
        stack.orientation = .vertical
        stack.spacing = 0
        window.contentView = stack
        playerView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        bar.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        tools.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        load()
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        return b
    }

    private func load() {
        let asset = AVURLAsset(url: url)
        playerView.player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        muteButton.state = .off
        zoomButton.state = .off
        zoomButton.isEnabled = !info.clicks.isEmpty
        if info.clicks.isEmpty { zoomButton.toolTip = "录制时没有点击，无法自动缩放" }
        backdropMenu.selectItem(at: 0)
        speedMenu.selectItem(at: Self.speeds.firstIndex(of: 1) ?? 0)
        effects = RecordingEffects()
        saveButton.isEnabled = false
        Task {
            duration = (try? await asset.load(.duration)) ?? .zero
            hasAudio = (try? await asset.loadTracks(withMediaType: .audio))?.isEmpty == false
            muteButton.isHidden = !hasAudio
            describe()
        }
    }

    /// 剪辑后保留的范围
    private var range: CMTimeRange {
        guard let item = playerView.player?.currentItem else { return .zero }
        let start = item.reversePlaybackEndTime.isNumeric ? max(item.reversePlaybackEndTime, .zero) : .zero
        let end = item.forwardPlaybackEndTime.isNumeric ? min(item.forwardPlaybackEndTime, duration) : duration
        return CMTimeRange(start: start, end: max(start, end))
    }

    private var isTrimmed: Bool { (duration - range.duration).seconds > 0.02 }

    private func describe() {
        let total = RecordingSession.format(duration.seconds.rounded())
        status.stringValue = isTrimmed ? "保留 \(RecordingSession.format(range.duration.seconds.rounded())) / \(total)" : total
        saveButton.isEnabled = export == nil && (isTrimmed || muteButton.state == .on || !effects.isEmpty)
    }

    @objc private func effectsChanged() {
        var next = RecordingEffects()
        next.zooms = zoomButton.state == .on
        next.speed = Self.speeds[max(0, speedMenu.indexOfSelectedItem)]
        if backdropMenu.indexOfSelectedItem > 0 {
            var backdrop = Backdrop.saved   // 留白、圆角沿用截图背景的设置
            backdrop.preset = backdropMenu.indexOfSelectedItem - 1
            next.backdrop = backdrop
        }
        effects = next
        describe()
    }

    /// 播放时直接看到缩放和背景，变速用播放速度模拟
    private func applyPreview() {
        guard let player = playerView.player, let item = player.currentItem else { return }
        player.defaultRate = Float(effects.speed)
        if player.rate > 0 { player.rate = Float(effects.speed) }
        let effects = effects, info = info
        preview?.cancel()
        preview = Task {
            let composition = try? await RecordingCompositor.composition(for: item.asset, effects: effects, info: info)
            if !Task.isCancelled { item.videoComposition = composition }
        }
    }

    @objc private func trim() {
        guard playerView.canBeginTrimming else { NSSound.beep(); return }
        playerView.beginTrimming { [weak self] _ in MainActor.assumeIsolated { self?.describe() } }
    }

    @objc private func muteChanged() {
        playerView.player?.isMuted = muteButton.state == .on
        describe()
    }

    @objc private func revealFile() { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    @objc private func save() {
        let source = url, range = range, mute = muteButton.state == .on, effects = effects, info = info
        run("正在存储…") { report in
            let result = try await RecordingTrimmer.export(source, range: range, muted: mute, effects: effects, info: info, progress: report)
            do {
                try FileManager.default.trashItem(at: source, resultingItemURL: nil)
                try FileManager.default.moveItem(at: result, to: source)
            } catch {
                // 放不回原处时另存一份，两份都保留
                let other = ImageOutput.uniqueURL(ext: "mp4")
                try FileManager.default.moveItem(at: result, to: other)
                return other
            }
            return source
        } done: { [weak self] saved in
            self?.url = saved
            self?.info.clicks = []   // 效果已经写进视频，点击时间也对不上了
            self?.window.title = saved.lastPathComponent
            self?.window.representedURL = saved
            self?.load()
        }
    }

    @objc private func exportGIF() {
        let source = url, range = range, effects = effects, info = info
        run("正在生成 GIF…") { report in
            let target = ImageOutput.uniqueURL(ext: "gif")
            guard !effects.isEmpty else {
                try await GIFExporter.export(source, to: target, range: range, progress: report)
                return target
            }
            let draft = try await RecordingTrimmer.export(source, range: range, muted: true, effects: effects, info: info) { report($0 * 0.5) }
            defer { try? FileManager.default.removeItem(at: draft) }
            try await GIFExporter.export(draft, to: target) { report(0.5 + $0 * 0.5) }
            return target
        } done: { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    }

    private func run(_ title: String, _ work: @escaping (@escaping @Sendable (Double) -> Void) async throws -> URL,
                     done: @escaping (URL) -> Void) {
        guard export == nil else { return }
        playerView.player?.pause()
        status.stringValue = title
        progress.doubleValue = 0
        progress.isHidden = false
        buttons.forEach { $0.isEnabled = false }
        export = Task {
            var result: Result<URL, Error>
            do {
                result = .success(try await work { value in Task { @MainActor [weak self] in self?.progress.doubleValue = value } })
            } catch { result = .failure(error) }
            export = nil
            progress.isHidden = true
            buttons.forEach { $0.isEnabled = true }
            zoomButton.isEnabled = !info.clicks.isEmpty
            describe()
            switch result {
            case .success(let url): done(url)
            case .failure(is CancellationError): break
            case .failure(let error): CaptureCoordinator.showError("导出失败", error)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        export?.cancel()
        preview?.cancel()
        playerView.player?.pause()
        playerView.player = nil
        Self.editors.removeAll { $0 === self }
    }
}

enum RecordingTrimmer {
    /// 截取一段视频到同目录的临时文件。剪过头尾时重新编码，直接封装会把剪掉的画面留在文件里。
    static func export(_ source: URL, range: CMTimeRange, muted: Bool, effects: RecordingEffects = RecordingEffects(), info: RecordingInfo = RecordingInfo(),
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let asset = AVURLAsset(url: source)
        let composition = AVMutableComposition()
        var full = CMTimeRange.zero
        for type in muted ? [AVMediaType.video] : [.video, .audio] {
            for track in try await asset.loadTracks(withMediaType: type) {
                let available = try await track.load(.timeRange)
                if type == .video { full = available }
                let part = available.intersection(range)
                guard part.duration > .zero else { continue }
                guard let copy = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw RecordingWriter.error("无法创建媒体轨道。") }
                try copy.insertTimeRange(part, of: track, at: part.start - range.start)
            }
        }
        guard composition.duration > .zero else { throw RecordingWriter.error("剪辑后没有内容。") }
        let whole = (full.duration - full.intersection(range).duration).seconds < 0.02 && effects.isEmpty
        if effects.speed != 1 {
            let length = composition.duration
            composition.scaleTimeRange(CMTimeRange(start: .zero, duration: length), toDuration: CMTimeMultiplyByFloat64(length, multiplier: 1 / effects.speed))
        }
        guard let session = AVAssetExportSession(asset: composition, presetName: whole ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality)
        else { throw RecordingWriter.error("无法导出视频。") }
        let start = range.start.seconds, speed = effects.speed
        session.videoComposition = try await RecordingCompositor.composition(for: composition, effects: effects, info: info) { start + $0 * speed }
        session.audioTimePitchAlgorithm = .spectral   // 变速不变调
        let target = source.deletingLastPathComponent().appendingPathComponent(".snipgo-\(UUID().uuidString).mp4")
        let monitor = Task {
            for await state in session.states(updateInterval: 0.2) {
                if case .exporting(let value) = state { progress(value.fractionCompleted) }
            }
        }
        defer { monitor.cancel(); withExtendedLifetime(asset) {} }
        do { try await session.export(to: target, as: .mp4) } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
        return target
    }
}

/// 录制格式选 GIF 时，录完直接转换；右下角显示进度，可以取消并保留 MP4
@MainActor
final class GIFExportPanel: NSObject {
    private static var current: [GIFExportPanel] = []
    private let panel: FloatingPanel
    private let bar = NSProgressIndicator()
    private var task: Task<Void, Never>?

    static func run(_ source: URL, removesSource: Bool) {
        let export = GIFExportPanel()
        current.append(export)
        export.start(source, removesSource: removesSource)
    }

    private override init() {
        let area = NSScreen.main?.visibleFrame ?? .zero
        panel = FloatingPanel(rect: NSRect(x: area.maxX - 276, y: area.minY + 16, width: 260, height: 74), level: .statusBar)
        super.init()
        let title = NSTextField(labelWithString: "正在生成 GIF…")
        title.textColor = ToolbarStyle.icon
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        cancel.toolTip = "停止转换，保留录好的 MP4"
        cancel.controlSize = .small
        bar.isIndeterminate = false
        bar.maxValue = 1
        let top = NSStackView(views: [title, NSView(), cancel])
        let stack = NSStackView(views: [top, bar])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.appearance = NSAppearance(named: .darkAqua)
        stack.frame = NSRect(origin: .zero, size: panel.frame.size)
        stack.autoresizingMask = [.width, .height]
        let background = HUDBackgroundView(frame: stack.frame)
        background.addSubview(stack)
        panel.contentView = background
        panel.canHide = false
        panel.orderFrontRegardless()
    }

    @objc private func cancel() { task?.cancel() }

    private func start(_ source: URL, removesSource: Bool) {
        task = Task {
            var result = source
            do {
                let target = ImageOutput.uniqueURL(ext: "gif")
                try await GIFExporter.export(source, to: target) { value in Task { @MainActor [weak self] in self?.bar.doubleValue = value } }
                result = target
                if removesSource { try? FileManager.default.removeItem(at: source) }
            } catch is CancellationError {
            } catch { CaptureCoordinator.showError("无法生成 GIF，已保留 MP4", error) }
            panel.close()
            Self.current.removeAll { $0 === self }
            NSWorkspace.shared.activateFileViewerSelecting([result])
        }
    }
}
