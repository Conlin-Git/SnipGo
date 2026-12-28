import AppKit
import ScreenCaptureKit

/// 某块屏幕被冻结时的快照
struct ScreenSnapshot {
    let screen: NSScreen
    /// 实时采集（长截图、录屏）用的显示器；重新编辑历史截图时没有
    var display: SCDisplay?
    let image: CGImage
    /// 图像所在的位置（全局坐标）；nil 为铺满整块屏幕。重新编辑历史截图时只占屏幕中间一块
    var area: CGRect?
    /// 显示尺寸与原始尺寸之比，图太大时缩小显示，导出仍为原尺寸
    var zoom: CGFloat = 1
}

extension NSScreen {
    /// 鼠标顶到屏幕最上沿时，位置正好等于屏幕上边界。CGRect 的上边不算在内，会认成别的屏幕，要用系统判断鼠标的规则
    func hasMouse(at point: CGPoint) -> Bool { NSMouseInRect(point, frame, false) }
    static func with(_ point: CGPoint) -> NSScreen? { screens.first { $0.hasMouse(at: point) } }
}

/// 一块显示器的编号、位置、尺寸和缩放。进出全屏、改程序坞大小也会收到屏幕变化的通知，要靠它判断是不是真的变了
struct ScreenPlace: Equatable {
    let id: CGDirectDisplayID?
    let frame: CGRect
    let scale: CGFloat

    init(id: CGDirectDisplayID?, frame: CGRect, scale: CGFloat) { (self.id, self.frame, self.scale) = (id, frame, scale) }
    init(_ screen: NSScreen) { self.init(id: ScreenSnapshotter.displayID(of: screen), frame: screen.frame, scale: screen.backingScaleFactor) }
}

/// 屏幕上的一个普通窗口（全局 Cocoa 坐标）
struct CapturableWindow {
    let id: CGWindowID
    let rect: CGRect
    var pid: pid_t = 0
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
                  let pid = info[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0.01,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds),
                  r.width >= 40, r.height >= 40 else { continue }
            out.append(CapturableWindow(id: id, rect: cocoaRect(fromCG: r), pid: pid))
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
