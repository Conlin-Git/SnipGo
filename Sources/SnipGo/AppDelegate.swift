import AppKit
import Carbon.HIToolbox

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var keyMonitor: Any?
    private var editingShortcut = false
    private var usesGlobalEscape = false
    private let escapeHotKeyID: UInt32 = 4

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppSettings.registerDefaults()
        setupMainMenu()
        Updater.shared.start()
        if !OtohaBridge.hosted { setupStatusItem() }
        registerHotKeys()
        installKeyMonitor()

        RecentCaptures.shared.restore()
        ControlServer.shared.refresh()
        RecordingDraft.recoverOnLaunch()
        let nc = NotificationCenter.default
        nc.addObserver(forName: .shortcutsChanged, object: nil, queue: .main) { [weak self] _ in
            // 录制时先不注册，按下的组合键要交给输入框；录完时会统一注册
            MainActor.assumeIsolated { if self?.editingShortcut == false { self?.registerHotKeys() } }
        }
        nc.addObserver(forName: .shortcutRecordingBegan, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.editingShortcut = true
                self?.usesGlobalEscape = false
                HotKeyCenter.shared.unregisterAll()
            }
        }
        nc.addObserver(forName: .shortcutRecordingEnded, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.editingShortcut = false
                self?.registerHotKeys()
            }
        }
        nc.addObserver(forName: .recordingTick, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                if let recording = note.object as? RecordingSession { self?.statusItem?.button?.title = recording.status }
            }
        }
        nc.addObserver(forName: .recordingStateChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateGlobalEscape()
                if OtohaBridge.hosted { self?.updateHostedStatusItem() }
                self?.updateStatusButton()
            }
        }

        nc.addObserver(forName: CaptureCoordinator.activityChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateGlobalEscape() }
        }

        guard OtohaBridge.hosted else {
            // 检查屏幕录制权限（未授权时系统会弹出授权；更新后旧授权失效时先清除再申请）
            Permissions.checkScreenCaptureOnLaunch()
            return
        }
        HostedMode.start()
        DispatchQueue.main.async {
            switch OtohaBridge.launch() {
            case .settings: PreferencesWindowController.shared.showPreferences()
            case .action(let id): HostedMode.perform(id)
            case .menu: self.presentHostedMenu()
            case .background: break
            }
        }
    }

    /// 音羽托管时没有菜单栏图标，菜单在鼠标处弹出
    private func presentHostedMenu() {
        rebuildMenu()
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if OtohaBridge.hosted {
            presentHostedMenu()
            return false
        }
        PreferencesWindowController.shared.show()
        return true
    }

    // MARK: - 快捷键

    private func registerHotKeys() {
        let center = HotKeyCenter.shared
        center.unregisterAll()
        usesGlobalEscape = false
        updateGlobalEscape()
        var failed: [String] = []
        for (index, action) in HotKeyAction.allCases.enumerated() {
            guard let shortcut = action.shortcut else { continue }
            if !center.register(id: escapeHotKeyID + 1 + UInt32(index), shortcut: shortcut, handler: { [weak self] in self?.perform(action) }) {
                failed.append("\(action.title) \(shortcut.displayString)")
            }
        }
        UserDefaults.standard.set(failed.joined(separator: "、"), forKey: "shortcutConflicts")
        if !failed.isEmpty {
            NSLog("SnipGo: 快捷键注册失败（可能被占用）: \(failed.joined(separator: ", "))")
        }
        rebuildMenu()
    }

    // 选区窗口接管键盘前、以及录制过程中，焦点可能仍在其他应用。
    private func updateGlobalEscape() {
        let capture = CaptureCoordinator.shared
        let needsEscape = capture.isActive ? capture.isPreparingSelection : RecordingSession.current?.isSaving == false
        let enabled = !editingShortcut && needsEscape
        guard usesGlobalEscape != enabled else { return }
        let center = HotKeyCenter.shared
        guard enabled else { center.unregister(id: escapeHotKeyID); usesGlobalEscape = false; return }
        let escape = Shortcut(keyCode: UInt32(kVK_Escape), modifiers: [], key: "Esc")
        usesGlobalEscape = center.register(id: escapeHotKeyID, shortcut: escape) { [weak self] in _ = self?.handleEscape() }
        if !usesGlobalEscape { NSLog("SnipGo: 无法注册全局 Esc") }   // 下次状态变化时再试
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == kVK_Escape, self?.editingShortcut == false,
                  event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty else { return event }
            return self?.handleEscape() == true ? nil : event
        }
    }

    func handleEscape() -> Bool {
        if AnnotationColorPicker.shared.close() { return true }
        // 录屏时全局 Esc 先到这里。标尺铺满屏幕、提示按 Esc 退出，不能越过它把录屏停掉
        if let ruler = ScreenRuler.current { ruler.close(); return true }
        let capture = CaptureCoordinator.shared
        if capture.isActive {
            if !capture.isPreparingSelection, NSApp.keyWindow?.firstResponder is NSTextView { return false }
            if capture.closeTextCard() { return true }   // 先关闭结果卡片，再按一次才退出截图
            capture.cancel()
        } else if let recording = RecordingSession.current, !recording.isSaving {
            if recording.isDrawing { recording.toggleDrawing() } else { recording.stop() }   // 正在画标注时先结束画标注
        } else {
            return false
        }
        return true
    }

    // MARK: - 动作

    private func perform(_ action: HotKeyAction) {
        let capture = CaptureCoordinator.shared
        switch action {
        case .capture: captureScreenshot()
        case .fullScreen: capture.start(mode: .screenshot, intent: .fullScreen)
        case .currentWindow: capture.start(mode: .screenshot, intent: .currentWindow)
        case .delayed: capture.start(mode: .screenshot, delay: AppSettings.captureDelay)
        case .repeatLast: capture.start(mode: .screenshot, intent: .repeatLast)
        case .scroll: capture.start(mode: .screenshot, intent: .scroll)
        case .recognize: capture.start(mode: .screenshot, intent: .recognize)
        case .pinClipboard: if !capture.isActive { ClipboardPin.pin() }
        case .livePin: capture.start(mode: .screenshot, intent: .livePin)
        case .liveTranslate: if let running = LiveTranslation.current { running.close() } else { capture.start(mode: .screenshot, intent: .liveTranslate) }
        case .ruler: ScreenRuler.toggle()
        case .recent: showRecent()
        case .editLast: RecentCaptures.shared.editLast()
        case .openFile: FileOpener.choose()
        case .record: toggleRecording()
        case .pauseRecord: togglePause()
        case .drawOnRecording: toggleDrawing()
        }
    }

    /// snipgo://capture 等，供 Raycast、快捷指令和脚本调用。名称与 HotKeyAction 一致，不接受参数。
    func application(_ application: NSApplication, open urls: [URL]) {
        for action in urls.compactMap(Self.action(for:)) { perform(action) }
    }

    static func action(for url: URL) -> HotKeyAction? {
        guard url.scheme?.lowercased() == "snipgo", let name = url.host()?.lowercased() else { return nil }
        return HotKeyAction.allCases.first { $0.rawValue.lowercased() == name }
    }

    @objc private func performMenuAction(_ item: NSMenuItem) {
        if let action = (item.representedObject as? String).flatMap(HotKeyAction.init(rawValue:)) { perform(action) }
    }

    @objc private func delayedCapture(_ item: NSMenuItem) {
        AppSettings.captureDelay = item.tag   // 快捷键沿用上次选的时长
        rebuildMenu()
        perform(.delayed)
    }

    @objc func captureScreenshot() {
        CaptureCoordinator.shared.start(mode: .screenshot)
    }

    @objc func toggleRecording() {
        if RecordingSession.isRecording {
            RecordingSession.stopCurrent()
        } else {
            CaptureCoordinator.shared.start(mode: .record)
        }
    }

    @objc private func toggleDrawing() { RecordingSession.current?.toggleDrawing() }

    @objc private func togglePause() { RecordingSession.current?.togglePause() }

    @objc private func stopRecording() { RecordingSession.stopCurrent() }

    @objc private func recordingButtonClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            rebuildMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY), in: sender)
        } else if event.modifierFlags.contains(.option) {
            togglePause()
        } else {
            stopRecording()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard RecordingEditor.canQuit() else { return .terminateCancel }
        Permissions.prepareForSettingsRelaunch()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        ControlServer.shared.stop()
        RecordingSession.finishBeforeExit()
        RecentCaptures.shared.finishBeforeExit()
    }

    @objc private func restorePins() { PinManager.restoreMouse() }

    @objc private func showRecent() {
        guard !CaptureCoordinator.shared.isActive else { return }
        RecentCaptures.shared.show()
    }

    @objc func openSaveFolder() {
        NSWorkspace.shared.open(AppSettings.saveDirectory)
    }

    @objc func openPreferences() {
        PreferencesWindowController.shared.showPreferences()
    }

    @objc func checkForUpdates() {
        PreferencesWindowController.shared.showAbout()
        Updater.shared.check()
    }

    // MARK: - 菜单栏

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        menu.delegate = self
        item.menu = menu
        updateStatusButton()
        rebuildMenu()
    }

    private static let hostedItemName = "SnipGoRecording"
    private static let hostedItemPosition = "NSStatusItem Preferred Position " + hostedItemName

    /// 音羽托管时只在录屏期间占用菜单栏，显示计时和停止按钮
    private func updateHostedStatusItem() {
        let defaults = AppSettings.defaults
        if RecordingSession.current != nil, statusItem == nil {
            // 新图标默认排在最左边，会被 BarFold 一类的工具收起来；首次放在最右侧，之后沿用用户拖动的位置
            if defaults.object(forKey: Self.hostedItemPosition) == nil { defaults.set(0, forKey: Self.hostedItemPosition) }
            setupStatusItem()
            statusItem?.autosaveName = Self.hostedItemName
        } else if RecordingSession.current == nil, let item = statusItem {
            // 移除图标时系统会一并删掉记住的位置
            let position = defaults.object(forKey: Self.hostedItemPosition)
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            defaults.set(position, forKey: Self.hostedItemPosition)
        }
    }

    private func updateStatusButton() {
        guard let item = statusItem, let button = item.button else { return }
        if RecordingSession.current?.isSaving == true {
            button.image = nil
            button.title = "正在保存录屏…"
            button.toolTip = button.title
            button.action = nil
            item.menu = nil
        } else if let rec = RecordingSession.current {
            // QuickTime 风格：菜单栏显示停止按钮，单击即停止录制
            let img = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "停止录制")
            img?.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading
            button.title = rec.status
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.toolTip = HotKeyAction.record.shortcut.map { "停止录制（\($0.displayString)）" } ?? "停止录制"
            button.toolTip = (button.toolTip ?? "") + " · ⌥ 点按暂停或继续 · 右键打开菜单"
            item.menu = nil
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.action = #selector(recordingButtonClicked(_:))
        } else {
            let img = NSImage(systemSymbolName: "scissors", accessibilityDescription: "SnipGo")
            img?.isTemplate = true
            button.image = img
            button.title = ""
            button.toolTip = "SnipGo"
            button.sendAction(on: .leftMouseUp)
            button.action = nil
            item.menu = menu
        }
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        if RecordingSession.isRecording {
            let stop = NSMenuItem(title: "停止录制", action: #selector(stopRecording), keyEquivalent: "")
            stop.target = self
            stop.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: nil)
            applyShortcut(.record, to: stop)
            menu.addItem(stop)
            let pause = menu.addItem(withTitle: RecordingSession.current?.paused == true ? "继续录制" : "暂停录制",
                                     action: #selector(togglePause), keyEquivalent: "")
            pause.target = self
            applyShortcut(.pauseRecord, to: pause)
            let draw = menu.addItem(withTitle: "在画面上画标注", action: #selector(toggleDrawing), keyEquivalent: "")
            draw.target = self
            applyShortcut(.drawOnRecording, to: draw)
            menu.addItem(.separator())
        }

        let cap = NSMenuItem(title: "截图", action: #selector(captureScreenshot), keyEquivalent: "")
        cap.target = self
        cap.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: nil)
        applyShortcut(.capture, to: cap)
        menu.addItem(cap)
        addAction(.fullScreen, symbol: "rectangle.inset.filled")
        addAction(.currentWindow, symbol: "macwindow")
        let delayed = menu.addItem(withTitle: "延时截图", action: nil, keyEquivalent: "")
        delayed.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        let delays = NSMenu()
        for seconds in AppSettings.captureDelays {
            let item = delays.addItem(withTitle: "\(seconds) 秒后", action: #selector(delayedCapture(_:)), keyEquivalent: "")
            item.target = self
            item.tag = seconds
            if seconds == AppSettings.captureDelay {
                item.state = .on
                applyShortcut(.delayed, to: item)
            }
        }
        delayed.submenu = delays
        addAction(.repeatLast, symbol: "arrow.counterclockwise")
        addAction(.scroll, symbol: "rectangle.expand.vertical")
        addAction(.recognize, symbol: "text.viewfinder")
        addAction(.pinClipboard, symbol: "pin")
        addAction(.livePin, symbol: "macwindow.on.rectangle")
        addAction(.liveTranslate, symbol: "character.bubble")
        addAction(.ruler, symbol: "ruler")

        if !RecordingSession.isRecording {
            let rec = NSMenuItem(title: "新建录屏", action: #selector(toggleRecording), keyEquivalent: "")
            rec.target = self
            rec.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
            applyShortcut(.record, to: rec)
            menu.addItem(rec)
        }

        menu.addItem(.separator())
        let recent = menu.addItem(withTitle: "最近截图…", action: #selector(showRecent), keyEquivalent: "")
        recent.target = self
        applyShortcut(.recent, to: recent)
        addAction(.editLast, symbol: "")
        addAction(.openFile, symbol: "")
        menu.addItem(withTitle: "恢复钉图鼠标操作", action: #selector(restorePins), keyEquivalent: "").target = self
        let folder = NSMenuItem(title: "打开保存目录", action: #selector(openSaveFolder), keyEquivalent: "")
        folder.target = self
        menu.addItem(folder)
        let prefs = NSMenuItem(title: "偏好设置…", action: #selector(openPreferences), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)
        let update = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "")
        update.target = self
        if !OtohaBridge.hosted { menu.addItem(update) }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 SnipGo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func addAction(_ action: HotKeyAction, symbol: String) {
        let item = menu.addItem(withTitle: action.title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = action.rawValue
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        applyShortcut(action, to: item)
    }

    private func applyShortcut(_ action: HotKeyAction, to item: NSMenuItem) {
        guard let s = action.shortcut, !s.menuKeyEquivalent.isEmpty else { return }
        item.keyEquivalent = s.menuKeyEquivalent
        item.keyEquivalentModifierMask = s.modifiers
    }

    /// 让文字输入框支持 ⌘C / ⌘V / ⌘A 等
    func setupMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "退出 SnipGo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        edit.addItem(NSMenuItem(title: "撤销", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        NSApp.mainMenu = main
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// 打开菜单时更新标题：屏幕翻译进行中时，同一项用来停止
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.representedObject as? String == HotKeyAction.liveTranslate.rawValue {
            item.title = LiveTranslation.current == nil ? HotKeyAction.liveTranslate.title : "停止屏幕翻译"
        }
        return true
    }
}
