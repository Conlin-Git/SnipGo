import Foundation

/// One outstanding wake-up per application. Manual checks share the deadline but bypass skips.
@MainActor
final class UpdateSchedule {
    static let enabledKey = "ConlinAutomaticUpdateChecks"
    static var hosted: Bool {
        Bundle.main.object(forInfoDictionaryKey: "OtohaHostProtocol") != nil
            || CommandLine.arguments.contains("--otoha-host")
            || Bundle.main.bundleURL.deletingLastPathComponent().lastPathComponent == "Tools.noindex"
    }
    private let defaults: UserDefaults
    private let lastKey: String
    private let skipKey: String
    private let retryKey: String
    private var wake: Task<Void, Never>?
    private var action: (() -> Void)?

    init(prefix: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lastKey = prefix + "LastUpdateCheck"
        skipKey = prefix + "SkippedVersion"
        retryKey = prefix + "RetryUpdateAfter"
    }
    var enabled: Bool { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
    func skip(_ version: String) { defaults.set(version, forKey: skipKey) }
    func shouldPrompt(_ version: String, manual: Bool) -> Bool {
        manual || (enabled && defaults.string(forKey: skipKey) != version)
    }
    func delay(at now: Date = Date()) -> TimeInterval {
        if let retry = defaults.object(forKey: retryKey) as? Date {
            return min(3600, max(0, retry.timeIntervalSince(now)))
        }
        guard let last = defaults.object(forKey: lastKey) as? Date else { return 0 }
        return min(86400, max(0, 86400 - now.timeIntervalSince(last)))
    }
    func start(_ action: @escaping () -> Void) {
        guard !Self.hosted else { return }
        self.action = action
        reschedule()
    }
    func complete(success: Bool, now: Date = Date()) {
        if success {
            defaults.set(now, forKey: lastKey)
            defaults.removeObject(forKey: retryKey)
        } else {
            defaults.set(now.addingTimeInterval(3600), forKey: retryKey)
        }
        reschedule()
    }
    func reschedule(minimum: TimeInterval = 5) {
        wake?.cancel()
        guard enabled, action != nil else { return }
        let seconds = max(minimum, delay())
        wake = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.enabled, !Task.isCancelled else { return }
            self.action?()
        }
    }
}
