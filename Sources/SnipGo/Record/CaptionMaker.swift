import AVFoundation
import NaturalLanguage
import Speech
import SnipCore

/// 离线语音识别生成字幕。录音不会离开本机：没有离线模型时直接报错，不改用联网识别。
enum CaptionMaker {
    struct Word: Equatable, Sendable {
        var start: Double
        var end: Double
        var text: String
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static let languages: [(title: String, id: String)] = [("中文", "zh-CN"), ("英文", "en-US"), ("日文", "ja-JP"), ("韩文", "ko-KR"), ("粤语", "yue-CN")]

    static var defaultLanguage: String {
        let code = Locale.preferredLanguages.first ?? "zh-CN"
        return languages.first { code.prefix(2) == $0.id.prefix(2) }?.id ?? "zh-CN"
    }

    /// microphone：麦克风所在的音轨，有的话只听这一条，不受系统声音干扰
    static func make(from video: URL, microphone: Int? = nil, language: String, status: @escaping @Sendable (String) -> Void = { _ in }) async throws -> [RecordingProject.Caption] {
        let asset = AVURLAsset(url: video)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else { throw Failure("这段录屏没有声音。") }
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("snipgo-caption-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: audio) }
        var input: AVAsset = asset
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        if let microphone, tracks.count > 1, tracks.indices.contains(microphone) {
            let only = AVMutableComposition(), track = tracks[microphone], range = try await track.load(.timeRange)
            try only.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?.insertTimeRange(range, of: track, at: range.start)
            input = only
        }
        guard let session = AVAssetExportSession(asset: input, presetName: AVAssetExportPresetAppleM4A) else { throw Failure("无法读取声音。") }
        try await session.export(to: audio, as: .m4a)
        let words = try await transcribe(audio, language: language, status: status)
        let length = try await asset.load(.duration).seconds
        let captions = group(words).map { RecordingProject.Caption(start: $0.start, end: min($0.end, length), text: $0.text) }.filter { $0.end > $0.start }
        guard !captions.isEmpty else { throw Failure("没有听到说话声。") }
        return captions
    }

    private static func transcribe(_ audio: URL, language: String, status: @escaping @Sendable (String) -> Void) async throws -> [Word] {
        #if compiler(>=6.2)
        if #available(macOS 26, *), SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) {
            let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                status("正在下载语音模型…")
                try await request.downloadAndInstall()
            }
            status("正在识别语音…")
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            async let words = collect(transcriber)
            let file = try AVAudioFile(forReading: audio)
            if let last = try await analyzer.analyzeSequence(from: file) { try await analyzer.finalizeAndFinish(through: last) }
            else { await analyzer.cancelAndFinishNow() }
            return try await words
        }
        #endif
        status("正在识别语音…")
        return try await classic(audio, language: language)
    }

    #if compiler(>=6.2)
    @available(macOS 26, *)
    private static func collect(_ transcriber: SpeechTranscriber) async throws -> [Word] {
        var words: [Word] = []
        for try await result in transcriber.results {
            for run in result.text.runs {
                let text = String(result.text[run.range].characters)
                guard let range = run.audioTimeRange, !text.isEmpty else {
                    if !words.isEmpty { words[words.count - 1].text += text }   // 标点没有自己的时间
                    continue
                }
                words.append(Word(start: range.start.seconds, end: range.end.seconds, text: text))
            }
        }
        return words
    }
    #endif

