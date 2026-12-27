import AppKit
import UniformTypeIdentifiers

struct RecentCaptureHistory {
    struct Entry {
        let file: CaptureFile
        var time = Date()
    }

    private let byteLimit: Int
    private(set) var entries: [Entry] = []

    init(byteLimit: Int = 1_024 * 1_024 * 1_024) {
        self.byteLimit = byteLimit
    }

    @discardableResult
    mutating func add(_ file: CaptureFile) -> Bool {
        guard file.byteCount <= byteLimit else { return false }
        entries.insert(Entry(file: file), at: 0)
        trim()
        return true
    }

    static let maximum = 100
    static var limit: Int { min(maximum, max(1, (UserDefaults.standard.object(forKey: "recentLimit") as? Int) ?? 5)) }

    /// 接上之前运行留下的截图，排在本次的后面
    mutating func restore(_ saved: [(file: CaptureFile, time: Date)]) {
        entries += saved.map { Entry(file: $0.file, time: $0.time) }
        trim()
    }

    mutating func trim() {
        while entries.count > Self.limit || entries.reduce(0, { $0 + $1.file.byteCount }) > byteLimit {
            entries.removeLast()
        }
    }

    mutating func remove(_ file: CaptureFile) { entries.removeAll { $0.file === file } }

    mutating func clear() { entries.removeAll() }
}

