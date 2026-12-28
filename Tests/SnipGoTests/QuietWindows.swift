import AppKit
import ObjectiveC
@testable import SnipGo

/// 后台静默：窗口都放到桌面之下（按窗口截图仍能拍到），不激活应用、不抢焦点
@MainActor
enum QuietWindows {
    private static var installed = false

    static func install() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        CaptureCoordinator.shared.activate = { _ in }   // 截图结束时不去激活用户正在用的应用
        guard !installed else { return }
        installed = true
        for (old, new) in [(#selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.quiet_makeKeyAndOrderFront(_:))),
                           (#selector(NSWindow.orderFront(_:)), #selector(NSWindow.quiet_orderFront(_:))),
                           (#selector(NSWindow.orderFrontRegardless), #selector(NSWindow.quiet_orderFrontRegardless))] {
            method_exchangeImplementations(class_getInstanceMethod(NSWindow.self, old)!, class_getInstanceMethod(NSWindow.self, new)!)
        }
    }
}

extension NSWindow {
    private func sink() {
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        ignoresMouseEvents = true
        orderBack(nil)
    }
    @objc fileprivate func quiet_makeKeyAndOrderFront(_ sender: Any?) { sink() }
    @objc fileprivate func quiet_orderFront(_ sender: Any?) { sink() }
    @objc fileprivate func quiet_orderFrontRegardless() { sink() }
}
