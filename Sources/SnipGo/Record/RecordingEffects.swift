import AppKit
import AVFoundation
import CoreImage

/// 录制时记下的一次点击；位置按画面比例，左下角为原点
struct RecordedClick: Codable, Equatable, Sendable {
    var time: Double
    var point: CGPoint
}

/// 剪辑时可用的录制信息
struct RecordingInfo: Codable, Equatable, Sendable {
    var clicks: [RecordedClick] = []
    /// 视频像素与屏幕 pt 之比，用来换算背景的留白、圆角和指针大小
    var density: CGFloat = 2
    /// 有值时录像里不含指针，要在合成时画上
    var cursor: CursorTrack?
}

/// 由点击生成缩放段：点击前半秒开始推近，相邻的点击连成一段，停顿后拉回全景
enum AutoZoom {
    static let scale = 1.8
    private static let lead = 0.6, hold = 1.8, join = 1.0

    static func zooms(for clicks: [RecordedClick], length: Double) -> [RecordingProject.Zoom] {
        var result: [RecordingProject.Zoom] = []
        for click in clicks.sorted(by: { $0.time < $1.time }) where click.time <= length {
            let start = max(0, click.time - lead), end = min(length, click.time + hold)
            if let last = result.last, start <= last.end + join { result[result.count - 1].end = end }
            else if end - start >= 0.4 { result.append(.init(start: start, end: end)) }
        }
        return result
    }
}

/// 逐帧合成：指针 → 缩放 → 背景 → 字幕。预览和导出共用。
struct RecordingRenderer: @unchecked Sendable {
    let render: CGSize
    private let size: CGSize
    private let content: CGRect
    private let project: RecordingProject
    private let zoom: ZoomTrack
    private let path: CursorPath?
    private let pictures: [(image: CIImage, hot: CGPoint)]
    private let clicks: [RecordedClick]
    private let density: CGFloat
    private let frame: (background: CIImage, mask: CIImage)?
    private let captions: CaptionPainter
    private static let ring = makeRing()

    init(project: RecordingProject, info: RecordingInfo, size: CGSize) {
        self.project = project
        self.size = size
        density = info.density
        clicks = info.clicks
        (render, content) = RecordingCompositor.layout(for: size, backdrop: project.backdrop, density: info.density)
        let path = info.cursor.map { CursorPath($0, smooth: project.cursor.smooth, clicks: info.clicks) }
        self.path = path
        zoom = ZoomTrack(zooms: project.zooms, clicks: info.clicks, pointer: path.map { path in { path.position(at: $0) ?? CGPoint(x: 0.5, y: 0.5) } })
        pictures = (info.cursor?.images ?? []).compactMap { picture in
            guard let source = CGImageSourceCreateWithData(picture.png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            let k = picture.width / Double(image.width)   // 还原为 pt 尺寸
            return (CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: k, y: k)), CGPoint(x: picture.hotX, y: picture.height - picture.hotY))
        }
        frame = project.backdrop.flatMap { [render, content] in RecordingCompositor.frame($0, render: render, content: content, density: info.density * content.width / size.width) }
        captions = CaptionPainter(render: render, size: project.captionSize)
    }

    /// 需要逐帧合成；否则直接沿用原画面
    var isNeeded: Bool { path != nil || !project.zooms.isEmpty || project.backdrop != nil || (project.showsCaptions && !project.captions.isEmpty) }

    /// time 为原录像时间
    func draw(_ source: CIImage, at time: Double) -> CIImage {
        var image = source.clampedToExtent()
        image = pointer(at: time).reduce(image) { $1.composited(over: $0) }
        let state = zoom.state(at: time)
        if state.scale > 1.0005 {
            image = image.transformed(by: CGAffineTransform(translationX: size.width / 2, y: size.height / 2).scaledBy(x: state.scale, y: state.scale)
                .translatedBy(x: -state.center.x * size.width, y: -state.center.y * size.height))
        }
        image = image.cropped(to: CGRect(origin: .zero, size: size))
            .transformed(by: CGAffineTransform(translationX: content.minX, y: content.minY).scaledBy(x: content.width / size.width, y: content.height / size.height))
        if let frame {
            image = image.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: frame.background, kCIInputMaskImageKey: frame.mask])
        }
        if project.showsCaptions, let caption = project.captions.first(where: { $0.start <= time && time < $0.end }), let text = captions.image(caption.text) {
            image = text.composited(over: image)
        }
        return image.cropped(to: CGRect(origin: .zero, size: render))
    }

    private func pointer(at time: Double) -> [CIImage] {
        guard let path, !project.cursor.hidden, let p = path.position(at: time) else { return [] }
        let at = CGPoint(x: p.x * size.width, y: p.y * size.height), k = density * project.cursor.size
        var layers: [CIImage] = []
        if project.cursor.showsClicks, let click = clicks.last(where: { $0.time <= time && time - $0.time < 0.45 }) {
            // 点击处的圆环向外扩散并淡出
            let t = (time - click.time) / 0.45, scale = k * (0.55 + 0.75 * t) / 4
            layers.append(Self.ring.transformed(by: CGAffineTransform(translationX: click.point.x * size.width, y: click.point.y * size.height).scaledBy(x: scale, y: scale))
                .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1 - t * t)]))
        }
        if let index = path.image(at: time), pictures.indices.contains(index) {
            let picture = pictures[index]
            layers.append(picture.image.transformed(by: CGAffineTransform(translationX: at.x - picture.hot.x * k, y: at.y - picture.hot.y * k).scaledBy(x: k, y: k)))
        }
        return layers
    }

    /// 以原点为中心、4 倍大小的圆环
    private static func makeRing() -> CIImage {
        let side = 208
        let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let box = CGRect(x: 16, y: 16, width: 176, height: 176)
        ctx.setFillColor(CGColor(red: 0.1, green: 0.54, blue: 1, alpha: 0.35))
        ctx.fillEllipse(in: box)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
        ctx.setLineWidth(12)
        ctx.strokeEllipse(in: box)
        return CIImage(cgImage: ctx.makeImage()!).transformed(by: CGAffineTransform(translationX: -CGFloat(side) / 2, y: -CGFloat(side) / 2))
    }
}

