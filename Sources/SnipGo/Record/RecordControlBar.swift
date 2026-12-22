import AppKit
import AVFoundation

/// QuickTime「新建录屏」风格的底部控制条：✕ | 录制整个屏幕 · 录制所选部分 · 录制窗口 | 选项 ⌄ · 录制
final class RecordControlBar: NSVisualEffectView {
    enum Command {
        case close
        case fullScreen
        case region
        case window
        case record
    }

    enum Mode { case fullScreen, region, window }

    var onCommand: ((Command) -> Void)?

    private let stack = NSStackView()
    private var fullButton: NSButton!
    private var regionButton: NSButton!
    private var windowButton: NSButton!
    private let meter = MicrophoneMeter(frame: .zero)
    private var optionsButton: NSButton!

    init() {
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        layer?.borderWidth = 0.5

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let close = iconButton(["xmark.circle.fill"], tip: "关闭 Esc", action: #selector(closeClicked), size: 18)
        close.contentTintColor = NSColor(white: 1, alpha: 0.55)
        stack.addArrangedSubview(close)
        stack.addArrangedSubview(separator())
        fullButton = iconButton(["menubar.dock.rectangle.badge.record", "display"], tip: "录制整个屏幕",
                                action: #selector(fullClicked), size: 20)
        regionButton = iconButton(["rectangle.dashed.badge.record", "rectangle.dashed"], tip: "录制所选部分",
                                  action: #selector(regionClicked), size: 20)
        stack.addArrangedSubview(fullButton)
        stack.addArrangedSubview(regionButton)
        windowButton = iconButton(["macwindow.badge.plus", "macwindow"], tip: "录制窗口，被挡住也能录到", action: #selector(windowClicked), size: 20)
        stack.addArrangedSubview(windowButton)
        stack.addArrangedSubview(separator())

        optionsButton = textButton("选项", chevron: true, action: #selector(optionsClicked))
        stack.addArrangedSubview(optionsButton)
        stack.addArrangedSubview(meter)
        meter.isHidden = !AppSettings.recordMicrophone
        let record = textButton("录制", chevron: false, action: #selector(recordClicked))
        record.keyEquivalent = "\r"
        stack.addArrangedSubview(record)

        setFrameSize(stack.fittingSize)
        setMode(.region)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { meter.refresh() }
    }

    /// 打开或关掉麦克风后，音量条跟着显示并重新居中
    private func refreshMeter() {
        meter.refresh()
        let middle = frame.midX
        setFrameSize(stack.fittingSize)
        setFrameOrigin(NSPoint(x: middle - frame.width / 2, y: frame.minY))
    }

    required init?(coder: NSCoder) { fatalError() }

    func setMode(_ mode: Mode) {
        for (b, on) in [(fullButton!, mode == .fullScreen), (regionButton!, mode == .region), (windowButton!, mode == .window)] {
            b.layer?.backgroundColor = on ? NSColor(white: 1, alpha: 0.2).cgColor : nil
            b.contentTintColor = on ? .white : NSColor(white: 1, alpha: 0.7)
        }
    }

    // MARK: - 构建

    private func iconButton(_ symbols: [String], tip: String, action: Selector, size: CGFloat) -> NSButton {
        let img = symbols.lazy.compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: tip) }.first?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .regular))
        let b = NSButton(image: img ?? NSImage(), target: self, action: action)
        b.isBordered = false
        b.toolTip = tip
        b.contentTintColor = .white
        b.wantsLayer = true
        b.layer?.cornerRadius = 7
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 44).isActive = true
        b.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return b
    }

    private func textButton(_ title: String, chevron: Bool, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 14, weight: .medium),
        ])
        if chevron {
            b.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
            b.imagePosition = .imageTrailing
            b.contentTintColor = .white
        }
        b.wantsLayer = true
        b.layer?.cornerRadius = 7
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 36).isActive = true
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: chevron ? 70 : 60).isActive = true
        return b
    }

    private func separator() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(white: 1, alpha: 0.2).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return v
    }

    // MARK: - 动作

    @objc private func closeClicked() { onCommand?(.close) }
    @objc private func fullClicked() { setMode(.fullScreen); onCommand?(.fullScreen) }
    @objc private func regionClicked() { setMode(.region); onCommand?(.region) }
    @objc private func windowClicked() { setMode(.window); onCommand?(.window) }
    @objc private func recordClicked() { onCommand?(.record) }

    @objc private func optionsClicked() {
        let menu = NSMenu()
        menu.appearance = NSAppearance(named: .darkAqua)
        func toggle(_ title: String, _ on: Bool, _ action: Selector) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(NSMenuItem.sectionHeader(title: "格式"))
        toggle("MP4 视频", !AppSettings.recordsGIF, #selector(selectMP4))
        toggle("GIF 动图", AppSettings.recordsGIF, #selector(selectGIF))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: "输出分辨率"))
        for resolution in RecordingResolution.allCases {
            let item = NSMenuItem(title: resolution.title, action: #selector(selectResolution(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = resolution.rawValue
            item.state = AppSettings.recordResolution == resolution ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        // GIF 有自己的帧率，视频的帧率只影响 MP4
        menu.addItem(NSMenuItem.sectionHeader(title: "帧率"))
        for rate in AppSettings.recordsGIF ? AppSettings.gifRates : AppSettings.recordRates {
            let item = NSMenuItem(title: "\(rate) 帧", action: #selector(selectRate(_:)), keyEquivalent: "")
            item.target = self
            item.tag = rate
            item.state = (AppSettings.recordsGIF ? AppSettings.gifFPS : AppSettings.recordFPS) == rate ? .on : .off
            if rate > 60 { item.toolTip = "需要高刷新率屏幕" }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: "声音"))
        toggle("录制麦克风", AppSettings.recordMicrophone, #selector(toggleMic))
        menu.addItem(submenu("选择麦克风", Microphone.devices, selected: AppSettings.recordMicrophoneID, #selector(selectMicrophone(_:))))
        toggle("录制系统声音", AppSettings.recordSystemAudio, #selector(toggleAudio))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: "选项"))
        toggle("显示鼠标指针", AppSettings.recordShowCursor, #selector(toggleCursor))
        toggle("点击时显示描边圆环", AppSettings.recordShowClicks, #selector(toggleClicks))
        toggle("录完可调整鼠标和摄像头", AppSettings.recordEditableCursor, #selector(toggleEditableCursor))
        toggle("显示快捷键按键", AppSettings.recordShowKeys, #selector(toggleKeys))
        toggle("显示摄像头画面", AppSettings.recordCamera, #selector(toggleCamera))
        menu.addItem(submenu("选择摄像头", Camera.devices, selected: AppSettings.recordCameraID, #selector(selectCamera(_:))))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem.sectionHeader(title: "存储位置"))
        let path = NSMenuItem(title: (AppSettings.saveDirectory.path as NSString).abbreviatingWithTildeInPath, action: nil, keyEquivalent: "")
        path.isEnabled = false
        menu.addItem(path)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: optionsButton.bounds.height + 4), in: optionsButton)
    }

    /// 「系统默认」加上现在连着的设备
    private func submenu(_ title: String, _ devices: [AVCaptureDevice], selected: String?, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), list = NSMenu()
        for (name, id) in [("系统默认", "")] + devices.map({ ($0.localizedName, $0.uniqueID) }) {
            let device = list.addItem(withTitle: name, action: action, keyEquivalent: "")
            device.target = self
            device.representedObject = id
            device.state = (selected ?? "") == id ? .on : .off
        }
        item.submenu = list
        return item
    }

    @objc private func selectResolution(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let resolution = RecordingResolution(rawValue: value) else { return }
        AppSettings.recordResolution = resolution
    }

    @objc private func selectMP4() { AppSettings.recordsGIF = false }
    @objc private func selectGIF() { AppSettings.recordsGIF = true }
    @objc private func selectCamera(_ item: NSMenuItem) {
        AppSettings.recordCameraID = item.representedObject as? String
        AppSettings.recordCamera = true
    }
    @objc private func toggleCamera() { AppSettings.recordCamera.toggle() }
    @objc private func toggleEditableCursor() { AppSettings.recordEditableCursor.toggle() }
    @objc private func toggleKeys() {
        AppSettings.recordShowKeys.toggle()
        if AppSettings.recordShowKeys { KeystrokeOverlay.requestAccess() }
    }
    @objc private func selectRate(_ item: NSMenuItem) {
        if AppSettings.recordsGIF { AppSettings.gifFPS = item.tag } else { AppSettings.recordFPS = item.tag }
    }
    @objc private func selectMicrophone(_ item: NSMenuItem) {
        AppSettings.recordMicrophoneID = item.representedObject as? String
        AppSettings.recordMicrophone = true
        askForMicrophone()
    }
    @objc private func toggleMic() {
        AppSettings.recordMicrophone.toggle()
        askForMicrophone()
    }
    /// 第一次打开麦克风时先问权限，这样录制前就能看到音量
    private func askForMicrophone() {
        refreshMeter()
        guard AppSettings.recordMicrophone else { return }
        Task { [weak self] in
            _ = await Permissions.ensureMicrophone()
            self?.refreshMeter()
        }
    }
    @objc private func toggleAudio() { AppSettings.recordSystemAudio.toggle() }
    @objc private func toggleClicks() { AppSettings.recordShowClicks.toggle() }
    @objc private func toggleCursor() {
        AppSettings.defaults.set(!AppSettings.recordShowCursor, forKey: SettingsKey.recordShowCursor)
    }
}
