import AVFoundation
import SwiftUI

/// 剪辑窗口的状态：方案、选中项、播放和撤销
@MainActor
final class RecordingEditorModel: ObservableObject {
    enum Selection: Equatable { case clip(UUID), zoom(UUID), title(UUID), caption(UUID) }

    let player = AVPlayer()
    @Published private(set) var package: RecordingPackage
    @Published private(set) var url: URL
    @Published private(set) var project: RecordingProject
    @Published var selection: Selection?
    /// 成片中的播放位置（秒）
    @Published private(set) var playhead = 0.0
    @Published private(set) var isPlaying = false
    /// 音轨数量；0 为没有声音
    @Published private(set) var soundCount = 0
    var hasAudio: Bool { soundCount > 0 }
    /// 刚完成的操作说明，显示在底部
    @Published private(set) var notice: String?
    @Published private(set) var thumbnails: [CGImage] = []
    @Published private(set) var status: String?
    @Published private(set) var progress: Double?
    @Published var captionLanguage = CaptionMaker.defaultLanguage

    private var undoStack: [RecordingProject] = [], redoStack: [RecordingProject] = []
    private let asset: AVURLAsset
    private let camera: (asset: AVAsset, offset: Double)?
    private var observer: Any?
    private var refresh: Task<Void, Never>?
    private var needsTimeline = true
    private var job: Task<Void, Never>?
    private var continuous: (key: String, time: Date)?

