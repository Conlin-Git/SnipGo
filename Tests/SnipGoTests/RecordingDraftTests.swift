import AVFoundation
import XCTest
@testable import SnipGo

/// 录到一半断掉时能保住多少。复制一份正在写的文件，就相当于那一刻崩溃留下的样子。
@MainActor
final class RecordingDraftTests: XCTestCase {
    private var folder: URL!
    private var saved: [String] = []
    private var oldDirectory: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-draft-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        saved = RecordingDraft.paths
        RecordingDraft.paths = []
        oldDirectory = RecordingStore.directory
        RecordingStore.directory = folder.appending(path: "Projects")
    }

    override func tearDown() async throws {
        RecordingDraft.paths = saved
        RecordingStore.directory = oldDirectory
        try? FileManager.default.removeItem(at: folder)
    }

    private func tone(at seconds: Double) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!, pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        pcm.frameLength = 4800
        for channel in 0..<2 { for i in 0..<4800 { pcm.floatChannelData![channel][i] = Float(sin(2 * .pi * 440 * (seconds + Double(i) / 48_000)) * 0.4) } }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateWithPacketDescriptions(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription, sampleCount: 4800,
                                                        presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList)
        return try XCTUnwrap(sample)
    }

    /// 送入 seconds 秒的画面和声音；still 时只有第一帧画面。时间照 100 秒开始算，按 20 倍速送
    private func feed(_ recorder: RecordingWriter, seconds: Int, still: Bool = false) async throws {
        let frames = (0..<2).map { i in RecordingLayersTests.buffer(640, 360) { $0.setFillColor(CGColor(gray: i == 0 ? 0.9 : 0.6, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 640, height: 360)) } }
        for n in 0..<seconds * 10 {
            let time = 100 + Double(n) / 10, sound = try tone(at: time)
            recorder.queue.sync {
                if !still || n == 0 { recorder.appendScreen(frames[n % 2], at: CMTime(seconds: time, preferredTimescale: 60_000)) }
                recorder.appendAudio(sound, type: .audio)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(300))   // 等最后一段落盘
    }

    private func makeRecorder(_ url: URL) throws -> RecordingWriter {
        try RecordingWriter(url: url, width: 640, height: 360, fps: 30, color: .rec709, pointer: nil, systemAudio: true, microphone: false) { XCTFail($0.localizedDescription) }
    }

    private func boxes(_ url: URL) throws -> [String] {
        let data = try Data(contentsOf: url)
        var at = 0, names: [String] = []
        while at + 8 <= data.count {
            var size = data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            names.append(String(decoding: data[at + 4..<at + 8], as: UTF8.self))
            if size == 1 { size = data[at + 8..<at + 16].reduce(0) { $0 << 8 | Int($1) } }
            guard size > 0 else { break }
            at += size
        }
        return names
    }

    func testInterruptedRecordingCanStillBeUsed() async throws {
        let url = folder.appending(path: ".snipgo-a.mp4"), crashed = folder.appending(path: ".snipgo-crashed.mp4"), recorder = try makeRecorder(url)
        try await feed(recorder, seconds: 18)
        try FileManager.default.copyItem(at: url, to: crashed)
        try await recorder.finish(at: CMTime(value: 118, timescale: 1))

        // 正常结束的仍是普通 mp4，长度不变
        let parts = try boxes(url)
        XCTAssertFalse(parts.contains("moof"), "\(parts)")
        let whole = AVURLAsset(url: url), length = try await whole.load(.duration).seconds, tracks = try await whole.load(.tracks)
        XCTAssertEqual(length, 18, accuracy: 0.05)
        for track in tracks { let range = try await track.load(.timeRange); XCTAssertEqual(range.start.seconds, 0, accuracy: 0.001); XCTAssertEqual(range.duration.seconds, 18, accuracy: 0.05) }

        // 断掉的那份最多少最后几秒，并且能剪辑、导出和转 GIF
        let playable = await RecordingDraft.isPlayable(crashed)
        XCTAssertTrue(playable)
        let kept = try await AVURLAsset(url: crashed).load(.duration).seconds
        XCTAssertGreaterThanOrEqual(kept, 10)
        let package = try await RecordingStore.create(from: crashed, info: RecordingInfo(density: 1, rate: 30))
        var project = package.project
        XCTAssertEqual(project.length, kept, accuracy: 0.05)
        project.clips[0].start = 2
        project.titles = [.init(start: 0, end: 4)]
        let result = try await RecordingExporter.export(package, project: project, nextTo: folder.appending(path: "x.mp4")), exported = try await AVURLAsset(url: result).load(.duration).seconds
        XCTAssertEqual(exported, kept - 2, accuracy: 0.1)
        let audio = try await AVURLAsset(url: result).loadTracks(withMediaType: .audio).count
        XCTAssertEqual(audio, 1)
        try await GIFExporter.export(crashed, to: folder.appending(path: "x.gif"), maxWidth: 160, framesPerSecond: 10)
    }

    func testStillScreenIsAlsoWrittenRegularly() async throws {
        let url = folder.appending(path: ".snipgo-b.mp4"), crashed = folder.appending(path: ".snipgo-still.mp4"), recorder = try makeRecorder(url)
        try await feed(recorder, seconds: 150, still: true)
        try FileManager.default.copyItem(at: url, to: crashed)
        try await recorder.finish(at: CMTime(value: 250, timescale: 1))
        let playable = await RecordingDraft.isPlayable(crashed)
        XCTAssertTrue(playable, "画面一直不变，之前的声音也要保住")
        let kept = try await AVURLAsset(url: crashed).load(.duration).seconds, length = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertGreaterThan(kept, 80)
        XCTAssertEqual(length, 150, accuracy: 0.05)
    }

    func testShortStillRecordingGetsNoExtraFrames() async throws {
        let url = folder.appending(path: ".snipgo-c.mp4"), recorder = try makeRecorder(url)
        try await feed(recorder, seconds: 50, still: true)
        try await recorder.finish(at: CMTime(value: 150, timescale: 1))
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .video)[0], outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var count = 0
        while let sample = output.copyNextSampleBuffer() { count += sample.numSamples }
        XCTAssertEqual(count, 2, "只有开头一帧和结尾补的一帧，与以前相同")
    }

    func testUnfinishedRecordingIsRecoveredOnce() async throws {
        let url = folder.appending(path: ".snipgo-d.mp4"), crashed = folder.appending(path: ".snipgo-e.mp4"), recorder = try makeRecorder(url)
        try await feed(recorder, seconds: 12)
        try FileManager.default.copyItem(at: url, to: crashed)
        try await recorder.finish(at: CMTime(value: 112, timescale: 1))
        let broken = folder.appending(path: ".snipgo-f.mp4"), away = "/Volumes/没有接上的磁盘/.snipgo-g.mp4", bystander = folder.appending(path: ".snipgo-别人的.mp4")
        try Data(repeating: 7, count: 5000).write(to: broken)
        try FileManager.default.copyItem(at: crashed, to: bystander)
        RecordingDraft.paths = [crashed.path, broken.path, folder.appending(path: ".snipgo-没有了.mp4").path, away]
        var n = 0
        func target() -> URL { n += 1; return folder.appending(path: "找回\(n).mp4") }
        let found = await RecordingDraft.recover(to: target)
        XCTAssertEqual(found.map(\.lastPathComponent), ["找回1.mp4"])
        let playable = await RecordingDraft.isPlayable(found[0])
        XCTAssertTrue(playable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: crashed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path), "打不开的留在原处")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bystander.path), "没有记下的文件不去碰")
        XCTAssertEqual(RecordingDraft.paths, [away], "磁盘没接上的先记着")
        let again = await RecordingDraft.recover(to: target)
        XCTAssertEqual(again, [])
    }

    func testRecordingInProgressIsLeftAlone() async throws {
        let url = folder.appending(path: ".snipgo-h.mp4"), recorder = try makeRecorder(url), draft = RecordingDraft(url)
        XCTAssertEqual(RecordingDraft.paths, [url.path])
        try await feed(recorder, seconds: 12)
        // 独立版和音羽里的版本可能同时运行：另一个启动时，正在录的不能动
        let found = await RecordingDraft.recover(to: { XCTFail("不该动它"); return url })
        XCTAssertEqual(found, [])
        XCTAssertEqual(RecordingDraft.paths, [url.path])
        try await recorder.finish(at: CMTime(value: 112, timescale: 1))
        // 正常结束：改名后不再记着
        try FileManager.default.moveItem(at: url, to: folder.appending(path: "录屏.mp4"))
        draft.close()
        XCTAssertEqual(RecordingDraft.paths, [])
        // 没能放到保存位置、还留在原处的，下次启动再试
        let left = folder.appending(path: ".snipgo-i.mp4")
        try FileManager.default.copyItem(at: folder.appending(path: "录屏.mp4"), to: left)
        RecordingDraft(left).close()
        XCTAssertEqual(RecordingDraft.paths, [left.path])
        let later = await RecordingDraft.recover(to: { folder.appending(path: "找回.mp4") })
        XCTAssertEqual(later.count, 1)
        XCTAssertEqual(RecordingDraft.paths, [])
    }

    /// 关两次时，不能把后来拿到同一个编号的文件关掉；忘了关的在释放时放开
    func testClosingTwiceLeavesOtherFilesAlone() throws {
        let url = folder.appending(path: ".snipgo-c.mp4"), other = folder.appending(path: "other")
        try Data([1]).write(to: url)
        try Data([2]).write(to: other)
        let draft = RecordingDraft(url)
        draft.close()
        let files = (0..<8).map { _ in open(other.path, O_RDONLY) }
        defer { files.forEach { close($0) } }
        draft.close()
        XCTAssertTrue(files.allSatisfy { fcntl($0, F_GETFD) != -1 })
        var forgotten: RecordingDraft? = RecordingDraft(url)
        let blocked = open(url.path, O_RDONLY)
        defer { close(blocked) }
        XCTAssertNotNil(forgotten)
        XCTAssertNotEqual(flock(blocked, LOCK_EX | LOCK_NB), 0)
        forgotten = nil
        XCTAssertEqual(flock(blocked, LOCK_EX | LOCK_NB), 0)
    }
}
