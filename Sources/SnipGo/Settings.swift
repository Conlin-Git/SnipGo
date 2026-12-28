import AppKit
import Carbon.HIToolbox
import os

enum SettingsKey {
    static let playSound = "playSound"
    static let imageFormat = "imageFormat"            // ImageFormat
    static let imageQuality = "imageQuality"          // JPG、HEIC、AVIF 的画质，0.3–1
    static let saveAt1x = "saveAt1x"                  // 复制和保存时缩小到 1 倍
    static let dateFolders = "dateFolders"            // DateFolders
    static let recognizeCopies = "recognizeCopies"    // 截图识字后直接复制，不打开卡片
    static let recordResolution = "recordResolution"
    static let recordSystemAudio = "recordSystemAudio"
    static let recordMicrophone = "recordMicrophone"
    static let recordShowCursor = "recordShowCursor"
    static let recordShowClicks = "recordShowClicks"
    static let recordFormat = "recordFormat"          // "mp4" | "gif"
    static let recordShowKeys = "recordShowKeys"
    static let recordCamera = "recordCamera"
    static let recordFPS = "recordFPS"
    static let gifFPS = "gifFPS"
    static let recordMicrophoneID = "recordMicrophoneID"   // 指定的麦克风，空为系统默认
    static let recordCameraID = "recordCameraID"   // 指定的摄像头，空为系统默认
    static let savedCopy = "savedCopy"   // SavedCopy
    static let allowsAutomation = "allowsAutomation"   // 允许命令行和 AI 客户端截图，默认关闭
    static let lastRecording = "lastRecording"   // 上次录制的区域（相对所在屏幕），整屏为 full
    static let recordEditableCursor = "recordEditableCursor"   // 鼠标单独记录，录完可以调整
    static let recordOpensEditor = "recordOpensEditor"   // 录完打开剪辑窗口，关闭则在访达中选中文件
    static let filePrefix = "filePrefix"
    static let saveDirectory = "saveDirectory"
    static let saveDirectoryConfirmed = "saveDirectoryConfirmed"   // 已完成首次保存位置引导
    static let annotationColor = "annotationColor"    // 颜色索引
    static let annotationSize = "annotationSize"      // 0/1/2
    static let annotationCustomColor = "annotationCustomColor"   // 自定义颜色，#RRGGBB
    static let hotKeyCapture = "hotKey.capture"
    static let hotKeyRecord = "hotKey.record"
    static let keepRecent = "keepRecent"              // 退出后保留最近截图
    static let saveOnCopy = "saveOnCopy"              // 复制的同时保存到文件
    static let windowStyle = "windowStyle"
    static let captureDelay = "captureDelay"          // 延时截图秒数
    static let lastSelection = "lastSelection"        // 上次截图的选区（全局坐标）
    static let picksElements = "picksElements"        // 选区前高亮控件而不是窗口
    static let snapsSelection = "snapsSelection"      // 拖选区时贴合界面边缘
    static let backdrop = "backdrop"                  // 上次使用的背景美化参数
    static let translationCovers = "translationCovers"   // 译文直接盖在原图上
    static let translateTarget = "translateTarget"   // 上次手动选择的翻译目标语言
}

enum AppSettings {
    static let defaults = UserDefaults.standard

    static func registerDefaults() {
        defaults.register(defaults: [
            SettingsKey.playSound: true,
            SettingsKey.imageFormat: "png",
            SettingsKey.imageQuality: 0.92,
            SettingsKey.recordResolution: RecordingResolution.original.rawValue,
            SettingsKey.recordSystemAudio: false,
            SettingsKey.recordMicrophone: false,
            SettingsKey.recordShowCursor: true,
            SettingsKey.recordShowClicks: true,
            SettingsKey.recordFPS: 60,
            SettingsKey.gifFPS: 15,
            SettingsKey.recordFormat: "mp4",
            SettingsKey.recordOpensEditor: true,
            SettingsKey.filePrefix: "SnipGo_",
            SettingsKey.saveDirectory: defaultSaveDirectory,
            SettingsKey.keepRecent: true,
            SettingsKey.snapsSelection: true,
            SettingsKey.saveOnCopy: false,
            SettingsKey.windowStyle: WindowStyle.shadow.rawValue,
            SettingsKey.captureDelay: 5,
            SettingsKey.annotationColor: 0,
            SettingsKey.annotationSize: 1,
        ])
    }

