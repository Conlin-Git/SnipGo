import AppKit
import ServiceManagement
import SwiftUI

struct PreferencesView: View {
    @AppStorage(SettingsKey.playSound) private var playSound = true
    @AppStorage(SettingsKey.imageFormat) private var imageFormat = "png"
    @AppStorage(SettingsKey.recordResolution) private var recordResolution = RecordingResolution.original
    @AppStorage(SettingsKey.recordSystemAudio) private var recordSystemAudio = false
    @AppStorage(SettingsKey.recordMicrophone) private var recordMicrophone = false
    @AppStorage(SettingsKey.recordShowCursor) private var recordShowCursor = true
    @AppStorage(SettingsKey.recordShowClicks) private var recordShowClicks = true
    @AppStorage("shortcutConflicts") private var conflicts = ""
    @AppStorage("recentLimit") private var recentLimit = 5
    @AppStorage("preventDoubleClose") private var protectPins = false
    @AppStorage("pixelLabels") private var pixels = false
    @AppStorage("recordCountdown") private var countdown = false
    @AppStorage(SettingsKey.saveOnCopy) private var saveOnCopy = false
    @AppStorage(SettingsKey.saveAt1x) private var saveAt1x = false
    @AppStorage(SettingsKey.recognizeCopies) private var recognizeCopies = false
    @AppStorage(SettingsKey.dateFolders) private var dateFolders = DateFolders.none
    @AppStorage(SettingsKey.keepRecent) private var keepRecent = true
    @AppStorage(SettingsKey.windowStyle) private var windowStyle = WindowStyle.shadow
    @AppStorage(SettingsKey.recordFormat) private var recordFormat = "mp4"
    @AppStorage(SettingsKey.recordShowKeys) private var recordShowKeys = false
    @AppStorage(SettingsKey.recordCamera) private var recordCamera = false
    @AppStorage(SettingsKey.recordEditableCursor) private var recordEditableCursor = false
    @AppStorage(SettingsKey.allowsAutomation) private var allowsAutomation = false
    @AppStorage(SettingsKey.imageQuality) private var imageQuality = 0.92
    @State private var transferMessage: String?
    @AppStorage(SettingsKey.snapsSelection) private var snapsSelection = true
    @AppStorage(SettingsKey.recordFPS) private var recordFPS = 60
    @AppStorage(SettingsKey.gifFPS) private var gifFPS = 15
    @AppStorage(SettingsKey.recordMicrophoneID) private var microphoneID = ""
    @AppStorage(SettingsKey.recordCameraID) private var cameraID = ""
    @AppStorage(SettingsKey.savedCopy) private var savedCopy = SavedCopy.none
    @AppStorage(SettingsKey.recordOpensEditor) private var recordOpensEditor = true
    @AppStorage(SettingsKey.filePrefix) private var filePrefix = "SnipGo_"
    @AppStorage(SettingsKey.saveDirectory) private var saveDirectory = AppSettings.defaultSaveDirectory
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var launchError: String?

    /// 系统只在 SnipGo 自己重复设置时报告失败，和其他应用冲突时照样返回成功
    static func conflictNote(_ list: String) -> String { "快捷键重复，没有生效：" + list }

    private var previewName: String {
        "\(filePrefix.replacingOccurrences(of: "{app}", with: "Safari"))\(ImageOutput.stamp()).\(imageFormat)"
    }

