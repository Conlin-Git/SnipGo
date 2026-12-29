import AppKit

enum CaptureMode {
    case screenshot
    case record
}

/// 工具栏种类
enum ToolbarKind {
    case screenshot
    case scrolling   // 长截图进行中
}

enum ToolbarCommand {
    case tool(AnnotationTool)
    case pin
    case undo
    case scroll
    case autoScroll
    case cancel
    case save
    case copy
    case startRecord
    case recognizeText
    case translate
    case redact(TextRecognizer.Redaction)
    case backdrop
    case cutout
    case strip
    case cutStrip(StripCut)
    case restoreCut
    case variant(Int)
    case stamp(StampChoice)
    case moreStamps
    case textStyle(Annotation.TextStyle)
    case textAlignment
    case color(Int)
    case size(Int)
}

private func symbolImage(_ name: String, size: CGFloat = 19, weight: NSFont.Weight = .regular) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight))
}

/// 工具栏统一配色（参考样式：近黑底、白色细线图标、红色取消）
enum ToolbarStyle {
    static let background = NSColor(white: 0.04, alpha: 0.94)
    static let border = NSColor(white: 1, alpha: 0.08)
    static let icon = NSColor(white: 1, alpha: 0.92)
    static let disabledAlpha: CGFloat = 0.3
    static let active = NSColor(srgbRed: 0.33, green: 0.62, blue: 1, alpha: 1)
    static let cancel = NSColor(srgbRed: 1, green: 0.2, blue: 0.2, alpha: 1)
    static let buttonSize = NSSize(width: 40, height: 40)
    static let hover = NSColor(white: 1, alpha: 0.1)
    static let selected = NSColor(white: 1, alpha: 0.14)
}

/// 带悬停样式的按钮：鼠标移入时显示浅色背景，光标变为手形；isActive 时保持选中背景
class HoverButton: NSButton {
    /// 常态背景（nil 为透明）
    var baseColor: NSColor? { didSet { refreshBackground() } }
    var hoverColor = ToolbarStyle.hover { didSet { refreshBackground() } }
    var activeColor = ToolbarStyle.selected
    var isActive = false { didSet { refreshBackground() } }
    private var hovering = false

    override var isEnabled: Bool {
        didSet {
            if !isEnabled { hovering = false }
            refreshBackground()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        hovering = true
        refreshBackground()
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        guard hovering else { return }
        hovering = false
        refreshBackground()
        NSCursor.arrow.set()
    }

    override func viewDidHide() {
        super.viewDidHide()
        hovering = false
        refreshBackground()
    }

    func refreshBackground() {
        wantsLayer = true
        let color = isActive ? activeColor : (hovering && isEnabled ? hoverColor : baseColor)
        layer?.backgroundColor = color?.cgColor
    }
}

/// 主工具栏
final class ToolbarView: HUDBackgroundView {
    var onCommand: ((ToolbarCommand) -> Void)?

    private let kind: ToolbarKind
    private let stack = NSStackView()
    private var commands: [ToolbarCommand] = []
    private var toolButtons: [AnnotationTool: HoverButton] = [:]
    private var undoButton: NSButton?
    private var autoScrollButton: HoverButton?
    private var scrollButton: HoverButton?

