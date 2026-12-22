import AppKit
import ScreenCaptureKit

/// 某块屏幕被冻结时的快照
struct ScreenSnapshot {
    let screen: NSScreen
    let display: SCDisplay
    let image: CGImage
}

/// 屏幕上的一个普通窗口（全局 Cocoa 坐标）
struct CapturableWindow {
    let id: CGWindowID
    let rect: CGRect
}

enum ScreenSnapshotter {
    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// CG 全局坐标（左上原点）→ Cocoa 全局坐标（左下原点）
    static func cocoaRect(fromCG r: CGRect) -> CGRect {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height)
    }

    /// 屏幕本地矩形（Cocoa）→ SCStream sourceRect（显示器本地，左上原点）
    static func sourceRect(forLocal r: CGRect, screenHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: screenHeight - r.maxY, width: r.width, height: r.height)
    }

    /// 前后顺序的普通窗口（排除本进程、菜单栏、Dock 等）
    static func orderedWindows() -> [CapturableWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        var out: [CapturableWindow] = []
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowOwnerPID as String] as? Int32) != me,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0.01,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds),
                  r.width >= 40, r.height >= 40 else { continue }
            out.append(CapturableWindow(id: id, rect: cocoaRect(fromCG: r)))
        }
        return out
    }

    @MainActor static func captureAll() async throws -> [ScreenSnapshot] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let screens = NSScreen.screens
        return try await withThrowingTaskGroup(of: (Int, ScreenSnapshot).self) { group in
            for (index, screen) in screens.enumerated() {
                guard let id = displayID(of: screen),
                      let display = content.displays.first(where: { $0.displayID == id }) else { continue }
                let scale = screen.backingScaleFactor
                let cfg = SCStreamConfiguration()
                cfg.width = Int(screen.frame.width * scale)
                cfg.height = Int(screen.frame.height * scale)
                cfg.showsCursor = false
                cfg.captureResolution = .best
                let filter = SCContentFilter(display: display, excludingWindows: [])
                group.addTask {
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                    return (index, ScreenSnapshot(screen: screen, display: display, image: image))
                }
            }
            var result: [(Int, ScreenSnapshot)] = []
            for try await item in group { result.append(item) }
            return result.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// 本应用的 SCRunningApplication，用于把自己的窗口排除在采集之外
    static func filterExcludingSelf(display: SCDisplay) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let pid = ProcessInfo.processInfo.processIdentifier
        if let me = content.applications.first(where: { $0.processID == pid }) {
            return SCContentFilter(display: display, excludingApplications: [me], exceptingWindows: [])
        }
        let mine = content.windows.filter { $0.owningApplication?.processID == pid }
        return SCContentFilter(display: display, excludingWindows: mine)
    }
}