    static var defaultSaveDirectory: String {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first?.path
            ?? NSHomeDirectory() + "/Desktop"
    }

    static var playSound: Bool { defaults.bool(forKey: SettingsKey.playSound) }
    static var imageQuality: Double {
        validQuality(defaults.double(forKey: SettingsKey.imageQuality))
    }
    /// 没存过或不是数字时用默认值，其余限制在 0.3–1
    static func validQuality(_ v: Double) -> Double { v == 0 || !v.isFinite ? 0.92 : min(max(v, 0.3), 1) }
    static var imageFormat: ImageFormat { ImageFormat(rawValue: defaults.string(forKey: SettingsKey.imageFormat) ?? "") ?? .png }
    static var saveAt1x: Bool { defaults.bool(forKey: SettingsKey.saveAt1x) }
    static var recognizeCopies: Bool { defaults.bool(forKey: SettingsKey.recognizeCopies) }
    static var recordResolution: RecordingResolution {
        get { RecordingResolution(rawValue: defaults.string(forKey: SettingsKey.recordResolution) ?? "") ?? .original }
        set { defaults.set(newValue.rawValue, forKey: SettingsKey.recordResolution) }
    }
    static var recordSystemAudio: Bool {
        get { defaults.bool(forKey: SettingsKey.recordSystemAudio) }
        set { defaults.set(newValue, forKey: SettingsKey.recordSystemAudio) }
    }
    static var recordMicrophone: Bool {
        get { defaults.bool(forKey: SettingsKey.recordMicrophone) }
        set { defaults.set(newValue, forKey: SettingsKey.recordMicrophone) }
    }
    static var recordShowCursor: Bool { defaults.bool(forKey: SettingsKey.recordShowCursor) }
    static var recordShowClicks: Bool {
        get { defaults.bool(forKey: SettingsKey.recordShowClicks) }
        set { defaults.set(newValue, forKey: SettingsKey.recordShowClicks) }
    }
    static var recordsGIF: Bool {
        get { defaults.string(forKey: SettingsKey.recordFormat) == "gif" }
        set { defaults.set(newValue ? "gif" : "mp4", forKey: SettingsKey.recordFormat) }
    }
    static var recordShowKeys: Bool {
        get { defaults.bool(forKey: SettingsKey.recordShowKeys) }
        set { defaults.set(newValue, forKey: SettingsKey.recordShowKeys) }
    }
    static var recordCamera: Bool {
        get { defaults.bool(forKey: SettingsKey.recordCamera) }
        set { defaults.set(newValue, forKey: SettingsKey.recordCamera) }
    }
    /// 录制帧率上限；实际不超过屏幕刷新率
    static let recordRates = [24, 30, 60, 120]
    static var recordFPS: Int {
        get { let v = defaults.integer(forKey: SettingsKey.recordFPS); return recordRates.contains(v) ? v : 60 }
        set { defaults.set(newValue, forKey: SettingsKey.recordFPS) }
    }
    static let gifRates = [10, 15, 20, 30]
    static var gifFPS: Int {
        get { let v = defaults.integer(forKey: SettingsKey.gifFPS); return gifRates.contains(v) ? v : 15 }
        set { defaults.set(newValue, forKey: SettingsKey.gifFPS) }
    }
    static var snapsSelection: Bool { defaults.bool(forKey: SettingsKey.snapsSelection) }
    static var recordCameraID: String? {
        get { defaults.string(forKey: SettingsKey.recordCameraID).flatMap { $0.isEmpty ? nil : $0 } }
        set { defaults.set(newValue, forKey: SettingsKey.recordCameraID) }
    }
    static var savedCopy: SavedCopy { SavedCopy(rawValue: defaults.string(forKey: SettingsKey.savedCopy) ?? "") ?? .none }
    static var allowsAutomation: Bool { defaults.bool(forKey: SettingsKey.allowsAutomation) }
    static var recordMicrophoneID: String? {
        get { defaults.string(forKey: SettingsKey.recordMicrophoneID).flatMap { $0.isEmpty ? nil : $0 } }
        set { defaults.set(newValue, forKey: SettingsKey.recordMicrophoneID) }
    }
    static var lastRecording: LastRecording? {
        get { defaults.string(forKey: SettingsKey.lastRecording).flatMap(LastRecording.init) }
        set { defaults.set(newValue?.text, forKey: SettingsKey.lastRecording) }
    }
    static var recordEditableCursor: Bool {
        get { defaults.bool(forKey: SettingsKey.recordEditableCursor) }
        set { defaults.set(newValue, forKey: SettingsKey.recordEditableCursor) }
    }
    static var recordOpensEditor: Bool { defaults.bool(forKey: SettingsKey.recordOpensEditor) }
    /// 旧版只限制字符数。导入时先核对原值，不能用字节截断掩盖后面的非法字符。
    static func prefixCharacters(_ raw: String) -> String {
        // 组合字符里的斜杠仍是路径分隔符。
        let forbidden = CharacterSet.newlines.union(CharacterSet(charactersIn: "/:\0"))
        let clean = raw.unicodeScalars.filter { !forbidden.contains($0) }.drop(while: { $0 == "." })
        return String(String(clean).prefix(45))
    }
    static func safePrefix(_ raw: String) -> String {
        // 按完整字符截断，给时间、序号和扩展名留空间。
        var prefix = ""
        for character in prefixCharacters(raw) {
            guard prefix.utf8.count + character.utf8.count <= 200 else { break }
            prefix.append(character)
        }
        return prefix
    }
    /// 文件名前缀；{app} 换成截图时最前面的应用名
    static var filePrefix: String {
        let raw = defaults.string(forKey: SettingsKey.filePrefix) ?? "SnipGo_"
        return safePrefix(raw.replacingOccurrences(of: "{app}", with: captureApp ?? "SnipGo"))
    }
    /// 开始截图或录屏时最前面的应用。主线程写入，起文件名时可能在后台读
    static var captureApp: String? {
        get { frontApp.withLock { $0 } }
        set { frontApp.withLock { $0 = newValue } }
    }
    private static let frontApp = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// 实际写入的文件夹：保存位置下按日期建的子文件夹
    static var outputDirectory: URL {
        let kind = DateFolders(rawValue: defaults.string(forKey: SettingsKey.dateFolders) ?? "") ?? .none
        guard let name = kind.folder(for: Date()) else { return saveDirectory }
        return saveDirectory.appendingPathComponent(name, isDirectory: true)
    }
    static var saveDirectory: URL {
        URL(fileURLWithPath: defaults.string(forKey: SettingsKey.saveDirectory) ?? defaultSaveDirectory, isDirectory: true)
    }
    static var annotationColorIndex: Int {
        get { defaults.integer(forKey: SettingsKey.annotationColor) }
        set { defaults.set(newValue, forKey: SettingsKey.annotationColor) }
    }
    static var keepRecent: Bool { defaults.bool(forKey: SettingsKey.keepRecent) }
    static var saveOnCopy: Bool { defaults.bool(forKey: SettingsKey.saveOnCopy) }
    static var windowStyle: WindowStyle {
        WindowStyle(rawValue: defaults.string(forKey: SettingsKey.windowStyle) ?? "") ?? .shadow
    }
    static let captureDelays = [3, 5, 10]
    static var captureDelay: Int {
        get { let v = defaults.integer(forKey: SettingsKey.captureDelay); return captureDelays.contains(v) ? v : 5 }
        set { defaults.set(newValue, forKey: SettingsKey.captureDelay) }
    }
    static var lastSelection: CGRect? {
        get { defaults.string(forKey: SettingsKey.lastSelection).map(NSRectFromString).flatMap { $0.isEmpty ? nil : $0 } }
        set { defaults.set(newValue.map(NSStringFromRect), forKey: SettingsKey.lastSelection) }
    }
    static var customColor: NSColor {
        get { defaults.string(forKey: SettingsKey.annotationCustomColor).flatMap(AnnotationPalette.color(hex:)) ?? NSColor(srgbRed: 0, green: 0.78, blue: 0.75, alpha: 1) }
        set { defaults.set(AnnotationPalette.hex(newValue), forKey: SettingsKey.annotationCustomColor) }
    }
    static var picksElements: Bool {
        get { defaults.bool(forKey: SettingsKey.picksElements) }
        set { defaults.set(newValue, forKey: SettingsKey.picksElements) }
    }
    /// 每种标注工具上次用的画法
    static func annotationVariant(_ tool: AnnotationTool) -> Int {
        let saved = defaults.integer(forKey: "annotationVariant.\(tool.rawValue)")
        return tool.variants.indices.contains(saved) ? saved : 0
    }
    static func setAnnotationVariant(_ variant: Int, for tool: AnnotationTool) {
        defaults.set(variant, forKey: "annotationVariant.\(tool.rawValue)")
    }
    static var textStyle: Annotation.TextStyle {
        get { .init(rawValue: defaults.integer(forKey: "annotationTextStyle") & 3) }
        set { defaults.set(newValue.rawValue, forKey: "annotationTextStyle") }
    }
    static var textAlignment: Annotation.Alignment {
        get { .init(rawValue: defaults.integer(forKey: "annotationTextAlignment")) ?? .left }
        set { defaults.set(newValue.rawValue, forKey: "annotationTextAlignment") }
    }
    /// 下一个要贴的贴纸；图片被删掉后回到默认表情
    static var stamp: StampChoice {
        get {
            let saved = defaults.string(forKey: "stampChoice") ?? ""
            if saved.hasPrefix("picture:") { return StickerStore.picture(String(saved.dropFirst(8))).map(StampChoice.picture) ?? .emoji(StampChoice.common[0]) }
            return .emoji(saved.isEmpty ? StampChoice.common[annotationVariant(.stamp)] : saved)
        }
        set {
            switch newValue {
            case .emoji(let emoji): defaults.set(emoji, forKey: "stampChoice")
            case .picture(let image): defaults.set("picture:" + image.id, forKey: "stampChoice")
            }
        }
    }
    static var translationCovers: Bool {
        get { defaults.bool(forKey: SettingsKey.translationCovers) }
        set { defaults.set(newValue, forKey: SettingsKey.translationCovers) }
    }
    static var annotationSize: Int {
        // 导入的设置可能损坏，超出范围时取最近的一档
        get { min(max(defaults.integer(forKey: SettingsKey.annotationSize), 0), AnnotationPalette.lineWidths.count - 1) }
        set { defaults.set(newValue, forKey: SettingsKey.annotationSize) }
    }
}

