import AppKit
import ScreenCaptureKit
import SnipCore
import SwiftUI
import Translation

/// 用系统翻译框架翻译一组同语言的文字。macOS 15 只能从 SwiftUI 的 translationTask 里拿到会话，所以要挂在界面上。
@MainActor
final class UnitTranslator: ObservableObject {
    @Published var config: TranslationSession.Configuration?
    /// 一次请求。拿到结果、出错、取消、等不到会话，哪个先发生就以哪个结束，只结束一次
    private final class Job {
        let source: String, target: String, texts: [String]
        var started = false
        var done: CheckedContinuation<[String], Error>?
        init(source: String, target: String, texts: [String]) { (self.source, self.target, self.texts) = (source, target, texts) }
    }
    private var current: Job?
    /// 多久拿不到会话就算失败。只算等会话的时间：拿到之后可能要下载语言包，由系统和用户决定多久
    var patience = Duration.seconds(TranslateLanguages.sessionPatience)

    func translate(_ texts: [String], from source: String, to target: String) async throws -> [String] {
        cancel()
        let job = Job(source: source, target: target, texts: texts)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                job.done = done
                current = job
                var next = config ?? TranslationSession.Configuration()
                next.source = Locale.Language(identifier: source)
                next.target = Locale.Language(identifier: target)
                next.invalidate()
                config = next
                Task { [weak self, patience] in
                    try? await Task.sleep(for: patience)
                    if !job.started { self?.finish(job, .failure(TranslateLanguages.NoSession())) }
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(job, .failure(CancellationError())) }
        }
    }

    func run(_ session: TranslationSession) async {
        guard let job = current, !job.started else { return }
        // 语言对不上，说明是上一次请求留下的会话；这次的会话随后就到
        if let source = session.sourceLanguage.flatMap(TranslateLanguages.normalizedID), source != job.source { return }
        if let target = session.targetLanguage.flatMap(TranslateLanguages.normalizedID), target != job.target { return }
        job.started = true
        do {
            let replies = try await session.translations(from: job.texts.enumerated().map { TranslationSession.Request(sourceText: $1, clientIdentifier: String($0)) })
            var result = job.texts
            for reply in replies { if let i = reply.clientIdentifier.flatMap({ Int($0) }), result.indices.contains(i) { result[i] = reply.targetText } }
            finish(job, .success(result))
        } catch { finish(job, .failure(error)) }
    }

    func cancel() {
        if let current { finish(current, .failure(CancellationError())) }
    }

    private func finish(_ job: Job, _ result: Result<[String], Error>) {
        if current === job { current = nil }
        job.done?.resume(with: result)
        job.done = nil
    }
}

/// 反复识别并翻译同一块屏幕区域。画面没变时不识别，文字没变时不翻译。
@MainActor
final class LiveTranslationModel: ObservableObject {
    @Published private(set) var text = ""
    /// 盖在原位的译文图层
    @Published private(set) var layer: CGImage?
    @Published private(set) var problem: String?
    @Published private(set) var target: String
    @Published var paused = false {
        didSet {
            guard paused, !oldValue else { return }
            // 保留暂停前的字幕，废弃已经在识别、翻译或渲染的帧。恢复时即使画面静止也重新取帧。
            revision += 1
            signature = []
            confirmingText = nil
            source = ""
            pending = nil
            delay = 0
        }
    }
    @Published var covers = AppSettings.defaults.bool(forKey: "liveTranslateCovers") {
        didSet { AppSettings.defaults.set(covers, forKey: "liveTranslateCovers"); redo() }
    }
    nonisolated static let intervals = [0.5, 1, 2, 5]
    @Published var interval: Double = { let v = AppSettings.defaults.double(forKey: "liveTranslateInterval"); return intervals.contains(v) ? v : 1 }() {
        didSet { AppSettings.defaults.set(interval, forKey: "liveTranslateInterval") }
    }

