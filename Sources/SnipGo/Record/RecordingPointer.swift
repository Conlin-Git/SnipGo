import AppKit
import CoreImage

/// Only the writer queue changes the click state. ScreenCaptureKit draws the system cursor.
final class RecordingPointer {
    struct State: Equatable { var position: CGPoint? }
    private(set) var state = State()
    /// 录窗口时随窗口移动
    var region: CGRect
    private let dot: CIImage

    init(region: CGRect) {
        self.region = region
        let ctx = CGContext(data: nil, width: 52, height: 52, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let ring = CGRect(x: 4, y: 4, width: 44, height: 44)
        ctx.setFillColor(CGColor(red: 0.1, green: 0.54, blue: 1, alpha: 0.38))
        ctx.fillEllipse(in: ring)
        for (width, gray) in [(CGFloat(7), CGFloat(0.1)), (3, 1)] {
            ctx.setLineWidth(width)
            ctx.setStrokeColor(CGColor(gray: gray, alpha: 0.92))
            ctx.strokeEllipse(in: ring)
        }
        dot = CIImage(cgImage: ctx.makeImage()!)
    }

    func update(_ point: CGPoint?) {
        guard let point, region.contains(point) else { state = State(); return }
        state.position = CGPoint(x: point.x - region.minX, y: point.y - region.minY)
    }

    /// content：录制范围在画面中的位置（左下角为原点）；nil 表示占满
    func frame(_ source: CIImage, state: State, in content: CGRect? = nil) -> CIImage {
        guard let point = state.position else { return source }
        let bounds = source.extent, area = content ?? bounds
        let sx = area.width / region.width
        let sy = area.height / region.height
        let transform = CGAffineTransform(a: sx / 2, b: 0, c: 0, d: sy / 2,
            tx: area.minX + (point.x - 13) * sx, ty: area.minY + (point.y - 13) * sy)
        return dot.transformed(by: transform).composited(over: source).cropped(to: bounds)
    }
}
