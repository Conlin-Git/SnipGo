import Foundation

/// 导出和导入偏好设置。只带得走的才导出：保存位置、设备编号、上次的选区这些只对这台 Mac 有意义；
/// 「允许命令行和 AI 客户端截图」关系到安全，要在每台 Mac 上自己打开。
enum SettingsTransfer {
    static let fileExtension = "snipgosettings"
    private static let marker = "SnipGoSettings"

    private static let fixed: Set<String> = [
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
            || key.hasPrefix("annotationVariant.") && Int(key.dropFirst("annotationVariant.".count)).flatMap(AnnotationTool.init) != nil
    }

    static func export(from defaults: UserDefaults = AppSettings.defaults, domain: String = Bundle.main.bundleIdentifier ?? "") throws -> Data {
        // 只取用户改过的，没改过的跟着新版本的默认值走
        let values = (defaults.persistentDomain(forName: domain) ?? [:]).filter { isPortable($0.key) }
        return try PropertyListSerialization.data(fromPropertyList: [marker: 1, "values": values], format: .xml, options: 0)
    }

    /// 返回导入了多少项。类型不对或不认识的键跳过，不会写进偏好设置。
    @discardableResult
    static func `import`(_ data: Data, into defaults: UserDefaults = AppSettings.defaults) throws -> Int {
        guard let file = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], file[marker] as? Int != nil,
              let values = file["values"] as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "这不是 SnipGo 导出的设置文件。"])
        }
        var count = 0
        for (key, value) in values where isPortable(key) && isValid(value, for: key) {
            defaults.set(value, forKey: key)
            count += 1
        }
        return count
    }

    private static func isValid(_ value: Any, for key: String) -> Bool {
        if key.hasPrefix("hotKey.") {
            guard let shortcut = value as? [String: Any] else { return false }
            return shortcut.isEmpty || shortcut["keyCode"] is Int && shortcut["modifiers"] is Int && shortcut["key"] is String
        }
        switch key {
        case SettingsKey.backdrop: return (value as? Data).flatMap { try? JSONDecoder().decode(Backdrop.self, from: $0) } != nil
        case SettingsKey.filePrefix: return (value as? String).map { AppSettings.safePrefix($0) == $0 } ?? false
        case SettingsKey.imageFormat: return (value as? String).flatMap(ImageFormat.init) != nil
        default: return value is String || value is NSNumber
        }
    }
}