    private let capture: () async throws -> CGImage
    private let translate: ([String], String, String) async throws -> [String]
    var recognize: (CGImage) async throws -> [TextFragment] = { try await TextRecognizer.recognize($0) }
    private var userTarget: String?
    private var signature: [UInt8] = []
    private var confirmingText: String?
    private var source = ""
    private var empties = 0
    /// 换语言或换显示方式时加一，途中的旧结果据此丢弃
    private var revision = 0
    private var cache: [String: String] = [:]
    /// 暂时没译成的文字和语言，到时间再试；画面没变时不用重新识别
    private var pending: (text: RecognizedText, languages: Set<String>, time: Date)?
    private var delay: TimeInterval = 0
    var supports: (_ source: String, _ target: String) async -> Bool = { source, target in
        await LanguageAvailability().status(from: Locale.Language(identifier: source), to: Locale.Language(identifier: target)) != .unsupported
    }
    private(set) var recognitions = 0
    private var loop: Task<Void, Never>?

    init(capture: @escaping () async throws -> CGImage, translate: @escaping ([String], String, String) async throws -> [String]) {
        self.capture = capture
        self.translate = translate
        target = TranslateLanguages.defaultTarget(forSource: nil)
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !self.paused { await self.tick() }
                try? await Task.sleep(for: .seconds(self.interval))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    func setTarget(_ id: String) {
        if id != target { text = ""; problem = nil }
        userTarget = id
        target = id
        AppSettings.defaults.set(id, forKey: SettingsKey.translateTarget)
        redo()
    }

    /// 换语言或换显示方式后，下一次重新处理
    private func redo() {
        signature = []
        confirmingText = nil
        source = ""
        layer = nil   // 暂停时不会再取帧，切换显示方式也要立刻撤掉旧图层
        revision += 1
        pending = nil
        delay = 0
    }

    func tick() async {
        guard !paused, !Task.isCancelled else { return }
        let started = revision
        do {
            // 截图可能有上千万像素，缩小、排版和比较都放到后台，译文条才不会一卡一卡
            let image = try await capture(), previous = signature
            let (now, changed) = await Task.detached(priority: .userInitiated) {
                let now = Self.signature(image)
                return (now, Self.changed(previous, now))
            }.value
            guard !Task.isCancelled, started == revision else { return }
            guard changed || confirmingText != nil else {
                // 画面没变就不再识别，只把上次没译成的段落再试一次
                if let pending, pending.time <= Date() { await show(pending.text, on: image) }
                return
            }
            let fragments = try await recognize(image), before = source
            let (recognized, change) = await Task.detached(priority: .userInitiated) {
                let text = TextLayout.analyze(fragments)
                return (text, Self.compare(before, text.text))
            }.value
            guard !Task.isCancelled, started == revision else { return }
            signature = now
            recognitions += 1
            let confirming = confirmingText
            confirmingText = nil
            guard !recognized.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // 字幕切换时会有一瞬间没有文字，连续两次都没有才清空
                empties += 1
                if empties > 1 { text = ""; layer = nil; source = ""; pending = nil; problem = nil; delay = 0 } else { signature = [] }
                return
            }
            empties = 0
            if change == .possibleMisread, !covers, confirming != recognized.text {
                // 形近字要连续两帧识别成同一份新文字。即使画面静止也再确认一次。
                confirmingText = recognized.text
                return
            }
            if change != .unchanged { pending = nil; delay = 0 }
            if change == .unchanged, !covers, (pending?.time ?? .distantFuture) > Date() { return }
            await show(recognized, on: image)
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, started == revision else { return }
            problem = error.localizedDescription
            signature = []
            confirmingText = nil
            source = ""
            layer = nil
        }
    }

