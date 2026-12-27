import AVFoundation
import CoreImage
import ScreenCaptureKit
import VideoToolbox

enum RecordingColor {
    case rec709, displayP3

    var name: CFString { self == .displayP3 ? CGColorSpace.displayP3 : CGColorSpace.itur_709 }
    var videoProperties: [String: String] {
        [
            AVVideoColorPrimariesKey: self == .displayP3 ? AVVideoColorPrimaries_P3_D65 : AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: self == .displayP3 ? AVVideoTransferFunction_IEC_sRGB : AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]
    }
}

/// 录窗口时窗口画面在输出里的位置。中途改变窗口的宽高比例后，系统保持比例缩放，四周会有留白。
struct WindowPlacement: Equatable {
    /// 像素，左上角为原点
    var rect: CGRect
    /// 输出像素与窗口 pt 之比
    var scale: CGFloat
    var output: CGSize

    /// 由每一帧附带的信息得到；占满画面（差两三个像素只是取整）时为 nil
    init?(_ info: [SCStreamFrameInfo: Any], output: CGSize) {
        guard let value = info[.contentRect] as? NSDictionary, let points = CGRect(dictionaryRepresentation: value), let factor = (info[.scaleFactor] as? NSNumber)?.doubleValue,
              let shrink = (info[.contentScale] as? NSNumber)?.doubleValue, points.width > 0, points.height > 0, factor > 0, shrink > 0 else { return nil }
        let pixels = points.applying(CGAffineTransform(scaleX: factor, y: factor)).intersection(CGRect(origin: .zero, size: output))
        guard pixels.width >= 1, pixels.height >= 1, output.width - pixels.width > 3 || output.height - pixels.height > 3 else { return nil }
        rect = pixels
        scale = factor * shrink
        self.output = output
    }

    /// 左下角为原点
    var flipped: CGRect { CGRect(x: rect.minX, y: output.height - rect.maxY, width: rect.width, height: rect.height) }

    /// 窗口内的位置换成画面中的位置，都按比例、左下角为原点
    func place(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (flipped.minX + point.x * rect.width) / output.width, y: (flipped.minY + point.y * rect.height) / output.height)
    }
}

