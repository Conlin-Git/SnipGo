import AppKit
import AVFoundation

/// 录过的视频和 GIF。文件仍在用户的保存位置，这里只记下是哪些文件，移动或改名后也能找到。
struct RecentRecording: Codable, Equatable {
    var bookmark: Data
    var time: Date
    /// 秒；GIF 为循环一次的时长
    var duration: Double
    var width: Int
    var height: Int

    /// 文件现在的位置；已删除或在废纸篓里时为 nil
    var url: URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale),
              !url.pathComponents.contains(".Trash"), !url.pathComponents.contains(".Trashes"),
              RecordingBookmark.matches(bookmark, at: url, recordedAt: time, resolvedStale: stale) else { return nil }
        return url
    }
}

@MainActor
enum RecentRecordings {
    static let maximum = 50
    private static var generation: UInt = 0
    static var file: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SnipGo/recordings.json")
    }()

    /// 最近的在前，已经找不到的不列出
    static func all() -> [(item: RecentRecording, url: URL)] {
        load().compactMap { item in item.url.map { (item, $0) } }
    }

    private static func load() -> [RecentRecording] {
        (try? JSONDecoder().decode([RecentRecording].self, from: Data(contentsOf: file))) ?? []
    }

    private static func store(_ list: [RecentRecording]) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(Array(list.prefix(maximum))).write(to: file, options: .atomic)
    }

    /// 录制或存储完成时先记下批次，防止排队期间被清空。
    @discardableResult
    static func enqueue(_ url: URL) -> Task<Void, Never> {
        let batch = generation
        return Task {
            guard batch == generation else { return }
            await add(url)
        }
    }

    /// 录完、导出 GIF 或存储剪辑后记下；同一个文件只留一条
    static func add(_ url: URL) async {
        let batch = generation
        guard let bookmark = try? RecordingBookmark.make(url), let info = await describe(url),
              batch == generation, RecordingBookmark.matches(bookmark, at: url, recordedAt: nil) else { return }
        let path = url.standardizedFileURL.path
        let item = RecentRecording(bookmark: bookmark, time: Date(), duration: info.duration, width: info.width, height: info.height)
        store([item] + load().filter { other in other.url.map { $0.standardizedFileURL.path != path } ?? false })
        RecentCaptures.shared.recordingsChanged()
    }

    static func remove(_ url: URL) { store(load().filter { $0.url?.standardizedFileURL != url.standardizedFileURL }) }
    static func clear() {
        generation &+= 1
        store([])
    }

    /// 不在主线程上做：GIF 要逐帧读出停留时间
    nonisolated static func describe(_ url: URL) async -> (duration: Double, width: Int, height: Int)? {
        if url.pathExtension.lowercased() == "gif" {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let first = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            let duration = (0..<CGImageSourceGetCount(source)).reduce(0.0) { total, i in
                let info = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any], gif = info?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                return total + (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0)
            }
            return (duration, first.width, first.height)
        }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first, let natural = try? await track.load(.naturalSize),
              let duration = try? await asset.load(.duration).seconds else { return nil }
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let size = CGRect(origin: .zero, size: natural).applying(transform).size
        guard let width = Int(exactly: size.width.rounded()), let height = Int(exactly: size.height.rounded()) else { return nil }
        return (duration, width, height)
    }

    nonisolated static func thumbnail(_ url: URL) async -> CGImage? {
        if url.pathExtension.lowercased() == "gif" {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 200] as CFDictionary)
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.maximumSize = CGSize(width: 200, height: 200)
        generator.appliesPreferredTrackTransform = true
        return try? await generator.image(at: CMTime(value: 1, timescale: 2)).image
    }
}
