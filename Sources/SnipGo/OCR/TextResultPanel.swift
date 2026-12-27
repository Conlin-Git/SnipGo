import AppKit
import SnipCore
import SwiftUI
import Translation

// MARK: - 语言工具

enum TranslateLanguages {
    /// 常用语言放在列表前面
    static let common = ["zh-Hans", "en", "ja", "ko", "zh-Hant"]

    /// 统一成「语言代码」或「zh-Hans / zh-Hant」形式的标识，便于比较和存储
    static func normalizedID(_ l: Locale.Language) -> String? {
        guard let code = l.languageCode?.identifier, code != "und" else { return nil }
        guard code == "zh" else { return code }
        let hant = l.script?.identifier == "Hant" || ["TW", "HK", "MO"].contains(l.region?.identifier ?? "")
        return hant ? "zh-Hant" : "zh-Hans"
    }

    static func displayName(_ id: String) -> String {
        switch id {
        case "zh-Hans": return "简体中文"
        case "zh-Hant": return "繁体中文"
        default: return Locale(identifier: "zh-Hans").localizedString(forLanguageCode: id) ?? id
        }
    }

    static func isChinese(_ id: String?) -> Bool { id?.hasPrefix("zh") == true }

    /// 申请翻译会话后最多等多少秒；正常一两帧之内就到
    static let sessionPatience = 15.0
    struct NoSession: LocalizedError { var errorDescription: String? { "系统翻译没有响应，请稍后再试。" } }

    /// 默认目标语言：优先用上次手动选择的；原文是中文且上次选的也是中文时改用英文；没选过时 中文→英文、其他→简体中文
    static func defaultTarget(forSource source: String?) -> String {
        if let saved = AppSettings.defaults.string(forKey: SettingsKey.translateTarget), !saved.isEmpty {
            if !(isChinese(source) && isChinese(saved)) && saved != source { return saved }
        }
        return isChinese(source) ? "en" : "zh-Hans"
    }
}

// MARK: - 模型

@MainActor
final class TextPanelModel: ObservableObject {
    enum Mode { case recognize, translate }

    @Published private(set) var mode: Mode
    @Published private(set) var isRecognizing = true
    @Published private(set) var recognizeError: String?
    @Published var table: [[String]] = []
    @Published var viewingTable = false
    @Published var sourceText = ""
    /// 图中的二维码、条形码内容
    @Published private(set) var codes: [String] = []
    @Published private(set) var sourceLanguage: String?
    @Published var translatedText = "" {
        didSet {
            guard translatedText != oldValue, !translationLayout.isEmpty else { return }
            let updated = editedCover()
            guard updated != translatedUnits else { return }
            translatedUnits = updated
            guard covers else { return }
            // 渲染新文字需要时间，先撤下旧图层，避免这时导出旧译文。
            onCover?(nil)
            if !updated.isEmpty { onCover?(updated) }
        }
    }
    @Published private(set) var isTranslating = false
    @Published private(set) var translateError: String?
    /// 部分段落没有翻译（保留原文）时的说明
    @Published private(set) var translateNotice: String?
    @Published private(set) var target: String
    @Published private(set) var targetOptions: [String] = TranslateLanguages.common
    @Published var config: TranslationSession.Configuration?
    @Published private(set) var hint: String?

    @Published private(set) var isReadingTable = false
    private var image: CGImage?
    private var didReadTable = false

    func toggleTable() {
        viewingTable.toggle()
        guard viewingTable, !didReadTable, let image else { return }
        didReadTable = true
        isReadingTable = true
        tasks.append(Task { [weak self] in
            let cells = await TextRecognizer.documentTable(image)
            guard let self else { return }
            if let cells { table = cells }
            self.image = nil
            isReadingTable = false
        })
    }