/// 最近完成的截图和录屏。截图默认退出后保留，关闭「退出后保留最近截图」则在退出时清空。
@MainActor
final class RecentCaptures: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    static let shared = RecentCaptures()

    private var history = RecentCaptureHistory()
    private(set) var pendingPins = ImageOutput.PendingPins()
    /// 已挤出列表的截图可能还在等待命令行取走、OCR 或钉图释放。弱引用不延长文件的生命期。
    private let tracked = NSHashTable<CaptureFile>(options: [.weakMemory, .objectPointerPersonality])
    /// 列表里的一行
    enum Row {
        case capture(RecentCaptureHistory.Entry)
        case recording(RecentRecording, URL)

        // 同一路径重新保存的录屏不继承原文件的选中状态和已打开的右键菜单。
        enum Identity: Hashable {
            case capture(URL)
            case recording(Data)
        }
        var identity: Identity {
            switch self {
            case .capture(let entry): return .capture(entry.file.url)
            case .recording(let item, _): return .recording(item.bookmark)
            }
        }

        var time: Date {
            switch self {
            case .capture(let entry): return entry.time
            case .recording(let item, _): return item.time
            }
        }
        var file: CaptureFile? { if case .capture(let entry) = self { return entry.file } else { return nil } }
        var recording: URL? { if case .recording(_, let url) = self { return url } else { return nil } }
        /// 面板打开后原路径可能已被另一份文件占用。复制、拖出、打开前都要重新核实。
        var verifiedRecording: URL? {
            guard case .recording(let item, let displayed) = self,
                  let current = item.url, current.standardizedFileURL == displayed.standardizedFileURL else { return nil }
            return current
        }
        var url: URL {
            switch self {
            case .capture(let entry): return entry.file.url
            case .recording(_, let url): return url
            }
        }
        /// GIF 不能再剪辑
        var canEdit: Bool { file != nil || recording?.pathExtension.lowercased() == "mp4" || recording?.pathExtension.lowercased() == "mov" }
    }

    /// 列表中显示的内容：按类别和搜索筛选过
    private var rows: [Row] = []
    private var thumbnails: [URL: NSImage] = [:]
    private let kind = NSSegmentedControl(labels: ["全部", "截图", "录屏"], trackingMode: .selectOne, target: nil, action: nil)
    private var texts: [URL: String] = [:]
    /// 打开列表时读到的录屏和它们的字幕，搜索时逐字筛选不再读盘
    private var recordings: [(item: RecentRecording, url: URL)] = []
    private var captions: [URL: String] = [:]
    private var captionsAreCurrent = false
    private var captionsTask: Task<Void, Never>?
    private var indexing: Task<Void, Never>?
    private var restoring: (before: Date, task: Task<Void, Never>)?
    private let search = NSSearchField()

    /// 空格分开的每个词都要出现在图中文字、时间或尺寸里
    static func filter(_ entries: [RecentCaptureHistory.Entry], query: String, text: (CaptureFile) -> String) -> [RecentCaptureHistory.Entry] {
        entries.filter { matches(query, text($0.file), $0.time, $0.file.width, $0.file.height) }
    }

    private static func matches(_ query: String, _ text: String, _ time: Date, _ width: Int, _ height: Int) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let content = text + "\n" + time.formatted(date: .numeric, time: .shortened) + "\n\(width)x\(height)"
        return words.allSatisfy { content.localizedCaseInsensitiveContains($0) }
    }

    /// 截图和录屏按时间排在一起；录屏按文件名和字幕搜索
    static func rows(captures: [RecentCaptureHistory.Entry], recordings: [(item: RecentRecording, url: URL)], kind: Int, query: String,
                     captions: (URL) -> String = { captions(of: $0) }, text: (CaptureFile) -> String) -> [Row] {
        let shots = kind == 2 ? [] : filter(captures, query: query, text: text).map(Row.capture)
        let videos = kind == 1 ? [] : recordings.filter { recording in
            let captions = query.isEmpty ? "" : captions(recording.url)
            return matches(query, recording.url.lastPathComponent + "\n" + captions, recording.item.time, recording.item.width, recording.item.height)
        }.map { Row.recording($0.item, $0.url) }
        return videos.isEmpty ? shots : (shots + videos).sorted { $0.time > $1.time }
    }

    private nonisolated static func captions(of video: URL) -> String {
        RecordingStore.captions(for: video)
    }

    /// 字幕存在各自的剪辑工程里，开始搜索时在后台读好；读好之前先用上次的
    private func loadCaptions() {
        guard captionsTask == nil, !captionsAreCurrent else { return }
        captionsAreCurrent = true
        let urls = recordings.map { $0.url }
        captionsTask = Task {
            captions = await Task.detached(priority: .userInitiated) { Dictionary(urls.map { ($0, Self.captions(of: $0)) }, uniquingKeysWith: { a, _ in a }) }.value
            captionsTask = nil
            refresh(reload: false)
        }
    }

    func recordingsChanged() {
        thumbnails.removeAll()   // 同一个文件可能刚重新存过
        refresh()
    }

    /// 逐张识别还没有索引的截图，在后台慢慢做，不和截图抢资源
    private func indexTexts() {
        guard indexing == nil else { return }
        indexing = Task(priority: .background) {
            var wait = 1.0
            while let done = await indexNext() {
                if done { wait = 1; continue }
                try? await Task.sleep(for: .seconds(wait))   // 让给手动识别，过一会儿再来
                wait = min(wait * 2, 30)
            }
            guard !Task.isCancelled else { return }   // 清空历史时取消，之后可能已经有新的在跑
            let alive = Set(history.entries.map(\.file.url))
            texts = texts.filter { alive.contains($0.key) }
            indexing = nil
        }
    }
    /// 识别下一张；全部识别过时返回 nil，中途让给了手动识别时返回 false
    private func indexNext() async -> Bool? {
        guard let file = history.entries.first(where: { texts[$0.file.url] == nil })?.file else { return nil }
        let text = await ImageOutput.indexText(of: file)
        guard !Task.isCancelled else { return nil }
        guard let text else { return false }
        texts[file.url] = text
        if panel?.isVisible == true { refresh(reload: false) }
        return true
    }

    /// 正在往外拖的文件
    private var draggedFiles: [CaptureFile] = []
    /// 刚松手的文件。对方可能过一会儿才读，这时被新截图挤出历史也先不删；用户自己清空或删除时不留
    private var droppedFiles: [UUID: [CaptureFile]] = [:]
    var dropGrace = Duration.seconds(30)

    func beginDrag(_ files: [CaptureFile]) { draggedFiles = files }

    func endDrag() {
        guard !draggedFiles.isEmpty else { return }
        let id = UUID()
        droppedFiles[id] = draggedFiles
        draggedFiles.removeAll()
        Task { [weak self, dropGrace] in
            try? await Task.sleep(for: dropGrace)
            self?.droppedFiles[id] = nil
        }
    }

    /// 退出前：按偏好设置清空，并等移出历史的文件真正删完，下次启动不会又冒出来
    func finishBeforeExit() {
        autoreleasepool {
            if !AppSettings.keepRecent {
                clearCaptures()
            } else {
                let retained = Set(history.entries.map { $0.file.url })
                ImageOutput.discard(tracked.allObjects.filter { !retained.contains($0.url) })
            }
            draggedFiles.removeAll()
            droppedFiles.removeAll()
        }
        ImageOutput.finishCleanup()
    }

    private let table = NSTableView()
    private var panel: NSPanel?
    private var thumbnail: RecentThumbnailPanel?
    private let status = NSTextField(labelWithString: "")
    private let copyButton = NSButton()
    private let editButton = NSButton()
    private let clearButton = NSButton()

    /// 启动时读回上次的截图；没有开启保留时清掉可能残留的文件
    func restore() {
        ImageOutput.useApplicationSupport()
        restoreStoredFiles()
    }

    @discardableResult
    func restoreStoredFiles() -> Task<Void, Never> {
        if let restoring { return restoring.task }
        let now = Date()
        let task = Task {
            let saved = await ImageOutput.storedFiles(before: now, limit: AppSettings.keepRecent ? RecentCaptureHistory.limit : 0)
            guard !Task.isCancelled else { return }
            restoring = nil
            history.restore(saved)
            for entry in saved { tracked.add(entry.file) }
            refresh()
            indexTexts()
        }
        restoring = (now, task)
        return task
    }

    /// 打开最近一张继续编辑
    func editLast() {
        guard let file = history.entries.first?.file else {
            CopyToast.show("还没有截图", success: false, near: NSEvent.mouseLocation)
            return
        }
        CaptureCoordinator.shared.edit(file)
    }

    func add(_ file: CaptureFile, edit: EditSource? = nil, showsThumbnail: Bool = true) {
        tracked.add(file)
        guard history.add(file) else { return }
        if let edit { Task { await ImageOutput.attach(edit, to: file) } }
        indexTexts()
        refresh()
        dismissThumbnail()
        guard showsThumbnail, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let thumbnail = RecentThumbnailPanel(image: previewImage(file), screen: screen,
            export: { [weak self] in self?.beginDrag([file]); return file.url as NSURL },
            dropped: { [weak self] in self?.endDrag() },
            actions: [
                .edit: { CaptureCoordinator.shared.edit(file) },
                .copy: { [weak self] in self?.quick("已复制") { try await ImageOutput.copy(file) } },
                .save: { [weak self] in self?.quick(AppSettings.savedCopy == .none ? "已保存" : "已保存并复制\(AppSettings.savedCopy.title)") { try await Self.save(file) } },
                .pin: { [weak self] in self?.dismissThumbnail(); Self.pin(file) },
                .delete: { [weak self] in self?.remove(file) },
            ],
            open: { [weak self] in self?.show() })
        self.thumbnail = thumbnail
        thumbnail.present()
    }

    /// 缩略图上的操作：完成后收起缩略图并提示
    private func quick(_ done: String, _ work: @escaping () async throws -> Void) {
        let point = NSEvent.mouseLocation
        dismissThumbnail()
        Task {
            do { try await work(); CopyToast.show(done, near: point) }
            catch { CaptureCoordinator.showError("操作失败", error) }
        }
    }

    private static func save(_ file: CaptureFile) async throws {
        SaveLocationGuide.runIfNeeded()
        let (image, size) = try await ImageOutput.load(file)
        SavedCopy.apply(try await ImageOutput.save(image, pointSize: size, prepared: file))
    }

    private static func pin(_ file: CaptureFile) {
        let point = NSEvent.mouseLocation
        Task {
            guard let (image, size) = try? await ImageOutput.load(file) else { return }
            PinManager.pin(image, frame: NSRect(origin: point, size: size), pointSize: size, lossless: true, remember: false)
        }
    }

    private func remove(_ file: CaptureFile) {
        dismissThumbnail()
        history.remove(file)
        ImageOutput.discard([file])
        tracked.remove(file)
        for id in droppedFiles.keys { droppedFiles[id]?.removeAll { $0 === file } }
        refresh()
    }

    func dismissThumbnail() {
        thumbnail?.close()
        thumbnail = nil
    }

    func show() {
        dismissThumbnail()
        if panel == nil { buildPanel() }
        refresh()
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildPanel() {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 480),
                             styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        window.title = "最近截图和录屏"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.center()
        let column = NSTableColumn(identifier: .init("captures"))
        column.width = 365
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 49
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        table.target = self
        table.doubleAction = #selector(editClicked)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        copyButton.title = "复制选中"
        copyButton.target = self
        copyButton.action = #selector(copySelected)
        clearButton.title = "清空"
        clearButton.target = self
        clearButton.action = #selector(clear)
        editButton.title = "继续编辑"
        editButton.target = self
        editButton.action = #selector(editSelected)
        let actions = NSStackView(views: [editButton, copyButton, clearButton])
        kind.selectedSegment = 0
        kind.target = self
        kind.action = #selector(searchChanged)
        search.placeholderString = "搜索图中的文字、录屏的文件名和字幕"
        search.target = self
        search.action = #selector(searchChanged)
        search.sendsSearchStringImmediately = true
        let stack = NSStackView(views: [search, kind, status, scroll, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        window.contentView = stack
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        search.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 346).isActive = true
        panel = window
    }

    /// reload 为 false 时沿用已经读到的录屏，只去掉文件已经不在的
    private func refresh(reload: Bool = true) {
        guard panel != nil else { return }
        if reload {
            recordings = RecentRecordings.all()
            captionsAreCurrent = false
        } else { recordings.removeAll { !FileManager.default.fileExists(atPath: $0.url.path) } }
        if !search.stringValue.isEmpty { loadCaptions() }
        // 后台识字、字幕搜索和新增截图都会刷新列表。选择跟着文件走，移出列表的文件不再选中。
        let selected = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].identity : nil })
        rows = Self.rows(captures: history.entries, recordings: recordings, kind: kind.selectedSegment, query: search.stringValue, captions: { captions[$0] ?? "" }) { texts[$0.url] ?? "" }
        table.reloadData()
        let indexes = IndexSet(rows.indices.filter { selected.contains(rows[$0].identity) })
        if table.selectedRowIndexes != indexes { table.selectRowIndexes(indexes, byExtendingSelection: false) }
        let empty = history.entries.isEmpty && recordings.isEmpty
        status.stringValue = empty ? "完成截图或录屏后会显示在这里" : rows.isEmpty ? "没有找到相符的内容" : "双击继续编辑，拖到附件区或 Finder，按住 ⌘ 可多选"
        clearButton.isEnabled = !empty
        updateButtons()
    }

    private func updateButtons() {
        let row = table.numberOfSelectedRows == 1 && rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
        copyButton.isEnabled = row != nil
        editButton.isEnabled = row?.canEdit == true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard rows.indices.contains(table.clickedRow) else { return }
        let row = rows[table.clickedRow]
        func add(_ title: String, _ tag: Int) {
            let item = menu.addItem(withTitle: title, action: #selector(useCapture(_:)), keyEquivalent: "")
            item.tag = tag
            item.representedObject = row.identity
            item.target = self
        }
        if row.recording != nil {
            if row.canEdit { add("继续剪辑", 3) } else { add("打开", 6) }
            add("复制文件", 7)
            add("在访达中显示", 8)
            add("从列表移除", 9)
        } else {
            for (i, title) in ["钉在桌面", "另存为…", "识别文字", "继续编辑", "纵向拼接选中的截图", "横向拼接选中的截图"].enumerated() { add(title, i) }
            let compress = menu.insertItem(withTitle: "压缩后保存", action: nil, keyEquivalent: "", at: 2), sizes = NSMenu()
            for (i, limit) in ImageCompressor.limits.enumerated() {
                let item = sizes.addItem(withTitle: limit.title, action: #selector(compressCapture(_:)), keyEquivalent: "")
                item.tag = i
                item.representedObject = row.url
                item.target = self
            }
            compress.submenu = sizes
        }
    }

    @objc private func searchChanged() {
        captionsAreCurrent = false   // 剪辑窗口可能刚改过字幕，在后台再读一遍
        refresh(reload: search.stringValue.isEmpty)
    }

    func applyLimit() {
        history.trim()
        refresh()
    }

    @objc func clear() {
        clearCaptures()
        RecentRecordings.clear()   // 用户点清空时也清录屏列表，文件还在原处
        refresh()
    }

    private func clearCaptures() {
        pendingPins.invalidate()
        pendingPins = ImageOutput.PendingPins()
        dismissThumbnail()
        if let restoring {
            restoring.task.cancel()
            ImageOutput.discardStoredFiles(before: restoring.before)
            self.restoring = nil
        }
        indexing?.cancel()
        indexing = nil
        texts.removeAll()
        thumbnails.removeAll()
        ImageOutput.discard(tracked.allObjects + droppedFiles.values.flatMap { $0 } + draggedFiles)
        tracked.removeAllObjects()
        droppedFiles.removeAll()
        history.clear()
    }

    @objc private func useCapture(_ sender: NSMenuItem) {
        // 菜单展开期间列表也可能更新，不能再拿旧行号去操作另一份文件。
        guard let target = sender.representedObject as? Row.Identity, let row = rows.first(where: { $0.identity == target }) else { return }
        if sender.tag == 3 { edit(row); return }
        if let url = row.verifiedRecording {
            switch sender.tag {
            case 6: NSWorkspace.shared.open(url)
            case 7: copy(url)
            case 8: NSWorkspace.shared.activateFileViewerSelecting([url])
            case 9: RecentRecordings.remove(url); refresh()
            default: break
            }
            return
        }
        guard let file = row.file else { return }
        if sender.tag >= 4 { join(vertical: sender.tag == 4); return }
        if sender.tag == 1 {
            let save = NSSavePanel()
            save.nameFieldStringValue = "SnipGo.png"
            save.allowedContentTypes = [.png]
            save.begin { result in
                guard result == .OK, let url = save.url else { return }
                Task { do { try await ImageOutput.export(file, to: url) } catch { CaptureCoordinator.showError("无法另存截图", error) } }
            }
            return
        }
        if sender.tag == 0 { Self.pin(file); return }
        Task { if let (image, _) = try? await ImageOutput.load(file) { ImageTextWindow.show(image) } }
    }

    @objc private func compressCapture(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? URL, let file = rows.first(where: { $0.url == target })?.file else { return }
        let limit = ImageCompressor.limits[sender.tag].bytes
        status.stringValue = "正在压缩…"
        Task {
            guard let (image, size) = try? await ImageOutput.load(file) else { status.stringValue = "无法读取这张截图"; return }
            guard let result = await Task.detached(priority: .userInitiated, operation: { ImageCompressor.fit(image, within: limit, width: size.width) }).value else {
                status.stringValue = "压不到这么小，请选大一档"
                return
            }
            SaveLocationGuide.runIfNeeded()
            let url = ImageOutput.uniqueURL(ext: "jpg")
            do {
                try await Task.detached(priority: .userInitiated) { try result.data.write(to: url, options: .withoutOverwriting) }.value
                let copied = SavedCopy.apply(url)
                status.stringValue = "已保存 \(ByteCountFormatter.string(fromByteCount: Int64(result.data.count), countStyle: .file))，\(result.width) × \(result.height)" + (copied == nil ? "" : "，并复制\(AppSettings.savedCopy.title)")
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { CaptureCoordinator.showError("无法保存", error) }
        }
    }

    private func edit(_ row: Row) {
        if let file = row.file {
            panel?.orderOut(nil)   // 编辑界面铺满屏幕，历史面板不必留在后面
            CaptureCoordinator.shared.edit(file)
        } else if let url = row.verifiedRecording {
            if row.canEdit { RecordingEditor.show(url) } else { NSWorkspace.shared.open(url) }
        }
    }

    private func copy(_ url: URL) {
        NSPasteboard.general.clearContents()
        status.stringValue = NSPasteboard.general.writeObjects([url as NSURL]) ? "已复制文件，可以粘贴到聊天或访达" : "复制失败，请重试"
    }

    /// 按列表从旧到新的顺序拼成一张，复制并加入历史
    private func join(vertical: Bool) {
        let files = table.selectedRowIndexes.filter { rows.indices.contains($0) }.compactMap { rows[$0].file }.reversed()
        guard files.count > 1 else { status.stringValue = "按住 ⌘ 选中两张以上再拼接"; return }
        Task {
            do {
                guard let (result, size) = try await ImageOutput.join(Array(files), vertical: vertical) else {
                    status.stringValue = "拼接后的图片太大或尺寸已改变"
                    return
                }
                let file = try await ImageOutput.prepare(result, pointSize: size)
                try await ImageOutput.copy(file)
                add(file)
                status.stringValue = "已拼接 \(files.count) 张并复制"
            } catch { CaptureCoordinator.showError("拼接失败", error) }
        }
    }

    @objc private func editSelected() {
        if rows.indices.contains(table.selectedRow) { edit(rows[table.selectedRow]) }
    }

    @objc private func editClicked() {
        if rows.indices.contains(table.clickedRow) { edit(rows[table.clickedRow]) }
    }

    @objc private func copySelected() {
        guard rows.indices.contains(table.selectedRow) else { return }
        if let url = rows[table.selectedRow].verifiedRecording { copy(url); return }
        guard let file = rows[table.selectedRow].file else { return }
        Task {
            var done = true
            do { try await ImageOutput.copy(file) } catch { done = false }
            if rows.contains(where: { $0.file === file }) { status.stringValue = done ? "已复制截图" : "复制失败，请重试" }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let today = Calendar.current.isDateInToday(rows[row].time)
        let time = rows[row].time.formatted(date: today ? .omitted : .numeric, time: .standard)
        let preview = NSImageView(), title: String, summary: String
        switch rows[row] {
        case .capture(let entry):
            preview.image = previewImage(entry.file)
            title = "\(time)     \(entry.file.width) × \(entry.file.height)"
            summary = (texts[entry.file.url] ?? "").split(whereSeparator: \.isNewline).prefix(3).joined(separator: " ")
        case .recording(let item, let url):
            preview.image = thumbnails[url] ?? NSImage(systemSymbolName: "film", accessibilityDescription: "录屏")
            loadThumbnail(url)
            title = "\(time)     \(url.pathExtension.uppercased()) \(RecordingSession.format(item.duration.rounded()))"
            summary = url.lastPathComponent
        }
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.widthAnchor.constraint(equalToConstant: 64).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 42).isActive = true
        let label = NSTextField(labelWithString: title + (summary.isEmpty ? "" : "\n" + summary))
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [preview, label])
        stack.distribution = .gravityAreas
        stack.spacing = 12
        return stack
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard rows.indices.contains(row) else { return nil }
        return (rows[row].file?.url ?? rows[row].verifiedRecording) as NSURL?
    }

    private func loadThumbnail(_ url: URL) {
        guard thumbnails[url] == nil else { return }
        thumbnails[url] = NSImage(systemSymbolName: "film", accessibilityDescription: "录屏")
        Task {
            guard let image = await RecentRecordings.thumbnail(url) else { return }
            thumbnails[url] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            if let index = rows.firstIndex(where: { $0.recording == url }) { table.reloadData(forRowIndexes: [index], columnIndexes: [0]) }
        }
    }

    private func previewImage(_ file: CaptureFile) -> NSImage {
        NSImage(cgImage: file.preview, size: NSSize(width: file.preview.width, height: file.preview.height))
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        // 清空历史或加入新截图时，已开始的拖拽仍持有这些文件。
        beginDrag(rowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].file : nil })
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        endDrag()
    }
}