/// 字幕图层；同一句只排版一次
private final class CaptionPainter: @unchecked Sendable {
    private let render: CGSize
    private let fontSize: CGFloat
    private let lock = NSLock()
    private var cache: [String: CIImage] = [:]

    init(render: CGSize, size: Int) {
        self.render = render
        fontSize = max(14, min(render.width, render.height * 1.6) * [0.026, 0.034, 0.045][min(max(size, 0), 2)])
    }

    func image(_ text: String) -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[text] { return cached }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: fontSize, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: style])
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let bounds = string.boundingRect(with: CGSize(width: render.width * 0.86, height: render.height * 0.5), options: options)
        let pad = fontSize * 0.45, w = ceil(bounds.width) + pad * 2, h = ceil(bounds.height) + pad
        guard let ctx = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.82))   // 合成按线性亮度混合，看起来比数值浅
        ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: CGFloat(Int(w)), height: CGFloat(Int(h))), cornerWidth: fontSize * 0.3, cornerHeight: fontSize * 0.3, transform: nil))
        ctx.fillPath()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        string.draw(with: CGRect(x: pad, y: pad / 2, width: ceil(bounds.width), height: ceil(bounds.height)), options: options)
        NSGraphicsContext.restoreGraphicsState()
        let image = ctx.makeImage().map { CIImage(cgImage: $0).transformed(by: CGAffineTransform(translationX: ((render.width - w) / 2).rounded(), y: (render.height * 0.055).rounded())) }
        if cache.count > 300 { cache.removeAll() }
        cache[text] = image
        return image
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

    /// 按片段拼出成片：剪掉的部分不放进来，变速用拉伸时间实现
    static func timeline(_ asset: AVAsset, project: RecordingProject) async throws -> AVMutableComposition {
        let result = AVMutableComposition()
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60_000) }
        for type in project.muted ? [AVMediaType.video] : [.video, .audio] {
            for track in try await asset.loadTracks(withMediaType: type) {
                let available = try await track.load(.timeRange)
                guard let copy = result.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw RecordingWriter.error("无法创建媒体轨道。") }
                for (clip, start) in zip(project.clips, project.starts) {
                    let part = CMTimeRange(start: time(clip.start), end: time(clip.end)).intersection(available)
                    guard part.duration > .zero else { continue }
                    let at = time(start + (part.start.seconds - clip.start) / clip.speed)
                    try copy.insertTimeRange(part, of: track, at: at)
                    if clip.speed != 1 {
                        copy.scaleTimeRange(CMTimeRange(start: at, duration: part.duration), toDuration: time(part.duration.seconds / clip.speed))
                    }
                }
            }
        }
        guard result.duration > .zero else { throw RecordingWriter.error("剪辑后没有内容。") }
        return result
    }

    static func effects(for timeline: AVAsset, project: RecordingProject, info: RecordingInfo) async throws -> AVVideoComposition? {
        guard let track = try await timeline.loadTracks(withMediaType: .video).first else { return nil }
        let (size, rate) = try await track.load(.naturalSize, .nominalFrameRate)
        let renderer = RecordingRenderer(project: project, info: info, size: size)
        guard renderer.isNeeded else { return nil }
        let composition = try await AVMutableVideoComposition.videoComposition(with: timeline, applyingCIFiltersWithHandler: { request in
            request.finish(with: renderer.draw(request.sourceImage, at: project.locate(request.compositionTime.seconds).source), context: nil)
        })
        composition.renderSize = renderer.render
        // 静止画面的录像帧数很少，按原帧率合成时缩放和指针会一卡一卡，改用固定帧率
        composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        composition.frameDuration = CMTime(value: 1, timescale: rate > 70 ? 120 : rate > 35 || info.cursor != nil ? 60 : 30)
        return composition
    }

    /// 背景和阴影只画一次；圆角用蒙版
    static func frame(_ backdrop: Backdrop, render: CGSize, content: CGRect, density: CGFloat) -> (background: CIImage, mask: CIImage)? {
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
