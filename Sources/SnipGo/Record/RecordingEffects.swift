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
    /// 录像里各条音轨的来源，按轨道顺序
    var sounds: [Sound]?
    /// 有值时摄像头画面在单独的文件里；数值是它的第一帧对应的录像时间
    var camera: Double?
    /// 录制时设定的帧率；旧工程里没有，按视频的平均帧率估计
    var rate: Int?

    enum Sound: String, Codable, Sendable {
        case system, microphone
        var title: String { self == .system ? "系统声音" : "麦克风" }
    }

    /// 录像本身不完整，要合成过才能直接看
    var needsRendering: Bool { cursor != nil || camera != nil }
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

/// 剪辑时反复换方案，背景、指针路径这些只随少数几项变化。留着上一次的，拖别的滑杆时不用重画。只给同一段录屏用。
final class RenderingCache: @unchecked Sendable {
    typealias Picture = (image: CIImage, hot: CGPoint)
    typealias Frame = (background: CIImage, mask: CIImage)
    private let lock = NSLock()
    private var paths: [Bool: CursorPath] = [:]
    private var pictures: [Picture]?
    private var frame: (backdrop: Backdrop, hasPicture: Bool, render: CGSize, content: CGRect, value: Frame)?

    func path(smooth: Bool, _ make: () -> CursorPath) -> CursorPath {
        lock.withLock {
            if let known = paths[smooth] { return known }
            let path = make()
            paths[smooth] = path
            return path
        }
    }

    func pictures(_ make: () -> [Picture]) -> [Picture] {
        lock.withLock {
            let list = pictures ?? make()
            pictures = list
            return list
        }
    }

    func frame(_ backdrop: Backdrop, render: CGSize, content: CGRect, _ make: () -> Frame?) -> Frame? {
        let hasPicture = backdrop.picture.map(BackdropPicture.exists) ?? false   // 图片可能在别处删掉了，那时改用预设颜色
        return lock.withLock {
            if let frame, frame.backdrop == backdrop, frame.hasPicture == hasPicture, frame.render == render, frame.content == content { return frame.value }
            let value = make()
            if let value { frame = (backdrop, hasPicture, render, content, value) }
            return value
        }
    }
}