    /// 识字完成后交出每段文字的位置
    var onRecognized: (([TextFragment]) -> Void)?
    /// 译文覆盖原图：打开时交出已翻译的段落，关闭时交出 nil。没有设置时界面不显示这个选项。
    var onCover: (([RecognizedText.Unit]?) -> Void)?
    @Published var covers = AppSettings.translationCovers {
        didSet {
            guard covers != oldValue else { return }
            AppSettings.translationCovers = covers
            onCover?(covers && !translatedUnits.isEmpty ? translatedUnits : nil)
        }
    }
    /// 换成译文、并且知道原文位置的段落
    @Published private(set) var translatedUnits: [RecognizedText.Unit] = []
    var canCover: Bool { onCover != nil && !translatedUnits.isEmpty }
    /// 保留首次排版的全部段落，未翻译的段落只占位，不参与覆盖。
    private var translationLayout: [RecognizedText.Unit] = []

    /// 译文按换行、空行或同一行的双空格分隔。结构改变时不猜位置，恢复后可继续覆盖。
    private func editedCover() -> [RecognizedText.Unit] {
        let hasCells = translationLayout.contains { $0.lead == "  " }
        var rest = translatedText[...], result: [RecognizedText.Unit] = []
        for (i, original) in translationLayout.enumerated() {
            let part: Substring
            if i + 1 < translationLayout.count {
                guard let split = rest.range(of: translationLayout[i + 1].lead) else { return [] }
                part = rest[..<split.lowerBound]
                rest = rest[split.upperBound...]
            } else { part = rest }
            guard !part.contains(where: \.isNewline), !(hasCells && part.contains("  ")) else { return [] }
            guard !original.lines.isEmpty, !part.allSatisfy(\.isWhitespace) else { continue }
            var edited = original
            edited.text = String(part)
            result.append(edited)
        }
        return result
    }

    private var userPickedTarget = false
    private var recognized = RecognizedText.empty
    /// 每次发起翻译加一，晚到的旧结果据此丢弃
    private var translationRun = 0
    private var job: TranslationJob?

    /// 系统要求同一批文字是同一种语言，所以按原文语言分组，逐组翻译后再按原来的顺序拼回去
    private struct TranslationJob {
        let run: Int
        let target: String
        var units: [RecognizedText.Unit]
        var groups: [(source: String, indices: [Int])]
        var translated = Set<Int>()
        var skipped: [String]
        var lastError: Error?
    }
    private var hintTask: Task<Void, Never>?
    /// 识别、读表格这些后台任务，卡片关闭时一并取消。它们不持有卡片，关掉后大图和文字随即释放
    private var tasks: [Task<Void, Never>] = []
    /// 量过的单元格宽度。改一个字只需重新量那一格
    private var measured: [String: CGFloat] = [:]
    private static let cellFont = NSFont.systemFont(ofSize: 14)

    /// 每列取最宽的一格，64–260 pt
    var columnWidths: [CGFloat] {
        var widths = [CGFloat](repeating: 64, count: table.map(\.count).max() ?? 0)
        for row in table {
            for (index, value) in row.enumerated() {
                let width = measured[value] ?? (value as NSString).size(withAttributes: [.font: Self.cellFont]).width
                measured[value] = width
                widths[index] = max(widths[index], min(260, ceil(width) + 20))
            }
        }
        return widths
    }
    private var sessionTask: Task<Void, Never>?
    /// 多久拿不到翻译会话就算失败
    var patience = Duration.seconds(TranslateLanguages.sessionPatience)

    init(image: CGImage, translate: Bool) {
        if #available(macOS 26, *) { self.image = image }
        mode = translate ? .translate : .recognize
        target = TranslateLanguages.defaultTarget(forSource: nil)
        tasks = [
            Task { [weak self] in
                let result: Result<([TextFragment], RecognizedText, [[String]]), Error>
                do {
                    let fragments = try await TextRecognizer.recognize(image), layout = await Self.layOut(fragments)
                    result = .success((fragments, layout.text, layout.table))
                } catch { result = .failure(error) }
                if !Task.isCancelled { self?.show(result) }
            },
            Task { [weak self] in
                let codes = await TextRecognizer.codes(in: image)
                if !Task.isCancelled { self?.codes = codes }
            },
            Task { [weak self] in
                let supported = await LanguageAvailability().supportedLanguages
                if !Task.isCancelled { self?.showTargetOptions(supported) }
            },
        ]
    }

