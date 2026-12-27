import AVFoundation
import Foundation

/// 一段录屏的剪辑工程：原录像、录制信息和剪辑方案放在一个文件夹里，存过之后还能接着改
struct RecordingPackage: Sendable {
    let id: UUID
    let folder: URL
    var source: URL { folder.appendingPathComponent("source.mp4") }
    var camera: URL { folder.appendingPathComponent("camera.mp4") }
    /// 摄像头画面和它的开始时间
    var cameraAsset: (asset: AVAsset, offset: Double)? { info.camera.map { (AVURLAsset(url: camera), $0) } }
    var info: RecordingInfo
    var project: RecordingProject
    /// 视频文件里已经包含的方案；nil 表示还没合成过
    var rendered: RecordingProject?
}

/// 工程存在「应用支持」里，成片用扩展属性记住对应的工程，改名或移动后仍能找到
enum RecordingStore {
    static var directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SnipGo/Projects", isDirectory: true)
    }()
    private static let attribute = "local.snipgo.project"
    private static let ownerKeys: Set<URLResourceKey> = [.volumeSupportsPersistentIDsKey, .volumeUUIDStringKey, .fileIdentifierKey]

    /// 由录像新建工程。同一磁盘上复制不占额外空间（APFS 克隆），成片改动后才各占一份。
    static func create(from video: URL, camera: URL? = nil, info: RecordingInfo, edit: (inout RecordingProject) -> Void = { _ in }) async throws -> RecordingPackage {
        let length = try await AVURLAsset(url: video).load(.duration).seconds
        guard length > 0 else { throw RecordingWriter.error("视频内容为空。") }
        let id = UUID(), folder = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var project = RecordingProject(length: length)
        edit(&project)
        let package = RecordingPackage(id: id, folder: folder, info: info, project: project, rendered: info.needsRendering ? nil : project)
        do {
            try FileManager.default.copyItem(at: video, to: package.source)
            if let camera, info.camera != nil { try FileManager.default.copyItem(at: camera, to: package.camera) }
            try JSONEncoder().encode(info).write(to: folder.appendingPathComponent("info.json"), options: .atomic)
            try save(package)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return package
    }

    static func save(_ package: RecordingPackage) throws {
        try JSONEncoder().encode(package.project).write(to: package.folder.appendingPathComponent("project.json"), options: .atomic)
        if let rendered = package.rendered { try JSONEncoder().encode(rendered).write(to: package.folder.appendingPathComponent("rendered.json"), options: .atomic) }
    }

    static func load(_ id: UUID) -> RecordingPackage? {
        let folder = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        guard let info = try? JSONDecoder().decode(RecordingInfo.self, from: Data(contentsOf: folder.appendingPathComponent("info.json"))),
              let project = try? JSONDecoder().decode(RecordingProject.self, from: Data(contentsOf: folder.appendingPathComponent("project.json"))),
              !project.clips.isEmpty else { return nil }
        let rendered = try? JSONDecoder().decode(RecordingProject.self, from: Data(contentsOf: folder.appendingPathComponent("rendered.json")))
        let package = RecordingPackage(id: id, folder: folder, info: info, project: project, rendered: rendered)
        return FileManager.default.fileExists(atPath: package.source.path) ? package : nil
    }

    /// 拷贝文件时扩展属性也会被复制。书签只在本机工程内保存，用它区分改名与副本。
    private static func linkedID(_ video: URL, allowLegacy: Bool = true) -> UUID? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = getxattr(video.path, attribute, &buffer, buffer.count, 0, 0)
        guard count > 0, let id = UUID(uuidString: String(decoding: buffer[..<count], as: UTF8.self)) else { return nil }
        let owner = directory.appendingPathComponent(id.uuidString).appendingPathComponent("owner.bookmark")
        // 旧工程还没有书签。已有书签却找不到原件时，不能把副本认作原件，带出未导出的内容。
        let data: Data
        do { data = try Data(contentsOf: owner) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return allowLegacy ? id : nil }
        catch { return nil }
        // fileResourceIdentifier 可能在重启后改变。只在支持持久编号的卷上跨会话比较卷 UUID 和文件编号。
        let url = URL(fileURLWithPath: video.path)
        if let saved = URL.resourceValues(forKeys: ownerKeys, fromBookmarkData: data),
           saved.volumeSupportsPersistentIDs == true, let volume = saved.volumeUUIDString, let file = saved.fileIdentifier {
            guard let current = try? url.resourceValues(forKeys: ownerKeys), current.volumeSupportsPersistentIDs == true,
                  current.volumeUUIDString == volume, current.fileIdentifier == file else { return nil }
            return id
        }
        // 旧版书签或没有持久编号的卷只比较本次解析的标识。过期后仍指向原路径，可能是同名副本。
        var stale = false
        guard let original = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale),
              let current = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
              let identity = try? original.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
              identity.isEqual(current) else { return nil }
        if stale {
            guard let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data)?.path,
                  URL(fileURLWithPath: path).standardizedFileURL != original.standardizedFileURL else { return nil }
        }
        return id
    }

    static func package(for video: URL) -> RecordingPackage? { linkedID(video).flatMap(load) }

    /// 旧工程首次打开时会补书签，覆盖文件前则必须能核实归属。
    static func owns(_ video: URL, project id: UUID) -> Bool { linkedID(video, allowLegacy: false) == id }

    /// 搜索字幕不需要读取完整鼠标轨迹和上次渲染方案。
    static func captions(for video: URL) -> String {
        guard let id = linkedID(video) else { return "" }
        let folder = directory.appendingPathComponent(id.uuidString)
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("source.mp4").path),
              let data = try? Data(contentsOf: folder.appendingPathComponent("project.json")),
              let project = try? JSONDecoder().decode(RecordingProject.self, from: data) else { return "" }
        return project.captions.map(\.text).joined(separator: "\n")
    }

    /// 在非主线程读取工程，旧工程第一次打开时补上归属。副本只使用它实际包含的画面。
    static func forEditing(_ video: URL, info: RecordingInfo) async throws -> RecordingPackage {
        if let existing = package(for: video) {
            let owner = existing.folder.appendingPathComponent("owner.bookmark")
            rememberOwner(video, in: owner)
            return existing
        }
        let created = try await create(from: video, info: info)
        link(video, to: created.id)
        return created
    }

    private static func rememberOwner(_ video: URL, in file: URL) {
        guard let data = try? URL(fileURLWithPath: video.path).bookmarkData(options: [], includingResourceValuesForKeys: ownerKeys, relativeTo: nil) else { return }
        try? data.write(to: file, options: .atomic)
    }

    static func link(_ video: URL, to id: UUID) {
        let value = Array(id.uuidString.utf8)
        if setxattr(video.path, attribute, value, value.count, 0, 0) == 0 {
            rememberOwner(video, in: directory.appendingPathComponent(id.uuidString).appendingPathComponent("owner.bookmark"))
        }
    }

    /// 只留最近用过的若干个工程
    static func cleanUp(keeping limit: Int, except open: Set<UUID> = []) {
        let files = FileManager.default
        guard let folders = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let dated = folders.filter { UUID(uuidString: $0.lastPathComponent) != nil }.map { folder -> (URL, Date) in
            let file = folder.appendingPathComponent("project.json")
            return (folder, (try? files.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (folder, _) in dated.dropFirst(max(0, limit)) where !open.contains(UUID(uuidString: folder.lastPathComponent)!) { try? files.removeItem(at: folder) }
    }
}

enum RecordingExporter {
    static var hevcPreset = AVAssetExportPresetHEVCHighestQuality

    /// 导出成片到 target 同目录的临时文件。没有任何改动时直接复制；否则重新编码，剪掉的画面不会留在文件里。
    /// full 为 false 时只供转成 GIF，不必保留录制的帧率。
    static func export(_ package: RecordingPackage, project: RecordingProject? = nil, nextTo target: URL, full: Bool = true,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let project = project ?? package.project
        let draft = target.deletingLastPathComponent().appendingPathComponent(".snipgo-\(UUID().uuidString).mp4")
        let asset = AVURLAsset(url: package.source)
        if project.isUntouched, !package.info.needsRendering, try await asset.loadTracks(withMediaType: .audio).count < 2 {
            try FileManager.default.copyItem(at: package.source, to: draft)
            return draft
        }
        let camera = package.cameraAsset
        let timeline = try await RecordingCompositor.timeline(asset, camera: camera, project: project)
        func write(_ output: RecordingCompositor.Output?) async throws {
            guard let session = AVAssetExportSession(asset: timeline, presetName: output?.hevc == true ? hevcPreset : AVAssetExportPresetHighestQuality) else { throw RecordingWriter.error("无法导出视频。") }
            session.videoComposition = try await RecordingCompositor.effects(for: timeline, project: project, info: package.info, output: output)
            session.audioMix = try await RecordingCompositor.mix(for: timeline, project: project)
            session.audioTimePitchAlgorithm = .spectral   // 变速不变调
            session.shouldOptimizeForNetworkUse = true
            let monitor = Task {
                for await state in session.states(updateInterval: 0.2) {
                    if case .exporting(let value) = state { progress(value.fractionCompleted) }
                }
            }
            defer { monitor.cancel(); withExtendedLifetime((asset, camera?.asset)) {} }
            do { try await session.export(to: draft, as: .mp4) } catch {
                try? FileManager.default.removeItem(at: draft)
                throw error
            }
        }
        let output = full ? try await RecordingCompositor.output(for: timeline, project: project, info: package.info) : nil
        do { try await write(output) } catch {
            // 这台 Mac 不能用 HEVC 时退回 H.264，帧率会低一些，但不能存不了
            guard output?.hevc == true, !(error is CancellationError), !Task.isCancelled else { throw error }
            try await write(nil)
        }
        return draft
    }

    /// 同目录下发布自动命名的成品。检查与改名是同一次操作，不会替换并发写入的文件。
    static func publish(_ draft: URL, to target: URL) throws -> URL {
        let base = target.deletingPathExtension()
        var candidate = target, number = 2
        while renamex_np(draft.path, candidate.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            candidate = base.deletingLastPathComponent().appendingPathComponent("\(base.lastPathComponent)_\(number).\(target.pathExtension)")
            number += 1
        }
        return candidate
    }

    /// 用新导出的文件替换成片，之前的移到废纸篓；放不回原处时另存一份
    static func replace(_ target: URL, with draft: URL, project id: UUID) throws -> URL {
        let files = FileManager.default
        var place = target
        do {
            // 剪辑期间原件可能被移动，原路径也可能已有其他文件。只替换仍属于本工程的成片。
            let exists = files.fileExists(atPath: target.path)
            if exists, !RecordingStore.owns(target, project: id) {
                place = try publish(draft, to: target)
            } else {
                if exists { try files.trashItem(at: target, resultingItemURL: nil) }
                try files.moveItem(at: draft, to: target)
            }
        } catch {
            place = ImageOutput.uniqueURL(ext: "mp4")
            try files.moveItem(at: draft, to: place)
        }
        RecordingStore.link(place, to: id)
        return place
    }
}