/// 逐帧合成：指针 → 缩放 → 背景 → 摄像头 → 文字 → 字幕。预览和导出共用。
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
    private let painter: TextPainter
    private let captionSize: CGFloat
    /// 摄像头画面的位置和蒙版；没有摄像头或隐藏时为 nil
    private let camera: (box: CGRect, mask: CIImage, rim: CIImage)?
    private static let ring = makeRing()

    init(project: RecordingProject, info: RecordingInfo, size: CGSize, limit: CGFloat = RecordingCompositor.limit, cache: RenderingCache? = nil) {
        let cache = cache ?? RenderingCache()
        self.project = project
        self.size = size
        density = info.density
        clicks = info.clicks
        (render, content) = RecordingCompositor.layout(for: size, backdrop: project.backdrop, density: info.density, limit: limit)
        let path = info.cursor.map { track in cache.path(smooth: project.cursor.smooth) { CursorPath(track, smooth: project.cursor.smooth, clicks: info.clicks) } }
        self.path = path
        zoom = ZoomTrack(zooms: project.zooms, clicks: info.clicks, pointer: path.map { path in { path.position(at: $0) ?? CGPoint(x: 0.5, y: 0.5) } })
        pictures = cache.pictures { (info.cursor?.images ?? []).compactMap { picture in
            guard let source = CGImageSourceCreateWithData(picture.png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            let k = picture.width / Double(image.width)   // 还原为 pt 尺寸
            return (CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: k, y: k)), CGPoint(x: picture.hotX, y: picture.height - picture.hotY))
        } }
        frame = project.backdrop.flatMap { [render, content] backdrop in cache.frame(backdrop, render: render, content: content) {
            RecordingCompositor.frame(backdrop, render: render, content: content, density: info.density * content.width / size.width)
        } }
        painter = TextPainter(render: render)
        captionSize = max(14, min(render.width, render.height * 1.6) * [0.026, 0.034, 0.045][min(max(project.captionSize, 0), 2)])
        camera = info.camera == nil || project.camera.hidden ? nil : Self.cameraFrame(project.camera, render: render, content: content)
    }

    /// 需要逐帧合成；否则直接沿用原画面
    var isNeeded: Bool { path != nil || !project.zooms.isEmpty || project.backdrop != nil || (project.showsCaptions && !project.captions.isEmpty) || !project.titles.isEmpty || camera != nil }

    /// time 为原录像时间；face 为摄像头当时的画面
    func draw(_ source: CIImage, face: CIImage? = nil, at time: Double) -> CIImage {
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
        if let camera, let face { image = draw(face, camera).composited(over: image) }
        for title in project.titles where title.start <= time && time < title.end {
            guard let text = painter.image(title.text, size: max(8, content.height * title.size), color: AnnotationPalette.color(hex: title.color) ?? .white, filled: title.filled) else { continue }
            let at = CGPoint(x: content.minX + content.width * title.x - text.extent.width / 2, y: content.minY + content.height * title.y - text.extent.height / 2)
            // 出现和消失各用四分之一秒淡入淡出
            let fade = min(0.25, (title.end - title.start) / 3), alpha = min(1, (time - title.start) / fade + 0.05, (title.end - time) / fade)
            var layer = text.transformed(by: CGAffineTransform(translationX: at.x.rounded(), y: at.y.rounded()))
            if alpha < 1 { layer = layer.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: max(0, alpha))]) }
            image = layer.composited(over: image)
        }
        if project.showsCaptions, let caption = project.captions.first(where: { $0.start <= time && time < $0.end }),
           let text = painter.image(caption.text, size: captionSize, color: .white, filled: true) {
            image = text.transformed(by: CGAffineTransform(translationX: ((render.width - text.extent.width) / 2).rounded(), y: (render.height * 0.055).rounded())).composited(over: image)
        }
        return image.cropped(to: CGRect(origin: .zero, size: render))
    }

    /// 摄像头画面居中裁切后填满外框
    private func draw(_ face: CIImage, _ camera: (box: CGRect, mask: CIImage, rim: CIImage)) -> CIImage {
        let box = camera.box, size = face.extent.size, k = max(box.width / size.width, box.height / size.height)
        let flip: CGFloat = project.camera.mirrored ? -1 : 1
        let placed = face.transformed(by: CGAffineTransform(translationX: box.midX, y: box.midY).scaledBy(x: k * flip, y: k).translatedBy(x: -face.extent.midX, y: -face.extent.midY))
        let shaped = placed.cropped(to: box).applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: camera.mask])
        return camera.rim.composited(over: shaped)
    }

    static func cameraBox(_ camera: RecordingProject.Camera, content: CGRect) -> CGRect {
        // 竖屏、方屏和 4:3 录屏放不下最大号的宽幅摄像头，先按比例缩小，再按实际像素尺寸定位。
        let aspect: CGFloat = camera.shape == .wide ? 16 / 9 : 1
        let height = min(min(content.width, content.height) * camera.size, content.width / aspect)
        let w = max(2, (height * aspect).rounded()), side = max(2, height.rounded())
        let x = min(max(content.minX + content.width * camera.x - w / 2, content.minX), max(content.minX, content.maxX - w))
        let y = min(max(content.minY + content.height * camera.y - side / 2, content.minY), max(content.minY, content.maxY - side))
        return CGRect(x: x.rounded(), y: y.rounded(), width: w, height: side)
    }

    private static func cameraFrame(_ camera: RecordingProject.Camera, render: CGSize, content: CGRect) -> (box: CGRect, mask: CIImage, rim: CIImage)? {
        let box = cameraBox(camera, content: content), line = max(2, box.height * 0.012)
        let radius: CGFloat = camera.shape == .circle ? box.height / 2 : camera.shape == .square ? 0 : box.height * 0.14
        func draw(_ body: (CGContext, CGRect) -> Void) -> CIImage? {
            guard let ctx = CGContext(data: nil, width: Int(box.width), height: Int(box.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            body(ctx, CGRect(origin: .zero, size: box.size))
            return ctx.makeImage().map { CIImage(cgImage: $0).transformed(by: CGAffineTransform(translationX: box.minX, y: box.minY)) }
        }
        func path(_ r: CGRect, _ radius: CGFloat) -> CGPath { let k = min(max(radius, 0), r.width / 2, r.height / 2); return CGPath(roundedRect: r, cornerWidth: k, cornerHeight: k, transform: nil) }
        guard let mask = draw({ ctx, r in ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.addPath(path(r, radius)); ctx.fillPath() }),
              let rim = draw({ ctx, r in
                  ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.85)); ctx.setLineWidth(line); ctx.addPath(path(r.insetBy(dx: line / 2, dy: line / 2), radius - line / 2)); ctx.strokePath()
              }) else { return nil }
        return (box, mask, rim)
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

/// 文字和字幕的图层，左下角在原点；同样的文字只排版一次
final class TextPainter: @unchecked Sendable {
    private let render: CGSize
    private let lock = NSLock()
    private var cache: [String: (image: CIImage, used: Int)] = [:]
    private var clock = 0
    /// 每张图都不大；字幕很多时丢掉最久没用的，不整批清空，预览来回拖动时不用重新排版
    static let limit = 300

    init(render: CGSize) { self.render = render }

    /// filled：带底色。字幕是半透明黑底白字，其他颜色的文字以该颜色为底
    func image(_ text: String, size: CGFloat, color: NSColor, filled: Bool) -> CIImage? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let key = "\(size)|\(AnnotationPalette.hex(color))|\(filled)|\(text)"
        lock.lock()
        defer { lock.unlock() }
        clock += 1
        if let cached = cache[key]?.image {
            cache[key]?.used = clock
            return cached
        }
        // 这里在视频合成的后台线程上运行，用 CoreText 排版，不碰 AppKit 的绘图状态
        let plain = AnnotationPalette.hex(color) == "#FFFFFF", ink = filled && !plain ? Annotation.ink(on: color) : color
        let font = NSFont.systemFont(ofSize: size, weight: .semibold) as CTFont
        let string = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): ink.cgColor])
        // 行高只看系统字体，中文、表情用替补字体也一样高，字幕底色的高度才一致
        let descent = CTFontGetDescent(font).rounded(), row = CTFontGetAscent(font).rounded() + descent
        let typesetter = CTTypesetterCreateWithAttributedString(string), room = CGSize(width: render.width * 0.86, height: render.height * 0.9)
        var lines: [(line: CTLine, width: CGFloat)] = [], start = 0
        while start < string.length, CGFloat(lines.count + 1) * row <= max(room.height, row) {
            let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, room.width)), line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            lines.append((line, CTLineGetTypographicBounds(line, nil, nil, nil)))
            start += count
        }
        let bounds = CGSize(width: lines.map(\.width).max() ?? 0, height: CGFloat(lines.count) * row)
        let pad = size * 0.45, w = ceil(bounds.width) + pad * 2, h = ceil(bounds.height) + pad
        guard let ctx = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if filled {
            ctx.setFillColor(plain ? CGColor(gray: 0, alpha: 0.82) : color.cgColor)   // 合成按线性亮度混合，看起来比数值浅
            ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: CGFloat(Int(w)), height: CGFloat(Int(h))), cornerWidth: size * 0.3, cornerHeight: size * 0.3, transform: nil))
            ctx.fillPath()
        }
        // 没有底色时靠阴影和画面分开
        if !filled { ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.03), blur: size * 0.14, color: CGColor(gray: 0, alpha: 0.75)) }
        for (i, item) in lines.enumerated() {
            let shown = item.width - CTLineGetTrailingWhitespaceWidth(item.line)   // 行尾的空格不参与居中
            ctx.textPosition = CGPoint(x: pad + (ceil(bounds.width) - shown) / 2, y: pad / 2 + CGFloat(lines.count - 1 - i) * row + descent)
            CTLineDraw(item.line, ctx)
        }
        guard let image = ctx.makeImage().map({ CIImage(cgImage: $0) }) else { return nil }
        if cache.count >= Self.limit { for old in cache.sorted(by: { $0.value.used < $1.value.used }).prefix(Self.limit / 4) { cache[old.key] = nil } }
        cache[key] = (image, clock)
        return image
    }
}