    deinit {
        tasks.forEach { $0.cancel() }
        sessionTask?.cancel()
        hintTask?.cancel()
    }

    var hasText: Bool { !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func show(_ result: Result<([TextFragment], RecognizedText, [[String]]), Error>) {
        switch result {
        case .success(let (fragments, text, cells)):
            recognized = text
            onRecognized?(fragments)
            table = cells
            sourceText = recognized.text
        case .failure(let error): recognizeError = "识别失败：\(error.localizedDescription)"
        }
        isRecognizing = false
        if mode == .translate { startTranslation() }
    }

    /// 长截图可能有上千行，排版放到后台。每张卡片只识别一次，不会有先后两次结果互相覆盖。
    nonisolated static func layOut(_ fragments: [TextFragment],
                                   analyze: @escaping @Sendable ([TextFragment]) -> RecognizedText = { TextLayout.analyze($0) }) async -> (text: RecognizedText, table: [[String]]) {
        await Task.detached(priority: .userInitiated) { (analyze(fragments), TextLayout.tableRows(fragments)) }.value
    }

    private func showTargetOptions(_ supported: [Locale.Language]) {
        var ids = TranslateLanguages.common
        for id in supported.compactMap(TranslateLanguages.normalizedID) where !ids.contains(id) { ids.append(id) }
        let rest = ids.dropFirst(TranslateLanguages.common.count)
            .sorted { TranslateLanguages.displayName($0).localizedStandardCompare(TranslateLanguages.displayName($1)) == .orderedAscending }
        targetOptions = TranslateLanguages.common + rest
        if !targetOptions.contains(target) { targetOptions.append(target) }
    }

    // MARK: 翻译

    func startTranslation() {
        mode = .translate   // 识别还没结束时先切过去，识别完成后会自动开始翻译
        guard !isRecognizing else { return }
        translationRun += 1
        let run = translationRun
        sessionTask?.cancel()
        job = nil
        translateError = nil
        translateNotice = nil
        // 原文删空时也要使旧请求失效，否则旧译文仍能被复制或盖到截图上。
        guard hasText else {
            isTranslating = false
            sourceLanguage = nil
            clearTranslation()
            return
        }
        // 原文可能被编辑过，重新拆分并判断语言
        let units = recognized.units(for: sourceText)
        let context = TextLanguage.Context(sourceText)
        let languages = units.map { TextLanguage.identify($0.text, in: context) }
        let source = TextLanguage.dominant(zip(languages, units).map { ($0, $1.text) })
        sourceLanguage = source
        if !userPickedTarget { target = TranslateLanguages.defaultTarget(forSource: source) }
        let target = target

        var groups: [(source: String, indices: [Int])] = []
        for (i, language) in languages.enumerated() {
            guard let language, language != target else { continue }   // 已是目标语言的段落保留原文
            if let g = groups.firstIndex(where: { $0.source == language }) { groups[g].indices.append(i) }
            else { groups.append((language, [i])) }
        }
        guard !groups.isEmpty else {
            isTranslating = false
            clearTranslation()
            translateError = source == nil ? "没有需要翻译的文字"
                : "原文已经是\(TranslateLanguages.displayName(target))，请换一种目标语言"
            return
        }
        isTranslating = true
        // 切换目标语言或重新提交原文时，旧译文不能再被复制或随截图导出。
        if !translatedText.isEmpty || !translationLayout.isEmpty { clearTranslation() }
        Task {
            var available: [(source: String, indices: [Int])] = [], skipped: [String] = []
            for group in groups {
                let status = await LanguageAvailability().status(from: Locale.Language(identifier: group.source),
                                                                 to: Locale.Language(identifier: target))
                if status == .unsupported { skipped.append(group.source) } else { available.append(group) }
            }
            guard run == translationRun else { return }
            guard !available.isEmpty else {
                isTranslating = false
                clearTranslation()
                translateError = "系统不支持 \(Self.names(skipped)) → \(TranslateLanguages.displayName(target)) 的翻译"
                return
            }
            job = TranslationJob(run: run, target: target, units: units, groups: available, skipped: skipped)
            requestSession()
        }
    }

    /// 没有可用的译文时，连同盖在图上的旧译文一起撤下
    private func clearTranslation() {
        translationLayout = []
        translatedText = ""
        translatedUnits = []
        if covers { onCover?(nil) }
    }

    /// 为下一组文字申请翻译会话；macOS 15 只能通过更新 .translationTask 的配置取得
    private func requestSession() {
        guard let job, let group = job.groups.first else { return }
        var next = config ?? TranslationSession.Configuration()
        next.source = Locale.Language(identifier: group.source)
        next.target = Locale.Language(identifier: job.target)
        next.invalidate()
        config = next
        // 等不到会话时不能一直转圈
        sessionTask?.cancel()
        sessionTask = Task { [weak self, patience, run = job.run] in
            try? await Task.sleep(for: patience)
            guard !Task.isCancelled, let self, self.job?.run == run else { return }
            let rest = self.job?.groups.map { $0.source } ?? []
            self.job?.skipped += rest
            self.job?.groups.removeAll()
            self.job?.lastError = TranslateLanguages.NoSession()
            self.finishTranslation()
        }
    }

    func translate(using session: TranslationSession) async {
        guard let current = job, let group = current.groups.first else { return }
        // 会话的语言和当前这一组对不上，说明是上一次请求留下的
        if let source = session.sourceLanguage.flatMap(TranslateLanguages.normalizedID), source != group.source { return }
        if let target = session.targetLanguage.flatMap(TranslateLanguages.normalizedID), target != current.target { return }
        sessionTask?.cancel()   // 会话到了。接下来可能要下载语言包，不限时
        let requests = group.indices.map {
            TranslationSession.Request(sourceText: current.units[$0].text, clientIdentifier: String($0))
        }
        do {
            let responses = try await session.translations(from: requests)
            guard current.run == translationRun else { return }
            for response in responses {
                guard let i = response.clientIdentifier.flatMap({ Int($0) }) else { continue }
                job?.units[i].text = response.targetText
                job?.translated.insert(i)
            }
        } catch {
            guard current.run == translationRun else { return }
            job?.skipped.append(group.source)
            job?.lastError = error
        }
        job?.groups.removeFirst()
        if job?.groups.isEmpty == false { requestSession() } else { finishTranslation() }
    }

    private func finishTranslation() {
        guard let job else { return }
        self.job = nil
        isTranslating = false
        guard !job.translated.isEmpty else {
            clearTranslation()
            translateError = "翻译失败：\(job.lastError?.localizedDescription ?? "没有返回译文")"
            return
        }
        applyTranslation(job.units, translated: job.translated)
        if !job.skipped.isEmpty { translateNotice = "\(Self.names(job.skipped))未翻译，已保留原文" }
    }

    /// 翻译结果与原图位置一起更新，手动改字时沿用这一版布局。
    func applyTranslation(_ units: [RecognizedText.Unit], translated: Set<Int>) {
        translationLayout = []
        translatedText = units.map { $0.lead + $0.text }.joined()
        translationLayout = units
        for i in translationLayout.indices where !translated.contains(i) { translationLayout[i].lines = [] }
        translatedUnits = translationLayout.filter { !$0.lines.isEmpty }
        if covers { onCover?(translatedUnits.isEmpty ? nil : translatedUnits) }
    }

    private static func names(_ ids: [String]) -> String {
        ids.map(TranslateLanguages.displayName).joined(separator: "、")
    }

    /// 切回识别结果（复用已识别的文字，不重新识别）
    func showRecognition() {
        mode = .recognize
        if isTranslating {
            translationRun += 1
            sessionTask?.cancel()
            job = nil
            config = nil
            isTranslating = false
        }
    }

    func setTarget(_ id: String) {
        guard id != target else { return }
        target = id
        userPickedTarget = true
        AppSettings.defaults.set(id, forKey: SettingsKey.translateTarget)
        startTranslation()
    }

    // MARK: 复制

    func copy(_ text: String, hint message: String, to board: NSPasteboard = .general) {
        guard !text.isEmpty else { NSSound.beep(); return }
        board.clearContents()
        board.setString(text, forType: .string)
        hint = message
        hintTask?.cancel()
        hintTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { hint = nil }
        }
    }

