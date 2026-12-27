import AppKit

/// 应用内更新：查询 GitHub 最新 Release，下载 dmg，校验后替换当前应用并重新打开
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    struct Release {
        let version: String
        let notes: String
        let dmgURL: URL
        let pageURL: URL
    }

    enum State {
        case idle
        case checking
        case upToDate
        case available(Release)
        case downloading(Double)
        case installing
        case failed(String)
    }

    @Published private(set) var state: State = .idle

    static let latestReleaseAPI = URL(string: "https://api.github.com/repos/Conlin-Git/SnipGo/releases/latest")!
    static let releasesPage = URL(string: "https://github.com/Conlin-Git/SnipGo/releases/latest")!

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private var downloadTask: URLSessionDownloadTask?
    private var progressObservation: NSKeyValueObservation?

    /// 更新提示正开着。这时菜单栏仍点得到「检查更新」，不拦住会叠出第二个提示
    private(set) var prompting = false

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    // MARK: - 检查

    let schedule = UpdateSchedule(prefix: "SnipGo")

    func start() {
        schedule.start { [weak self] in self?.check(manual: false) }
    }

    var activeCapture: Bool {
        RecordingSession.isRecording || CaptureCoordinator.shared.isActive || ScreenRuler.current != nil
    }

    func check(manual: Bool = true) {
        guard !UpdateSchedule.hosted else { return }
        guard !isBusy, !prompting, !activeCapture, manual || NSApp.modalWindow == nil else {
            if !manual { schedule.reschedule(minimum: 60) }
            else if prompting { NSApp.activate(ignoringOtherApps: true) }
            else if !isBusy { state = .failed("请先完成截图或录屏，并关闭屏幕标尺。") }
            return
        }
        let previous = state
        state = .checking
        Task {
            do {
                let release = try await fetchLatest()
                guard !activeCapture, manual || NSApp.modalWindow == nil else {
                    state = previous
                    schedule.reschedule(minimum: 60)
                    return
                }
                schedule.complete(success: true)
                if Self.compare(release.version, Self.currentVersion) == .orderedDescending {
                    guard schedule.shouldPrompt(release.version, manual: manual) else { state = .idle; return }
                    state = .available(release)
                    promptInstall(release)
                } else {
                    state = .upToDate
                }
            } catch {
                schedule.complete(success: false)
                state = manual ? .failed("检查更新失败：\(error.localizedDescription)") : previous
            }
        }
    }

    private func fetchLatest() async throws -> Release {
        var request = URLRequest(url: Self.latestReleaseAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("SnipGo-Updater", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Self.error("服务器没有响应") }
        guard http.statusCode == 200 else {
            throw Self.error(http.statusCode == 404 ? "还没有发布任何版本" : "服务器返回 \(http.statusCode)")
        }
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws -> Release {
        struct Payload: Decodable {
            struct Asset: Decodable {
                let name: String
                let browser_download_url: URL
            }
            let draft: Bool, prerelease: Bool
            let tag_name: String
            let body: String?
            let html_url: URL
            let assets: [Asset]
        }
        let p = try JSONDecoder().decode(Payload.self, from: data)
        let version = String(p.tag_name.dropFirst())
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let file = "SnipGo-\(version).dmg"
        let base = "https://github.com/Conlin-Git/SnipGo/releases/download/\(p.tag_name)/"
        func asset(_ name: String) -> Payload.Asset? {
            p.assets.first { $0.name == name && $0.browser_download_url.absoluteString == base + name }
        }
        guard !p.draft, !p.prerelease, p.tag_name.hasPrefix("v"), parts.count == 3,
              parts.allSatisfy({ UInt32($0).map(String.init) == String($0) }),
              let dmg = asset(file), asset(file + ".sig") != nil else {
            throw Self.error("正式版缺少有效的安装包或签名。")
        }
        let ours = p.html_url.absoluteString.hasPrefix("https://github.com/Conlin-Git/SnipGo/releases/")
        return Release(version: version, notes: p.body ?? "", dmgURL: dmg.browser_download_url, pageURL: ours ? p.html_url : releasesPage)
    }

    /// 按数字段比较版本号（1.10.0 > 1.9.2）
    nonisolated static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    private func promptInstall(_ release: Release) {
        let alert = NSAlert()
        alert.messageText = "发现新版本 \(release.version)"
        var info = "当前版本 \(Self.currentVersion)。点「立即更新」会自动下载安装包，替换当前应用并重新打开。"
        let notes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { info += "\n\n" + String(notes.prefix(1200)) }
        info += "\n\n首次切换签名身份时，macOS 可能要求重新允许「屏幕与系统录音」。"
        alert.informativeText = info
        alert.addButton(withTitle: "立即更新")
        alert.addButton(withTitle: "稍后提醒")
        alert.addButton(withTitle: "跳过此版本")
        alert.addButton(withTitle: "查看发布页")
        NSApp.activate(ignoringOtherApps: true)
        prompting = true
        let choice = alert.runModal()
        prompting = false
        switch choice {
        case .alertFirstButtonReturn: download(release)
        case .alertThirdButtonReturn: schedule.skip(release.version); state = .idle
        case NSApplication.ModalResponse(rawValue: 1003): NSWorkspace.shared.open(release.pageURL)
        default: break
        }
    }

    // MARK: - 下载

    private var downloadID = UUID()
    func cancelDownload() {
        guard case .downloading = state else { return }
        downloadID = UUID()
        progressObservation = nil
        downloadTask?.cancel()
        downloadTask = nil
        state = .idle
    }
    func download(_ release: Release) {
        guard !isBusy, !UpdateSchedule.hosted, !activeCapture else { return }
        let id = UUID()
        downloadID = id
        state = .downloading(0)
        let task = URLSession.shared.downloadTask(with: release.dmgURL) { [weak self] location, response, error in
            // 临时文件在回调返回后会被删除，先移走
            var saved: URL?
            var failure = error?.localizedDescription
            if let location, failure == nil {
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    failure = "服务器返回 \(http.statusCode)"
                } else {
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SnipGoUpdate-\(UUID().uuidString)")
                    let dest = dir.appendingPathComponent("SnipGo.dmg")
                    do {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try FileManager.default.moveItem(at: location, to: dest)
                        saved = dest
                    } catch {
                        failure = error.localizedDescription
                    }
                }
            }
            Task { @MainActor in
                guard let self, self.downloadID == id else {
                    if let saved { try? FileManager.default.removeItem(at: saved.deletingLastPathComponent()) }
                    return
                }
                self.progressObservation = nil
                self.downloadTask = nil
                if let saved {
                    self.install(dmg: saved, release: release)
                } else {
                    self.state = .failed("下载失败：\(failure ?? "未知错误")")
                }
            }
        }
        progressObservation = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            let value = p.fractionCompleted
            Task { @MainActor in
                if self?.downloadID == id, case .downloading = self?.state { self?.state = .downloading(value) }
            }
        }
        downloadTask = task
        task.resume()
    }

    // MARK: - 安装

    private func install(dmg: URL, release: Release) {
        state = .installing
        let target = Bundle.main.bundleURL
        let bundleID = Bundle.main.bundleIdentifier
        Task {
            do {
                try await UpdateSignature.verify(dmg, from: release.dmgURL)
                let staged = try await Task.detached(priority: .userInitiated) {
                    try Self.extractApp(from: dmg, expectedBundleID: bundleID, expectedVersion: release.version)
                }.value
                guard !activeCapture else { throw Self.error("请先完成截图或录屏，并关闭屏幕标尺后再安装。") }
                try Self.launchReplacer(staged: staged, target: target)
                NSApp.terminate(nil)
            } catch {
                try? FileManager.default.removeItem(at: dmg.deletingLastPathComponent())
                state = .failed("安装失败：\(error.localizedDescription)")
            }
        }
    }

    /// 挂载 dmg，取出其中的 .app 拷到临时目录，校验 Bundle ID 和版本号后卸载
    nonisolated private static func extractApp(from dmg: URL, expectedBundleID: String?, expectedVersion: String) throws -> URL {
        let work = dmg.deletingLastPathComponent()
        let mount = work.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }

        let items = try FileManager.default.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil)
        guard let app = items.first(where: { $0.pathExtension == "app" }) else { throw error("安装包里没有找到应用") }
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let id = info?["CFBundleIdentifier"] as? String
        let version = info?["CFBundleShortVersionString"] as? String
        guard info?["OtohaHostProtocol"] == nil, id != nil, id == expectedBundleID else { throw error("安装包里的应用不是 SnipGo（\(id ?? "未知")）") }
        guard version == expectedVersion else { throw error("安装包版本（\(version ?? "未知")）与发布版本（\(expectedVersion)）不一致") }

        let staged = work.appendingPathComponent(app.lastPathComponent)
        try run("/usr/bin/ditto", [app.path, staged.path])
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path])
        try UpdateSignature.verifyIdentity(of: staged)
        return staged
    }

    /// 参数：旧版本的进程号、新应用、要替换的应用。退出时可能还在保存录屏，最多等两分钟，这里多留一点。
    /// 换不成时放回旧版本并重新打开；不管走到哪一步，下载的安装包都清掉。
    static let replacer = """
        #!/bin/sh
        PID="$1"; SRC="$2"; DST="$3"; WORK=$(dirname "$SRC")
        trap 'rm -f "$0"; case "$WORK" in */SnipGoUpdate-*) rm -rf "$WORK";; esac' EXIT
        attempts=0
        while kill -0 "$PID" 2>/dev/null; do
          attempts=$((attempts + 1))
          [ "$attempts" -lt 650 ] || exit 1
          sleep 0.2
        done
        # 同卷独占目录。替换和回滚都失败时保留旧应用，绝不清理相邻的同名文件。
        STAGE=$(/usr/bin/mktemp -d "$(dirname "$DST")/.SnipGoUpdate.XXXXXXXX") || { open "$DST"; exit 1; }
        TMP="$STAGE/SnipGo.app.updating"; OLD="$STAGE/SnipGo.app"
        if ! /usr/bin/ditto "$SRC" "$TMP"; then rm -rf "$TMP"; rmdir "$STAGE"; open "$DST"; exit 1; fi
        if ! mv "$DST" "$OLD" || ! mv "$TMP" "$DST"; then
          [ -d "$DST" ] || mv "$OLD" "$DST"
          rm -rf "$TMP"
          rmdir "$STAGE" 2>/dev/null
          open "$DST"
          exit 1
        fi
        rm -rf "$OLD"
        rmdir "$STAGE"
        /usr/bin/xattr -dr com.apple.quarantine "$DST" 2>/dev/null
        open "$DST"
        """

    private static func launchReplacer(staged: URL, target: URL) throws {
        let parent = target.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw error("没有写入 \(parent.path) 的权限，请到发布页下载安装包手动更新")
        }
        let scriptURL = FileManager.default.temporaryDirectory.appendingPathComponent("snipgo-update-\(UUID().uuidString).sh")
        try replacer.write(to: scriptURL, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptURL.path, String(ProcessInfo.processInfo.processIdentifier), staged.path, target.path]
        try p.run()
    }

    @discardableResult
    nonisolated private static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        guard p.terminationStatus == 0 else {
            throw error("\((tool as NSString).lastPathComponent) 失败：\(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return text
    }

    nonisolated private static func error(_ message: String) -> NSError {
        NSError(domain: "SnipGo.Updater", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