    /// 翻译并显示。某种语言翻译不了或暂时失败时保留那几段的原文，其他段照常翻译。
    private func show(_ recognized: RecognizedText, on image: CGImage) async {
        let revision = revision, waiting = pending.map { $0.time > Date() ? $0.languages : [] } ?? []
        var units = recognized.units(for: recognized.text)
        let context = TextLanguage.Context(recognized.text), languages = units.map { TextLanguage.identify($0.text, in: context) }
        let main = TextLanguage.dominant(zip(languages, units).map { ($0, $1.text) })
        if userTarget == nil { target = TranslateLanguages.defaultTarget(forSource: main) }
        let target = target
        var done = Set<Int>(), unsupported: [String] = [], failed = Set<String>(), failure: String?
        // 在统计缺失项前淘汰，避免同一帧原本命中的译文在请求返回时被一并清掉。
        if cache.count > 800 { cache.removeAll() }
        for language in Set(languages.compactMap { $0 }).sorted() where language != target {
            guard !Task.isCancelled, revision == self.revision else { return }
            let indices = languages.indices.filter { languages[$0] == language }
            let missing = indices.filter { cache[Self.key(language, target, units[$0].text)] == nil }
            if !missing.isEmpty {
                if waiting.contains(language) { failed.insert(language) }
                else if await !supports(language, target) { unsupported.append(language) }
                else {
                    guard !Task.isCancelled, revision == self.revision else { return }
                    do {
                        let replies = try await translate(missing.map { units[$0].text }, language, target)
                        guard !Task.isCancelled, revision == self.revision else { return }
                        for (i, reply) in zip(missing, replies) { cache[Self.key(language, target, units[i].text)] = reply }
                    } catch {
                        guard !Task.isCancelled else { return }
                        failed.insert(language)
                        failure = error.localizedDescription
                    }
                }
            }
            for i in indices { if let reply = cache[Self.key(language, target, units[i].text)] { units[i].text = reply; done.insert(i) } }
        }
        guard !Task.isCancelled, revision == self.revision else { return }
        source = recognized.text
        if failed.isEmpty { pending = nil; delay = 0 }
        else if failure != nil {
            // 先马上重试一次，之后越等越久，最多半分钟
            pending = (recognized, failed, Date() + delay)
            delay = min(max(delay * 2, 2), 30)
        } else { pending?.text = recognized }
        if done.isEmpty, !failed.isEmpty { if let failure { problem = failure } }
        else if done.isEmpty, !unsupported.isEmpty { problem = "系统不支持 \(unsupported.map(TranslateLanguages.displayName).joined(separator: "、")) → \(TranslateLanguages.displayName(target)) 的翻译" }
        else { problem = nil }
        text = units.map { $0.lead + $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if covers {
            let shown = done.sorted().map { units[$0] }.filter { !$0.lines.isEmpty }
            let rendered = shown.isEmpty ? nil : await Task.detached(priority: .userInitiated) { TranslationOverlay.render(shown, on: image) }.value
            guard !Task.isCancelled, revision == self.revision else { return }
            layer = rendered
        } else { layer = nil }
    }

    private static func key(_ a: String, _ b: String, _ text: String) -> String { "\(a)>\(b)|\(text)" }

    /// 大图每约 6 像素取一个灰度样本，让单个字母的变化也能触发识别。每边最多 640 个样本。
    nonisolated static func signature(_ image: CGImage) -> [UInt8] {
        let step = min(6, max(1, image.width / 96))
        let w = min(640, (image.width + step - 1) / step)
        let h = min(640, (image.height + step - 1) / step)
        var data = [UInt8](repeating: 0, count: w * h)
        data.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return data
    }

    nonisolated static func changed(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        a.count != b.count || a.indices.contains { abs(Int(a[$0]) - Int(b[$0])) > 6 }
    }

    /// 单帧比较允许轻微的识别抖动，连续两帧见到差异时仍需更新。
    nonisolated static func isSame(_ a: String, _ b: String) -> Bool {
        compare(a, b) != .different
    }

    private enum TextChange: Sendable { case unchanged, possibleMisread, different }

    nonisolated private static func compare(_ a: String, _ b: String) -> TextChange {
        // 数量、符号和单位变化会改变语义，含数字的文本只忽略空白和大小写。
        if a.contains(where: \.isNumber) || b.contains(where: \.isNumber) {
            return a.lowercased().split(whereSeparator: \.isWhitespace) == b.lowercased().split(whereSeparator: \.isWhitespace)
                ? .unchanged : .different
        }
        func words(_ s: String) -> [Substring] { s.split { !$0.isLetter } }
        let x = words(a), y = words(b)
        guard !x.isEmpty, x.count == y.count else { return .different }
        // 短词、专名和混合文字中的 i/l 可能改变含义。仅容忍长句中一个小写拉丁词内部的一处识别抖动。
        var confused = false
        for (left, right) in zip(x, y) where left.lowercased() != right.lowercased() {
            guard left.count >= 5, left.count == right.count, left.first == right.first, left.last == right.last,
                  left.allSatisfy({ $0.isASCII && $0.isLowercase }), right.allSatisfy({ $0.isASCII && $0.isLowercase })
            else { return .different }
            for (p, q) in zip(left, right) where p != q {
                guard !confused, (p == "i" && q == "l") || (p == "l" && q == "i") else { return .different }
                confused = true
            }
        }
        guard confused else { return .unchanged }
        return x.reduce(0) { $0 + $1.count } >= 20 ? .possibleMisread : .different
    }
}

/// 屏幕翻译的浮窗：选区外的虚线框、译文条，以及盖在原位的译文
@MainActor
final class LiveTranslation {
    private(set) static var current: LiveTranslation?
    let model: LiveTranslationModel
    private let translator = UnitTranslator()
    private let region: CGRect
    private let frame: FloatingPanel
    private let bar: FloatingPanel
    private let cover = CALayer()