    /// ⌘C 且没有选中文字时：翻译模式复制译文，识别模式复制全部识别结果
    func copyPrimary(to board: NSPasteboard = .general) {
        if mode == .translate {
            guard !isTranslating, !translatedText.isEmpty else { return }
            copy(translatedText, hint: "已复制译文", to: board)
        } else if viewingTable {
            guard !isReadingTable else { return }
            let tsv = TextLayout.tabSeparated(table)
            guard !tsv.isEmpty else { return }
            copy(tsv, hint: "已复制表格", to: board)
            board.setString(tsv, forType: .tabularText)
        } else if !hasText {
            copy(codes.joined(separator: "\n"), hint: "已复制", to: board)
        } else {
            copy(sourceText, hint: "已复制", to: board)
        }
    }
}

// MARK: - 视图

/// 内嵌在截图遮罩里、贴在选区旁边的结果卡片（参考样式：白色圆角卡片，标题 + 关闭，正文，底部蓝色「复制」）
struct TextCardView: View {
    @ObservedObject var model: TextPanelModel
    let onClose: () -> Void
    let onOpen: (URL) -> Void
    /// 正在选择目标语言：卡片内显示语言列表（遮罩窗口层级很高，系统弹出菜单可能被挡住，所以不用 Picker）
    @State private var pickingLanguage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if model.mode == .recognize, !model.viewingTable, !model.codes.isEmpty { codeList }
            Group {
                if pickingLanguage {
                    languageList
                } else if model.mode == .recognize {
                    if model.viewingTable && model.isReadingTable { ProgressView("正在读取表格…") }
                    else if model.viewingTable { tablePreview } else { sourceEditor }
                } else {
                    translationEditor
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .padding(EdgeInsets(top: 16, leading: 20, bottom: 16, trailing: 16))
        .frame(width: TextResultCard.size.width, height: TextResultCard.size.height)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .onChange(of: model.mode) { pickingLanguage = false }
        .translationTask(model.config) { session in
            await model.translate(using: session)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if model.mode == .recognize {
                Text(model.viewingTable ? "表格预览" : "识别结果").font(.system(size: 16, weight: .semibold))
            } else {
                Text("翻译为").font(.system(size: 16)).foregroundStyle(.secondary)
                Button { pickingLanguage.toggle() } label: {
                    HStack(spacing: 4) {
                        Text(TranslateLanguages.displayName(model.target)).font(.system(size: 16, weight: .semibold))
                        Image(systemName: pickingLanguage ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                    .hoverHighlight()
                }
                .buttonStyle(.plain)
                .padding(.leading, -6)
                .help("切换目标语言")
            }
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .hoverHighlight()
            }
            .buttonStyle(.plain)
            .help("关闭 Esc")
        }
        .frame(height: 24)
    }

    private var tablePreview: some View {
        let widths = model.columnWidths
        return ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(model.table.indices, id: \.self) { row in
                    HStack(spacing: 1) {
                        ForEach(model.table[row].indices, id: \.self) { column in
                            TextField("", text: $model.table[row][column])
                                .textFieldStyle(.plain)
                                .padding(4)
                                .frame(width: widths.indices.contains(column) ? widths[column] : 64, alignment: .leading)
                                .background(Color.secondary.opacity(0.09))
                                .accessibilityLabel("第\(row + 1)行第\(column + 1)列")
                        }
                    }
                }
            }
        }
    }

