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
    private var pausedScreen: (buffer: CVPixelBuffer, placement: WindowPlacement?)?
    /// 与 lastScreen 对应；有变化时通知
    private var placement: WindowPlacement? { didSet { if placement != oldValue { onPlacement?(placement) } } }
    var onPlacement: ((WindowPlacement?) -> Void)?
    private var screenStatus: SCFrameStatus = .started
    private var lastPointer = RecordingPointer.State()
    private var releaseClick: DispatchWorkItem?
    /// 录制时画的标注，叠在画面上；版本号用来判断最新的有没有写进视频
    private var overlay: CIImage?
    /// 暂停时的修改等继续录制才生效，直接停止时仍用暂停前的标注补最后一帧。
    private var pausedOverlay: CIImage?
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
                pausedOverlay = overlay
                releaseClick?.cancel()
                pointer?.update(nil)
            } else if let start = pauseStart {
                skipped = skipped + (time - start)
                pauseStart = nil
                resumeTime = time
                overlay = pausedOverlay
                pausedOverlay = nil
                if let screen = pausedScreen {
                    pausedScreen = nil
                    screenStatus = .complete
                    appendScreen(screen.buffer, at: time, placement: screen.placement)
                }
                flushOverlay()   // 暂停时画的内容，继续后就要看得到
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !closing, failure == nil, sample.isValid, sample.dataReadiness == .ready else { return }
        let live = pauseStart == nil && (resumeTime.map { sample.presentationTimeStamp >= $0 } ?? true)
        if type != .screen {
            if live { appendAudio(sample, type: type) }
            return
        }
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first, let raw = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return }
        let placement = fillsCorners ? sample.imageBuffer.flatMap { WindowPlacement(info, output: CGSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0))) } : nil
        guard live else {
            let buffer = status == .complete || status == .started ? sample.imageBuffer : nil
            if pauseStart != nil { if status != .idle { pausedScreen = buffer.map { ($0, placement) } } }
            else if let buffer, let resumeTime { appendScreen(buffer, at: resumeTime, placement: placement) }   // 暂停快结束时的画面，送到时已经继续了
            return
        }
        switch status {
        case .complete, .started:
            guard let buffer = sample.imageBuffer else { return }
            screenStatus = status
            appendScreen(buffer, at: sample.presentationTimeStamp, placement: placement)
        case .blank:
            guard screenStatus != .blank, let lastScreen else { return }
            screenStatus = .blank
            var blank: CVPixelBuffer?
            guard let pool = pixels.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &blank) == kCVReturnSuccess, let blank else {
                fail(Self.error("无法分配黑屏画面。"))
                return
            }
            let bounds = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(lastScreen), height: CVPixelBufferGetHeight(lastScreen))
            context.render(CIImage(color: .black), to: blank, bounds: bounds, colorSpace: colorSpace)
            self.lastScreen = blank
            append(blank, at: sample.presentationTimeStamp - skipped, state: .init())
        case .suspended, .stopped:
            screenStatus = status
        case .idle:
            keepAlive(at: sample.presentationTimeStamp - skipped)
        default:
            break
        }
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
        guard failure == nil, screenStatus == .started || screenStatus == .complete, let lastScreen, let lastTime, (time - lastTime).seconds > 60 else { return }
        append(lastScreen, at: time, state: pointer?.state ?? .init())
    }

    func appendScreen(_ buffer: CVPixelBuffer, at time: CMTime, placement: WindowPlacement? = nil) {
        guard !closing, failure == nil, pauseStart == nil else { return }
        let time = time - skipped
        if firstTime == nil {
            writer.startSession(atSourceTime: time)
            firstTime = time
        }
        if fillsCorners { CornerFill.fill(buffer, in: placement?.rect) }
        lastScreen = buffer
        self.placement = placement
        append(buffer, at: time, state: pointer?.state ?? .init())
    }

    func click(at point: CGPoint, released: Bool) {
        queue.async { [self] in
            guard !closing, pauseStart == nil, pointer != nil else { return }
            releaseClick?.cancel()
            if released {
                let work = DispatchWorkItem { [weak self] in self?.drawClick(nil) }
                releaseClick = work
                queue.asyncAfter(deadline: .now() + 0.16, execute: work)
            } else {
                drawClick(point)
            }
        }
    }

    func setOverlay(_ image: CIImage?) {
        queue.async { [self] in
            if pauseStart == nil { overlay = image } else { pausedOverlay = image }
            overlayVersion += 1
            flushOverlay()
        }
    }

    /// 桌面静止时没有新画面，要自己补一帧才能看到刚画的内容
    private func flushOverlay() {
        guard !closing, pauseStart == nil, failure == nil, overlayVersion != drawnVersion,
              screenStatus == .started || screenStatus == .complete, let lastScreen, let lastTime else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock()) - skipped, wait = (lastTime + frameInterval - now).seconds
        guard wait <= 0 else {
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.flushOverlay() }
            return
        }
        append(lastScreen, at: now, state: pointer?.state ?? .init())
    }

    private func drawClick(_ point: CGPoint?) {
        guard !closing, pauseStart == nil, failure == nil, let pointer else { return }
        pointer.update(point)
        guard screenStatus == .started || screenStatus == .complete,
              let lastScreen, let lastTime, lastPointer != pointer.state else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock()) - skipped
        if point != nil && lastPointer.position != nil && (now - lastTime).seconds < frameInterval.seconds { return }
        append(lastScreen, at: now, state: pointer.state)
    }

    private func append(_ buffer: CVPixelBuffer, at time: CMTime, state: RecordingPointer.State) {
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
        }
    }

    func finish(at stop: CMTime) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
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