/// 需要同时取录像和摄像头两条画面时用的合成器
final class RecordingLayerCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    final class Instruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
        let timeRange: CMTimeRange
        let enablePostProcessing = false
        let containsTweening = true
        let requiredSourceTrackIDs: [NSValue]?
        let passthroughTrackID = kCMPersistentTrackID_Invalid
        let screen: CMPersistentTrackID, camera: CMPersistentTrackID
        let renderer: RecordingRenderer
        let project: RecordingProject

        init(range: CMTimeRange, screen: CMPersistentTrackID, camera: CMPersistentTrackID, renderer: RecordingRenderer, project: RecordingProject) {
            timeRange = range
            self.screen = screen
            self.camera = camera
            self.renderer = renderer
            self.project = project
            requiredSourceTrackIDs = [NSNumber(value: screen), NSNumber(value: camera)]
        }
    }

    let sourcePixelBufferAttributes: [String: any Sendable]? = [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA]]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA]]
    private let context = CIContext(options: [.cacheIntermediates: false])

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) { autoreleasepool { compose(request) } }

    private func compose(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? Instruction, let screen = request.sourceFrame(byTrackID: instruction.screen),
              let output = request.renderContext.newPixelBuffer() else { request.finish(with: RecordingWriter.error("无法合成这一帧。")); return }
        let source = CIImage(cvPixelBuffer: screen), face = request.sourceFrame(byTrackID: instruction.camera).map { CIImage(cvPixelBuffer: $0) }
        let time = instruction.project.locate(request.compositionTime.seconds).source
        let image = instruction.renderer.draw(source, face: face, at: time)
        CVBufferPropagateAttachments(screen, output)
        context.render(image, to: output, bounds: CGRect(origin: .zero, size: instruction.renderer.render), colorSpace: source.colorSpace ?? CGColorSpace(name: CGColorSpace.itur_709)!)
        request.finish(withComposedVideoFrame: output)
    }
}