    private var codeList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.codes, id: \.self) { code in
                    HStack(spacing: 8) {
                        Image(systemName: "qrcode").foregroundStyle(.secondary)
                        Text(code).font(.system(size: 13)).lineLimit(3).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading).help(code)
                        if let url = TextRecognizer.link(in: code) { Button("打开") { onOpen(url) } }
                        Button("复制") { model.copy(code, hint: "已复制") }
                    }
                }
            }
            .padding(8)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: model.hasText ? 96 : 200)
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.09)))
    }

    private var sourceEditor: some View {
        editor(text: $model.sourceText)
            .overlay {
                if model.isRecognizing {
                    ProgressView("正在识别…").controlSize(.small)
                } else if let err = model.recognizeError {
                    placeholder(err)
                } else if !model.hasText {
                    placeholder(model.codes.isEmpty ? "未识别到文字" : "没有其他文字")
                }
            }
    }

    private var translationEditor: some View {
        editor(text: $model.translatedText)
            .overlay {
                if model.isRecognizing || model.isTranslating {
                    ProgressView("正在翻译…").controlSize(.small)
                } else if let err = model.recognizeError ?? model.translateError {
                    placeholder(err)
                } else if !model.hasText {
                    placeholder("未识别到文字")
                }
            }
    }

    private func editor(text: Binding<String>) -> some View {
        TextEditor(text: text)
            .font(.system(size: 14))
            .lineSpacing(3)
            .scrollContentBackground(.hidden)
            .padding(.leading, -5)   // 抵消 NSTextView 的内边距，让文字与标题左对齐
    }

    private var languageList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(model.targetOptions, id: \.self) { id in
                    Button {
                        pickingLanguage = false
                        model.setTarget(id)
                    } label: {
                        HStack {
                            Text(TranslateLanguages.displayName(id)).font(.system(size: 14))
                            Spacer()
                            if id == model.target {
                                Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .background(RoundedRectangle(cornerRadius: 6).fill(id == model.target ? Color.accentColor.opacity(0.1) : .clear))
                        .contentShape(Rectangle())
                        .hoverHighlight()
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding()
            .allowsHitTesting(false)
    }

    private var footer: some View {
        let canCopy = model.mode == .recognize ? (model.viewingTable ? !model.isReadingTable && !model.table.isEmpty : model.hasText || !model.codes.isEmpty) : !model.isTranslating && !model.translatedText.isEmpty
        return HStack {
            if let hint = model.hint {
                Label(hint, systemImage: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(.green)
            } else if model.mode == .recognize && !model.table.isEmpty {
                Button(model.viewingTable ? "返回文字" : "表格预览") { model.toggleTable() }
            } else if model.mode == .translate && model.canCover {
                Toggle("覆盖原图", isOn: $model.covers).toggleStyle(.checkbox).font(.system(size: 13))
                    .help(model.translateNotice ?? "把译文排在原文的位置，复制和保存时一并输出")
            } else {
                Text(model.mode == .recognize ? "系统离线识别" : model.translateNotice ?? "系统离线翻译").font(.system(size: 12)).foregroundStyle(.tertiary)
            }
            Spacer()
            Button { model.copyPrimary() } label: {
                CopyButtonLabel(enabled: canCopy, title: model.mode == .recognize && model.viewingTable ? "复制表格" : "复制")
            }
            .buttonStyle(.plain)
            .disabled(!canCopy)
            .opacity(canCopy ? 1 : 0.4)
            .help(model.mode == .recognize ? "复制识别结果" : "复制译文")
        }
    }
}

// MARK: - 容器

/// 截图遮罩中的结果卡片容器：作为 SelectionView 的子视图显示，不单独弹出窗口
@MainActor
final class TextResultCard: NSView {
    static let size = NSSize(width: 320, height: 360)

    let model: TextPanelModel
    /// 卡片对应的选区（全局坐标）；选区变化后结果失效，卡片随之关闭
    let anchor: CGRect
    var onClose: (() -> Void)?
    var onOpen: ((URL) -> Void)?

    init(image: CGImage, anchor: CGRect, translate: Bool) {
        model = TextPanelModel(image: image, translate: translate)
        self.anchor = anchor
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.25
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        let host = NSHostingView(rootView: TextCardView(model: model, onClose: { [weak self] in self?.onClose?() },
                                                        onOpen: { [weak self] in self?.onOpen?($0) }))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 键盘焦点是否在卡片内（正在编辑 / 选择文字）
    var containsFirstResponder: Bool {
        guard let v = window?.firstResponder as? NSView else { return false }
        return v.isDescendant(of: self)
    }

    /// 卡片内的文本框处于输入法组字状态
    var hasMarkedText: Bool {
        (window?.firstResponder as? NSTextView).map { $0.isDescendant(of: self) && $0.hasMarkedText() } ?? false
    }

    /// ⌘C：有选中文字时复制选中部分，否则复制当前主要内容（识别结果 / 译文）
    func copyText() {
        if let tv = window?.firstResponder as? NSTextView, tv.isDescendant(of: self), tv.selectedRange().length > 0 {
            tv.copy(nil)
        } else {
            model.copyPrimary()
        }
    }
}

// MARK: - 悬停样式

/// 卡片内按钮的悬停样式：浅色背景 + 手形光标
private struct HoverHighlight: ViewModifier {
    var cornerRadius: CGFloat
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: cornerRadius).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
            .onHover { inside in
                hovering = inside
                (inside ? NSCursor.pointingHand : NSCursor.arrow).set()
            }
    }
}

private extension View {
    func hoverHighlight(cornerRadius: CGFloat = 6) -> some View {
        modifier(HoverHighlight(cornerRadius: cornerRadius))
    }
}

/// 蓝色「复制」按钮：悬停时加深并显示手形光标
private struct CopyButtonLabel: View {
    let enabled: Bool
    let title: String
    @State private var hovering = false

    var body: some View {
        Text(title)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .frame(height: 32)
            .background(Capsule().fill(Color.accentColor))
            .overlay(Capsule().fill(Color.black.opacity(enabled && hovering ? 0.15 : 0)))
            .contentShape(Capsule())
            .onHover { inside in
                hovering = inside
                (inside && enabled ? NSCursor.pointingHand : NSCursor.arrow).set()
            }
    }
}

@MainActor
enum ImageTextWindow {
    private static var panels: [UUID: NSPanel] = [:]
    static func show(_ image: CGImage, translate: Bool = false) {
        let id = UUID()
        let card = TextResultCard(image: image, anchor: .zero, translate: translate)
        let panel = NSPanel(contentRect: card.bounds, styleMask: [.titled, .utilityWindow, .closable],
                            backing: .buffered, defer: false)
        panel.title = translate ? "翻译" : "识别文字"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        panel.contentView = card
        panel.center()
        panels[id] = panel
        card.onClose = { [weak panel] in panel?.close() }
        card.onOpen = { NSWorkspace.shared.open($0) }
        panel.delegate = TextPanelCloser.shared
        panel.makeKeyAndOrderFront(nil)
    }
    private final class TextPanelCloser: NSObject, NSWindowDelegate {
        static let shared = TextPanelCloser()
        func windowWillClose(_ notification: Notification) {
            panels = panels.filter { $0.value !== notification.object as? NSPanel }
        }
    }
}
