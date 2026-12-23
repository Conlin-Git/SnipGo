import Accelerate
import AppKit
import ScreenCaptureKit

/// 单击窗口截图时的输出样式
enum WindowStyle: String, CaseIterable {
    case shadow, rounded, plain

    var title: String {
        switch self {
        case .shadow: return "圆角和阴影"
        case .rounded: return "只保留圆角"
        case .plain: return "矩形原样"
        }
    }
}

/// 窗口的真实轮廓。画面仍取自冻结的截图，这里只借用系统单独渲染窗口时的透明边角。
enum WindowShape {
    /// 阴影四周留出的边距（pt）
    static let margin: CGFloat = 40

    static func capture(_ id: CGWindowID, scale: CGFloat) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == id }) else { return nil }
        return await capture(window, scale: scale)
    }

    static func capture(_ window: SCWindow, scale: CGFloat) async -> CGImage? {
        let cfg = SCStreamConfiguration()
        cfg.width = Int((window.frame.width * scale).rounded())
        cfg.height = Int((window.frame.height * scale).rounded())
        cfg.ignoreShadowsSingleWindow = true
        cfg.includeChildWindows = false
        cfg.shouldBeOpaque = false
        cfg.showsCursor = false
        cfg.captureResolution = .best
        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: cfg) else { return nil }
        return mask(from: image)
    }

    /// 把透明度转成灰度蒙版。半透明窗口（如终端）内部也要完整保留，按内部最低的不透明度放大。
    static func mask(from image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        guard w > 2, h > 2, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let alpha = data.assumingMemoryBound(to: UInt8.self)
        let row = ctx.bytesPerRow
        var inside = 255
        for i in 2...30 {
            inside = min(inside, Int(alpha[h / 2 * row + w * i / 32]), Int(alpha[h * i / 32 * row + w / 2]))
        }
        guard inside >= 25 else { return nil }   // 几乎全透明的窗口没有可用的轮廓
        var table = (0...255).map { UInt8(min(255, $0 * 255 / inside)) }
        var buffer = vImage_Buffer(data: data, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: row)
        vImageTableLookUp_Planar8(&buffer, &buffer, &table, vImage_Flags(kvImageNoFlags))
        guard let provider = CGDataProvider(data: Data(bytes: data, count: row * h) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: row,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// 按轮廓裁掉窗口四角露出的桌面，需要时加阴影。rect 是窗口在图中的位置（左下角原点，pt）。
    static func apply(_ mask: CGImage, windowRect rect: CGRect, to image: CGImage, pointSize: NSSize,
                      style: WindowStyle) -> (image: CGImage, size: NSSize)? {
        guard style != .plain, pointSize.width > 0 else { return (image, pointSize) }
        let scale = CGFloat(image.width) / pointSize.width
        let inset = style == .shadow ? margin : 0
        let size = NSSize(width: pointSize.width + 2 * inset, height: pointSize.height + 2 * inset)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: Int((size.width * scale).rounded()), height: Int((size.height * scale).rounded()),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: AnnotationRenderer.textureColorSpace(image), bitmapInfo: info)
        else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: inset, y: inset)
        if style == .shadow {
            // 阴影的偏移和半径不受坐标变换影响，按像素给出
            ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 28 * scale, color: NSColor(white: 0, alpha: 0.45).cgColor)
        }
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.clip(to: rect, mask: mask)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(origin: .zero, size: pointSize))
        ctx.endTransparencyLayer()
        return ctx.makeImage().map { ($0, size) }
    }
}

extension CGImage {
    /// 四角之一完全透明，说明是按窗口轮廓裁过的图
    var hasTransparentCorner: Bool {
        guard ![.none, .noneSkipFirst, .noneSkipLast].contains(alphaInfo) else { return false }
        return [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)].contains { x, y in
            guard let corner = cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
                  let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
            ctx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
            ctx.draw(corner, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return ctx.data?.load(as: UInt8.self) == 0
        }
    }
}
