import AVFoundation
import CoreImage

/// 录制时记下的一次点击；位置按画面比例，左下角为原点
struct RecordedClick: Equatable, Sendable {
    var time: Double
    var point: CGPoint
}

/// 剪辑时可用的录制信息
struct RecordingInfo: Sendable {
    var clicks: [RecordedClick] = []
    /// 视频像素与屏幕 pt 之比，用来换算背景的留白和圆角
    var density: CGFloat = 2
}

struct RecordingEffects: Equatable, Sendable {
    var zooms = false
    var backdrop: Backdrop?
    var speed = 1.0

    var isEmpty: Bool { self == RecordingEffects() }
    /// 需要逐帧合成；只变速时不用
    var composites: Bool { zooms || backdrop != nil }
}

/// 按点击自动放大：点击前半秒开始推近，相邻的点击连成一段，镜头在点击处之间平移，停顿后拉回全景
struct AutoZoom: Sendable {
    struct Segment: Equatable, Sendable {
        var start: Double
        var end: Double
        var clicks: [RecordedClick]
    }

    static let scale = 1.8
    private static let lead = 0.6, hold = 1.8, ramp = 0.6, join = 1.0
    let segments: [Segment]

    init(clicks: [RecordedClick]) {
        var result: [Segment] = []
        for click in clicks.sorted(by: { $0.time < $1.time }) {
            let start = click.time - Self.lead, end = click.time + Self.hold
            if let last = result.last, start <= last.end + Self.join {
                result[result.count - 1].end = end
                result[result.count - 1].clicks.append(click)
            } else {
                result.append(Segment(start: start, end: end, clicks: [click]))
            }
        }
        segments = result
    }

    /// 某一时刻的放大倍数和画面中心；中心已限制在画面内，不会露出边缘
    func state(at time: Double) -> (scale: Double, center: CGPoint) {
        guard let segment = segments.first(where: { $0.start <= time && time <= $0.end }) else { return (1, CGPoint(x: 0.5, y: 0.5)) }
        func smooth(_ v: Double) -> Double { let t = min(1, max(0, v)); return t * t * (3 - 2 * t) }
        let amount = min(smooth((time - segment.start) / Self.ramp), smooth((segment.end - time) / Self.ramp))
        let scale = 1 + (Self.scale - 1) * amount
        var focus = segment.clicks[0].point
        for click in segment.clicks.dropFirst() {
            let t = smooth((time - (click.time - Self.lead)) / Self.ramp)
            focus = CGPoint(x: focus.x + (click.point.x - focus.x) * t, y: focus.y + (click.point.y - focus.y) * t)
        }
        let half = 0.5 / scale
        return (scale, CGPoint(x: min(max(focus.x, half), 1 - half), y: min(max(focus.y, half), 1 - half)))
    }
}

enum RecordingCompositor {
    /// 输出尺寸和画面所在位置（像素，左下角为原点）。宽高取偶数，长边不超过 3840，H.264 编码器才能处理。
    static func layout(for size: CGSize, backdrop: Backdrop?, density: CGFloat) -> (render: CGSize, content: CGRect) {
        var canvas = size, content = CGRect(origin: .zero, size: size)
        if var backdrop {
            backdrop.padding *= density
            (canvas, content) = backdrop.layout(for: size)
        }
        let k = min(1, 3840 / max(canvas.width, canvas.height))
        let render = CGSize(width: max(2, (canvas.width * k / 2).rounded() * 2), height: max(2, (canvas.height * k / 2).rounded() * 2))
        return (render, CGRect(x: (content.minX * k).rounded(), y: (content.minY * k).rounded(), width: (content.width * k).rounded(), height: (content.height * k).rounded()))
    }

    /// - Parameter source: 把合成时间换算成原录像的时间，剪过头尾或变速后两者不同
    static func composition(for asset: AVAsset, effects: RecordingEffects, info: RecordingInfo,
                            source: @escaping @Sendable (Double) -> Double = { $0 }) async throws -> AVVideoComposition? {
        guard effects.composites, let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let (size, rate) = try await track.load(.naturalSize, .nominalFrameRate)
        let (render, content) = layout(for: size, backdrop: effects.backdrop, density: info.density)
        let zoom = effects.zooms ? AutoZoom(clicks: info.clicks) : nil
        let frame = effects.backdrop.flatMap { self.frame($0, render: render, content: content, density: info.density * content.width / size.width) }
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { request in
            var image = request.sourceImage.clampedToExtent()
            if let zoom {
                let state = zoom.state(at: source(request.compositionTime.seconds))
                if state.scale > 1.0005 {
                    image = image.transformed(by: CGAffineTransform(translationX: size.width / 2, y: size.height / 2).scaledBy(x: state.scale, y: state.scale)
                        .translatedBy(x: -state.center.x * size.width, y: -state.center.y * size.height))
                }
            }
            image = image.cropped(to: CGRect(origin: .zero, size: size))
                .transformed(by: CGAffineTransform(translationX: content.minX, y: content.minY).scaledBy(x: content.width / size.width, y: content.height / size.height))
            if let frame {
                image = image.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: frame.background, kCIInputMaskImageKey: frame.mask])
            }
            request.finish(with: image.cropped(to: CGRect(origin: .zero, size: render)), context: nil)
        })
        composition.renderSize = render
        // 静止画面的录像帧数很少，按原帧率合成时缩放会一卡一卡，改用固定帧率
        composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        composition.frameDuration = CMTime(value: 1, timescale: rate > 35 ? 60 : 30)
        return composition
    }

    /// 背景和阴影只画一次；圆角用蒙版
    private static func frame(_ backdrop: Backdrop, render: CGSize, content: CGRect, density: CGFloat) -> (background: CIImage, mask: CIImage)? {
        let info = CGImageAlphaInfo.premultipliedLast.rawValue, space = CGColorSpace(name: CGColorSpace.sRGB)!
        func draw(_ body: (CGContext) -> Void) -> CIImage? {
            guard let ctx = CGContext(data: nil, width: Int(render.width), height: Int(render.height), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info) else { return nil }
            body(ctx)
            return ctx.makeImage().map { CIImage(cgImage: $0) }
        }
        let radius = min(backdrop.radius * density, content.width / 2, content.height / 2)
        let shape = CGPath(roundedRect: content, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let background = draw { ctx in
            backdrop.fill(ctx, size: render)
            guard backdrop.shadow else { return }
            let blur = min(30, max(6, backdrop.padding * 0.7)) * density
            ctx.setShadow(offset: CGSize(width: 0, height: -blur * 0.3), blur: blur, color: CGColor(gray: 0, alpha: 0.42))
            ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
            ctx.addPath(shape)
            ctx.fillPath()
        }
        let mask = draw { ctx in
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.addPath(shape)
            ctx.fillPath()
        }
        guard let background, let mask else { return nil }
        return (background, mask)
    }
}
