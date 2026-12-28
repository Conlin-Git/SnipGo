import AVFoundation
import SwiftUI

/// 剪辑窗口的状态：方案、选中项、播放和撤销
@MainActor
final class RecordingEditorModel: ObservableObject {
    enum Selection: Equatable { case clip(UUID), zoom(UUID), title(UUID), caption(UUID) }

    let player = AVPlayer()
    @Published private(set) var package: RecordingPackage
    @Published private(set) var url: URL
    @Published private(set) var project: RecordingProject {
        didSet {
            // 拖动时只更新预览工程，松手才落盘。两种状态的坐标都必须及时更新。
            if project.clips != oldValue.clips {
                clipStarts = project.starts
                timelineDuration = project.duration
            }
        }
    }
    private(set) var clipStarts: [Double]
    private(set) var timelineDuration: Double
    @Published var selection: Selection?
    /// 成片中的播放位置（秒）
    @Published private(set) var playhead = 0.0
    @Published private(set) var isPlaying = false
    /// 音轨数量；0 为没有声音
    @Published private(set) var soundCount = 0
    var hasAudio: Bool { soundCount > 0 }
    /// 成片里系统声音和麦克风还是两条音轨（混音失败过，或异常退出后找回的）。没有改动也可以再存一次来混音
    private(set) var isUnmixed = false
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
    private var needsRefresh = false, needsTimeline = true, needsEffects = true
    private var previewFailed = false
    private let cache = RenderingCache()
    private var media: Task<Void, Never>?
    private var saving: Task<Void, Never>?
    private var needsWrite = false
    private var quitting: Any?
    private var job: Task<Void, Never>?
    private var continuous: (key: String, time: Date)?