    var body: some View {
        // 参考样式：右对齐的标签列 + 左对齐的内容列，分组之间留出较大间距
        ScrollView {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 18) {
            if !OtohaBridge.hosted {
                row("启动:") {
                    VStack(alignment: .leading, spacing: 4) {
                        // 只有用户点了才去登记，跟着系统状态更新时不算
                        Toggle("开机自动运行 SnipGo", isOn: Binding { launchAtLogin } set: { launchAtLogin = $0; setLaunchAtLogin($0) })
                        if let launchError {
                            Text(launchError).font(.caption).foregroundStyle(.red)
                        }
                    }
                }
            }

            row("截图:") {
                VStack(alignment: .leading, spacing: 5) {
                    Toggle("截图完成时播放提示音", isOn: $playSound)
                    Toggle("复制的同时保存到文件", isOn: $saveOnCopy)
                    Toggle("复制和保存时缩小到 1 倍（文件更小，Retina 屏上略模糊）", isOn: $saveAt1x)
                    Toggle("「截图识字」识别后直接复制，不打开卡片", isOn: $recognizeCopies)
                    Toggle("选区尺寸显示物理像素", isOn: $pixels)
                    Toggle("禁用双击关闭钉图", isOn: $protectPins)
                    Toggle("拖选区时贴合界面边缘（按住 ⌘ 临时关闭）", isOn: $snapsSelection)
                    Stepper("最近截图最多保留 \(recentLimit) 张", value: $recentLimit, in: 1...RecentCaptureHistory.maximum)
                        .onChange(of: recentLimit) { RecentCaptures.shared.applyLimit() }
                    Toggle("退出后保留最近截图", isOn: $keepRecent)
                    Picker("单击窗口截图", selection: $windowStyle) {
                        ForEach(WindowStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .fixedSize()
                    .help("复制和保存时生效。移动或调整选区后按普通区域截图处理")
                }
            }

            row("普通截图存储格式:") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("", selection: $imageFormat) {
                        ForEach(ImageFormat.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                    HStack {
                        Text("画质")
                        Slider(value: $imageQuality, in: 0.3...1).frame(width: 180)
                        // 存的值可能损坏，不是数字时不能直接转成整数
                        Text("\(Int((AppSettings.validQuality(imageQuality) * 100).rounded()))%").monospacedDigit().foregroundStyle(.secondary)
                    }
                    .disabled(ImageFormat(rawValue: imageFormat)?.isLossy != true)
                    .help("只影响 jpg、heic 和 avif；png 始终无损")
                }
            }

            row("录屏:") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("录制系统声音", isOn: $recordSystemAudio)
                    Toggle("录制麦克风", isOn: $recordMicrophone)
                    Picker("麦克风", selection: $microphoneID) {
                        Text("系统默认").tag("")
                        ForEach(Microphone.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                    }
                    .fixedSize()
                    .disabled(!recordMicrophone)
                    Toggle("显示鼠标指针", isOn: $recordShowCursor)
                    Toggle("点击时显示描边圆环", isOn: $recordShowClicks)
                    Toggle("录完可调整鼠标和摄像头", isOn: $recordEditableCursor)
                        .disabled(!(recordShowCursor || recordCamera) || !recordOpensEditor || recordFormat == "gif")
                        .help("鼠标和摄像头画面单独录制，剪辑时可以改大小、位置或隐藏；录完要多花一点时间合成")
                    Toggle("显示快捷键按键（需要辅助功能权限）", isOn: $recordShowKeys)
                        .onChange(of: recordShowKeys) { _, on in if on { KeystrokeOverlay.requestAccess() } }
                    Toggle("显示摄像头画面", isOn: $recordCamera)
                    Picker("摄像头", selection: $cameraID) {
                        Text("系统默认").tag("")
                        ForEach(Camera.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                    }
                    .fixedSize()
                    .disabled(!recordCamera)
                    Toggle("录制前倒计时 3 秒", isOn: $countdown)
                    Toggle("录完打开剪辑窗口", isOn: $recordOpensEditor)
                    Picker("录制格式", selection: $recordFormat) {
                        Text("MP4 视频").tag("mp4")
                        Text("GIF 动图").tag("gif")
                    }
                    .fixedSize()
                    .help("GIF 没有声音，宽度最多 960 像素")
                    Picker("帧率", selection: $recordFPS) {
                        ForEach(AppSettings.recordRates, id: \.self) { Text("\($0) 帧").tag($0) }
                    }
                    .fixedSize()
                    .help("不超过屏幕的刷新率")
                    Picker("GIF 帧率", selection: $gifFPS) {
                        ForEach(AppSettings.gifRates, id: \.self) { Text("\($0) 帧").tag($0) }
                    }
                    .fixedSize()
                    .help("帧率越高越流畅，文件也越大")
                    Picker("输出分辨率", selection: $recordResolution) {
                        ForEach(RecordingResolution.allCases, id: \.self) { resolution in
                            Text(resolution.title).tag(resolution)
                        }
                    }
                    .fixedSize()
                    .help("按选区比例缩小，小选区保留原始尺寸")
                }
            }

            row("快捷键:") {
                VStack(alignment: .leading, spacing: 6) {
                    if !conflicts.isEmpty { Text(Self.conflictNote(conflicts)).foregroundStyle(.red) }
                    ForEach(HotKeyAction.allCases, id: \.self) { action in
                        HStack(spacing: 10) {
                            Text(action.title).frame(width: 110, alignment: .leading)
                            ShortcutRecorderView(action: action).frame(width: 200, height: 28)
                        }
                    }
                    Text("录屏快捷键在录制中再按一次即停止。").font(.callout).foregroundStyle(.secondary)
                    Text("设置方法：点击上方输入框，直接按下新的组合键即可保存。\n组合键需包含 ⌘、⌃、⌥ 之一（如 ⌘⇧1），也可单独使用 F1–F12（fn+F1…F12）。\n按 Delete 清除，按 Esc 取消。\n和其他应用的快捷键冲突时检测不到，按了没有反应就换一组。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            row("备份设置:") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Button("导出设置…") { transferMessage = SettingsTransfer.exportWithPanel() ?? transferMessage }
                        Button("导入设置…") { transferMessage = SettingsTransfer.importWithPanel() ?? transferMessage }
                    }
                    Text(transferMessage ?? "包含快捷键、截图和录屏选项。不含保存位置、设备选择、贴纸和背景图片，也不含「允许命令行和 AI 客户端截图」。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            row("命令行和 AI:") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("允许命令行和 AI 客户端截图", isOn: $allowsAutomation)
                        .onChange(of: allowsAutomation) { ControlServer.shared.refresh() }
                    Text("打开后，这台 Mac 上你运行的任何程序都能通过 SnipGo 截图和录屏，不会再逐个询问。\n每次截图都会弹出缩略图，录屏会显示边框和菜单栏计时。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("拷贝命令行用法") { CommandLineHelp.copyUsage() }
                        Button("拷贝 MCP 配置") { CommandLineHelp.copyMCP() }
                    }
                    .disabled(!allowsAutomation)
                }
            }

            row("文件名前缀:") {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("", text: $filePrefix)
                        .onChange(of: filePrefix) { _, value in filePrefix = AppSettings.safePrefix(value) }
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                    Text("预览：\(previewName)\n{app} 会换成截图时最前面的应用名").font(.callout).foregroundStyle(.secondary)
                }
            }

            row("截图保存位置:") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(saveDirectory)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 320, alignment: .leading)
                    HStack(spacing: 10) {
                        Button("修改") { chooseDirectory() }
                        Button("在 Finder 中显示") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: saveDirectory, isDirectory: true))
                        }
                    }
                    .controlSize(.large)
                    Picker("保存截图后复制", selection: $savedCopy) {
                        ForEach(SavedCopy.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .fixedSize()
                    Picker("按日期建子文件夹", selection: $dateFolders) {
                        ForEach(DateFolders.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .fixedSize()
                }
            }
        }
        .toggleStyle(.checkbox)
        .font(.system(size: 14))
        .padding(.horizontal, 60)
        .padding(.top, 36)
        .padding(.bottom, 40)
        .frame(width: 640, alignment: .topLeading)
        // 窗口关掉再打开用的是同一个界面，登录项可能已经在系统设置里改过
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if !OtohaBridge.hosted, note.object as? NSWindow === PreferencesWindowController.shared.window { launchAtLogin = SMAppService.mainApp.status == .enabled }
        }
        }.frame(width: 650, height: min(680, (NSScreen.main?.visibleFrame.height ?? 820) - 135))
    }

    @ViewBuilder
    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        GridRow {
            Text(label)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 130, alignment: .trailing)
                .gridColumnAlignment(.trailing)
            content()
                .gridColumnAlignment(.leading)
        }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchError = nil
        } catch {
            launchError = "设置失败：\(error.localizedDescription)"
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        panel.directoryURL = URL(fileURLWithPath: saveDirectory, isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            saveDirectory = url.path
            SaveLocationGuide.markConfirmed()
        }
    }
}

