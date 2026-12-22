import AppKit
import UniformTypeIdentifiers

struct RecentCaptureHistory {
    struct Entry {
        let file: CaptureFile
        var time = Date()
    }

    private let byteLimit: Int
    private(set) var entries: [Entry] = []

    init(byteLimit: Int = 192 * 1_024 * 1_024) {
        self.byteLimit = byteLimit
    }

    @discardableResult
    mutating func add(_ file: CaptureFile) -> Bool {
        guard file.byteCount <= byteLimit else { return false }
        entries.insert(Entry(file: file), at: 0)
        trim()
        return true
    }

    static var limit: Int { min(20, max(1, (UserDefaults.standard.object(forKey: "recentLimit") as? Int) ?? 5)) }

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

    mutating func clear() { entries.removeAll() }
}

/// 最近完成的截图。默认退出后保留，关闭「退出后保留最近截图」则在退出时清空。
@MainActor
final class RecentCaptures: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = RecentCaptures()

    private var history = RecentCaptureHistory()
    private var entries: [RecentCaptureHistory.Entry] { history.entries }
    private var draggedFiles: [CaptureFile] = []
    private let table = NSTableView()
    private var panel: NSPanel?
    private var thumbnail: RecentThumbnailPanel?
    private let status = NSTextField(labelWithString: "")
    private let copyButton = NSButton()
    private let clearButton = NSButton()

    /// 启动时读回上次的截图；没有开启保留时清掉可能残留的文件
    func restore() {
        ImageOutput.useApplicationSupport()
        let now = Date()
        Task {
            let saved = await ImageOutput.storedFiles(before: now, limit: AppSettings.keepRecent ? RecentCaptureHistory.limit : 0)
            history.restore(saved)
            refresh()
        }
    }

    func add(_ file: CaptureFile) {
        guard history.add(file) else { return }
        refresh()
        dismissThumbnail()
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let thumbnail = RecentThumbnailPanel(image: previewImage(file), screen: screen,
            export: { file.url as NSURL },
            open: { [weak self] in self?.show() })
        self.thumbnail = thumbnail
        thumbnail.present()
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
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 355),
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
        for (i, title) in ["钉在桌面", "另存为…", "识别文字"].enumerated() {
            let action = menu.addItem(withTitle: title, action: #selector(useCapture(_:)), keyEquivalent: "")
            action.tag = i
            action.target = self
        }
        table.menu = menu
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
        let actions = NSStackView(views: [copyButton, clearButton])
        let stack = NSStackView(views: [status, scroll, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        window.contentView = stack
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 253).isActive = true
        panel = window
    }

    private func refresh() {
        guard panel != nil else { return }
        table.reloadData()
        status.stringValue = entries.isEmpty ? "完成截图后会显示在这里" : "拖到附件区或 Finder，按住 ⌘ 可多选"
        clearButton.isEnabled = !entries.isEmpty
        copyButton.isEnabled = table.numberOfSelectedRows == 1
    }

    @objc func clear() {
        dismissThumbnail()
        history.clear()
        refresh()
    }

    @objc private func useCapture(_ sender: NSMenuItem) {
        guard entries.indices.contains(table.clickedRow) else { return }
        let file = entries[table.clickedRow].file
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
        let label = NSTextField(labelWithString: "\(time)     \(entry.file.width) × \(entry.file.height)")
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
