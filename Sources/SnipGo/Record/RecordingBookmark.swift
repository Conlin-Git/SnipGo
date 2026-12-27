import Foundation

/// 工程和历史共用同一套归属检查。文件编号区分副本，内容版本区分保留编号的原地改写。
enum RecordingBookmark {
    private static let keys: Set<URLResourceKey> = [
        .volumeSupportsPersistentIDsKey, .volumeUUIDStringKey, .fileIdentifierKey,
        .generationIdentifierKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey
    ]

    static func make(_ url: URL) throws -> Data {
        try URL(fileURLWithPath: url.path).bookmarkData(options: [], includingResourceValuesForKeys: keys, relativeTo: nil)
    }

    /// 历史列表已解析过书签，可传入解析结果，避免旧格式再寻址一次。
    static func matches(_ data: Data, at location: URL, recordedAt: Date?, resolvedStale: Bool? = nil) -> Bool {
        // URL 可能还缓存着上次打开时的属性。
        let url = URL(fileURLWithPath: location.path)
        guard let saved = URL.resourceValues(forKeys: keys, fromBookmarkData: data),
              let current = try? url.resourceValues(forKeys: keys.union([.isRegularFileKey, .isSymbolicLinkKey])),
              current.isRegularFile == true, current.isSymbolicLink != true else { return false }
        if let size = saved.fileSize, size != current.fileSize { return false }
        // 有内容版本时，以它为准。只改文件日期不应切断工程。旧书签没有这个键时可能返回 NSNull。
        if let generation = saved.generationIdentifier, !(generation is NSNull) {
            guard generation.isEqual(current.generationIdentifier) else { return false }
        } else if let modified = saved.contentModificationDate {
            guard current.contentModificationDate == modified else { return false }
        } else {
            // 老书签没有记录内容版本。至少排除创建历史或写入工程书签后改写的文件。
            if let recordedAt, let modified = current.contentModificationDate, modified > recordedAt { return false }
            if let created = saved.creationDate, created != current.creationDate { return false }
        }

        if saved.volumeSupportsPersistentIDs == true, let volume = saved.volumeUUIDString, let file = saved.fileIdentifier {
            return current.volumeSupportsPersistentIDs == true && current.volumeUUIDString == volume && current.fileIdentifier == file
        }
        // 旧格式或不支持持久编号的磁盘，只能比较本次解析的标识。过期且回到原路径可能是同名替代品。
        var stale = resolvedStale ?? false
        if resolvedStale == nil {
            guard let original = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale),
                  let identity = try? original.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
                  let candidate = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
                  identity.isEqual(candidate) else { return false }
        }
        if stale {
            guard let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data)?.path,
                  URL(fileURLWithPath: path).standardizedFileURL != url.standardizedFileURL else { return false }
        }
        return true
    }
}
