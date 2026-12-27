import Foundation

/// 导出和导入偏好设置。只带得走的才导出：保存位置、设备编号、上次的选区这些只对这台 Mac 有意义；
/// 「允许命令行和 AI 客户端截图」关系到安全，要在每台 Mac 上自己打开。
enum SettingsTransfer {
    static let fileExtension = "snipgosettings"
    private static let marker = "SnipGoSettings"

    static let fixed: Set<String> = [
        SettingsKey.playSound, SettingsKey.imageFormat, SettingsKey.imageQuality, SettingsKey.saveAt1x, SettingsKey.dateFolders, SettingsKey.recognizeCopies,
        SettingsKey.recordResolution, SettingsKey.recordSystemAudio, SettingsKey.recordMicrophone, SettingsKey.recordShowCursor, SettingsKey.recordShowClicks,
        SettingsKey.recordFormat, SettingsKey.recordShowKeys, SettingsKey.recordCamera, SettingsKey.recordFPS, SettingsKey.gifFPS, SettingsKey.savedCopy,
        SettingsKey.recordEditableCursor, SettingsKey.recordOpensEditor, SettingsKey.filePrefix, SettingsKey.annotationColor, SettingsKey.annotationSize,
        SettingsKey.annotationCustomColor, SettingsKey.keepRecent, SettingsKey.saveOnCopy, SettingsKey.windowStyle, SettingsKey.captureDelay,
        SettingsKey.picksElements, SettingsKey.snapsSelection, SettingsKey.backdrop, SettingsKey.translationCovers, SettingsKey.translateTarget,
        "recordCountdown", "recentLimit", "pixelLabels", "preventDoubleClose", "stampChoice", "annotationTextStyle", "annotationTextAlignment",
        "liveTranslateCovers", "liveTranslateInterval",
    ]

    /// 可以带走的键：固定的几十个，加上快捷键和各工具的画法
    static func isPortable(_ key: String) -> Bool {
        fixed.contains(key) || HotKeyAction.allCases.contains { $0.defaultsKey == key }
            || key.hasPrefix(variantPrefix) && Int(key.dropFirst(variantPrefix.count)).flatMap(AnnotationTool.init) != nil
    }
    private static let variantPrefix = "annotationVariant."

    static func export(from defaults: UserDefaults = AppSettings.defaults, domain: String = Bundle.main.bundleIdentifier ?? "") throws -> Data {
        // 只取用户改过的，没改过的跟着新版本的默认值走
        let values = (defaults.persistentDomain(forName: domain) ?? [:]).filter { isPortable($0.key) }
        return try PropertyListSerialization.data(fromPropertyList: [marker: 1, "values": values], format: .xml, options: 0)
    }

    /// 返回导入了多少项。类型不对或不认识的键跳过，不会写进偏好设置。
    @discardableResult
    static func `import`(_ data: Data, into defaults: UserDefaults = AppSettings.defaults, onPrefixShortened: () -> Void = {}) throws -> Int {
        guard let file = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], file[marker] as? Int != nil,
              let values = file["values"] as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "这不是 SnipGo 导出的设置文件。"])
        }
        var count = 0
        for (key, value) in values where isPortable(key) && isValid(value, for: key) {
            if key == SettingsKey.filePrefix, let raw = value as? String {
                let prefix = AppSettings.safePrefix(raw)
                defaults.set(prefix, forKey: key)
                if prefix != raw { onPrefixShortened() }
            } else {
                defaults.set(value, forKey: key)
            }
            count += 1
        }
        return count
    }

    private static func isValid(_ value: Any, for key: String) -> Bool {
        if key.hasPrefix("hotKey.") {
            guard let shortcut = value as? [String: Any] else { return false }
            return shortcut.isEmpty || Shortcut(saved: shortcut) != nil
        }
        // true 和 1 都是 NSNumber，要分开；XML 里还能写 nan 和 inf
        let text = value as? String, isBool = CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
        let number = isBool ? nil : (value as? NSNumber)?.doubleValue, whole = number.flatMap(Int.init(exactly:))
        if key.hasPrefix(variantPrefix) {
            guard let tool = Int(key.dropFirst(variantPrefix.count)).flatMap(AnnotationTool.init), let whole else { return false }
            return whole == 0 || tool.variants.indices.contains(whole)
        }
        switch key {
        case SettingsKey.backdrop: return (value as? Data).flatMap(Backdrop.validated) != nil
        case SettingsKey.filePrefix: return text.map { AppSettings.prefixCharacters($0) == $0 } ?? false
        case SettingsKey.imageFormat: return text.flatMap(ImageFormat.init) != nil
        case SettingsKey.recordResolution: return text.flatMap(RecordingResolution.init) != nil
        case SettingsKey.savedCopy: return text.flatMap(SavedCopy.init) != nil
        case SettingsKey.windowStyle: return text.flatMap(WindowStyle.init) != nil
        case SettingsKey.dateFolders: return text.flatMap(DateFolders.init) != nil
        case SettingsKey.recordFormat: return text == "mp4" || text == "gif"
        case SettingsKey.annotationCustomColor: return text.flatMap(AnnotationPalette.color(hex:)) != nil
        case SettingsKey.translateTarget, "stampChoice": return text != nil
        case SettingsKey.imageQuality: return number.map { (0.3...1).contains($0) } ?? false
        case "liveTranslateInterval": return number.map(LiveTranslationModel.intervals.contains) ?? false
        case SettingsKey.recordFPS: return whole.map(AppSettings.recordRates.contains) ?? false
        case SettingsKey.gifFPS: return whole.map(AppSettings.gifRates.contains) ?? false
        case SettingsKey.captureDelay: return whole.map(AppSettings.captureDelays.contains) ?? false
        case SettingsKey.annotationColor: return whole.map { (0...AnnotationPalette.customIndex).contains($0) } ?? false
        case SettingsKey.annotationSize: return whole.map(AnnotationPalette.lineWidths.indices.contains) ?? false
        case "recentLimit": return whole.map { (1...RecentCaptureHistory.maximum).contains($0) } ?? false
        case "annotationTextStyle": return whole.map { (0...3).contains($0) } ?? false
        case "annotationTextAlignment": return whole.flatMap(Annotation.Alignment.init) != nil
        default: return isBool || whole == 0 || whole == 1   // 其余都是开关；用 defaults 命令写的可能是 0 和 1
        }
    }
}