/// SCStream 的三个回调与静态桌面的指针更新共用一条串行队列。
final class RecordingWriter: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "snipgo.record.writer", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let audio: [SCStreamOutputType: AVAssetWriterInput]
    private let pointer: RecordingPointer?
    private let onError: (Error) -> Void
    private let frameInterval: CMTime
    /// 只录一个窗口时，四角的透明部分要补上颜色
    private let fillsCorners: Bool
    /// 标注的输出像素与窗口 pt 之比
    private let overlayScale: CGFloat?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace: CGColorSpace
    private var firstTime: CMTime?
    private var lastTime: CMTime?
    private var lastScreen: CVPixelBuffer?
    /// 暂停时屏幕上最新的画面，不写进视频；画面静止时系统不会重送，继续时要自己补上
    private enum PausedScreen {
        case frame(CVPixelBuffer, WindowPlacement?)
        case packed(PackedScreen, WindowPlacement?)
        case blank
    }

    /// 反复暂停而没有实时帧时，归还采集队列的旧缓冲。只在内存里无损压缩，
    /// 仍可被迟到的挂起通知替换，不能因为采集队列快满了就提前写进成片。
    private struct PackedScreen {
        let bytes: NSData
        let stride: Int
        let width: Int
        let height: Int
        let attachments: CFDictionary?

        init?(_ buffer: CVPixelBuffer) {
            guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            width = CVPixelBufferGetWidth(buffer)
            height = CVPixelBufferGetHeight(buffer)
            stride = CVPixelBufferGetBytesPerRow(buffer)
            guard let base = CVPixelBufferGetBaseAddress(buffer),
                  let data = try? NSData(bytesNoCopy: base, length: stride * height, freeWhenDone: false).compressed(using: .lz4) else { return nil }
            bytes = data
            attachments = CVBufferCopyAttachments(buffer, .shouldPropagate)
        }

        func unpack(in pool: CVPixelBufferPool?) -> CVPixelBuffer? {
            var output: CVPixelBuffer?
            guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output,
                  CVPixelBufferGetWidth(output) == width, CVPixelBufferGetHeight(output) == height,
                  let data = try? bytes.decompressed(using: .lz4), data.length == stride * height,
                  CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(output, []) }
            guard let base = CVPixelBufferGetBaseAddress(output) else { return nil }
            let destinationStride = CVPixelBufferGetBytesPerRow(output)
            for row in 0..<height {
                memcpy(base + row * destinationStride, data.bytes + row * stride, width * 4)
            }
            if let attachments { CVBufferSetAttachments(output, attachments, .shouldPropagate) }
            return output
        }
    }
    private var pausedScreen: PausedScreen?
    /// 同一时刻的黑屏、挂起优先于有像素的画面。
    private struct ScreenStamp {
        let time: CMTime
        let blank: Bool

        func supersedes(_ old: ScreenStamp?) -> Bool {
            guard let old else { return true }
            return time > old.time || (time == old.time && !old.blank)
        }
    }
    private var latestScreen: ScreenStamp?
    private var committedThrough: CMTime?

    /// 画板可能只有几条细线，外接框却接近整屏。按需压缩旧画板，保留清空前的独立笔迹。
    private struct PackedOverlay {
        let bytes: NSData
        let rect: CGRect
        private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

        init?(_ image: CIImage, context: CIContext) {
            let bounds = image.extent.integral
            guard !bounds.isEmpty, bounds.width * bounds.height <= 8192 * 8192,
                  let raw = NSMutableData(length: Int(bounds.width * bounds.height) * 4) else { return nil }
            context.render(image, toBitmap: raw.mutableBytes, rowBytes: Int(bounds.width) * 4,
                           bounds: bounds, format: .RGBA8, colorSpace: Self.space)
            guard let compressed = try? raw.compressed(using: .lz4), compressed.length < raw.length else { return nil }
            rect = bounds
            bytes = compressed
        }

        func unpack() -> CIImage? {
            guard let raw = try? bytes.decompressed(using: .lz4),
                  raw.length == Int(rect.width * rect.height) * 4 else { return nil }
            return CIImage(bitmapData: raw as Data, bytesPerRow: Int(rect.width) * 4, size: rect.size,
                           format: .RGBA8, colorSpace: Self.space)
                .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
        }
    }

    private enum Drawing {
        case overlay(CIImage?)
        case packedOverlay(PackedOverlay)
        case click(RecordingPointer.State)

        func sameKind(as other: Drawing) -> Bool {
            switch (self, other) {
            case (.click, .click): return true
            case (.click, _), (_, .click): return false
            default: return true
            }
        }
    }
    /// 鼠标、标注和再次暂停都无法证明上一段暂停的最后一个屏幕回调已经送到。
    private struct Resume {
        let boundary: CMTime  // 系统时钟，用来接收迟到的屏幕回调
        let time: CMTime      // 成片时钟，不受下一次暂停影响
        var screen: PausedScreen?
        var stamp: ScreenStamp?
        let overlay: CIImage?
        var edits: [(Drawing, CMTime)] = []

        mutating func add(_ drawing: Drawing, at time: CMTime, frameInterval: CMTime) {
            // 同一帧只保留同类操作的最后状态，点击和标注互不覆盖。
            if let last = edits.lastIndex(where: { $0.0.sameKind(as: drawing) }), time - edits[last].1 < frameInterval {
                edits[last].0 = drawing
            } else {
                edits.append((drawing, time))
            }
        }

        /// 拖动画笔时每次传入的都是完整画板。优先舍弃时间最密集的中间态，
        /// 保留起笔、最后一笔、擦除以及鼠标按下和松开的时间。
        mutating func thinStroke() -> Bool {
            var previous: Int?, middle: Int?, candidate: Int?, shortest = CMTime.positiveInfinity
            for (i, edit) in edits.enumerated() {
                guard case .overlay(let image) = edit.0 else { continue }
                guard image != nil else { previous = nil; middle = nil; continue }
                if let previous, let middle, edit.1 - edits[previous].1 < shortest {
                    candidate = middle
                    shortest = edit.1 - edits[previous].1
                }
                previous = middle
                middle = i
            }
            guard let candidate else { return false }
            edits.remove(at: candidate)
            return true
        }

        /// 画板当前状态本来就由 currentOverlay 持有，只统计为回放额外保留的字节。
        func overlayBytes(excluding current: CIImage?) -> CGFloat {
            func size(_ image: CIImage?) -> CGFloat {
                guard image !== current, let bounds = image?.extent else { return 0 }
                return bounds.width * bounds.height * 4
            }
            var total = size(overlay)
            for (edit, _) in edits {
                switch edit {
                case .overlay(let image): total += size(image)
                case .packedOverlay(let packed): total += CGFloat(packed.bytes.length)
                case .click: break
                }
            }
            return total
        }

        mutating func packOverlay(excluding current: CIImage?, context: CIContext) -> Bool {
            for i in edits.indices {
                guard case .overlay(let image?) = edits[i].0, image !== current,
                      let packed = autoreleasepool(invoking: { PackedOverlay(image, context: context) }) else { continue }
                edits[i].0 = .packedOverlay(packed)
                return true
            }
            return false
        }

        /// 长时间只有静止回调时，优先舍弃已被后续状态替代的笔迹或点击。
        /// 必须保留每类操作的最后状态，以及首次清空或松开鼠标的时间。
        mutating func discardCompletedEdit(overlayOnly: Bool) -> Bool {
            var clear = false, released = false
            for (i, edit) in edits.enumerated() {
                switch edit.0 {
                case .overlay(let image):
                    if image == nil && !clear { clear = true; continue }
                    clear = image == nil
                case .packedOverlay:
                    clear = false
                case .click(let state):
                    if overlayOnly { continue }
                    if state.position == nil && !released { released = true; continue }
                    released = state.position == nil
                }
                guard edits.dropFirst(i + 1).contains(where: { $0.0.sameKind(as: edit.0) }) else { continue }
                edits.remove(at: i)
                return true
            }
            return false
        }
    }
    private var resumes: [Resume] = []
    private var resumePending: Bool { !resumes.isEmpty }
    private var replayDeadline: DispatchTime?
    /// 合成时的留白必须和 lastScreen 一致。独立鼠标轨道则要及时知道新窗口位置，不能等到恢复帧写入。
    private var placement: WindowPlacement?
    private var cursorPlacement: WindowPlacement? { didSet { if cursorPlacement != oldValue { onPlacement?(cursorPlacement) } } }
    var onPlacement: ((WindowPlacement?) -> Void)?
    private var screenStatus: SCFrameStatus = .started
    private var lastPointer = RecordingPointer.State()
    private var releaseClick: DispatchWorkItem?
    /// 录制时画的标注，叠在画面上；版本号用来判断最新的有没有写进视频
    private var overlay: CIImage?
    /// 当前画板与实际写进视频的标注可能不同。暂停中直接停止时，仍用暂停前的标注补最后一帧。
    private var currentOverlay: CIImage?
    private var overlayVersion = 0, drawnVersion = 0
    private var pauseStart: CMTime?
    private var skipped = CMTime.zero
    private var resumeTime: CMTime?
    private var failure: Error?
    private var closing = false

    init(url: URL, width: Int, height: Int, fps: Int, color: RecordingColor, pointer: RecordingPointer?,
         systemAudio: Bool, microphone: Bool, fillsCorners: Bool = false, overlayScale: CGFloat? = nil, onError: @escaping (Error) -> Void) throws {
        colorSpace = CGColorSpace(name: color.name)!
        self.pointer = pointer
        self.onError = onError
        self.fillsCorners = fillsCorners
        self.overlayScale = overlayScale
        frameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // 每隔几秒把索引写进文件，中途断掉时前面的仍能打开；正常结束后系统会整理成普通的 mp4
        writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)
        // H.264 的级别上限约为 4K 60 帧，更大或更快时改用 HEVC
        let codec: AVVideoCodecType = max(width, height) > 4096 || width * height * max(fps, 60) > 4096 * 2304 * 60 ? .hevc : .h264
        var compression: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: fps, AVVideoMaxKeyFrameIntervalDurationKey: 2,
            AVVideoAllowFrameReorderingKey: false
        ]
        var supported: CFDictionary?
        let codecType = codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        let status = VTCopySupportedPropertyDictionaryForEncoder(width: Int32(width), height: Int32(height),
                         codecType: codecType, encoderSpecification: nil, encoderIDOut: nil, supportedPropertiesOut: &supported)
        if status == noErr, (supported as NSDictionary?)?[kVTCompressionPropertyKey_Quality] != nil {
            // 以系统录屏样片校准质量，编码器按每帧的内容分配数据。
            compression[kVTCompressionPropertyKey_Quality as String] = 0.86
        } else {
            // 部分编码器只支持平均码率，按输出像素数给出兼容目标。
            compression[AVVideoAverageBitRateKey] = max(1_500_000, Int(Double(width * height) * min(Double(fps), 37.6) * 0.29))
        }
        let settings: [String: Any] = [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: color.videoProperties
        ]
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        video.mediaTimeScale = 60_000
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        guard writer.canAdd(video) else { throw Self.error("编码器不支持当前录制尺寸。") }
        writer.add(video)
        var inputs: [SCStreamOutputType: AVAssetWriterInput] = [:]
        for (type, enabled) in [(SCStreamOutputType.audio, systemAudio), (.microphone, microphone)] where enabled {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: type == .microphone ? 1 : 2, AVEncoderBitRateKey: type == .microphone ? 96_000 : 192_000
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw Self.error("无法添加录音轨道。") }
            writer.add(input)
            inputs[type] = input
        }
        audio = inputs
        super.init()
        guard writer.startWriting() else { throw writer.error ?? Self.error("无法创建视频文件。") }
    }

    static func error(_ message: String) -> NSError {
        NSError(domain: "SnipGo.Recording", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// 各条音轨的来源，顺序与文件里的一致
    var sounds: [RecordingInfo.Sound] {
        [(SCStreamOutputType.audio, RecordingInfo.Sound.system), (.microphone, .microphone)].compactMap { audio[$0.0] == nil ? nil : $0.1 }
    }

    /// 视频零点对应的系统时钟（已扣除暂停）；写完后再读
    var origin: CMTime? { queue.sync { firstTime } }

    func move(to region: CGRect) { queue.async { [self] in pointer?.region = region } }

    func pause(_ paused: Bool, at time: CMTime) {
        queue.async { [self] in
            guard !closing else { return }
            if paused {
                pauseStart = time
                releaseClick?.cancel()
                pointer?.state = .init()
            } else if let start = pauseStart {
                skipped = skipped + (time - start)
                pauseStart = nil
                resumeTime = time
                resumes.append(Resume(boundary: time, time: time - skipped, screen: pausedScreen, stamp: latestScreen, overlay: currentOverlay))
                pausedScreen = nil
                limitPendingResumes()
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !closing, failure == nil, sample.isValid, sample.dataReadiness == .ready else { return }
        let time = sample.presentationTimeStamp
        let live = pauseStart == nil && (resumeTime.map { time >= $0 } ?? true)
        if type != .screen {
            if live {
                // 首帧前就暂停时，先按恢复点建立音视频共用的时间原点，继续等可能晚到的画面。
                if let first = resumes.first, audio[type] != nil { startSessionIfNeeded(at: first.time) }
                appendAudio(sample, type: type)
            }
            return
        }
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first, let raw = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return }
        let placement = fillsCorners ? sample.imageBuffer.flatMap { WindowPlacement(info, output: CGSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0))) } : nil
        let inPause = !live || time == resumeTime
        let hasPixels = status == .complete || status == .started
        let suspended = inPause && (status == .suspended || status == .stopped)
        let resumeIndex = inPause ? resumes.firstIndex(where: { time <= $0.boundary }) : nil
        if hasPixels || status == .blank || suspended {
            if let committedThrough, time <= committedThrough { return }
            guard !hasPixels || sample.imageBuffer != nil else { return }
            let stamp = ScreenStamp(time: time, blank: status == .blank || suspended)
            // 下一段暂停可能已经收到了画面，上一段的迟到挂起仍须生效，但不能改变现在的鼠标比例。
            if let resumeIndex {
                guard stamp.supersedes(resumes[resumeIndex].stamp) else { return }
                resumes[resumeIndex].stamp = stamp
            } else if !stamp.supersedes(latestScreen) { return }
            if stamp.supersedes(latestScreen) {
                latestScreen = stamp
                if hasPixels { cursorPlacement = placement }
            }
        }
        // 恰好采在恢复点的画面也参与合并。即使已再次暂停，也要按采集时间修正相应的恢复点。
        if inPause {
            let screen: PausedScreen
            switch status {
            case .complete, .started:
                guard let buffer = sample.imageBuffer else { return }
                screen = .frame(buffer, placement)
            case .blank, .suspended, .stopped:
                // 挂起时无法确认暂停中看到的内容仍在屏幕上，恢复时先清黑，等更新的画面。
                screen = .blank
            default: return
            }
            if let resumeIndex {
                resumes[resumeIndex].screen = screen
                if resumeIndex < resumes.count - 3 { packOlderScreens() }
            } else if pauseStart != nil {
                pausedScreen = screen
            }
            return
        }
        switch status {
        case .complete, .started:
            guard let buffer = sample.imageBuffer else { return }
            commitResumes {
                screenStatus = status
                appendScreen(buffer, at: time, placement: placement)
            }
        case .blank:
            commitResumes { appendBlank(at: time) }
        case .suspended, .stopped:
            // 挂起不带新像素，不能提前提交恢复点，也不能覆盖已经清黑的安全底图。
            if !resumePending, screenStatus != .blank { screenStatus = status }
        case .idle:
            keepAlive(at: time - skipped)
        default:
            break
        }
    }

    /// 只让最近三个恢复点占用采集缓冲，避免静止窗口反复暂停耗尽 SCStream 队列。
    private func packOlderScreens() {
        var remaining = 64 * 1024 * 1024
        for i in resumes.indices.dropLast(3) {
            if case .frame(let buffer, let placement) = resumes[i].screen {
                guard let packed = PackedScreen(buffer) else { resumes[i].screen = .blank; continue }
                resumes[i].screen = .packed(packed, placement)
            }
            if case .packed(let packed, _) = resumes[i].screen {
                if packed.bytes.length <= remaining { remaining -= packed.bytes.length }
                else { resumes[i].screen = .blank }
            }
        }
    }

    private func limitPendingResumes() {
        packOlderScreens()
        // 画板与压缩画面分别限制在约 64 MiB。优先合并连续的绘制，不改变底图。
        while resumePending {
            let count = resumes.reduce(0) { $0 + $1.edits.count }
            let large = resumes.reduce(CGFloat.zero, { $0 + $1.overlayBytes(excluding: currentOverlay) }) > 64 * 1024 * 1024
            if count > 8 || large, resumes.indices.contains(where: { resumes[$0].thinStroke() }) { continue }
            if large, resumes.indices.contains(where: { resumes[$0].packOverlay(excluding: currentOverlay, context: context) }) { continue }
            // 点击和擦除不持有画板，不能因为超过八次就把底图换成黑屏。
            if large || count > 64, resumes.indices.contains(where: { resumes[$0].discardCompletedEdit(overlayOnly: large) }) { continue }
            guard (large && resumes.count > 1) || resumes.count > 32 || count > 64 else { break }
            // 不能安全合并时仍优先保护暂停期间的隐私。
            if resumes[0].screen != nil { resumes[0].screen = .blank }
            commitResume()
        }
    }

    /// 收到实时画面或停止采集时，按各自的成片时间补上恢复点和标注。
    private func commitResumes(then appendLive: () -> Void = {}) {
        guard resumePending else { appendLive(); return }
        // 用户可能在下一次暂停中直接停止。这里只回放已经恢复过的片段，保留最后的暂停时间用于收尾。
        let paused = pauseStart
        pauseStart = nil
        replayDeadline = .now() + .milliseconds(200)
        defer { pauseStart = paused; replayDeadline = nil }
        while resumePending { commitResume() }
        // 补帧刚好填满编码队列时，紧接的实时帧也要等待，否则静止后可能一直显示旧画面。
        if failure == nil { appendLive() }
    }

    private func commitResume() {
        let resume = resumes.removeFirst()
        committedThrough = resume.boundary
        guard !closing, failure == nil else { return }
        let time = resume.time + skipped
        if overlay !== resume.overlay { overlay = resume.overlay; overlayVersion += 1 }
        pointer?.state = .init()
        switch resume.screen {
        case .frame(let buffer, let placement):
            screenStatus = .complete
            appendScreen(buffer, at: time, placement: placement)
        case .packed(let packed, let placement):
            startSessionIfNeeded(at: resume.time)
            guard let buffer = packed.unpack(in: pixels.pixelBufferPool) else {
                fail(Self.error("无法恢复暂停时的画面。"))
                return
            }
            screenStatus = .complete
            appendScreen(buffer, at: time, placement: placement)
        case .blank: appendBlank(at: time)
        case nil: break
        }
        // 没有新画面，或者暂停前后一直是黑屏，也要反映暂停时的标注改动。
        if failure == nil, overlayVersion != drawnVersion || lastPointer.position != nil, canDrawOverlay, let lastScreen {
            append(lastScreen, at: time - skipped, state: .init())
        }
        for (drawing, when) in resume.edits {
            // 恢复后不到一帧的改动放到下一帧。收尾时若再异步等待，关闭写入器会丢掉这次操作。
            draw(drawing, at: max(when, lastTime.map { $0 + frameInterval } ?? when))
        }
    }

    /// 黑屏也是一次画面变化。暂停时收到后，继续录制不能沿用之前的屏幕。
    private func appendBlank(at time: CMTime) {
        guard screenStatus != .blank else { return }
        screenStatus = .blank
        startSessionIfNeeded(at: time - skipped)
        var blank: CVPixelBuffer?
        guard let pool = pixels.pixelBufferPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &blank) == kCVReturnSuccess, let blank else {
            fail(Self.error("无法分配黑屏画面。"))
            return
        }
        let bounds = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(blank), height: CVPixelBufferGetHeight(blank))
        context.render(CIImage(color: .black), to: blank, bounds: bounds, colorSpace: colorSpace)
        self.lastScreen = blank
        append(blank, at: time - skipped, state: .init())
    }

    func appendAudio(_ sample: CMSampleBuffer, type: SCStreamOutputType) {
        guard !closing, pauseStart == nil, failure == nil, let firstTime, sample.presentationTimeStamp - skipped >= firstTime,
              let input = audio[type] else { return }
        guard input.isReadyForMoreMediaData else { return }
        var output = sample
        if skipped > .zero {
            do {
                var timings = try sample.sampleTimingInfos()
                for i in timings.indices {
                    timings[i].presentationTimeStamp = timings[i].presentationTimeStamp - skipped
                    if timings[i].decodeTimeStamp.isValid { timings[i].decodeTimeStamp = timings[i].decodeTimeStamp - skipped }
                }
                output = try CMSampleBuffer(copying: sample, withNewTiming: timings)
            } catch { fail(error); return }
        }
        if !input.append(output) { fail() }
        else if writer.status == .failed { fail() }
        keepAlive(at: output.presentationTimeStamp)
    }

    /// 画面一直不变时系统不送新画面，索引也就写不进文件。隔一分钟重复一次当前画面，中途断掉时最多少一分钟。
    private func keepAlive(at time: CMTime) {
        // 音频可能先于恢复后的第一张屏幕到达，不要把暂停前的画面补到恢复点之后。
        if resumePending {
            guard let resumeTime, (time - (resumeTime - skipped)).seconds > 60 else { return }
            commitResumes()
        }
        guard failure == nil, screenStatus == .started || screenStatus == .complete, let lastScreen, let lastTime, (time - lastTime).seconds > 60 else { return }
        append(lastScreen, at: time, state: pointer?.state ?? .init())
    }

    private func startSessionIfNeeded(at time: CMTime) {
        guard firstTime == nil else { return }
        writer.startSession(atSourceTime: time)
        firstTime = time
    }

    func appendScreen(_ buffer: CVPixelBuffer, at time: CMTime, placement: WindowPlacement? = nil) {
        guard !closing, failure == nil, pauseStart == nil else { return }
        let time = time - skipped
        startSessionIfNeeded(at: time)
        if fillsCorners { CornerFill.fill(buffer, in: placement?.rect) }
        lastScreen = buffer
        self.placement = placement
        // 延迟回放的点击按当时的窗口尺寸绘制。新实时帧到达后，仍按住的圆环要跟随当前窗口比例。
        if let pointer, pointer.state.position != nil, !pointer.region.isEmpty {
            pointer.state.regionSize = pointer.region.size
        }
        append(buffer, at: time, state: pointer?.state ?? .init())
    }

    func click(at point: CGPoint, released: Bool) {
        queue.async { [self] in
            guard !closing, pauseStart == nil, let pointer else { return }
            releaseClick?.cancel()
            if released {
                let work = DispatchWorkItem { [weak self] in self?.updateDrawing(.click(.init())) }
                releaseClick = work
                queue.asyncAfter(deadline: .now() + 0.16, execute: work)
            } else {
                updateDrawing(.click(pointer.state(at: point)))
            }
        }
    }

    func setOverlay(_ image: CIImage?) {
        queue.async { [self] in
            guard !resumePending || currentOverlay !== image else { return }
            currentOverlay = image
            if pauseStart == nil { updateDrawing(.overlay(image)) }
        }
    }

    private func updateDrawing(_ drawing: Drawing) {
        guard !closing, failure == nil else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock()) - skipped
        guard resumePending else { draw(drawing, at: now); return }
        resumes[resumes.count - 1].add(drawing, at: now, frameInterval: frameInterval)
        limitPendingResumes()
    }

    private func draw(_ drawing: Drawing, at time: CMTime) {
        switch drawing {
        case .overlay(let image):
            overlay = image
            overlayVersion += 1
            flushOverlay(at: time)
        case .packedOverlay(let packed):
            guard let image = packed.unpack() else { fail(Self.error("无法恢复录制标注。")); return }
            draw(.overlay(image), at: time)
        case .click(let state):
            drawClick(state, at: time)
        }
    }

    // 黑屏时 lastScreen 已替换为清黑的像素，可以安全重画或擦除标注。
    private var canDrawOverlay: Bool { screenStatus == .started || screenStatus == .complete || screenStatus == .blank }

    /// 桌面静止时没有新画面，要自己补一帧才能看到刚画的内容
    private func flushOverlay(at time: CMTime? = nil) {
        guard !closing, pauseStart == nil, time != nil || !resumePending, failure == nil, overlayVersion != drawnVersion,
              canDrawOverlay, let lastScreen, let lastTime else { return }
        let now = time ?? (CMClockGetTime(CMClockGetHostTimeClock()) - skipped), wait = (lastTime + frameInterval - now).seconds
        guard wait <= 0 else {
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.flushOverlay() }
            return
        }
        append(lastScreen, at: now, state: screenStatus == .blank ? .init() : pointer?.state ?? .init())
    }

    private func drawClick(_ state: RecordingPointer.State, at now: CMTime) {
        guard !closing, pauseStart == nil, failure == nil, let pointer else { return }
        pointer.state = state
        guard screenStatus == .started || screenStatus == .complete,
              let lastScreen, let lastTime, lastPointer != state else { return }
        if state.position != nil && lastPointer.position != nil && (now - lastTime).seconds < frameInterval.seconds { return }
        append(lastScreen, at: now, state: state)
    }

    private func append(_ buffer: CVPixelBuffer, at time: CMTime, state: RecordingPointer.State) {
        // 恢复时连续补写的画面可能相隔几秒。整批共享等待上限，正常实时帧仍不等待。
        if let replayDeadline {
            while !video.isReadyForMoreMediaData, writer.status == .writing, DispatchTime.now() < replayDeadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        guard video.isReadyForMoreMediaData else {
            if writer.status == .failed { fail() }
            return
        }
        let stamp = max(time, lastTime.map { $0 + CMTime(value: 1, timescale: 60_000) } ?? time)
        var result = buffer
        if overlay != nil || (pointer != nil && state.position != nil) {
            var output: CVPixelBuffer?
            guard let pool = pixels.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess,
                  let output else { fail(Self.error("无法分配视频帧。")); return }
            let source = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: colorSpace])
            var image = overlay.map { place($0).composited(over: source).cropped(to: source.extent) } ?? source
            if let pointer { image = pointer.frame(image, state: state, in: placement?.flipped) }
            CVBufferPropagateAttachments(buffer, output)
            context.render(image, to: output, bounds: source.extent, colorSpace: colorSpace)
            result = output
        }
        guard pixels.append(result, withPresentationTime: stamp) else { fail(); return }
        lastTime = stamp
        lastPointer = state
        drawnVersion = overlayVersion
    }

    /// 标注按开始录制时的窗口大小换算过，有留白时改按窗口现在的位置和比例摆放
    private func place(_ overlay: CIImage) -> CIImage {
        guard let placement, let overlayScale else { return overlay }
        let area = placement.flipped, k = placement.scale / overlayScale
        return overlay.transformed(by: CGAffineTransform(translationX: area.minX, y: area.minY).scaledBy(x: k, y: k))
    }

    private func fail(_ error: Error? = nil) {
        guard failure == nil else { return }
        let reason = error ?? writer.error ?? Self.error("视频编码失败。")
        failure = reason
        onError(reason)
    }

    func cancel() {
        queue.sync {
            self.closing = true
            self.releaseClick?.cancel()
            if self.writer.status == .writing { self.writer.cancelWriting() }
            self.lastScreen = nil
            self.pausedScreen = nil
            self.resumes.removeAll()
        }
    }

    func finish(at stop: CMTime) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                commitResumes()
                closing = true
                releaseClick?.cancel()
                // 只是个别画面没处理成、文件本身没坏时，照常收尾，保住已经录下的
                guard failure == nil || writer.status == .writing, let lastTime, let lastScreen else {
                    if writer.status == .writing { writer.cancelWriting() }
                    done.resume(throwing: failure ?? Self.error("未收到可保存的屏幕帧。"))
                    return
                }
                let end = max((pauseStart ?? stop) - skipped, lastTime + frameInterval)
                // 一个静止画面可以持续几分钟，让最后一个画面确实覆盖到停止时刻。
                if (end - lastTime).seconds > frameInterval.seconds * 2 {
                    append(lastScreen, at: end - frameInterval, state: lastPointer)
                }
                self.lastScreen = nil
                pausedScreen = nil
                guard writer.status == .writing else { done.resume(throwing: writer.error ?? Self.error("录屏写入失败。")); return }
                writer.endSession(atSourceTime: end)
                video.markAsFinished()
                audio.values.forEach { $0.markAsFinished() }
                writer.finishWriting { [writer] in
                    if writer.status == .completed { done.resume() }
                    else { done.resume(throwing: writer.error ?? Self.error("无法完成视频文件。")) }
                }
            }
        }
    }
}