    static func open(region: CGRect, on screen: NSScreen) {
        current?.close()
        let grabber = RegionGrabber(region: region, screen: screen)
        current = LiveTranslation(region: region, screen: screen) { try await grabber.grab() }
    }

    init(region: CGRect, screen: NSScreen, capture: @escaping () async throws -> CGImage) {
        self.region = region
        let translator = translator
        model = LiveTranslationModel(capture: capture) { try await translator.translate($0, from: $1, to: $2) }
        frame = FloatingPanel(rect: region.insetBy(dx: -3, dy: -3), level: .statusBar)
        let width = min(max(region.width, 380), screen.visibleFrame.width - 24)
        bar = FloatingPanel(rect: CGRect(x: region.midX - width / 2, y: region.minY - 90, width: width, height: 80), level: .statusBar)
        let outline = NSView(frame: CGRect(origin: .zero, size: frame.frame.size)), border = CAShapeLayer()
        outline.wantsLayer = true
        cover.frame = outline.bounds.insetBy(dx: 3, dy: 3)
        cover.contentsGravity = .resize
        outline.layer?.addSublayer(cover)
        border.path = CGPath(rect: outline.bounds.insetBy(dx: 1, dy: 1), transform: nil)
        border.fillColor = nil
        border.strokeColor = NSColor.controlAccentColor.cgColor
        border.lineWidth = 1.5
        border.lineDashPattern = [6, 4]
        outline.layer?.addSublayer(border)
        frame.contentView = outline
        frame.hasShadow = false
        frame.ignoresMouseEvents = true
        // 应用被隐藏时翻译还在进行，浮窗不能跟着消失
        frame.canHide = false
        bar.canHide = false
        let visible = screen.visibleFrame
        let host = NSHostingView(rootView: LiveTranslationBar(model: model, translator: translator, width: width) { [weak self] size in self?.place(size, in: visible) } onLayer: { [weak self] in self?.show($0) }
            onClose: { [weak self] in self?.close() })
        host.sizingOptions = []
        bar.contentView = host
        bar.isMovableByWindowBackground = true
        frame.orderFrontRegardless()
        bar.orderFrontRegardless()
        model.start()
    }

    private var placed = false

    /// 译文条紧贴选区下方，放不下时放到上方；用户拖走后只随文字增减高度
    private func place(_ height: CGFloat, in visible: CGRect) {
        let h = min(max(height, 44), visible.height * 0.45)
        var r = bar.frame
        if !placed {
            placed = true
            r.origin.x = min(max(region.midX - r.width / 2, visible.minX + 12), visible.maxX - r.width - 12)
            r.origin.y = region.minY - 10 - h >= visible.minY + 6 ? region.minY - 10 - h : min(region.maxY + 10, visible.maxY - h - 6)
        } else if r.maxY <= region.minY || r.minY < region.maxY { r.origin.y = r.maxY - h }   // 在下方时向下长，在上方时向上长
        r.size.height = h
        bar.setFrame(r, display: true)
    }

    private func show(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cover.contents = image
        CATransaction.commit()
    }

    func close() {
        model.stop()
        translator.cancel()
        frame.close()
        bar.close()
        if Self.current === self { Self.current = nil }
    }

