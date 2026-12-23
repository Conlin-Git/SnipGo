import AppKit

/// 音羽托管版与音羽之间的接线。源模板由 MacRelease 管理，各工具只实现下面几个回调。
/// 收到的消息只能重新读取设置、改快捷键和打开界面，系统授权始终由用户在系统设置里完成。
@MainActor
final class OtohaBridge: NSObject {
    static let shared = OtohaBridge()
    static let hosted = Bundle.main.object(forInfoDictionaryKey: "OtohaHostProtocol") != nil
        || CommandLine.arguments.contains("--otoha-host")
        || Bundle.main.bundleURL.deletingLastPathComponent().lastPathComponent == "Tools.noindex"

    /// 音羽启动工具时想做什么
    enum Launch: Equatable { case menu, settings, background, action(String) }
    static func launch(_ arguments: [String] = CommandLine.arguments) -> Launch {
        if let index = arguments.firstIndex(of: "--otoha-action"), arguments.indices.contains(index + 1) {
            return .action(arguments[index + 1])
        }
        if arguments.contains("--otoha-settings") { return .settings }
        return arguments.contains("--otoha-background") ? .background : .menu
    }

    struct Handlers {
        /// 打开工具自己的设置窗口
        var settings: () -> Void
        /// 设置清单里 action 和 permission 两种行的按钮
        var action: (String) -> Void
        /// 音羽改了这个键，新值已经写进偏好设置
        var changed: (String) -> Void
        /// 按下的组合键，nil 表示清除
        var shortcut: (String, NSEvent?) -> Void = { _, _ in }
        /// 音羽正在录制快捷键时先停用工具的全局快捷键
        var recording: (Bool) -> Void = { _ in }
        /// 权限、快捷键、动态选项和提示，见 README 的设置清单一节
        var state: () -> [String: Any]
    }
    private var handlers: Handlers?
    private var watched = false
    private var pending: Task<Void, Never>?
    private var recordingLimit: Task<Void, Never>?

    func start(_ handlers: Handlers) {
        guard self.handlers == nil else { return }
        self.handlers = handlers
        let pid = ProcessInfo.processInfo.processIdentifier
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(openSettings(_:)), name: .init("local.misaka.tools.preferences.\(pid)"),
                           object: nil, suspensionBehavior: .deliverImmediately)
        center.addObserver(self, selector: #selector(received(_:)), name: .init("local.misaka.tools.request.\(pid)"),
                           object: nil, suspensionBehavior: .deliverImmediately)
        // 工具自己的窗口或菜单改了设置，音羽正开着设置页时也要跟着变
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.publishSoon() }
        }
        publish()
    }

    @objc private func openSettings(_ note: Notification) { handlers?.settings() }

    @objc private func received(_ note: Notification) {
        guard let text = note.object as? String else { return }
        receive(text)
    }

    func receive(_ text: String) {
        guard let handlers, let message = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let kind = message["kind"] as? String else { return }
        let id = message["id"] as? String ?? ""
        switch kind {
        case "query": watched = true
        case "leave":
            watched = false
            return
        case "changed":
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
            handlers.changed(id)
        case "action": handlers.action(id)
        case "recording": setRecording(message["on"] as? Bool == true)
        case "shortcut":
            setRecording(false)
            // 不带按键才是清除；带了却看不懂的不处理，不能把用户的快捷键清掉
            let event = Self.event(message)
            guard event != nil || ["keyCode", "modifiers", "characters"].allSatisfy({ message[$0] == nil }) else { break }
            handlers.shortcut(id, event)
        default: return
        }
        publish()
    }

    private func setRecording(_ on: Bool) {
        let active = recordingLimit != nil
        recordingLimit?.cancel()
        recordingLimit = nil
        if on {
            // 音羽中途退出时不会再发结束消息，快捷键不能一直停用
            recordingLimit = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if !Task.isCancelled { self?.setRecording(false) }
            }
        }
        if active != on { handlers?.recording(on) }
    }

    private static func event(_ message: [String: Any]) -> NSEvent? {
        guard let code = (message["keyCode"] as? Int).flatMap(UInt16.init(exactly:)), let flags = message["modifiers"] as? UInt,
              let characters = message["characters"] as? String else { return nil }
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .init(rawValue: flags), timestamp: 0, windowNumber: 0,
                                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }

    private func publishSoon() {
        guard watched, pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            self?.pending = nil
            self?.publish()
        }
    }

    func publish() {
        guard var state = handlers?.state() else { return }
        state["pid"] = Int(ProcessInfo.processInfo.processIdentifier)
        guard JSONSerialization.isValidJSONObject(state), let data = try? JSONSerialization.data(withJSONObject: state) else { return }
        DistributedNotificationCenter.default().postNotificationName(
            .init("local.misaka.tools.state"), object: String(decoding: data, as: UTF8.self), userInfo: nil, deliverImmediately: true)
    }
}
