import AppKit
import AVFoundation
import os

/// 摄像头画面的来源：一个用来预览的图层，加上逐帧回调。测试时可以换成生成的画面。
protocol CameraFeed: AnyObject {
    var layer: CALayer { get }
    /// 在后台队列回调；时间与录屏同一个系统时钟
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)? { get set }
    func start()
    func stop()
}

final class DeviceCameraFeed: NSObject, CameraFeed, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let layer: CALayer
    /// 主线程设置，采集队列读取，要加锁
    private let handler = OSAllocatedUnfairLock<((CVPixelBuffer, CMTime) -> Void)?>(uncheckedState: nil)
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)? {
        get { handler.withLockUnchecked { $0 } }
        set { handler.withLockUnchecked { $0 = newValue } }
    }
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "snipgo.camera")

    init?(separate: Bool) {
        guard let device = Camera.selected, let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return nil }
        session.addInput(input)
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        // 和照镜子一样左右翻转，指向屏幕内容时方向才对
        if let connection = preview.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        layer = preview
        super.init()
        guard separate else { return }
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
    }

    func start() { queue.async { [session] in session.startRunning() } }
    func stop() { queue.async { [session] in session.stopRunning() } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = sample.imageBuffer else { return }
        var time = sample.presentationTimeStamp
        if let clock = session.synchronizationClock { time = CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock()) }
        onFrame?(buffer, time)
    }
}

/// 把摄像头画面单独写成一个视频，剪辑时再叠上去
final class CameraRecorder: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "snipgo.camera-writer")
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var first: CMTime?
    private var last: CMTime?
    private var pauseStart: CMTime?
    private var skipped = CMTime.zero
    private var resumeTime: CMTime?
    private var closing = false

    init(url: URL) { self.url = url }

    func pause(_ paused: Bool, at time: CMTime) {
        queue.async { [self] in
            if paused { pauseStart = time } else if let start = pauseStart { skipped = skipped + (time - start); pauseStart = nil; resumeTime = time }
        }
    }

    func append(_ buffer: CVPixelBuffer, at time: CMTime) {
        queue.async { [self] in
            // 暂停快结束时的画面，送到时已经继续了，扣掉暂停后会落到暂停之前
            guard !closing, pauseStart == nil, resumeTime.map({ time >= $0 }) ?? true else { return }
            let time = time - skipped
            guard last.map({ time > $0 }) ?? true else { return }
            if writer == nil { open(buffer, at: time) }
            guard writer?.status == .writing, let input, input.isReadyForMoreMediaData, adaptor?.append(buffer, withPresentationTime: time) == true else { return }
            last = time
        }
    }

    private func open(_ buffer: CVPixelBuffer, at time: CMTime) {
        let w = CVPixelBufferGetWidth(buffer) / 2 * 2, h = CVPixelBufferGetHeight(buffer) / 2 * 2
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { closing = true; return }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: w * h * 6]])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { closing = true; return }
        writer.add(input)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.startWriting() else { closing = true; return }
        writer.startSession(atSourceTime: time)
        self.writer = writer
        self.input = input
        first = time
    }

    /// 写完并返回第一帧的时间（系统时钟，已扣除暂停）；没有收到画面时返回 nil
    func finish() async -> CMTime? {
        await withCheckedContinuation { done in
            queue.async { [self] in
                closing = true
                guard let writer, let input, writer.status == .writing, last != nil else { done.resume(returning: nil); return }
                input.markAsFinished()
                writer.finishWriting { [first] in done.resume(returning: writer.status == .completed ? first : nil) }
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            closing = true
            if writer?.status == .writing { writer?.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
