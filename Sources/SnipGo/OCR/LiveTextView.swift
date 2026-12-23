import AppKit
import SnipCore
import VisionKit

/// 盖在选区上的实况文本：直接在图上拖选文字。只有文字所在的位置响应鼠标，其余操作照常交给选区。
@MainActor
final class LiveTextView: NSView {
    /// 所有卡片共用一个分析器
    private static let analyzer = ImageAnalyzer()
    private let overlay = ImageAnalysisOverlayView()
    private var task: Task<Void, Never>?
    private let pixels: CGSize
    /// 有文字的位置（本视图坐标）。系统的命中接口按哪个原点计算没有约定，这里用自己识字得到的文字框
    private var regions: [NSRect] = []

    static var isSupported: Bool { ImageAnalyzer.isSupported }

    init(image: CGImage, frame: NSRect) {
        pixels = CGSize(width: image.width, height: image.height)
        super.init(frame: frame)
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        overlay.preferredInteractionTypes = .textSelection
        overlay.isSupplementaryInterfaceHidden = true
        addSubview(overlay)
        let picture = NSImage(cgImage: image, size: frame.size)
        task = Task { [weak self] in
            let analysis = try? await Self.analyzer.analyze(picture, orientation: .up, configuration: .init([.text]))
            guard !Task.isCancelled, let self, let analysis else { return }
            self.overlay.analysis = analysis
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    var isReady: Bool { overlay.analysis != nil }
    var transcript: String { overlay.analysis?.transcript ?? "" }
    var selectedText: String { overlay.hasActiveTextSelection ? overlay.selectedText : "" }
    func hasText(at point: NSPoint) -> Bool { isReady && regions.contains { $0.contains(point) } }

    func setText(_ fragments: [TextFragment]) {
        let k = bounds.width / pixels.width
        regions = fragments.map { f in
            NSRect(x: f.minX * k, y: bounds.height - f.maxY * k, width: (f.maxX - f.minX) * k, height: (f.maxY - f.minY) * k).insetBy(dx: -3, dy: -2)
        }
    }

    func clearSelection() { overlay.resetSelection() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hasText(at: convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }

    // 选字视图处理完会把事件继续往上传，不拦住的话选区会跟着被拖走
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

    override func removeFromSuperview() {
        task?.cancel()
        super.removeFromSuperview()
    }
}