enum ImageFormat: String, CaseIterable {
    case jpg, png, heic, avif

    /// 有损格式才有画质可调
    var isLossy: Bool { self != .png }
}

/// 保存截图后往剪贴板放什么
enum SavedCopy: String, CaseIterable {
    case none, path, markdown

    var title: String {
        switch self {
        case .none: return "不复制"
        case .path: return "文件路径"
        case .markdown: return "Markdown 图片"
        }
    }

    func text(for url: URL) -> String? {
        switch self {
        case .none: return nil
        case .path: return url.path
        case .markdown:
            // 空格和括号会让 Markdown 提前结束，按网址的方式转义
            let path = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "()"))) ?? url.path
            let caption = url.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
            return "![\(caption)](\(path))"
        }
    }

    /// 按偏好设置复制，返回提示文字
    @MainActor @discardableResult
    static func apply(_ url: URL, to pasteboard: NSPasteboard = .general) -> String? {
        let kind = AppSettings.savedCopy
        guard let text = kind.text(for: url) else { return nil }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return "已保存并复制\(kind.title)"
    }
}

/// 保存位置下按日期分的子文件夹
enum DateFolders: String, CaseIterable {
    case none, month, day

    var title: String {
        switch self {
        case .none: return "不分"
        case .month: return "按月"
        case .day: return "按天"
        }
    }