@MainActor
final class PreferencesWindowController: NSWindowController {
    static let shared = PreferencesWindowController()

    private init() {
        // 参考样式：窗口顶部工具栏式标签页（通用 / 关于）
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = [.allowUserInteraction]
        tabs.addTabViewItem(Self.tab(PreferencesView(), label: "通用", symbol: "gearshape"))
        tabs.addTabViewItem(Self.tab(AboutView(), label: "关于", symbol: "info.circle"))
        if OtohaBridge.hosted { tabs.addTabViewItem(Self.tab(CaptureAccessView(), label: "权限", symbol: "hand.raised")) }

        let window = NSWindow(contentViewController: tabs)
        window.title = "偏好设置"
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        super.init(window: window)
    }

    private static func tab<V: View>(_ view: V, label: String, symbol: String) -> NSTabViewItem {
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = [.preferredContentSize]
        hosting.title = label
        let item = NSTabViewItem(viewController: hosting)
        item.label = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        return item
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 打开「关于」标签页（检查更新的状态显示在这里）
    func showAbout() {
        (contentViewController as? NSTabViewController)?.selectedTabViewItemIndex = 1
        show()
    }

    /// 音羽托管版缺少屏幕录制权限时先打开「权限」页
    func showPreferences() {
        if OtohaBridge.hosted {
            (contentViewController as? NSTabViewController)?.selectedTabViewItemIndex = CGPreflightScreenCaptureAccess() ? 0 : 2
        }
        show()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if !OtohaBridge.hosted || window?.isVisible != true { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// 「命令行和 AI」两个拷贝按钮的内容
@MainActor
enum CommandLineHelp {
    private static let path = Bundle.main.executablePath ?? ""

    /// 路径里可能有空格，加上引号
    static func copyUsage() { copy("\"\(path)\" help") }
    static func copyMCP() { copy(mcpConfig(path)) }
    static func mcpConfig(_ path: String) -> String {
        let config = ["mcpServers": ["snipgo": ["command": path, "args": ["mcp"]] as [String: Any]]]
        return (try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension SettingsTransfer {
    /// 选好位置并导出，返回要显示的结果；取消时返回 nil
    @MainActor
    static func exportWithPanel() -> String? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "SnipGo 设置.\(fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try export().write(to: url, options: .atomic)
            return "已导出到 \(url.lastPathComponent)"
        } catch { return "导出失败：\(error.localizedDescription)" }
    }

    @MainActor
    static func importWithPanel() -> String? {
        let panel = NSOpenPanel()
        panel.message = "选择 SnipGo 导出的设置文件，同名的设置会被覆盖"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            var shortened = false
            let count = try `import`(Data(contentsOf: url)) { shortened = true }
            RecentCaptures.shared.applyLimit()
            NotificationCenter.default.post(name: .shortcutsChanged, object: nil)
            return "已导入 \(count) 项设置" + (shortened ? "，文件名前缀过长，已缩短" : "")
        } catch { return "导入失败：\(error.localizedDescription)" }
    }
}