    /// macOS 15 的接口
    private static func classic(_ audio: URL, language: String) async throws -> [Word] {
        let allowed = await withCheckedContinuation { done in SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) } }
        guard allowed else { throw Failure("请在系统设置 › 隐私与安全性 › 语音识别 中允许 SnipGo。") }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)), recognizer.supportsOnDeviceRecognition else {
            throw Failure("这台 Mac 还没有这种语言的离线语音模型。请在系统设置 › 键盘 › 听写 中添加该语言后再试。")
        }
        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let job = SpeechJob()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                job.start(done) {
                    let task = recognizer.recognitionTask(with: request) { result, error in
                        if let result, result.isFinal {
                            job.finish(.success(result.bestTranscription.segments.map { Word(start: $0.timestamp, end: $0.timestamp + $0.duration, text: $0.substring) }))
                        } else if let error { job.finish(.failure(error)) }
                    }
                    return { [recognizer] in withExtendedLifetime(recognizer) { task.cancel() } }
                }
            }
        } onCancel: { job.cancel() }
    }

    /// 只交回一次结果。取消时马上结束等待，晚到的识别结果不再理会。
    final class SpeechJob: @unchecked Sendable {
        private let lock = NSLock()
        private var done: CheckedContinuation<[Word], Error>?
        private var stop: (() -> Void)?
        private var cancelled = false

        /// begin 开始识别并返回停止的办法
        func start(_ done: CheckedContinuation<[Word], Error>, _ begin: () -> () -> Void) {
            guard lock.withLock({ if !cancelled { self.done = done }; return !cancelled }) else { done.resume(throwing: CancellationError()); return }
            let stop = begin()
            if lock.withLock({ if !cancelled { self.stop = stop }; return cancelled }) { stop() }
        }

        func finish(_ result: Result<[Word], Error>) {
            let done = lock.withLock { defer { self.done = nil; stop = nil }; return self.done }
            done?.resume(with: result)
        }

        func cancel() {
            lock.withLock { cancelled = true; return stop }?()
            finish(.failure(CancellationError()))
        }
    }

    // MARK: 分句

    /// 把词连成一行行字幕：句末、明显停顿处换行；太长时优先断在逗号，其次断在词与词之间。
    /// 宽度按半角算，中文一行约 18 字，英文约 42 个字母。
    static func group(_ words: [Word], width: Int = 42) -> [RecordingProject.Caption] {
        let comma = Set("，、；：,;:"), stop = Set("。！？!?")
        var tokens: [Word] = []
        for word in words {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if text.allSatisfy(\.isPunctuation), !tokens.isEmpty { tokens[tokens.count - 1].text += text; continue }   // 标点跟着前一个词
            // 识别结果首尾相接，停顿会算进下一个词；一个词拖得太长时去掉前面的停顿
            let longest = 0.35 * Double(max(1, TextLayout.visualLength(text) / 2)) + 0.1
            tokens.append(Word(start: max(word.start, word.end - longest), end: word.end, text: text))
        }
        func join(_ part: ArraySlice<Word>) -> String {
            part.reduce(into: "") { line, word in
                let tight = line.isEmpty || TextLayout.visualLength(String(line.last!)) == 2 || TextLayout.visualLength(String(word.text.first!)) == 2
                line += tight ? word.text : " " + word.text
            }
        }
        var result: [RecordingProject.Caption] = []
        func flush(_ part: ArraySlice<Word>) {
            guard let first = part.first, let last = part.last else { return }
            var text = join(part)
            while let tail = text.last, "，。、,".contains(tail) { text.removeLast() }   // 字幕行尾不留逗号和句号
            if !text.isEmpty { result.append(.init(start: first.start, end: last.end, text: text)) }
        }
        var line: ArraySlice<Word> = []
        for word in tokens {
            if let last = line.last, word.start - last.end >= 0.7 || stop.contains(last.text.last!) || (last.text.hasSuffix(".") && word.text.first!.isUppercase) {
                flush(line)
                line = []
            }
            line.append(word)
            guard TextLayout.visualLength(join(line)) > width, line.count > 1 else { continue }
            let at = line.dropLast().lastIndex { comma.contains($0.text.last!) }.map { $0 + 1 } ?? wordBreak(line.map(\.text)).map { line.startIndex + $0 } ?? line.endIndex - 1
            flush(line[..<at])
            line = ArraySlice(line[at...])
        }
        flush(line)
        for i in result.indices {
            // 太短的字幕一闪而过，尽量多留一会儿，但不盖住下一句
            let next = i + 1 < result.count ? result[i + 1].start : .infinity
            result[i].end = min(max(result[i].end, result[i].start + 1), next)
        }
        return result.filter { $0.end > $0.start }
    }

    /// 中文逐字识别时，找最后一个不拆开词语的位置
    private static func wordBreak(_ parts: [String]) -> Int? {
        let text = parts.joined(), tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var ends = Set<Int>()
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in ends.insert(text.distance(from: text.startIndex, to: range.upperBound)); return true }
        var length = 0, best: Int?
        for (i, part) in parts.dropLast().enumerated() { length += part.count; if ends.contains(length) { best = i + 1 } }
        return best
    }

    static func exportSRT(_ project: RecordingProject, nextTo video: URL) throws -> URL {
        let text = srt(project)
        guard !text.isEmpty else { throw RecordingWriter.error("当前剪辑范围内没有可导出的字幕。") }
        let target = video.deletingPathExtension().appendingPathExtension("srt")
        let draft = target.deletingLastPathComponent().appendingPathComponent(".snipgo-\(UUID().uuidString).srt")
        try Data(text.utf8).write(to: draft, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: draft) }
        return try RecordingExporter.publish(draft, to: target)
    }

    /// 按成片时间导出 SRT；被剪掉的字幕不会出现
    static func srt(_ project: RecordingProject) -> String {
        func stamp(_ t: Double) -> String {
            let ms = Int((max(0, t) * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        var items: [(Double, Double, String)] = []
        for caption in project.captions where !caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 同一句字幕被切开后若在成片中仍连续，先拼起来，避免变速后各段都被当作闪烁的短字幕丢掉。
            var spans: [(start: Double, end: Double)] = []
            for place in project.places(from: caption.start, to: caption.end) {
                if let last = spans.last, abs(last.end - place.start) < 0.0005 {
                    spans[spans.count - 1].end = place.end
                } else { spans.append((place.start, place.end)) }
            }
            for span in spans where span.end - span.start > 0.05 { items.append((span.start, span.end, caption.text)) }
        }
        items.sort { $0.0 < $1.0 }
        return items.enumerated().map { "\($0 + 1)\n\(stamp($1.0)) --> \(stamp($1.1))\n\($1.2)\n" }.joined(separator: "\n")
    }
}
