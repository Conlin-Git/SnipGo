import AppKit
import AVFoundation

/// 正在写的录像。崩溃、断电或强制退出时来不及收尾，下次启动据此找回已经写好的部分。
@MainActor
final class RecordingDraft {
    private static let key = "recordingDrafts"
    static var paths: [String] {
        get { AppSettings.defaults.stringArray(forKey: key) ?? [] }
        set { if newValue.isEmpty { AppSettings.defaults.removeObject(forKey: key) } else { AppSettings.defaults.set(newValue, forKey: key) } }
    }

    private let url: URL
    private var lock: Int32

    /// 文件已经建好后调用。文件锁随进程结束自动放开，同时运行的另一个 SnipGo 看到锁还在，就知道这一段还在录。
    init(_ url: URL) {
        self.url = url
        lock = open(url.path, O_RDONLY | O_CLOEXEC)
        if lock >= 0 { flock(lock, LOCK_EX | LOCK_NB) }
        Self.paths = Self.paths.filter { $0 != url.path } + [url.path]
    }

    /// 录制结束。文件已经改名或删掉时不用再记；没能放到保存位置、还留在原处时，下次启动再试
    func close() {
        if lock >= 0 { Darwin.close(lock) }
        lock = -1   // 编号会给别的文件用，不能再关一次
        if !FileManager.default.fileExists(atPath: url.path) { Self.paths.removeAll { $0 == url.path } }
    }

    deinit { if lock >= 0 { Darwin.close(lock) } }

    /// 没有收尾或写到一半失败的录像，能不能当成正常视频用
    nonisolated static func isPlayable(_ url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds, duration > 0, (try? await asset.load(.isPlayable)) == true else { return false }
        return (try? await asset.loadTracks(withMediaType: .video).isEmpty) == false
    }

    /// 启动时找回上次没录完的录像，返回恢复出来的文件。只看记下的那几个路径，不扫描文件夹；打不开的留在原处，不删除。
    static func recover(to target: () -> URL = { ImageOutput.uniqueURL(ext: "mp4") }) async -> [URL] {
        var recovered: [URL] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else {
                // 所在的磁盘没接上时先留着
                if FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) { paths.removeAll { $0 == path } }
                continue
            }
            let lock = open(path, O_RDONLY | O_CLOEXEC)
            guard lock >= 0 else { continue }
            defer { Darwin.close(lock) }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { continue }   // 另一个 SnipGo 正在录，或这个磁盘不支持文件锁
            if await isPlayable(url) {
                let place = target()
                let moved = await Task.detached { (try? FileManager.default.moveItem(at: url, to: place)) != nil }.value
                guard moved else { continue }   // 下次再试
                recovered.append(place)
            }
            paths.removeAll { $0 == path }
        }
        return recovered
    }

    static func recoverOnLaunch() {
        guard !paths.isEmpty else { return }
        Task {
            let videos = await recover()
            guard !videos.isEmpty else { return }
            for video in videos { await RecentRecordings.add(video) }
            CopyToast.show("已找回上次没录完的录屏", near: NSEvent.mouseLocation)
            NSWorkspace.shared.activateFileViewerSelecting(videos)
        }
    }
}
