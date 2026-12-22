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

    private mutating func trim() {
        while entries.count > Self.limit || entries.reduce(0, { $0 + $1.file.byteCount }) > byteLimit {
            entries.removeLast()
        }
    }

    mutating func remove(_ file: CaptureFile) { entries.removeAll { $0.file === file } }

    mutating func clear() { entries.removeAll() }
}

/// 最近完成的截图。默认退出后保留，关闭「退出后保留最近截图」则在退出时清空。
@MainActor
final class RecentCaptures: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = RecentCaptures()

    private var history = RecentCaptureHistory()
    /// 列表中显示的截图：没有搜索时是全部
    private var entries: [RecentCaptureHistory.Entry] = []
    private var texts: [URL: String] = [:]
    private var indexing: Task<Void, Never>?
    private let search = NSSearchField()

    /// 空格分开的每个词都要出现在图中文字、时间或尺寸里
    static func filter(_ entries: [RecentCaptureHistory.Entry], query: String, text: (CaptureFile) -> String) -> [RecentCaptureHistory.Entry] {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return entries }
        return entries.filter { entry in
            let content = text(entry.file) + "\n" + entry.time.formatted(date: .numeric, time: .shortened) + "\n\(entry.file.width)x\(entry.file.height)"
            return words.allSatisfy { content.localizedCaseInsensitiveContains($0) }
        }
    }

    /// 逐张识别还没有索引的截图，在后台慢慢做，不和截图抢资源
    private func indexTexts() {
        guard indexing == nil else { return }
        indexing = Task(priority: .background) {
            while let file = history.entries.first(where: { texts[$0.file.url] == nil })?.file {
                let text = await ImageOutput.indexText(of: file)
                texts[file.url] = text
                if panel?.isVisible == true { refresh() }
            }
            let alive = Set(history.entries.map(\.file.url))
            texts = texts.filter { alive.contains($0.key) }
            indexing = nil
        }
    }
    private var draggedFiles: [CaptureFile] = []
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
        let now = Date()
        Task {
            let saved = await ImageOutput.storedFiles(before: now, limit: AppSettings.keepRecent ? RecentCaptureHistory.limit : 0)
            history.restore(saved)
            refresh()
            indexTexts()
        }
    }

    /// 打开最近一张继续编辑
    func editLast() {
        guard let file = history.entries.first?.file else {
            CopyToast.show("还没有截图", success: false, near: NSEvent.mouseLocation)
            return
        }
        CaptureCoordinator.shared.edit(file)
    }

    func add(_ file: CaptureFile, edit: EditSource? = nil) {
        guard history.add(file) else { return }
        if let edit { Task { await ImageOutput.attach(edit, to: file) } }
        indexTexts()
        refresh()
        dismissThumbnail()
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let thumbnail = RecentThumbnailPanel(image: previewImage(file), screen: screen,
            export: { file.url as NSURL },
            actions: [
                .edit: { CaptureCoordinator.shared.edit(file) },
                .copy: { [weak self] in self?.quick("已复制") { try await ImageOutput.copy(file) } },
                .save: { [weak self] in self?.quick("已保存") { try await Self.save(file) } },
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

    private static func image(_ file: CaptureFile) -> (image: CGImage, size: NSSize)? {
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return (image, NSImage(contentsOf: file.url)?.size ?? NSSize(width: image.width, height: image.height))
    }

    private static func save(_ file: CaptureFile) async throws {
        SaveLocationGuide.runIfNeeded()
        guard let (image, size) = image(file) else { throw CocoaError(.fileReadCorruptFile) }
        _ = try await ImageOutput.save(image, pointSize: size, prepared: file)
    }

    private static func pin(_ file: CaptureFile) {
        guard let (image, size) = image(file) else { return }
        PinManager.pin(image, frame: NSRect(origin: NSEvent.mouseLocation, size: size), pointSize: size, lossless: true, remember: false)
    }

    private func remove(_ file: CaptureFile) {
        dismissThumbnail()
        history.remove(file)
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
        window.title = "最近截图"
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
        for (i, title) in ["钉在桌面", "另存为…", "识别文字", "继续编辑", "纵向拼接选中的截图", "横向拼接选中的截图"].enumerated() {
            let action = menu.addItem(withTitle: title, action: #selector(useCapture(_:)), keyEquivalent: "")
            action.tag = i
            action.target = self
        }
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
        search.placeholderString = "搜索图中的文字"
        search.target = self
        search.action = #selector(searchChanged)
        search.sendsSearchStringImmediately = true
        let stack = NSStackView(views: [search, status, scroll, actions])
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

    private func refresh() {
        guard panel != nil else { return }
        entries = Self.filter(history.entries, query: search.stringValue) { texts[$0.url] ?? "" }
        table.reloadData()
        status.stringValue = history.entries.isEmpty ? "完成截图后会显示在这里" : entries.isEmpty ? "没有找到相符的截图" : "双击继续编辑，拖到附件区或 Finder，按住 ⌘ 可多选"
        clearButton.isEnabled = !history.entries.isEmpty
        copyButton.isEnabled = table.numberOfSelectedRows == 1
        editButton.isEnabled = copyButton.isEnabled
    }

    @objc private func searchChanged() { refresh() }

    @objc func clear() {
        dismissThumbnail()
        history.clear()
        refresh()
    }

    @objc private func useCapture(_ sender: NSMenuItem) {
        guard entries.indices.contains(table.clickedRow) else { return }
        let file = entries[table.clickedRow].file
        if sender.tag == 3 { edit(file); return }
        if sender.tag >= 4 { join(vertical: sender.tag == 4); return }
        if sender.tag == 1 {
            let save = NSSavePanel()
            save.nameFieldStringValue = "SnipGo.png"
            save.allowedContentTypes = [.png]
            save.begin { result in
                guard result == .OK, let url = save.url else { return }
                do { try Data(contentsOf: file.url, options: .mappedIfSafe).write(to: url, options: .atomic) }
                catch { CaptureCoordinator.showError("无法另存截图", error) }
            }
            return
        }
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        if sender.tag == 2 { ImageTextWindow.show(image); return }
        let size = NSImage(contentsOf: file.url)?.size ?? NSSize(width: image.width, height: image.height)
        PinManager.pin(image, frame: NSRect(origin: NSEvent.mouseLocation, size: size), pointSize: size, lossless: true)
    }

    private func edit(_ file: CaptureFile) {
        panel?.orderOut(nil)   // 编辑界面铺满屏幕，历史面板不必留在后面
        CaptureCoordinator.shared.edit(file)
    }

    /// 按列表从旧到新的顺序拼成一张，复制并加入历史
    private func join(vertical: Bool) {
        let files = table.selectedRowIndexes.filter { entries.indices.contains($0) }.map { entries[$0].file }.reversed()
        guard files.count > 1 else { status.stringValue = "按住 ⌘ 选中两张以上再拼接"; return }
        Task {
            var images: [(CGImage, CGFloat)] = []
            for file in files {
                guard let image = NSImage(contentsOf: file.url), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
                images.append((cg, CGFloat(cg.width) / max(image.size.width, 1)))
            }
            let sources = images.map(\.0), density = images.map(\.1).max() ?? 1
            guard let result = await Task.detached(priority: .userInitiated, operation: { ImageCompose.join(sources, vertical: vertical) }).value else {
                status.stringValue = "拼接后的图片太大"
                return
            }
            let size = NSSize(width: CGFloat(result.width) / density, height: CGFloat(result.height) / density)
            do {
                let file = try await ImageOutput.prepare(result, pointSize: size)
                try await ImageOutput.copy(file)
                add(file)
                status.stringValue = "已拼接 \(sources.count) 张并复制"
            } catch { CaptureCoordinator.showError("拼接失败", error) }
        }
    }

    @objc private func editSelected() {
        if entries.indices.contains(table.selectedRow) { edit(entries[table.selectedRow].file) }
    }

    @objc private func editClicked() {
        if entries.indices.contains(table.clickedRow) { edit(entries[table.clickedRow].file) }
    }

    @objc private func copySelected() {
        guard entries.indices.contains(table.selectedRow) else { return }
        let entry = entries[table.selectedRow]
        Task {
            do {
                try await ImageOutput.copy(entry.file)
                if entries.contains(where: { $0.file === entry.file }) { status.stringValue = "已复制截图" }
            } catch {
                if entries.contains(where: { $0.file === entry.file }) { status.stringValue = "复制失败，请重试" }
            }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        copyButton.isEnabled = table.numberOfSelectedRows == 1
        editButton.isEnabled = copyButton.isEnabled
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row]
        let preview = NSImageView(image: previewImage(entry.file))
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.widthAnchor.constraint(equalToConstant: 64).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 42).isActive = true
        let today = Calendar.current.isDateInToday(entry.time)
        let time = entry.time.formatted(date: today ? .omitted : .numeric, time: .standard)
        let summary = (texts[entry.file.url] ?? "").split(whereSeparator: \.isNewline).prefix(3).joined(separator: " ")
        let label = NSTextField(labelWithString: "\(time)     \(entry.file.width) × \(entry.file.height)" + (summary.isEmpty ? "" : "\n" + summary))
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [preview, label])
        stack.distribution = .gravityAreas
        stack.spacing = 12
        return stack
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        entries[row].file.url as NSURL
    }

    private func previewImage(_ file: CaptureFile) -> NSImage {
        NSImage(cgImage: file.preview, size: NSSize(width: file.preview.width, height: file.preview.height))
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        // 清空历史或加入新截图时，已开始的拖拽仍持有这些文件。
        draggedFiles = rowIndexes.compactMap { entries.indices.contains($0) ? entries[$0].file : nil }
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        draggedFiles.removeAll()
    }
}
