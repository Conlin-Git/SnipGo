import AppKit
import AVFoundation
import SwiftUI

/// 由音羽打开时的行为。设置嵌在音羽窗口里，这里负责让改动立即生效，并报告权限、快捷键和设备。
@MainActor
enum HostedMode {
    private static var shortcutNotice = ""
    private static var transferNotice = ""

    static func start() {
        apply(SettingsKey.filePrefix)
        OtohaBridge.shared.start(.init(
            settings: { PreferencesWindowController.shared.showPreferences() },
            action: perform, changed: apply, shortcut: setShortcut,
            recording: { NotificationCenter.default.post(name: $0 ? .shortcutRecordingBegan : .shortcutRecordingEnded, object: nil) },
            state: { state }))
    }

    /// 音羽已经把新值写进偏好设置；截图和录屏时才读取的项不用处理
    static func apply(_ key: String) {
        let defaults = AppSettings.defaults
        switch key {
        case SettingsKey.allowsAutomation: ControlServer.shared.refresh()
        case SettingsKey.recordShowKeys: if AppSettings.recordShowKeys { KeystrokeOverlay.requestAccess() }
        case SettingsKey.saveDirectory: SaveLocationGuide.markConfirmed()
        case "recentLimit": RecentCaptures.shared.applyLimit()
        case SettingsKey.filePrefix:
            let raw = defaults.string(forKey: key) ?? "", clean = AppSettings.safePrefix(raw)
            if clean != raw { defaults.set(clean, forKey: key) }
        default: break
        }
    }

    static func setShortcut(_ id: String, _ event: NSEvent?) {
        guard let action = HotKeyAction(rawValue: id) else { return }
        shortcutNotice = ""
        if let event {
            guard let shortcut = Shortcut(recorded: event) else {
                shortcutNotice = "组合键需包含 ⌘、⌃、⌥ 之一，也可单独使用 F1–F12。"
                return
            }
            action.shortcut = shortcut
        } else {
            action.shortcut = nil
        }
        NotificationCenter.default.post(name: .shortcutsChanged, object: nil)
    }

    static func perform(_ id: String) {
        switch id {
        case "permission:screen":
            Permissions.checkScreenCaptureOnLaunch()
            if !CGPreflightScreenCaptureAccess() { openPrivacy("ScreenCapture") }
        case "permission:microphone": request(.audio, pane: "Microphone")
        case "permission:camera": request(.video, pane: "Camera")
        case "permission:accessibility":
            KeystrokeOverlay.requestAccess()
            openPrivacy("Accessibility")
        case "exportSettings":
            NSApp.activate(ignoringOtherApps: true)
            transferNotice = SettingsTransfer.exportWithPanel() ?? transferNotice
        case "importSettings":
            NSApp.activate(ignoringOtherApps: true)
            transferNotice = SettingsTransfer.importWithPanel() ?? transferNotice
        case "copyCLI": CommandLineHelp.copyUsage()
        case "copyMCP": CommandLineHelp.copyMCP()
        default: break
        }
    }

    private static func request(_ media: AVMediaType, pane: String) {
        guard AVCaptureDevice.authorizationStatus(for: media) == .notDetermined else { openPrivacy(pane); return }
        Task {
            _ = await AVCaptureDevice.requestAccess(for: media)
            OtohaBridge.shared.publish()
        }
    }

    private static func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) { NSWorkspace.shared.open(url) }
    }

    static var state: [String: Any] {
        func access(_ media: AVMediaType) -> String { AVCaptureDevice.authorizationStatus(for: media) == .authorized ? "granted" : "denied" }
        func devices(_ list: [AVCaptureDevice]) -> [[String: Any]] {
            [["value": "", "title": "系统默认"]] + list.map { ["value": $0.uniqueID, "title": $0.localizedName] }
        }
        let conflicts = AppSettings.defaults.string(forKey: "shortcutConflicts") ?? ""
        return [
            "permissions": ["screen": CGPreflightScreenCaptureAccess() ? "granted" : "denied", "microphone": access(.audio), "camera": access(.video),
                            "accessibility": AXIsProcessTrusted() ? "granted" : "denied"],
            "shortcuts": Dictionary(uniqueKeysWithValues: HotKeyAction.allCases.map { ($0.rawValue, $0.shortcut?.displayString ?? "") }),
            "options": [SettingsKey.recordMicrophoneID: devices(Microphone.devices), SettingsKey.recordCameraID: devices(Camera.devices)],
            "notices": ["shortcuts": !shortcutNotice.isEmpty ? shortcutNotice : conflicts.isEmpty ? "" : PreferencesView.conflictNote(conflicts),
                        "transfer": transferNotice],
        ]
    }
}

/// 音羽托管版设置窗口的「权限」页。2.1.x 的音羽没有内嵌设置，仍从这里授权。
struct CaptureAccessView: View {
    @State private var screen = false
    @State private var microphone = AVAuthorizationStatus.notDetermined

    private func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("SnipGo 权限").font(.title2.bold())
            Text("请在系统设置中允许 SnipGo。授权后如系统提示重新打开，请退出并从音羽再次打开 SnipGo。")
                .fixedSize(horizontal: false, vertical: true)
            row("屏幕与系统音频录制", granted: screen, id: "permission:screen")
            Divider()
            row("麦克风（仅录制麦克风时需要）", granted: microphone == .authorized, id: "permission:microphone")
            Button("重新检查权限") { refresh() }
        }
        .padding(24).frame(width: 490)
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func row(_ title: String, granted: Bool, id: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button(granted ? "已允许" : "前往授权…") {
                HostedMode.perform(id)
                refresh()
            }.disabled(granted)
        }
    }
}
