import AppKit
import ScreenCaptureKit

/// 每块屏幕一层可点击穿透的蒙层，录制屏幕在实际采集区域留出透明窗口。
@MainActor
final class RecordingBoundary: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func drawOutline(_ path: CGRect, in context: CGContext) {
        context.saveGState()
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.5)
        context.setLineDash(phase: 0, lengths: [6, 4])
        context.stroke(path)
        context.restoreGState()
    }

    private final class OutlineView: NSView {
        let region: CGRect?

        init(frame: CGRect, region: CGRect?) {
            self.region = region
            super.init(frame: frame)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.setFillColor(NSColor(white: 0, alpha: 0.4).cgColor)
            context.addRect(bounds)
            if let region { context.addRect(region) }
            context.fillPath(using: .evenOdd)
            if let region {
                RecordingBoundary.drawOutline(region.insetBy(dx: 0.75, dy: 0.75), in: context)
            }
        }
    }

    init(screen: NSScreen, localRect: CGRect?) {
        let frame = screen.frame
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // 菜单栏的停止按钮保持清晰可见。
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        canHide = false
        isReleasedWhenClosed = false
        animationBehavior = .none

        let view = OutlineView(frame: CGRect(origin: .zero, size: frame.size), region: localRect)
        view.wantsLayer = true
        if let localRect, localRect.width >= 100 && localRect.height >= 40 {
            let badge = NSTextField(labelWithString: "●  录制中")
            badge.font = .systemFont(ofSize: 11, weight: .semibold)
            badge.textColor = .white
            badge.alignment = .center
            badge.frame = CGRect(x: localRect.minX + 3, y: localRect.maxY - 23, width: 62, height: 18)
            badge.wantsLayer = true
            badge.layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.86).cgColor
            badge.layer?.cornerRadius = 4
            view.addSubview(badge)
        }
        contentView = view
        setFrame(frame, display: false)
    }

    /// 这些窗口都在系统的窗口列表里，可以单独排除
    static func canExclude(_ windows: [NSWindow]) async -> Bool {
        let ids = Set(windows.map { CGWindowID($0.windowNumber) })
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(60)) }   // 刚打开的窗口可能要等一下
            if let content = try? await SCShareableContent.currentProcess, ids.isSubset(of: content.windows.map(\.windowID)) { return true }
        }
        return false
    }

    static func captureFilter(for display: SCDisplay, excluding boundaries: [NSWindow]) async throws -> SCContentFilter {
        let content = try await SCShareableContent.currentProcess
        let ids = Set(boundaries.map { CGWindowID($0.windowNumber) })
        let overlays = content.windows.filter { ids.contains($0.windowID) }
        if overlays.count == ids.count {
            return SCContentFilter(display: display, excludingWindows: overlays)
        }
        // 某些系统会略去透明面板。排除本进程，同时保留可见的钉图等窗口。
        guard let app = content.applications.first(where: { $0.processID == ProcessInfo.processInfo.processIdentifier }) else {
            throw NSError(domain: "SnipGo", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "无法把录屏蒙层排除在视频之外，请重新开始录制。"])
        }
        let others = content.windows.filter { $0.owningApplication?.processID == app.processID && !ids.contains($0.windowID) }
        return SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: others)
    }
}