    func folder(for date: Date) -> String? {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        guard self != .none, let y = c.year, let m = c.month, let d = c.day else { return nil }
        return self == .month ? String(format: "%04d-%02d", y, m) : String(format: "%04d-%02d-%02d", y, m, d)
    }
}

// MARK: - 快捷键

/// 上次录制的范围，按所在屏幕的本地坐标保存，换屏幕也能用
enum LastRecording: Equatable {
    case full
    case region(CGRect)

    init?(_ text: String) {
        if text == "full" { self = .full; return }
        let rect = NSRectFromString(text)
        guard !rect.isEmpty else { return nil }
        self = .region(rect)
    }

    var text: String {
        switch self {
        case .full: return "full"
        case .region(let rect): return NSStringFromRect(rect)
        }
    }
}

enum HotKeyAction: String, CaseIterable {
    case capture
    case fullScreen
    case currentWindow
    case delayed
    case repeatLast
    case scroll
    case recognize
    case pinClipboard
    case livePin
    case liveTranslate
    case ruler
    case recent
    case editLast
    case openFile
    case record
    case pauseRecord
    case drawOnRecording

    var defaultsKey: String {
        switch self {
        case .capture: return SettingsKey.hotKeyCapture
        case .recent: return "hotKey.recent"
        case .record: return SettingsKey.hotKeyRecord
        default: return "hotKey." + rawValue
        }
    }

