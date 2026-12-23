import AppKit
import ApplicationServices

/// 通过辅助功能接口找到鼠标下的控件，用来直接选中按钮、列表、输入框等区域
@MainActor
final class ElementPicker {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestAccess() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// 从最小的控件到整个窗口，逐级变大（全局 Cocoa 坐标）
    var onChange: (([CGRect]) -> Void)?
    private let queue = DispatchQueue(label: "snipgo.elements", qos: .userInteractive)
    private var pending: (point: CGPoint, window: CapturableWindow)?
    private var busy = false
    /// 每次停止加一，停止前发出的查询据此丢弃
    private var generation = 0

    /// 查询可能要等目标应用响应，放在后台；鼠标移动很快时只查最后停下的位置
    func look(at point: CGPoint, in window: CapturableWindow) {
        pending = (point, window)
        guard !busy else { return }
        busy = true
        next()
    }

    func stop() {
        pending = nil
        onChange = nil
        generation += 1
    }

    private func next() {
        guard let (point, window) = pending else { busy = false; return }
        pending = nil
        let top = NSScreen.screens.first?.frame.height ?? 0, generation = generation
        queue.async {
            let rects = Self.chain(pid: window.pid, at: CGPoint(x: point.x, y: top - point.y)).map {
                CGRect(x: $0.minX, y: top - $0.maxY, width: $0.width, height: $0.height)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if generation == self.generation { self.onChange?(Self.levels(rects, window: window.rect)) }
                self.next()
            }
        }
    }

    /// 去掉太小、超出窗口和大小几乎一样的层级，最后总是整个窗口
    nonisolated static func levels(_ rects: [CGRect], window: CGRect) -> [CGRect] {
        var result: [CGRect] = []
        for rect in rects {
            let r = rect.intersection(window)
            guard !r.isNull, r.width >= 8, r.height >= 8 else { continue }
            if let last = result.last, r.width * r.height < last.width * last.height * 1.03 { continue }
            result.append(r)
        }
        if let last = result.last, last.width * last.height * 1.03 >= window.width * window.height { result.removeLast() }
        return result + [window]
    }

    private nonisolated static func chain(pid: pid_t, at point: CGPoint) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)   // 目标应用卡住时不能拖住选区
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found) == .success else { return [] }
        var result: [CGRect] = []
        var element = found
        for _ in 0..<24 {
            guard let current = element else { break }
            if let frame = frame(of: current) { result.append(frame) }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success, let parent,
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            element = (parent as! AXUIElement)
        }
        return result
    }

    private nonisolated static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin), AXValueGetValue(size as! AXValue, .cgSize, &rect.size) else { return nil }
        return rect
    }
}
