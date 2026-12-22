import XCTest
@testable import SnipGo

final class RecordingProjectTests: XCTestCase {
    func testTimeMappingFollowsCutsOrderAndSpeed() {
        var project = RecordingProject(length: 10)
        XCTAssertTrue(project.isUntouched)
        XCTAssertTrue(project.split(at: 4))
        XCTAssertTrue(project.split(at: 6))
        XCTAssertFalse(project.isUntouched)
        project.removeClip(project.clips[1].id)              // 0–4、6–10
        XCTAssertEqual(project.duration, 8, accuracy: 0.0001)
        XCTAssertEqual(project.locate(5).source, 7, accuracy: 0.0001)
        project.moveClip(project.clips[1].id, to: 0)         // 6–10、0–4
        XCTAssertEqual(project.locate(1).source, 7, accuracy: 0.0001)
        project.clips[0].speed = 2                           // 6–10 两倍速，占 2 秒
        XCTAssertEqual(project.duration, 6, accuracy: 0.0001)
        XCTAssertEqual(project.locate(1).source, 8, accuracy: 0.0001)
        XCTAssertEqual(project.locate(3).source, 1, accuracy: 0.0001)
        XCTAssertEqual(project.locate(99).source, 4, accuracy: 0.0001, "超出末尾停在最后一帧")
        let places = project.places(from: 3, to: 7)          // 跨过被删掉的 4–6
        XCTAssertEqual(places.map(\.clip), [0, 1])
        XCTAssertEqual(places[0].start, 0, accuracy: 0.0001)
        XCTAssertEqual(places[0].end, 0.5, accuracy: 0.0001)
        XCTAssertEqual(places[1].start, 5, accuracy: 0.0001)
        XCTAssertEqual(places[1].end, 6, accuracy: 0.0001)
    }

    func testEditsStayValid() {
        var project = RecordingProject(length: 5)
        XCTAssertFalse(project.split(at: 0.02), "离边缘太近不切")
        XCTAssertFalse(project.removeClip(project.clips[0].id), "至少留一个片段")
        let id = project.clips[0].id
        project.trimClip(id, start: 9)
        XCTAssertGreaterThan(project.clips[0].duration, 0.09)
        project.trimClip(id, start: -3, end: 30)
        XCTAssertEqual([project.clips[0].start, project.clips[0].end], [0, 5], "可以把剪掉的拖回来，但不超出录像")
    }