    var windows: [NSWindow] { [frame, bar] }
}

/// 反复截取同一块区域，自己的窗口不算在内，否则会把译文又翻译一遍。
/// 列出全系统的窗口很费事，排除规则建好后一直用，截取失败或屏幕有变化时再重建。
@MainActor
final class RegionGrabber {
    private let region: CGRect
    private let screen: NSScreen
    private var filter: SCContentFilter?
    private var changes = 0
    private var observer: NSObjectProtocol?

    init(region: CGRect, screen: NSScreen) {
        self.region = region
        self.screen = screen
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.filter = nil; self?.changes += 1 }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    func grab() async throws -> CGImage {
        let ready = try await prepared()
        do { return try await capture(ready) } catch {
            filter = nil
            throw error
        }
    }

    private func prepared() async throws -> SCContentFilter {
        if let filter { return filter }
        let started = changes
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false), pid = ProcessInfo.processInfo.processIdentifier
        guard let display = content.displays.first(where: { $0.displayID == ScreenSnapshotter.displayID(of: screen) }) else { throw CaptionMaker.Failure("这块屏幕已经断开。") }
        guard let me = content.applications.first(where: { $0.processID == pid }) else {
            // 只能逐个窗口排除时，后开的窗口不在内，每次都要重新列
            return SCContentFilter(display: display, excludingWindows: content.windows.filter { $0.owningApplication?.processID == pid })
        }
        // 按应用排除，之后新开的窗口也算在内
        let made = SCContentFilter(display: display, excludingApplications: [me], exceptingWindows: [])
        if started == changes { filter = made }   // 等待期间屏幕又变了就不存
        return made
    }

    private func capture(_ filter: SCContentFilter) async throws -> CGImage {
        let config = SCStreamConfiguration(), scale = screen.backingScaleFactor
        config.sourceRect = ScreenSnapshotter.sourceRect(forLocal: region.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY), screenHeight: screen.frame.height)
        config.width = max(2, Int(region.width * scale))
        config.height = max(2, Int(region.height * scale))
        config.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}

private struct LiveTranslationBar: View {
    @ObservedObject var model: LiveTranslationModel
    @ObservedObject var translator: UnitTranslator
    let width: CGFloat
    let onSize: (CGFloat) -> Void
    let onLayer: (CGImage?) -> Void
    let onClose: () -> Void

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 10) {
                Text(content).font(.system(size: 17, weight: .medium)).foregroundStyle(model.text.isEmpty || model.problem != nil ? .secondary : .primary)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                Button { model.paused.toggle() } label: { Image(systemName: model.paused ? "play.fill" : "pause.fill") }.help(model.paused ? "继续翻译" : "暂停翻译")
                Menu {
                    Picker("译文位置", selection: $model.covers) {
                        Text("只显示在这里").tag(false)
                        Text("同时盖在原位").tag(true)
                    }
                    Picker("翻译为", selection: Binding { model.target } set: { model.setTarget($0) }) {
                        ForEach(TranslateLanguages.common, id: \.self) { Text(TranslateLanguages.displayName($0)).tag($0) }
                    }
                    Picker("刷新间隔", selection: $model.interval) { ForEach(LiveTranslationModel.intervals, id: \.self) { Text("\($0.formatted()) 秒").tag($0) } }
                    Button("拷贝译文") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.text, forType: .string)
                    }
                    .disabled(model.text.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize().help("译文位置、语言和刷新间隔")
                Button(action: onClose) { Image(systemName: "xmark") }.help("结束屏幕翻译")
            }
            .buttonStyle(.plain)
            .padding(12)
            .frame(width: width)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onSize($0) }
        }
        .scrollIndicators(.never)
        .background(Color(white: 0.1, opacity: 0.92), in: .rect(cornerRadius: 12))
        .environment(\.colorScheme, .dark)
        .onChange(of: model.layer) { _, layer in onLayer(layer) }
        .translationTask(translator.config) { session in await translator.run(session) }
    }

    private var content: String { model.problem.map { "翻译失败：\($0)" } ?? (model.text.isEmpty ? "正在等待文字…" : model.text) }
}