    init(package: RecordingPackage, url: URL) {
        self.package = package
        self.url = url
        project = package.project
        clipStarts = package.project.starts
        timelineDuration = package.project.duration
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
        quitting = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.writeNow() }
        }
        rebuild(timeline: true)
        media = Task { await loadMedia() }
    }

    func close() {
        writeNow()
        if let quitting { NotificationCenter.default.removeObserver(quitting) }
        quitting = nil
        media?.cancel()
        refresh?.cancel()
        job?.cancel()
        player.pause()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        player.replaceCurrentItem(with: nil)
    }

    private func loadMedia() async {
        soundCount = (try? await asset.loadTracks(withMediaType: .audio))?.count ?? 0
        if soundCount > 1 { isUnmixed = ((try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio))?.count ?? 0) > 1 }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 0, height: 96)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let count = 48
        var images: [CGImage] = []
        for i in 0..<count {
            let time = CMTime(seconds: package.project.length * (Double(i) + 0.5) / Double(count), preferredTimescale: 600)
            let image = try? await generator.image(at: time).image
            guard !Task.isCancelled else { return }   // 窗口已经关了
            if let image { images.append(image) }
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
        guard project != old else {
            // 若拖到一半存储过又回到起点，恢复草稿但不增加空的撤销步骤。
            if package.project != project { package.project = project; writeSoon() }
            return
        }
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
        writeSoon()   // 随改随存，直接关窗口也不丢
        var quieter = old
        quieter.volumes = next.volumes
        rebuild(timeline: old.clips != next.clips || old.muted != next.muted || old.camera.hidden != next.camera.hidden, effects: quieter != next)
    }

    /// 拖滑杆时每秒改动上百次，隔一会儿写一次就够；关窗口、退出应用、开始导出前会立刻写完
    private func writeSoon() {
        needsWrite = true
        guard saving == nil else { return }
        saving = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { writeNow() }
        }
    }

    @discardableResult
    func writeNow() -> Bool {
        guard needsWrite else { return true }
        saving?.cancel()
        saving = nil
        do {
            try RecordingStore.save(package)
            needsWrite = false
            if notice == Self.writeFailure { notice = nil }
            return true
        } catch {
            notice = Self.writeFailure
            return false
        }
    }

    private static let writeFailure = "剪辑方案未保存，请检查磁盘空间和写入权限"

    func split() { edit { $0.split(at: playhead) } }

    func addZoom() {
        let source = project.locate(playhead).source
        var id: UUID?
        edit { id = $0.addZoom(at: source) }
        if let id { selection = .zoom(id) } else { NSSound.beep() }
    }

    func addTitle() {
        let position = project.locate(playhead)
        var id: UUID?
        edit { id = $0.addTitle(at: position.source, in: position.index) }
        if let id { selection = .title(id) }
    }

    /// 去掉没有动静的片段，合成一步撤销
    func removeIdle(_ mode: IdleFinder.Mode) {
        let package = package, snapshot = project, camera = project.camera.hidden ? nil : package.cameraAsset
        run("正在查找没有动静的片段…") { [weak self] report in
            let ranges = try await IdleFinder.find(in: package.source, info: package.info, length: snapshot.length, mode: mode,
                                                   camera: camera, project: snapshot, progress: report)
            try Task.checkCancellation()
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

    private(set) var isSeeking = false
    private var seeks = 0

    func togglePlay() {
        if player.rate != 0 { player.pause(); isPlaying = false; return }
        if playhead >= project.duration - 0.05 { seek(to: 0) }
        player.play()
        isPlaying = true
    }

    func seek(to time: Double) {
        playhead = min(max(0, time), project.duration)
        isSeeking = true
        seeks += 1
        // 认次数，不认位置：等待途中剪短片段会挪动 playhead，按位置比对就再也等不到
        let number = seeks
        player.seek(to: CMTime(seconds: playhead, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in if self?.seeks == number { self?.isSeeking = false } }
        }
    }

    /// 片段变了要换新的播放内容；只改效果时更换合成，只改音量时换混音即可。
    /// 一次只准备一份：途中又有改动就先换上这一份，再接着做最新的，拖滑杆时预览一直跟着变，也不会积压。
    private func rebuild(timeline: Bool, effects: Bool = true) {
        if timeline { needsTimeline = true }
        if effects { needsEffects = true }
        needsRefresh = true
        guard refresh == nil else { return }
        refresh = Task {
            while needsRefresh, !Task.isCancelled {
                needsRefresh = false
                await updatePreview()
            }
            refresh = nil
        }
    }

    private func updatePreview() async {
        // 用已经确定的方案：project 在时间线上拖动时是半途的样子，松手放回原处就不会再刷新
        let project = package.project, info = package.info, timeline = needsTimeline, redraws = needsEffects
        (needsTimeline, needsEffects) = (false, false)
        do {
            if timeline {
                let content = try await RecordingCompositor.timeline(asset, camera: camera, project: project)
                let effects = try await RecordingCompositor.effects(for: content, project: project, info: info, cache: cache)
                let mix = try await RecordingCompositor.mix(for: content, project: project)
                guard !Task.isCancelled else { return }
                let item = AVPlayerItem(asset: content)
                item.audioTimePitchAlgorithm = .spectral
                item.videoComposition = effects
                item.audioMix = mix
                let resume = player.rate != 0
                player.replaceCurrentItem(with: item)
                seek(to: playhead)
                if resume { player.play() }
            } else if let item = player.currentItem {
                let effects = redraws ? try await RecordingCompositor.effects(for: item.asset, project: project, info: info, cache: cache) : nil
                let mix = try await RecordingCompositor.mix(for: item.asset, project: project)
                guard !Task.isCancelled else { return }
                item.audioMix = mix
                if redraws {
                    item.videoComposition = effects
                    if player.rate == 0 { seek(to: playhead) }   // 暂停时也要重画当前画面
                }
            }
            if previewFailed { previewFailed = false; status = nil }
        } catch {
            guard !Task.isCancelled else { return }
            // 没做成的留给下一次改动补上
            if timeline { needsTimeline = true }
            if redraws { needsEffects = true }
            status = "预览失败：\(error.localizedDescription)"
            previewFailed = true
        }
    }

    // MARK: 字幕与导出

    private func run(_ title: String, _ work: @escaping (@escaping @Sendable (Double) -> Void) async throws -> Void) {
        guard job == nil else { return }
        writeNow()
        player.pause()
        isPlaying = false
        status = title
        previewFailed = false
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
        do {
            let target = try CaptionMaker.exportSRT(project, nextTo: url)
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } catch { CaptureCoordinator.showError("无法导出字幕", error) }
    }

    /// 导出并替换成片；done 在成功后调用
    func save(done: (() -> Void)? = nil) {
        // 按住鼠标拖动时 package.project 还是上次松手的方案。输出和已存标记都用按下存储时的画面。
        let package = package, target = url, project = project
        run("正在存储…") { [weak self] report in
            let draft = try await RecordingExporter.export(package, project: project, nextTo: target, progress: report)
            defer { try? FileManager.default.removeItem(at: draft) }   // 取消或放不过去时不留下隐藏的大文件；已经换过去的不受影响
            try Task.checkCancellation()
            let place = try RecordingExporter.replace(target, with: draft, project: package.id)
            guard let self else { return }
            url = place
            // 存储可能在松手之前完成。草稿保留当前编辑位置，成片只对应按下 ⌘S 时的方案。
            self.package.project = self.project
            self.package.rendered = project
            isUnmixed = false
            needsWrite = true
            RecentRecordings.enqueue(place)
            if writeNow() { done?() }
        }
    }

    func exportGIF() {
        let package = package, target = url, project = project
        run("正在生成 GIF…") { report in
            var silent = project
            silent.muted = true
            let draft = try await RecordingExporter.export(package, project: silent, nextTo: target, full: false) { report($0 * 0.5) }
            defer { try? FileManager.default.removeItem(at: draft) }
            let gif = try await GIFExporter.export(draft, to: ImageOutput.uniqueURL(ext: "gif"), unique: true) { report(0.5 + $0 * 0.5) }
            await RecentRecordings.add(gif)
            NSWorkspace.shared.activateFileViewerSelecting([gif])
        }
    }
}