    var title: String {
        switch self {
        case .capture: return "截图"
        case .fullScreen: return "全屏截图"
        case .currentWindow: return "截取当前窗口"
        case .delayed: return "延时截图"
        case .repeatLast: return "重复上次区域"
        case .scroll: return "长截图"
        case .recognize: return "截图识字"
        case .pinClipboard: return "钉住剪贴板内容"
        case .livePin: return "实时贴窗"
        case .liveTranslate: return "屏幕翻译"
        case .ruler: return "屏幕标尺"
        case .recent: return "最近截图"
        case .editLast: return "编辑最近一张"
        case .openFile: return "打开图片或录屏"
        case .record: return "录屏"
        case .pauseRecord: return "暂停或继续录屏"
        case .drawOnRecording: return "录屏时画标注"
        }
    }

    /// 后来新增的动作默认不占用快捷键
    var defaultShortcut: Shortcut? {
        switch self {
        case .capture: return Shortcut(keyCode: UInt32(kVK_ANSI_1), modifiers: [.command, .shift], key: "1")
        case .recent: return Shortcut(keyCode: UInt32(kVK_ANSI_H), modifiers: [.control, .option], key: "H")
        case .record: return Shortcut(keyCode: UInt32(kVK_ANSI_2), modifiers: [.command, .shift], key: "2")
        default: return nil
        }
    }

    var shortcut: Shortcut? {
        get {
            let d = AppSettings.defaults
            if d.object(forKey: defaultsKey) == nil { return defaultShortcut }
            return d.dictionary(forKey: defaultsKey).flatMap(Shortcut.init(saved:)) // 存的是空 → 已清除
        }
        nonmutating set {
            if let s = newValue {
                AppSettings.defaults.set(["keyCode": Int(s.keyCode), "modifiers": Int(s.modifiers.rawValue), "key": s.key],
                                         forKey: defaultsKey)
            } else {
                AppSettings.defaults.set([String: Any](), forKey: defaultsKey)
            }
        }
    }
}

struct Shortcut: Equatable {
    var keyCode: UInt32
    var modifiers: NSEvent.ModifierFlags
    var key: String

    init(keyCode: UInt32, modifiers: NSEvent.ModifierFlags, key: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection([.command, .shift, .option, .control])
        self.key = key
    }

    /// 偏好设置里存的样子；缺项或数值不合理（文件损坏）时返回 nil
    init?(saved: [String: Any]) {
        func integer(_ name: String) -> Int? {
            guard let n = saved[name] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return n as? Int
        }
        guard let code = integer("keyCode").flatMap(UInt16.init(exactly:)), let mods = integer("modifiers").flatMap(UInt.init(exactly:)),
              let key = saved["key"] as? String, !key.isEmpty else { return nil }
        self.init(keyCode: UInt32(code), modifiers: NSEvent.ModifierFlags(rawValue: mods), key: key)
        guard Self.isAllowed(code, modifiers) else { return nil }
    }

    private static func isAllowed(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags) -> Bool {
        !modifiers.intersection([.command, .control, .option]).isEmpty || isFunctionKey(code)
    }

