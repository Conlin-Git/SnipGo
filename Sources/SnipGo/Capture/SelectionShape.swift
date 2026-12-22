import AppKit

/// 选区的比例锁定和固定尺寸
enum SelectionShape {
    static let ratios: [(title: String, value: CGFloat?)] = [
        ("自由", nil), ("1:1", 1), ("4:3", 4.0 / 3), ("3:2", 1.5), ("16:9", 16.0 / 9), ("9:16", 9.0 / 16), ("3:4", 0.75),
    ]
    static let sizes: [(Int, Int)] = [(1920, 1080), (1280, 720), (1080, 1080), (1080, 1920), (800, 600), (640, 480)]

    static func title(of ratio: CGFloat?) -> String? {
        ratio.flatMap { r in ratios.first { $0.value.map { abs($0 - r) < 0.001 } ?? false }?.title }
    }

    /// 从 start 拖到 end，按比例得到终点；以拖得更远的一边为准，超出范围时整体缩小
    static func corner(from start: CGPoint, to end: CGPoint, ratio: CGFloat, in limit: CGRect) -> CGPoint {
        let dx = end.x - start.x, dy = end.y - start.y
        var width = max(abs(dx), abs(dy) * ratio)
        let roomX = dx < 0 ? start.x - limit.minX : limit.maxX - start.x
        let roomY = dy < 0 ? start.y - limit.minY : limit.maxY - start.y
        width = max(0, min(width, roomX, roomY * ratio))
        return CGPoint(x: start.x + (dx < 0 ? -width : width), y: start.y + (dy < 0 ? -width : width) / ratio)
    }

    /// 改变比例或尺寸时以左上角为准，放不下就移进范围内
    static func resized(_ rect: CGRect, to size: CGSize, in limit: CGRect) -> CGRect {
        let scale = min(1, limit.width / size.width, limit.height / size.height)
        let w = min(limit.width, size.width * scale), h = min(limit.height, size.height * scale)
        return CGRect(x: min(max(rect.minX, limit.minX), limit.maxX - w), y: min(max(rect.maxY - h, limit.minY), limit.maxY - h), width: w, height: h)
    }

    /// 拖动边或角（编号同选区节点）时保持比例，对边或对角不动
    static func locked(_ rect: CGRect, ratio: CGFloat, handle: Int, in limit: CGRect) -> CGRect {
        let left = [0, 6, 7].contains(handle), bottom = [0, 1, 2].contains(handle)
        let start = CGPoint(x: left ? rect.maxX : rect.minX, y: bottom ? rect.maxY : rect.minY)
        var end = CGPoint(x: left ? rect.minX : rect.maxX, y: bottom ? rect.minY : rect.maxY)
        // 拖左右边时由宽度决定高度，拖上下边时反过来
        if handle == 3 || handle == 7 { end.y = start.y + (bottom ? -1 : 1) * 0.001 }
        if handle == 1 || handle == 5 { end.x = start.x + (left ? -1 : 1) * 0.001 }
        return AnnotationRenderer.rect(start, corner(from: start, to: end, ratio: ratio, in: limit))
    }

    /// 询问自定义尺寸；取消或无效时返回 nil
    @MainActor static func askSize(current: CGSize, unit: String) -> CGSize? {
        let alert = NSAlert()
        alert.messageText = "选区尺寸（\(unit)）"
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let fields = [current.width, current.height].map { value -> NSTextField in
            let field = NSTextField(string: "\(Int(value.rounded()))")
            field.alignment = .center
            field.widthAnchor.constraint(equalToConstant: 90).isActive = true
            return field
        }
        fields[0].nextKeyView = fields[1]
        let stack = NSStackView(views: [fields[0], NSTextField(labelWithString: "×"), fields[1]])
        stack.frame = NSRect(x: 0, y: 0, width: 230, height: 26)
        alert.accessoryView = stack
        alert.layout()
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        alert.window.initialFirstResponder = fields[0]
        guard alert.runModal() == .alertFirstButtonReturn, let w = Double(fields[0].stringValue), let h = Double(fields[1].stringValue),
              w >= 4, h >= 4, w <= 50_000, h <= 50_000 else { return nil }
        return CGSize(width: w, height: h)
    }
}