    init(kind: ToolbarKind) {
        self.kind = kind
        super.init(frame: .zero)
        layer?.backgroundColor = ToolbarStyle.background.cgColor
        layer?.borderColor = ToolbarStyle.border.cgColor
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 18, bottom: 4, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        build()
        setFrameSize(stack.fittingSize)
        layer?.cornerRadius = frame.height / 2   // 胶囊形
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        switch kind {
        case .scrolling:
            add(symbol: "xmark", tip: "取消 Esc", command: .cancel, tint: ToolbarStyle.cancel, weight: .medium, size: 21)
            autoScrollButton = add(symbol: "play.fill", tip: "自动滚动", command: .autoScroll)
            add(symbol: "pin", tip: "钉在桌面", command: .pin)
            add(symbol: "tray.and.arrow.down", tip: "保存无损 PNG", command: .save)
            add(symbol: "doc.on.doc", tip: "完成并复制", command: .copy)
        case .screenshot:
            for t in AnnotationTool.allCases {
                if t == .text {
                    toolButtons[t] = add(text: "A", tip: "\(t.title) \(t.key.uppercased())", command: .tool(t))
                } else {
                    toolButtons[t] = add(symbol: t.symbol, tip: "\(t.title) \(t.key.uppercased())", command: .tool(t))
                }
            }
            separator()
            undoButton = add(symbol: "arrow.uturn.backward", tip: "撤销 ⌘Z", command: .undo)
            separator()
            add(symbol: "xmark", tip: "取消 Esc", command: .cancel, tint: ToolbarStyle.cancel, weight: .medium, size: 21)
            scrollButton = add(symbol: "rectangle.expand.vertical", tip: "长截图（滚动截图）", command: .scroll)
            add(symbol: "tray.and.arrow.down", tip: "保存 ⌘S", command: .save)
            add(symbol: "doc.on.doc", tip: "复制到剪贴板 ↩ / ⌘C", command: .copy)
        }
    }

    private func makeButton(tip: String, command: ToolbarCommand) -> HoverButton {
        let b = HoverButton(title: "", target: self, action: #selector(clicked(_:)))
        b.isBordered = false
        b.toolTip = tip
        b.tag = commands.count
        b.wantsLayer = true
        b.layer?.cornerRadius = 8
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: ToolbarStyle.buttonSize.width).isActive = true
        b.heightAnchor.constraint(equalToConstant: ToolbarStyle.buttonSize.height).isActive = true
        commands.append(command)
        stack.addArrangedSubview(b)
        return b
    }

    @discardableResult
    private func add(symbol: String, tip: String, command: ToolbarCommand, tint: NSColor = ToolbarStyle.icon,
                     weight: NSFont.Weight = .regular, size: CGFloat = 19) -> HoverButton {
        let b = makeButton(tip: tip, command: command)
        if let img = symbolImage(symbol, size: size, weight: weight) {
            b.image = img
            b.imagePosition = .imageOnly
        } else {
            b.title = String(tip.prefix(1))
        }
        b.contentTintColor = tint
        return b
    }

    /// 文字工具：参考样式用一个细体的大写 A
    @discardableResult
    private func add(text: String, tip: String, command: ToolbarCommand) -> HoverButton {
        let b = makeButton(tip: tip, command: command)
        setTextTitle(b, text, color: ToolbarStyle.icon)
        return b
    }

    private func setTextTitle(_ b: NSButton, _ text: String, color: NSColor) {
        b.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 23, weight: .light), .foregroundColor: color,
        ])
    }

    private func separator() {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(white: 1, alpha: 0.28).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 16).isActive = true
        stack.addArrangedSubview(v)
        stack.setCustomSpacing(10, after: stack.arrangedSubviews[stack.arrangedSubviews.count - 2])
        stack.setCustomSpacing(10, after: v)
    }

    @objc private func clicked(_ sender: NSButton) {
        guard sender.tag < commands.count else { return }
        onCommand?(commands[sender.tag])
    }

    func setActiveTool(_ tool: AnnotationTool?) {
        for (t, b) in toolButtons {
            let on = t == tool
            b.isActive = on
            let color = on ? ToolbarStyle.active : ToolbarStyle.icon
            if t == .text { setTextTitle(b, "A", color: color) } else { b.contentTintColor = color }
        }
    }

    /// 历史截图没有可滚动的画面
    func hideScroll() {
        guard scrollButton?.isHidden == false else { return }
        scrollButton?.isHidden = true
        layoutSubtreeIfNeeded()
        setFrameSize(stack.fittingSize)
    }

    func setAutoScrolling(_ on: Bool) {
        guard let b = autoScrollButton else { return }
        b.image = symbolImage(on ? "pause.fill" : "play.fill")
        b.toolTip = on ? "停止自动滚动" : "自动滚动"
        b.isActive = on
        b.contentTintColor = on ? ToolbarStyle.active : ToolbarStyle.icon
    }

    func setUndoEnabled(_ enabled: Bool) {
        undoButton?.isEnabled = enabled
        undoButton?.alphaValue = enabled ? 1 : ToolbarStyle.disabledAlpha
    }
}