enum RecordingCompositor {
    /// 长边不超过 3840，H.264 编码器才能处理
    static let limit: CGFloat = 3840

    /// 输出尺寸和画面所在位置（像素，左下角为原点）。宽高取偶数，长边不超过 limit。
    static func layout(for size: CGSize, backdrop: Backdrop?, density: CGFloat, limit: CGFloat = limit) -> (render: CGSize, content: CGRect) {
        var canvas = size, content = CGRect(origin: .zero, size: size)
        if var backdrop {
            backdrop.padding *= density
            (canvas, content) = backdrop.layout(for: size)
        }
        let k = min(1, limit / max(canvas.width, canvas.height))
        let render = CGSize(width: max(2, (canvas.width * k / 2).rounded() * 2), height: max(2, (canvas.height * k / 2).rounded() * 2))
        return (render, CGRect(x: (content.minX * k).rounded(), y: (content.minY * k).rounded(), width: (content.width * k).rounded(), height: (content.height * k).rounded()))
    }

    /// 按片段拼出成片：剪掉的部分不放进来，变速用拉伸时间实现
    /// 摄像头画面另占一条轨道，按它开始的时间对齐
    static func timeline(_ asset: AVAsset, camera: (asset: AVAsset, offset: Double)? = nil, project: RecordingProject) async throws -> AVMutableComposition {
        let result = AVMutableComposition()
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60_000) }
        func add(_ track: AVAssetTrack, offset: Double = 0) async throws {
            let available = try await track.load(.timeRange)
            guard let copy = result.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw RecordingWriter.error("无法创建媒体轨道。") }
            if track.mediaType == .video { copy.preferredTransform = try await track.load(.preferredTransform) }
            // 各片段的边界统一取整，前一段的终点就是后一段的起点；分别取整会差出 1/60000 秒的缝，缝里取不到画面
            let edges = (project.starts + [project.duration]).map(time)
            for (i, clip) in project.clips.enumerated() {
                let from = time(clip.start - offset), length = clip.speed == 1 ? edges[i + 1] - edges[i] : time(clip.end - offset) - from
                let whole = CMTimeRange(start: from, duration: length), part = whole.intersection(available)
                guard part.duration > .zero else { continue }
                let at = part.start == whole.start ? edges[i] : time(edges[i].seconds + (part.start - whole.start).seconds / clip.speed)
                try copy.insertTimeRange(part, of: track, at: at)
                // 录像末尾的取整误差也补齐；这条轨道中途才开始或提前结束时照实留空
                let reaches = (whole.end - part.end).seconds < 0.002
                let end = reaches ? edges[i + 1] : at + time(part.duration.seconds / clip.speed)
                if clip.speed != 1 || (reaches && track.mediaType == .video && i < project.clips.count - 1 && at + part.duration != end) {
                    copy.scaleTimeRange(CMTimeRange(start: at, duration: part.duration), toDuration: end - at)
                }
            }
        }
        for type in project.muted ? [AVMediaType.video] : [.video, .audio] {
            for track in try await asset.loadTracks(withMediaType: type) { try await add(track) }
            // 紧跟在录像之后，第二条画面轨道就是摄像头
            if type == .video, !project.camera.hidden, let camera, let track = try await camera.asset.loadTracks(withMediaType: .video).first { try await add(track, offset: camera.offset) }
        }
        guard result.duration > .zero else { throw RecordingWriter.error("剪辑后没有内容。") }
        return result
    }

    /// 各条音轨按设定的音量混合；多于一条时也要混成一条，播放器通常只放第一条
    static func mix(for timeline: AVAsset, project: RecordingProject) async throws -> AVAudioMix? {
        let tracks = try await timeline.loadTracks(withMediaType: .audio)
        guard tracks.count > 1 || project.volume(0) != 1, !tracks.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.enumerated().map { i, track in
            let input = AVMutableAudioMixInputParameters(track: track)
            input.setVolume(Float(project.volume(i)), at: .zero)
            return input
        }
        return mix
    }

    /// 成片的编码、帧率和长边上限
    struct Output: Equatable {
        var hevc = false
        var rate: Int
        var limit = RecordingCompositor.limit
    }

    /// 存成片时保住录制的帧率。预览、GIF 和没有记帧率的旧工程仍按平均帧率估计；静止画面会把它拉低，录的是 60 帧也可能只算出 20。
    static func output(for timeline: AVAsset, project: RecordingProject, info: RecordingInfo) async throws -> Output {
        guard let track = try await timeline.loadTracks(withMediaType: .video).first else { return Output(rate: 30) }
        let (natural, transform, average) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let size = CGRect(origin: .zero, size: natural).applying(transform).size
        return output(size: size, average: average, project: project, info: info)
    }

    static func output(size: CGSize, average: Float, project: RecordingProject, info: RecordingInfo) -> Output {
        let estimated = estimate(average, info)
        guard let recorded = info.rate else { return Output(rate: estimated) }
        // 录像本身就超过 3840 时按原来的大小存
        let limit = max(limit, size.width, size.height), render = layout(for: size, backdrop: project.backdrop, density: info.density, limit: limit).render
        // 只剪切时没有固定帧率，按录像本身的平均帧率算
        let needed = draws(project, info) ? Double(recorded) : Double(average)
        return Output(hevc: needsHEVC(render, rate: needed), rate: max(estimated, recorded), limit: limit)
    }

    private static func estimate(_ average: Float, _ info: RecordingInfo) -> Int { average > 70 ? 120 : average > 35 || info.needsRendering ? 60 : 30 }

    /// 何时改用 HEVC 只看这里。系统的 H.264 预设到 5.1 级为止，实测每秒超过 983040 个宏块就把帧率减半再减半，
    /// 例如 3024×1964 的 60 帧变 30 帧。界限略低一点；1080p 120 帧、1440p 60 帧和 4K 30 帧都在界内，继续用 H.264。
    /// 长边超过 3840 时 H.264 预设会缩小画面，也改用 HEVC。
    static func needsHEVC(_ size: CGSize, rate: Double) -> Bool { max(size.width, size.height) > limit || (size.width / 16).rounded(.up) * (size.height / 16).rounded(.up) * rate > 980_000 }

    /// 要逐帧合成，而不只是剪切、变速
    private static func draws(_ project: RecordingProject, _ info: RecordingInfo) -> Bool {
        info.needsRendering || !project.zooms.isEmpty || project.backdrop != nil || (project.showsCaptions && !project.captions.isEmpty) || !project.titles.isEmpty
    }

    static func effects(for timeline: AVAsset, project: RecordingProject, info: RecordingInfo, output: Output? = nil, cache: RenderingCache? = nil) async throws -> AVVideoComposition? {
        let videos = try await timeline.loadTracks(withMediaType: .video)
        guard let track = videos.first else { return nil }
        let (natural, transform, rate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        // 系统的 CI 滤镜回调已应用轨道方向，画布也用显示尺寸。
        let size = CGRect(origin: .zero, size: natural).applying(transform).size
        let renderer = RecordingRenderer(project: project, info: info, size: size, limit: output?.limit ?? limit, cache: cache)
        guard renderer.isNeeded || videos.count > 1 else { return nil }
        let composition: AVMutableVideoComposition
        if videos.count > 1 {
            composition = AVMutableVideoComposition()
            composition.customVideoCompositorClass = RecordingLayerCompositor.self
            composition.instructions = [RecordingLayerCompositor.Instruction(range: CMTimeRange(start: .zero, duration: try await timeline.load(.duration)), screen: track.trackID,
                                                                             camera: videos[1].trackID, renderer: renderer, project: project)]
        } else {
            composition = try await AVMutableVideoComposition.videoComposition(with: timeline, applyingCIFiltersWithHandler: { request in
                request.finish(with: renderer.draw(request.sourceImage, at: project.locate(request.compositionTime.seconds).source), context: nil)
            })
        }
        composition.renderSize = renderer.render
        // 静止画面的录像帧数很少，按原帧率合成时缩放和指针会一卡一卡，改用固定帧率
        composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(output?.rate ?? estimate(rate, info)))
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