    init(package: RecordingPackage, url: URL) {
        self.package = package
        self.url = url
        project = package.project
        asset = AVURLAsset(url: package.source)
        camera = package.cameraAsset
        player.actionAtItemEnd = .pause
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isSeeking else { return }
                self.playhead = min(max(0, time.seconds), self.project.duration)
                self.isPlaying = self.player.rate != 0
            }
        }
        rebuild(timeline: true)
        Task { await loadMedia() }
    }

    func close() {
        refresh?.cancel()
        job?.cancel()
        player.pause()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        player.replaceCurrentItem(with: nil)
    }

    private func loadMedia() async {
        soundCount = (try? await asset.loadTracks(withMediaType: .audio))?.count ?? 0
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 0, height: 96)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let count = 48
        var images: [CGImage] = []
        for i in 0..<count {
            let time = CMTime(seconds: package.project.length * (Double(i) + 0.5) / Double(count), preferredTimescale: 600)
            guard let image = try? await generator.image(at: time).image else { continue }
            images.append(image)
        }
        thumbnails = images
    }

    /// 原录像某一刻的缩略图
    func thumbnail(at source: Double) -> CGImage? {
        thumbnails.isEmpty ? nil : thumbnails[min(max(Int(source / project.length * Double(thumbnails.count)), 0), thumbnails.count - 1)]
    }

    func show(_ caption: RecordingProject.Caption) {
        selection = .caption(caption.id)
        if let place = project.places(from: caption.start, to: caption.end).first { seek(to: place.start + 0.01) }
    }

    var isDirty: Bool { project != package.rendered }
    var isBusy: Bool { job != nil }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    // MARK: 编辑

    /// 改动方案并记入撤销。key 相同的连续改动（拖滑杆、打字）并成一步。
    func edit(_ key: String? = nil, _ change: (inout RecordingProject) -> Void) {
        var next = project
        change(&next)
        guard next != project else { return }
        let merges = key != nil && continuous?.key == key && Date().timeIntervalSince(continuous?.time ?? .distantPast) < 1
        if !merges { push(project) }
        continuous = key.map { ($0, Date()) }
        apply(next)
    }

    /// 音轨名称；只有一条时不必区分
    func soundTitle(_ track: Int) -> String {
        guard soundCount > 1, let sounds = package.info.sounds, sounds.indices.contains(track) else { return "音量" }
        return sounds[track].title
    }

    private func push(_ old: RecordingProject) {
        undoStack.append(old)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    /// 拖动过程中直接换方案，不重建预览；松手时用 finishDrag 记成一步
    func drag(to next: RecordingProject) { project = next }

    func finishDrag(from old: RecordingProject) {
        guard project != old else { return }
        push(old)
        continuous = nil
        let next = project
        project = old
        apply(next)
    }

    func undo() {
        guard let old = undoStack.popLast() else { return }
        redoStack.append(project)
        continuous = nil
        apply(old)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(project)
        continuous = nil
        apply(next)
    }

    private func apply(_ next: RecordingProject) {
        let old = project
        project = next
        switch selection {
        case .clip(let id) where !next.clips.contains { $0.id == id }: selection = nil
        case .zoom(let id) where !next.zooms.contains { $0.id == id }: selection = nil
        case .title(let id) where !next.titles.contains { $0.id == id }: selection = nil
        case .caption(let id) where !next.captions.contains { $0.id == id }: selection = nil
        default: break
        }
        playhead = min(playhead, next.duration)
        notice = nil
        package.project = next
        try? RecordingStore.save(package)   // 随改随存，直接关窗口也不丢
        rebuild(timeline: old.clips != next.clips || old.muted != next.muted)
    }

    func split() { edit { $0.split(at: playhead) } }

    func addZoom() {
        let source = project.locate(playhead).source
        var id: UUID?
        edit { id = $0.addZoom(at: source) }
        if let id { selection = .zoom(id) } else { NSSound.beep() }
    }

    func addTitle() {
        let source = project.locate(playhead).source
        var id: UUID?
        edit { id = $0.addTitle(at: source) }
        if let id { selection = .title(id) }
    }

    /// 去掉没有动静的片段，合成一步撤销
    func removeIdle(_ mode: IdleFinder.Mode) {
        let package = package, length = project.length
        run("正在查找没有动静的片段…") { [weak self] report in
            let ranges = try await IdleFinder.find(in: package.source, info: package.info, length: length, mode: mode, progress: report)
            guard let self else { return }
            var removed = 0.0, next = project
            removed = next.remove(ranges)
            guard removed > 0.05 else { notice = "没有找到超过 \(IdleFinder.shortest.formatted()) 秒的空闲"; return }
            edit { $0 = next }
            notice = String(format: "去掉了 %.1f 秒空闲，⌘Z 撤销", removed)
        }
    }

    func addZoomsFromClicks() {
        edit { $0.zooms = AutoZoom.zooms(for: package.info.clicks, length: $0.length) }
    }

    func deleteSelection() {
        switch selection {
        case .clip(let id): if project.clips.count > 1 { edit { $0.removeClip(id) } } else { NSSound.beep() }
        case .zoom(let id): edit { $0.zooms.removeAll { $0.id == id } }
        case .title(let id): edit { $0.titles.removeAll { $0.id == id } }
        case .caption(let id): edit { $0.captions.removeAll { $0.id == id } }
        case nil: NSSound.beep()
        }
    }

    // MARK: 播放

    private var isSeeking = false

    func togglePlay() {
        if player.rate != 0 { player.pause(); isPlaying = false; return }
        if playhead >= project.duration - 0.05 { seek(to: 0) }
        player.play()
        isPlaying = true
    }

    func seek(to time: Double) {
        playhead = min(max(0, time), project.duration)
        isSeeking = true
        let target = playhead
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in if self?.playhead == target { self?.isSeeking = false } }
        }
    }

    /// 片段变了要换新的播放内容；只改效果时更换合成即可
    private func rebuild(timeline: Bool) {
        refresh?.cancel()
        if timeline { needsTimeline = true }   // 被后面的刷新取消时，由后面的补上
        let project = project, info = package.info
        refresh = Task {
            do {
                if needsTimeline {
                    let content = try await RecordingCompositor.timeline(asset, camera: camera, project: project)
                    let effects = try await RecordingCompositor.effects(for: content, project: project, info: info)
                    guard !Task.isCancelled else { return }
                    let item = AVPlayerItem(asset: content)
                    item.audioTimePitchAlgorithm = .spectral
                    item.videoComposition = effects
                    item.audioMix = try await RecordingCompositor.mix(for: content, project: project)
                    let resume = player.rate != 0
                    player.replaceCurrentItem(with: item)
                    needsTimeline = false
                    seek(to: playhead)
                    if resume { player.play() }
                } else if let item = player.currentItem {
                    let effects = try await RecordingCompositor.effects(for: item.asset, project: project, info: info)
                    guard !Task.isCancelled else { return }
                    item.videoComposition = effects
                    item.audioMix = try await RecordingCompositor.mix(for: item.asset, project: project)
                    if player.rate == 0 { seek(to: playhead) }   // 暂停时也要重画当前画面
                }
            } catch { if !Task.isCancelled { status = "预览失败：\(error.localizedDescription)" } }
        }
    }

    // MARK: 字幕与导出

    private func run(_ title: String, _ work: @escaping (@escaping @Sendable (Double) -> Void) async throws -> Void) {
        guard job == nil else { return }
        player.pause()
        isPlaying = false
        status = title
        progress = 0
        job = Task {
            var failure: Error?
            do { try await work { value in Task { @MainActor [weak self] in if self?.job != nil { self?.progress = value } } } } catch { failure = error }
            job = nil
            status = nil
            progress = nil
            if let failure, !(failure is CancellationError), !Task.isCancelled { CaptureCoordinator.showError("没有完成", failure) }
        }
    }

    func cancelJob() { job?.cancel() }

    func makeCaptions() {
        let source = package.source, language = captionLanguage, microphone = package.info.sounds?.firstIndex(of: .microphone)
        run("正在准备声音…") { [weak self] _ in
            let captions = try await CaptionMaker.make(from: source, microphone: microphone, language: language) { text in Task { @MainActor in if self?.job != nil { self?.status = text } } }
            try Task.checkCancellation()
            self?.edit { $0.captions = captions; $0.showsCaptions = true }
        }
    }

    func exportSRT() {
        let target = url.deletingPathExtension().appendingPathExtension("srt")
        do {
            try CaptionMaker.srt(project).write(to: target, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } catch { CaptureCoordinator.showError("无法导出字幕", error) }
    }

    /// 导出并替换成片；done 在成功后调用
    func save(done: (() -> Void)? = nil) {
        let package = package, target = url, project = project
        run("正在存储…") { [weak self] report in
            let draft = try await RecordingExporter.export(package, nextTo: target, progress: report)
            try Task.checkCancellation()
            let place = try RecordingExporter.replace(target, with: draft, project: package.id)
            guard let self else { return }
            url = place
            self.package.rendered = project
            try? RecordingStore.save(self.package)
            Task { await RecentRecordings.add(place) }
            done?()
        }
    }

    func exportGIF() {
        let package = package, target = url
        run("正在生成 GIF…") { report in
            var silent = package.project
            silent.muted = true
            let draft = try await RecordingExporter.export(package, project: silent, nextTo: target, full: false) { report($0 * 0.5) }
            defer { try? FileManager.default.removeItem(at: draft) }
            let gif = ImageOutput.uniqueURL(ext: "gif")
            try await GIFExporter.export(draft, to: gif) { report(0.5 + $0 * 0.5) }
            await RecentRecordings.add(gif)
            NSWorkspace.shared.activateFileViewerSelecting([gif])
        }
    }
}