/// 主工具栏下方的文字工具条：提取文字、翻译（结果显示在选区旁的卡片里）、自动打码
final class TextToolBarView: HUDBackgroundView {
    enum Item: Int { case recognize, translate, redact, backdrop, cutout, strip }

    var onCommand: ((ToolbarCommand) -> Void)?
    private let stack = NSStackView()
    private var buttons: [Item: HoverButton] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer?.backgroundColor = ToolbarStyle.background.cgColor
        layer?.borderColor = ToolbarStyle.border.cgColor
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        buttons[.recognize] = add(symbol: "text.viewfinder", title: "提取文字", item: .recognize)
        buttons[.translate] = add(symbol: "character.bubble", title: "翻译", item: .translate)
        buttons[.redact] = add(symbol: "eye.slash", title: "自动打码", item: .redact)
        buttons[.backdrop] = add(symbol: "photo.on.rectangle.angled", title: "背景美化", item: .backdrop)
        buttons[.cutout] = add(symbol: "person.and.background.dotted", title: "抠图", item: .cutout)
        buttons[.strip] = add(symbol: "scissors", title: "剪掉一段", item: .strip)
        layoutSubtreeIfNeeded()
        setFrameSize(stack.fittingSize)
        highlight(nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 与主工具栏一致的胶囊形：初始化时 fittingSize 可能还没算出来，尺寸变化时再更新圆角
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layer?.cornerRadius = newSize.height / 2
    }

    private func add(symbol: String, title: String, item: Item) -> HoverButton {
        let b = HoverButton(title: title, target: self, action: #selector(clicked(_:)))
        b.isBordered = false
        b.tag = item.rawValue
        b.image = symbolImage(symbol, size: 16)
        b.imagePosition = .imageLeading
        b.imageHugsTitle = true
        b.wantsLayer = true
        b.layer?.cornerRadius = 8
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: ToolbarStyle.icon,
        ])
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 32).isActive = true
        b.widthAnchor.constraint(equalToConstant: b.intrinsicContentSize.width + 20).isActive = true
        stack.addArrangedSubview(b)
        return b
    }

    @objc private func clicked(_ sender: NSButton) {
        switch Item(rawValue: sender.tag) {
        case .recognize: onCommand?(.recognizeText)
        case .translate: onCommand?(.translate)
        case .redact: showRedactions(from: sender)
        case .backdrop: onCommand?(.backdrop)
        case .cutout: onCommand?(.cutout)
        case .strip: onCommand?(.strip)
        case nil: break
        }
    }

    private func showRedactions(from button: NSButton) {
        let menu = NSMenu()
        for (i, title) in ["敏感信息（电话、证件号、密钥等）", "人脸", "整个人", "全部文字"].enumerated() {
            let item = menu.addItem(withTitle: title, action: #selector(redact(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 4 : -4), in: button)
    }

    @objc private func redact(_ item: NSMenuItem) {
        onCommand?(.redact([.sensitive, .faces, .people, .allText][item.tag]))
    }

    private(set) var activeItem: Item?

    /// 高亮当前结果卡片对应的按钮
    func setActive(_ item: Item?) {
        guard item != activeItem else { return }
        activeItem = item
        highlight(item)
    }

    private func highlight(_ item: Item?) {
        for (i, b) in buttons {
            let on = i == item
            let color = on ? ToolbarStyle.active : ToolbarStyle.icon
            b.isActive = on
            b.contentTintColor = color
            b.attributedTitle = NSAttributedString(string: b.title, attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: color,
            ])
        }
    }
}