    func testZoomsNeverOverlap() throws {
        var project = RecordingProject(length: 10)
        let first = try XCTUnwrap(project.addZoom(at: 3)), second = try XCTUnwrap(project.addZoom(at: 6))
        XCTAssertNil(project.addZoom(at: 3.2), "已有缩放的地方不重复添加")
        project.setZoom(first, start: 1, end: 9)
        for (a, b) in zip(project.zooms, project.zooms.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start + 0.0001) }
        project.setZoom(second, start: 0, end: 20)
        XCTAssertEqual(project.zooms.last?.end ?? 0, 10, accuracy: 0.0001)
        for (a, b) in zip(project.zooms, project.zooms.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start + 0.0001) }
        XCTAssertTrue(project.zooms.allSatisfy { $0.end - $0.start >= 0.39 })
    }

    func testCaptionsBreakAtPausesAndLength() {
        func words(_ text: String, from start: Double, step: Double = 0.2) -> [CaptionMaker.Word] {
            text.enumerated().map { .init(start: start + Double($0.offset) * step, end: start + Double($0.offset + 1) * step, text: String($0.element)) }
        }
        let captions = CaptionMaker.group(words("先打开设置。", from: 0) + words("然后点击保存", from: 1.3) + words("最后关闭", from: 6))
        XCTAssertEqual(captions.map(\.text), ["先打开设置", "然后点击保存", "最后关闭"])
        let long = CaptionMaker.group(words(String(repeating: "字", count: 50), from: 0))
        XCTAssertEqual(long.count, 3)
        XCTAssertTrue(long.allSatisfy { $0.text.count <= 21 })
        for (a, b) in zip(long, long.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start + 0.0001) }
        // 真实的识别结果：首尾相接，停顿算在下一个字里，逗号前带空格
        var time = 1.0
        let spoken = "大家好，今天介绍怎样设置截图工具首先打开偏好设置，然后选择存储位置最后点击保存就完成了。".map { c -> CaptionMaker.Word in
            defer { time += 0.18 }
            return .init(start: c == "大" ? 0 : time, end: time + 0.18, text: c == "，" ? " ，" : String(c))
        }
        let real = CaptionMaker.group(spoken)
        XCTAssertGreaterThan(real[0].start, 0.6, "开头的静音不算进字幕")
        XCTAssertEqual(real.map(\.text).joined(), "大家好今天介绍怎样设置截图工具首先打开偏好设置然后选择存储位置最后点击保存就完成了")
        XCTAssertFalse(real.contains { $0.text.first?.isPunctuation == true || $0.text.contains(" ") })
        XCTAssertFalse(zip(real, real.dropFirst()).contains { $0.text.hasSuffix("偏") || $0.text.hasSuffix("存") || $1.text.hasPrefix("好设置") }, "不拆开词语")
        let english = CaptionMaker.group([.init(start: 0, end: 0.3, text: "Hello"), .init(start: 0.3, end: 0.6, text: "world"), .init(start: 0.6, end: 0.7, text: ".")])
        XCTAssertEqual(english.map(\.text), ["Hello world."])
    }

    /// macOS 15 的语音识别接口没法在这里实跑，只验证取消和交回结果的规则
    func testCancellingSpeechRecognitionEndsAtOnce() async {
        func run(_ job: CaptionMaker.SpeechJob, _ begin: @escaping () -> () -> Void) async throws -> [CaptionMaker.Word] {
            try await withTaskCancellationHandler { try await withCheckedThrowingContinuation { job.start($0, begin) } } onCancel: { job.cancel() }
        }
        let word = CaptionMaker.Word(start: 0, end: 1, text: "好")
        // 正常识别完；多余的回调不会再交回一次
        let normal = CaptionMaker.SpeechJob()
        let words = try? await run(normal) {
            DispatchQueue.global().async { normal.finish(.success([word])); normal.finish(.failure(CocoaError(.fileReadUnknown))) }
            return {}
        }
        XCTAssertEqual(words, [word])
        // 识别要很久，中途取消
        let slow = CaptionMaker.SpeechJob(), stopped = expectation(description: "停止识别"), start = Date()
        let task = Task { try await run(slow) { { stopped.fulfill() } } }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do { _ = try await task.value; XCTFail("应当取消") } catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        slow.finish(.success([word]))   // 晚到的结果
        // 还没开始就取消
        let early = CaptionMaker.SpeechJob()
        early.cancel()
        do { _ = try await run(early) { XCTFail("不该开始"); return {} }; XCTFail("应当取消") } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testSRTFollowsTheEditedTimeline() {
        var project = RecordingProject(length: 10)
        project.captions = [.init(start: 1, end: 2, text: "开头"), .init(start: 4.5, end: 5.5, text: "剪掉"), .init(start: 7, end: 8, text: "结尾")]
        project.split(at: 4)
        project.split(at: 6)
        project.removeClip(project.clips[1].id)
        project.clips[1].speed = 2
        XCTAssertEqual(CaptionMaker.srt(project), "1\n00:00:01,000 --> 00:00:02,000\n开头\n\n2\n00:00:04,500 --> 00:00:05,000\n结尾\n")
    }

    func testCursorPathSmoothsButHitsClicks() throws {
        // 来回抖动的直线
        let samples = (0...120).map { i in CursorTrack.Sample(time: Double(i) / 60, x: Double(i) / 120, y: 0.5 + (i % 2 == 0 ? 0.02 : -0.02), image: 0) }
        let click = RecordedClick(time: 1, point: CGPoint(x: 0.5, y: 0.52))
        let smooth = CursorPath(CursorTrack(samples: samples), smooth: true, clicks: [click]), raw = CursorPath(CursorTrack(samples: samples), smooth: false, clicks: [])
        XCTAssertLessThan(abs(try XCTUnwrap(smooth.position(at: 0.5)).y - 0.5), 0.004, "抖动被抹平")
        XCTAssertEqual(try XCTUnwrap(raw.position(at: 0.5)).y, 0.52, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(smooth.position(at: 1)).y, 0.52, accuracy: 0.002, "点击那一刻落在真实位置")
        XCTAssertNil(CursorPath(CursorTrack(), smooth: true, clicks: []).position(at: 1))
    }

    func testCursorTrackStartsWithTheVideo() {
        let track = CursorTrack(samples: [.init(time: 100, x: 0, y: 0, image: 0), .init(time: 100.5, x: 0.1, y: 0, image: 0), .init(time: 101.5, x: 0.2, y: 0, image: 1)]).starting(at: 101)
        XCTAssertEqual(track.samples.map(\.time), [0, 0.5])
        XCTAssertEqual(track.samples.map(\.x), [0.1, 0.2])
    }
}
