import AppKit
import AVFoundation
import CoreGraphics
import CoreServices

enum Permissions {
    @MainActor private static var requestedScreenAccess = false

    @MainActor private static func requestScreenAccess() {
        // 更新会在原路径替换整个 .app，先让系统重新登记实际发起授权的副本。
        let status = LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
        if status != noErr { NSLog("SnipGo: 登记权限重启路径失败（%d）", status) }
        requestedScreenAccess = true
        CGRequestScreenCaptureAccess()
    }

    /// 屏幕录制权限。未授权时触发系统授权并提示。
    @MainActor
    static func ensureScreenCapture() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        requestScreenAccess()
        let alert = NSAlert()
        alert.messageText = "需要「屏幕与系统录音」权限"
        alert.informativeText = "请在 系统设置 › 隐私与安全性 › 屏幕与系统录音 中允许 SnipGo，然后重新打开 SnipGo。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
        return false
    }

    /// 授权由系统按签名身份维护。版本变化不能作为撤销用户授权的依据。
    @MainActor
    static func checkScreenCaptureOnLaunch() {
        guard !CGPreflightScreenCaptureAccess() else { return }
        requestScreenAccess()
    }

    /// 系统设置要求退出时，让系统先尝试重新打开；必要时按原安装路径补一次。
    @MainActor static func prepareForSettingsRelaunch() {
        guard requestedScreenAccess, let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
              event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason)) == nil,
              let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
              let sender = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
              sender == "com.apple.systempreferences" || sender == "com.apple.settings.PrivacySecurity.extension"
        else { return }

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", """
            count=0
            while kill -0 "$1" 2>/dev/null; do
                [ "$count" -lt 100 ] || exit 0
                sleep 0.2
                count=$((count + 1))
            done
            sleep 1
            if [ -z "$(/usr/bin/lsappinfo find "bundlepath=$2")" ]; then
                /usr/bin/open -g "$2"
            fi
            """, "snipgo-permission-relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        do {
            try helper.run()
            requestedScreenAccess = false
        } catch {
            NSLog("SnipGo: 无法安排权限重启：%@", error.localizedDescription)
        }
    }

    /// 摄像头权限
    static func ensureCamera() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    /// 麦克风权限
    static func ensureMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }
}