/// 选区右上角外侧的圆形钉图按钮
final class PinCornerButton: HoverButton {
    static let diameter: CGFloat = 32

    init(target: AnyObject, action: Selector) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        toolTip = "钉在桌面"
        wantsLayer = true
        layer?.cornerRadius = Self.diameter / 2
        baseColor = NSColor(white: 0.22, alpha: 0.88)
        hoverColor = NSColor(white: 0.34, alpha: 0.92)
        layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        layer?.borderWidth = 0.5
        image = symbolImage("pin.fill", size: 15, weight: .medium)
        imagePosition = .imageOnly
        contentTintColor = .white
        // 参考样式：图钉斜放
        if let img = image { image = img.rotated(by: -45) }
    }

    required init?(coder: NSCoder) { fatalError() }
}

private extension NSImage {
    func rotated(by degrees: CGFloat) -> NSImage {
        let img = NSImage(size: size, flipped: false) { rect in
            let t = NSAffineTransform()
            t.translateX(by: rect.midX, yBy: rect.midY)
            t.rotate(byDegrees: degrees)
            t.translateX(by: -rect.midX, yBy: -rect.midY)
            t.concat()
            self.draw(in: rect)
            return true
        }
        img.isTemplate = isTemplate
        return img
    }
}

/// 画法 / 粗细 / 颜色选择行
final class StyleBarView: HUDBackgroundView {
    var onCommand: ((ToolbarCommand) -> Void)?
    private let stack = NSStackView()
    private var variantButtons: [HoverButton] = []
    private var variantTool: AnnotationTool?
    private let variantSeparator = StyleBarView.separator()
    private let colorSeparator = StyleBarView.separator()
    private var sizeButtons: [SwatchButton] = []
    private var colorButtons: [SwatchButton] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer?.backgroundColor = ToolbarStyle.background.cgColor
        layer?.borderColor = ToolbarStyle.border.cgColor
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 16, bottom: 5, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        stack.addArrangedSubview(variantSeparator)
        for (i, d) in [CGFloat(5), 9, 13].enumerated() {
            let b = SwatchButton(kind: .size(d), tag: i, target: self, action: #selector(sizeClicked(_:)))
            sizeButtons.append(b)
            stack.addArrangedSubview(b)
        }
        stack.addArrangedSubview(colorSeparator)
        for (i, c) in AnnotationPalette.colors.enumerated() {
            let b = SwatchButton(kind: .color(c), tag: i, target: self, action: #selector(colorClicked(_:)))
            colorButtons.append(b)
            stack.addArrangedSubview(b)
        }
        let custom = SwatchButton(kind: .custom, tag: AnnotationPalette.customIndex, target: self, action: #selector(colorClicked(_:)))
        custom.toolTip = "自定义颜色"
        colorButtons.append(custom)
        stack.addArrangedSubview(custom)
        refresh(tool: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func separator() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(white: 1, alpha: 0.18).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 16).isActive = true
        return v
    }

    /// 有选中的标注时显示它的样式，否则显示下一笔要用的
    func refresh(tool: AnnotationTool?, selected: Annotation? = nil) {
        let tool = selected?.tool ?? tool
        // 已画好的马赛克不能在涂抹和框选之间转换
        if tool == .stamp { refreshStamps(selected?.stamp ?? AppSettings.stamp) } else { stampButtons.forEach { $0.removeFromSuperview() }; stampButtons = [] }
        let variants = selected?.tool.hides == true || tool == .stamp ? [] : tool?.variants ?? []
        if variantTool != tool || variantButtons.count != variants.count {
            variantTool = tool
            variantButtons.forEach { $0.removeFromSuperview() }
            variantButtons = variants.enumerated().map { i, variant in
                let b = smallButton(variant.title, #selector(variantClicked(_:)), tag: i)
                b.image = symbolImage(variant.symbol, size: 14)
                b.imagePosition = .imageOnly
                stack.insertArrangedSubview(b, at: i)
                return b
            }
        }
        refreshTextButtons(tool == .text, style: selected?.textStyle ?? AppSettings.textStyle, alignment: selected?.alignment ?? AppSettings.textAlignment, after: variantButtons.count)
        let current = selected?.variant ?? tool.map(AppSettings.annotationVariant) ?? 0
        for b in variantButtons {
            b.isActive = b.tag == current
            b.contentTintColor = b.tag == current ? ToolbarStyle.active : ToolbarStyle.icon
        }
        let showSizes = tool != .spotlight && !(tool?.hides == true && current >= 1)
        let showColors = tool?.usesColor ?? true
        let color = selected.map { AnnotationPalette.index(of: $0.color) } ?? AppSettings.annotationColorIndex
        let size = selected.map { item in AnnotationPalette.sizes(for: item.tool).firstIndex { abs($0 - item.size) < 0.01 } ?? -1 } ?? AppSettings.annotationSize
        colorButtons.last?.customColor = color == AnnotationPalette.customIndex ? selected?.color ?? AppSettings.customColor : AppSettings.customColor
        for b in sizeButtons {
            b.isOn = b.tag == size
            b.isHidden = !showSizes
            b.toolTip = tool == .magnifier ? "放大 \(AnnotationPalette.magnifierZooms[b.tag].formatted()) 倍" : nil
            b.needsDisplay = true
        }
        colorButtons.forEach { $0.isOn = $0.tag == color; $0.isHidden = !showColors; $0.needsDisplay = true }
        variantSeparator.isHidden = variants.isEmpty && stampButtons.isEmpty || !showSizes
        colorSeparator.isHidden = !showColors
        // 先按新按钮的自然尺寸调整容器，再布局，避免沿用上一种工具的固定宽度。
        setFrameSize(stack.fittingSize)
        layoutSubtreeIfNeeded()
        layer?.cornerRadius = frame.height / 2
    }

    private func smallButton(_ title: String, _ action: Selector, tag: Int) -> HoverButton {
        let b = HoverButton(title: "", target: self, action: action)
        b.isBordered = false
        b.tag = tag
        b.toolTip = title
        b.setAccessibilityLabel(title)
        b.wantsLayer = true
        b.layer?.cornerRadius = 6
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return b
    }

    private var textButtons: [HoverButton] = []

    /// 文字工具的粗体、斜体和对齐
    private func refreshTextButtons(_ shown: Bool, style: Annotation.TextStyle, alignment: Annotation.Alignment, after index: Int) {
        guard shown else { textButtons.forEach { $0.removeFromSuperview() }; textButtons = []; return }
        if textButtons.isEmpty {
            textButtons = [smallButton("粗体", #selector(boldClicked), tag: 0), smallButton("斜体", #selector(italicClicked), tag: 1), smallButton("", #selector(alignClicked), tag: 2)]
            for (i, b) in textButtons.enumerated() {
                b.imagePosition = .imageOnly
                if i < 2 { b.image = symbolImage(["bold", "italic"][i], size: 14) }
                stack.insertArrangedSubview(b, at: index + i)
            }
        }
        for (b, on) in zip(textButtons, [!style.contains(.regular), style.contains(.italic), false]) {
            b.isActive = on
            b.contentTintColor = on ? ToolbarStyle.active : ToolbarStyle.icon
        }
        textButtons[2].image = symbolImage(alignment.symbol, size: 14)
        textButtons[2].toolTip = "\(alignment.title)，点击切换（多行文字）"
        textButtons[2].setAccessibilityLabel(alignment.title)
    }

    @objc private func boldClicked() { onCommand?(.textStyle(.regular)) }
    @objc private func italicClicked() { onCommand?(.textStyle(.italic)) }
    @objc private func alignClicked() { onCommand?(.textAlignment) }

    private var stampButtons: [HoverButton] = []
    private var stamps: [StampChoice] = []

    /// 常用表情、正在用的贴纸（不在常用里时排在最前）和「更多」
    private func refreshStamps(_ current: StampChoice) {
        let common = StampChoice.common.map(StampChoice.emoji), list = common.contains(current) ? common : [current] + common
        if list != stamps || stampButtons.isEmpty {
            stamps = list
            stampButtons.forEach { $0.removeFromSuperview() }
            stampButtons = list.enumerated().map { i, choice in
                switch choice {
                case .emoji(let emoji):
                    let b = smallButton(emoji, #selector(stampClicked(_:)), tag: i)
                    b.attributedTitle = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 15)])
                    return b
                case .picture(let picture):
                    let b = smallButton("图片贴纸", #selector(stampClicked(_:)), tag: i), k = 18 / max(picture.aspect, 1)
                    b.image = NSImage(cgImage: picture.image, size: NSSize(width: k * picture.aspect, height: k))
                    b.imagePosition = .imageOnly
                    return b
                }
            }
            let more = smallButton("更多表情和自己的图片", #selector(moreStampsClicked), tag: -1)
            more.image = symbolImage("ellipsis.circle", size: 15)
            more.imagePosition = .imageOnly
            more.contentTintColor = ToolbarStyle.icon
            stampButtons.append(more)
            for (i, b) in stampButtons.enumerated() { stack.insertArrangedSubview(b, at: i) }
        }
        for b in stampButtons { b.isActive = stamps.indices.contains(b.tag) && stamps[b.tag] == current }
    }

    @objc private func stampClicked(_ b: NSButton) { onCommand?(.stamp(stamps[b.tag])) }
    @objc private func moreStampsClicked() { onCommand?(.moreStamps) }

    /// 选中的标注没有可调的样式（如框选的马赛克）时不必显示这一行
    static func isUseful(tool: AnnotationTool, selected: Annotation?) -> Bool { selected?.isArea != true }

    @objc private func variantClicked(_ b: NSButton) { onCommand?(.variant(b.tag)) }
    @objc private func sizeClicked(_ b: NSButton) { onCommand?(.size(b.tag)) }
    @objc private func colorClicked(_ b: NSButton) { onCommand?(.color(b.tag)) }
}

final class SwatchButton: HoverButton {
    enum Kind {
        case size(CGFloat)
        case color(NSColor)
        case custom
    }

    let kind: Kind
    var isOn = false
    var customColor = NSColor.white

    init(kind: Kind, tag: Int, target: AnyObject, action: Selector) {
        self.kind = kind
        super.init(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        self.tag = tag
        self.target = target
        self.action = action
        isBordered = false
        title = ""
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 24).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        switch kind {
        case .size(let d):
            let r = NSRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)
            (isOn ? NSColor(srgbRed: 0.45, green: 0.72, blue: 1, alpha: 1) : NSColor(white: 1, alpha: 0.75)).setFill()
            NSBezierPath(ovalIn: r).fill()
        case .color, .custom:
            let r = NSRect(x: c.x - 8, y: c.y - 8, width: 16, height: 16)
            if case .color(let color) = kind {
                color.setFill()
                NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            } else {
                // 彩色边框 + 当前自定义颜色，和预设色块区分开
                let hues = stride(from: CGFloat(0), through: 1, by: 0.125).map { NSColor(hue: $0, saturation: 0.85, brightness: 1, alpha: 1) }
                NSGradient(colors: hues)?.draw(in: NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4), angle: 45)
                customColor.setFill()
                NSBezierPath(roundedRect: r.insetBy(dx: 3.5, dy: 3.5), xRadius: 2, yRadius: 2).fill()
            }
            NSColor(white: 1, alpha: 0.35).setStroke()
            let border = NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4)
            border.lineWidth = 0.5
            border.stroke()
            if isOn {
                NSColor.white.setStroke()
                let ring = NSBezierPath(roundedRect: r.insetBy(dx: -3, dy: -3), xRadius: 6, yRadius: 6)
                ring.lineWidth = 1.5
                ring.stroke()
            }
        }
    }
}