    /// 刚按下的组合键。至少需要 ⌘ / ⌃ / ⌥ 之一；F1–F12（Mac 键盘上即 fn+F1…F12）可单独使用
    init?(recorded event: NSEvent) {
        let key = Self.keyName(for: event)
        guard Self.isAllowed(event.keyCode, event.modifierFlags), !key.isEmpty else { return nil }
        self.init(keyCode: UInt32(event.keyCode), modifiers: event.modifierFlags, key: key)
    }

    var carbonModifiers: UInt32 {
        var m: UInt32 = 0
        if modifiers.contains(.command) { m |= UInt32(cmdKey) }
        if modifiers.contains(.shift) { m |= UInt32(shiftKey) }
        if modifiers.contains(.option) { m |= UInt32(optionKey) }
        if modifiers.contains(.control) { m |= UInt32(controlKey) }
        return m
    }

    var displayString: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        return s + key
    }

    /// 菜单项 keyEquivalent（仅用于显示）
    var menuKeyEquivalent: String { key.count == 1 ? key.lowercased() : "" }

    /// F1–F12
    static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
            .contains(Int(keyCode))
    }

    static func keyName(for event: NSEvent) -> String {
        switch Int(event.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
        case kVK_ForwardDelete: return "⌦"
        case kVK_ANSI_KeypadEnter: return "⌅"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        default:
            // 系统说的「忽略修饰键」不包括 ⇧，⇧⌘2 会得到 @
            if event.modifierFlags.contains(.shift), let text = event.characters(byApplyingModifiers: []), !text.isEmpty { return text.uppercased() }
            return (event.charactersIgnoringModifiers ?? "?").uppercased()
        }
    }
}

// MARK: - 标注样式

enum AnnotationPalette {
    static let colors: [NSColor] = [
        NSColor(srgbRed: 1.00, green: 0.23, blue: 0.19, alpha: 1), // 红
        NSColor(srgbRed: 1.00, green: 0.58, blue: 0.00, alpha: 1), // 橙
        NSColor(srgbRed: 1.00, green: 0.80, blue: 0.00, alpha: 1), // 黄
        NSColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1), // 绿
        NSColor(srgbRed: 0.04, green: 0.52, blue: 1.00, alpha: 1), // 蓝
        NSColor(srgbRed: 0.69, green: 0.32, blue: 0.87, alpha: 1), // 紫
        NSColor.white,
        NSColor.black,
    ]
    static let lineWidths: [CGFloat] = [2, 4, 7]
    static let fontSizes: [CGFloat] = [16, 22, 32]
    static let mosaicWidths: [CGFloat] = [14, 26, 42]
    static let stepFontSizes: [CGFloat] = [18, 22, 26]
    static let stampSizes: [CGFloat] = [28, 44, 72]
    static let magnifierZooms: [CGFloat] = [1.5, 2, 3]

    /// 紧跟在预设颜色后面的一格是自定义颜色
    static var customIndex: Int { colors.count }

    static func color(_ i: Int) -> NSColor { i == customIndex ? AppSettings.customColor : colors[max(0, min(colors.count - 1, i))] }

    /// 不在预设里的颜色都算自定义
    static func index(of color: NSColor) -> Int { colors.firstIndex { hex($0) == hex(color) } ?? customIndex }

    /// 三档粗细（文字和编号是字号）
    static func sizes(for tool: AnnotationTool) -> [CGFloat] {
        switch tool {
        case .text: return fontSizes
        case .step: return stepFontSizes
        case .stamp: return stampSizes
        case .mosaic, .blur, .highlighter: return mosaicWidths
        case .magnifier: return magnifierZooms
        case .rect, .ellipse, .line, .arrow, .pen, .ruler, .spotlight: return lineWidths
        }
    }

    static func hex(_ color: NSColor) -> String {
        guard let c = color.usingColorSpace(.sRGB) else { return "#000000" }
        let parts = [c.redComponent, c.greenComponent, c.blueComponent].map { Int((min(max($0, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", parts[0], parts[1], parts[2])
    }

    static func color(hex: String) -> NSColor? {
        guard hex.count == 7, hex.hasPrefix("#"), let v = Int(hex.dropFirst(), radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
}
