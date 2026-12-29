import AppKit
import ObjectiveC
import XCTest
@testable import SnipGo

/// 用固定的随机种子反复乱点乱按截图界面，每一步都核对几条不能破的规矩：
/// 互斥的状态不会同时出现、Esc 总能一步步退出去、撤销到底等于原图、遮住的内容不会出现在导出的图里。
/// 出错时会打印种子和操作步骤。想多跑几组：SNIPGO_FUZZ=2000 swift test --filter CaptureFuzzTests
@MainActor
final class CaptureFuzzTests: XCTestCase {
    /// 可复现的随机数
    struct Dice {
        var state: UInt64
        init(_ seed: Int) { state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 0x1234_5678 }
        mutating func roll(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(max(n, 1)))
        }
        mutating func chance(_ percent: Int) -> Bool { roll(100) < percent }
        mutating func pick<T>(_ list: [T]) -> T { list[roll(list.count)] }
    }

    /// 顶替截图流程：记下界面发出的命令，长截图照真实流程切换状态
    @MainActor private final class Host: SelectionViewDelegate {
        var isOver = false
        var commands: [ToolbarCommand] = []
        func selectionViewDidBegin(_ view: SelectionView) {}
        func selectionViewDidSelect(_ view: SelectionView) {}
        func selectionView(_ view: SelectionView, perform command: ToolbarCommand) {
            commands.append(command)
            switch command {
            case .cancel: isOver = true
            case .scroll: view.canvas.views.forEach { $0.enterScrollingMode() }
            default: break
            }
        }
    }

    private var before: [String: Any] = [:]

    override func setUp() async throws {
        QuietWindows.install()
        FuzzMenus.install()
        before = AppSettings.defaults.dictionaryRepresentation()
        restoreSettings()
    }

    override func tearDown() async throws { restoreSettings() }

    /// 每一局都从同样的设置开始，单独重跑一个种子才能复现
    private func restoreSettings() {
        for (key, value) in AppSettings.defaults.dictionaryRepresentation() where !(before[key] as AnyObject).isEqual(value) { AppSettings.defaults.set(before[key], forKey: key) }
        CaptureCanvas.ratio = nil
        CaptureCanvas.clipboard = []
    }

    // MARK: - 画面

    /// 白底上散布单个的品红像素。平均、模糊之后不会再是品红，导出图的遮挡处出现品红就是漏了
    private static let secret: [Int: CGImage] = Dictionary(uniqueKeysWithValues: [1, 2].map { scale in (scale, paint(800 * scale, 600 * scale, { x, y in x % 5 == 2 && y % 5 == 2 ? (255, 0, 255) : (255, 255, 255) })) })

    private static func paint(_ w: Int, _ h: Int, _ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CGImage {
        var data = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let c = color(x, y), i = (y * w + x) * 4
            (data[i], data[i + 1], data[i + 2]) = c
        } }
        return image(data, w, h)
    }

    private static func image(_ data: [UInt8], _ w: Int, _ h: Int) -> CGImage {
        CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: CGDataProvider(data: Data(data) as CFData)!,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    // MARK: - 一局

    @MainActor private final class Game {
        let seed: Int
        var dice: Dice
        let canvas: CaptureCanvas
        let host = Host()
        var windows: [NSWindow] = []
        var steps: [String] = []
        /// 鼠标正按着的那个视图
        var pressed: SelectionView?
        var problem: String?
        var usedCard = false

        init(seed: Int) throws {
            self.seed = seed
            dice = Dice(seed)
            canvas = CaptureCanvas(mode: .screenshot, windows: [CapturableWindow(id: 1, rect: CGRect(x: 120, y: 90, width: 420, height: 330), pid: 1)])
            for i in 0..<(dice.chance(30) ? 2 : 1) {
                let picture = CaptureFuzzTests.secret[dice.chance(35) ? 2 : 1]!, x = CGFloat(i) * 800
                let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: picture, area: CGRect(x: x, y: 0, width: 800, height: 600)), canvas: canvas)
                let window = NSWindow(contentRect: CGRect(x: -9000, y: -9000, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
                view.setBoundsOrigin(CGPoint(x: x, y: 0))
                window.contentView?.addSubview(view)
                view.delegate = host
                windows.append(window)
            }
            canvas.cursor = CGPoint(x: 400, y: 300)
        }

        func close() {
            canvas.detachViews()
            windows.forEach { $0.close() }
        }

        func fail(_ text: String) { if problem == nil { problem = text } }
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        for child in view.subviews { if let hit = child as? T ?? find(type, in: child) { return hit } }
        return nil
    }

    private func mouse(_ type: NSEvent.EventType, _ p: CGPoint, _ view: SelectionView, _ flags: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
        let q = view.toView(p)
        return NSEvent.mouseEvent(with: type, location: CGPoint(x: q.x - view.bounds.minX, y: q.y), modifierFlags: flags, timestamp: 0,
                                  windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    private func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }

    /// 焦点所在的视图：鼠标按下的、正在输入文字的那块屏幕，否则任意一块
    private func focus(_ game: Game) -> SelectionView {
        let views = game.canvas.views
        return game.pressed ?? views.first(where: \.hasPendingText) ?? game.dice.pick(views)
    }

    private func editor(_ game: Game) -> AnnotationTextEditor? { game.canvas.views.lazy.compactMap { self.find(AnnotationTextEditor.self, in: $0) }.first }

    /// 与 AppDelegate.handleEscape 和遮罩窗口的处理一致
    private func escape(_ game: Game) {
        if let editor = editor(game) { editor.onFinish?(false); return }
        if !game.canvas.closeTextCard() { game.canvas.views[0].delegate?.selectionView(game.canvas.views[0], perform: .cancel) }
    }

    /// 按键先走快捷键，再走普通按键；正在输入文字时普通按键归输入框
    private func press(_ game: Game, _ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
        let view = focus(game), event = key(text, code, flags)
        if flags.contains(.command), view.performKeyEquivalent(with: event) { return }
        if let editor = editor(game) {
            if flags.isEmpty, code == 36 { editor.onFinish?(true) } else if flags.isEmpty, code == 0 { editor.input.insertText(text, replacementRange: editor.input.selectedRange()) }
            return
        }
        if !flags.contains(.command) { view.keyDown(with: event) }
    }

    private func point(_ game: Game) -> CGPoint {
        let area = game.canvas.unionRect
        if let sel = game.canvas.selection, game.dice.chance(80) {
            return CGPoint(x: sel.minX + CGFloat(game.dice.roll(101)) / 100 * sel.width, y: sel.minY + CGFloat(game.dice.roll(101)) / 100 * sel.height)
        }
        return CGPoint(x: area.minX + CGFloat(game.dice.roll(Int(area.width))), y: area.minY + CGFloat(game.dice.roll(Int(area.height))))
    }

    private func mouseDown(_ game: Game, at p: CGPoint, clicks: Int = 1) {
        guard let view = game.canvas.view(containing: p) else { return }
        // 点在工具栏、卡片、输入框上时，事件归它们
        let place = view.toView(p)
        if view.subviews.contains(where: { !$0.isHidden && !($0 is LiveTextView) && String(describing: type(of: $0)) != "Lens" && $0.frame.contains(place) }) { return }
        let flags: NSEvent.ModifierFlags = game.dice.pick([[], [], [], .command, .shift, .option])
        let wasCutting = game.canvas.isCutting, hadTool = game.canvas.tool != nil, sent = game.host.commands.count
        view.mouseDown(with: mouse(.leftMouseDown, p, view, flags, clicks: clicks))
        for case .copy in game.host.commands.dropFirst(sent) where wasCutting || hadTool { game.fail("剪取或画标注时双击，误触发了复制") }
        game.pressed = view
    }

    private func mouseUp(_ game: Game, at p: CGPoint) {
        guard let view = game.pressed else { return }
        let wasCutting = game.canvas.isCutting, sent = game.host.commands.count
        view.mouseUp(with: mouse(.leftMouseUp, p, view))
        game.pressed = nil
        for case .cutStrip in game.host.commands.dropFirst(sent) where !wasCutting { game.fail("没有在剪取，却剪掉了一段") }
        if game.canvas.current != nil || !game.canvas.previews.isEmpty || !game.canvas.guides.isEmpty || game.canvas.isAdjusting || game.canvas.cut != nil {
            game.fail("松开鼠标后还留着拖动中的状态")
        }
    }

    private func toolbar(_ game: Game, _ command: ToolbarCommand) {
        // 只能点看得见的按钮；鼠标按着的时候点不了
        guard game.pressed == nil else { return }
        for view in game.canvas.views {
            switch command {
            case .stamp, .moreStamps:
                guard (game.canvas.tool ?? game.canvas.selectedAnnotation?.tool) == .stamp else { return }   // 别的工具没有这个按钮
                if let bar = find(StyleBarView.self, in: view), !bar.isHidden { bar.onCommand?(command); return }
            case .size, .color, .variant, .textStyle, .textAlignment:
                if let bar = find(StyleBarView.self, in: view), !bar.isHidden { bar.onCommand?(command); return }
            case .recognizeText, .backdrop, .strip, .cutout:
                if let bar = find(TextToolBarView.self, in: view), !bar.isHidden { bar.onCommand?(command); return }
            default:
                if let bar = find(ToolbarView.self, in: view), !bar.isHidden { bar.onCommand?(command); return }
            }
        }
    }

    private func step(_ game: Game) {
        let canvas = game.canvas
        func log(_ s: String) { game.steps.append(s) }
        let p = point(game)
        func at(_ p: CGPoint) -> String { "(\(Int(p.x)), \(Int(p.y)))" }
        switch game.dice.roll(100) {
        case 0..<34:
            // 完整地拖一次，偶尔中途夹一个别的操作
            let end = point(game), clicks = game.dice.chance(8) ? 2 : 1, isClick = game.dice.chance(25)
            log("按下\(at(p))\(clicks == 2 ? "双击" : "")\(isClick ? "" : " 拖到\(at(end))")")
            mouseDown(game, at: p, clicks: clicks)
            guard let view = game.pressed else { return }
            if !isClick {
                for k in 1...3 {
                    let q = CGPoint(x: p.x + (end.x - p.x) * CGFloat(k) / 3, y: p.y + (end.y - p.y) * CGFloat(k) / 3)
                    view.mouseDragged(with: mouse(.leftMouseDragged, q, view, game.dice.pick([[], [], .command, .shift])))
                    if k == 2, game.dice.chance(25) { interrupt(game); check(game) }
                    if game.host.isOver { return }
                }
            }
            mouseUp(game, at: isClick ? p : end)
        case 34..<52:
            let tool = game.dice.pick(AnnotationTool.allCases)
            log("工具栏 \(tool)")
            toolbar(game, .tool(tool))
            // 打码、擦除和实心图形最怕漏，多换几种画法
            if canvas.tool == tool, tool.hides || tool == .rect || tool == .ellipse, game.dice.chance(60) {
                let variant = game.dice.roll(tool.variants.count)
                log("画法 \(tool) \(variant)")
                toolbar(game, .variant(variant))
            }
        case 52..<58:
            let tool = game.dice.pick(AnnotationTool.allCases)
            log("按键 \(tool.key)")
            press(game, tool.key, 0)
        case 58..<63:
            let command = game.dice.pick([ToolbarCommand.size(game.dice.roll(3)), .color(game.dice.roll(6)), .moreStamps, .stamp(.emoji("🔥")), .textStyle(.italic), .textAlignment])
            log("样式 \(command)")
            toolbar(game, command)
        case 63..<69:
            guard let tool = canvas.selectedAnnotation?.tool ?? canvas.tool, tool.variants.count > 1, tool != .stamp else { return }
            let variant = game.dice.roll(tool.variants.count)
            log("画法 \(tool) \(variant)")
            toolbar(game, .variant(variant))
        case 69..<73: log("剪掉一段"); toolbar(game, .strip)
        case 73..<76: log("背景"); toolbar(game, .backdrop)
        case 76..<77:
            guard !game.usedCard else { return }
            game.usedCard = true
            log("提取文字")
            toolbar(game, .recognizeText)
        case 77..<84: keyboard(game)
        case 84..<88: log("撤销"); if game.dice.chance(50) { toolbar(game, .undo) } else { press(game, "z", 6, .command) }
        case 88..<90: log("重做"); press(game, "z", 6, [.command, .shift])
        case 90..<93:
            guard let view = canvas.view(containing: p) else { return }
            log("右键\(at(p))")
            view.rightMouseDown(with: mouse(.rightMouseDown, p, view))
        case 93..<95:
            guard let view = canvas.view(containing: p) else { return }
            log("放大")
            view.magnify(to: CGFloat(1 + game.dice.roll(4)), at: view.toView(p))
        case 95..<97:
            guard let sel = canvas.selection, sel.width >= 60, sel.height >= 60 else { return }
            log("盖上译文")
            canvas.translation = (sel, Self.blank)
        case 97..<99: log("Esc"); escape(game)
        default:
            guard game.dice.chance(15) else { return }
            log("长截图")
            toolbar(game, .scroll)
        }
    }

    private static let blank = paint(8, 8) { _, _ in (250, 250, 210) }

    private func keyboard(_ game: Game) {
        let keys: [(String, String, UInt16, NSEvent.ModifierFlags)] = [
            ("⌫", "\u{7f}", 51, []), ("←", "\u{f702}", 123, []), ("⇧↑", "\u{f700}", 126, .shift), ("⌘A", "a", 0, .command), ("⌘D", "d", 2, .command),
            ("⌘⇧C", "c", 8, [.command, .shift]), ("⌘V", "v", 9, .command), ("⌘]", "]", 30, .command), ("⌘[", "[", 33, .command), ("⌘=", "=", 24, .command),
            ("⌘0", "0", 29, .command), ("回车", "\r", 36, []), ("⌘C", "c", 8, .command), ("字", "字", 0, []), ("空格", " ", 49, []),
        ]
        let (name, text, code, flags) = game.dice.pick(keys)
        game.steps.append("按键 \(name)")
        press(game, text, code, flags)
    }

    /// 左键还按着的时候夹进来的操作
    private func interrupt(_ game: Game) {
        guard let view = game.pressed else { return }
        switch game.dice.roll(5) {
        case 0: game.steps.append("  途中右键"); view.rightMouseDown(with: mouse(.rightMouseDown, point(game), view))
        case 1: game.steps.append("  途中 Esc"); escape(game)
        case 2: game.steps.append("  途中撤销"); press(game, "z", 6, .command)
        case 3:
            let tool = game.dice.pick(AnnotationTool.allCases)
            game.steps.append("  途中按 \(tool.key)")
            press(game, tool.key, 0)
        default: game.steps.append("  途中"); keyboard(game)
        }
    }

    // MARK: - 规矩

    private func check(_ game: Game) {
        guard !game.host.isOver else { return }
        let canvas = game.canvas, views = canvas.views
        let cards = views.filter(\.hasTextCard).count, backdrops = views.filter(\.hasBackdropCard).count
        let pickers = views.filter(\.hasStampPicker).count, editors = views.filter(\.hasPendingText).count
        if views.contains(where: \.isScrolling) {
            if canvas.tool != nil || canvas.isCutting || cards + backdrops + pickers + editors > 0 || canvas.current != nil || !canvas.previews.isEmpty {
                game.fail("长截图时还开着别的：工具 \(String(describing: canvas.tool)) 剪取 \(canvas.isCutting) 卡片 \(cards) 背景 \(backdrops) 贴纸 \(pickers) 输入 \(editors)")
            }
            if views.contains(where: { view in view.subviews.contains { !$0.isHidden && ($0 is ToolbarView || $0 is TextToolBarView || $0 is StyleBarView) } }) { game.fail("长截图时工具栏还在") }
            return
        }
        if canvas.isCutting {
            if canvas.tool != nil { game.fail("剪取时还选着工具 \(canvas.tool!)") }
            if editors > 0 { game.fail("剪取时还在输入文字") }
            if cards + backdrops + pickers > 0 { game.fail("剪取时还开着卡片") }
        }
        if canvas.cut != nil, !canvas.isCutting { game.fail("没在剪取，却还画着要剪掉的范围") }
        if cards + backdrops > 1 { game.fail("同时开着 \(cards) 张文字卡片和 \(backdrops) 张背景卡片") }
        if editors > 1 { game.fail("同时有 \(editors) 个输入框") }
        if (canvas.backdrop != nil) != (backdrops > 0) { game.fail("背景卡片和背景不一致：卡片 \(backdrops)") }
        if pickers > 0, (canvas.tool ?? canvas.selectedAnnotation?.tool) != .stamp { game.fail("没选贴纸，贴纸面板还开着") }
        if cards + backdrops > 0, views.contains(where: { $0.magnification != 1 }) { game.fail("开着卡片时画面还放大着") }
        if canvas.editingTextIndex != nil, editors == 0 { game.fail("没有输入框，却有标注被当成正在编辑而不显示") }
        if let i = canvas.selectedIndex, !canvas.annotations.indices.contains(i) { game.fail("选中的标注不存在") }
        if canvas.tool != nil, canvas.selectedIndex != nil { game.fail("选着工具，又选中了标注") }
        if let sel = canvas.selection {
            if !canvas.unionRect.insetBy(dx: -1, dy: -1).contains(sel) { game.fail("选区超出屏幕：\(sel)") }
            if !canvas.isDragging, sel.width < 1 || sel.height < 1 { game.fail("选区是空的：\(sel)") }
        }
        guard game.pressed == nil else { return }
        // 停下来时：工具栏只在一块屏幕上，按钮的高亮和实际状态一致
        let shown = views.filter { find(ToolbarView.self, in: $0)?.isHidden == false }
        let wanted = (canvas.selection?.width ?? 0) >= 4 && editors == 0
        if wanted != (shown.count == 1) || shown.count > 1 { game.fail("应\(wanted ? "" : "不")显示工具栏，实际有 \(shown.count) 条") }
        for view in views {
            guard let bar = find(TextToolBarView.self, in: view), !bar.isHidden else { continue }
            let expected: TextToolBarView.Item? = canvas.isCutting ? .strip : backdrops > 0 ? .backdrop : cards > 0 ? .recognize : nil
            if bar.activeItem != expected { game.fail("按钮高亮 \(String(describing: bar.activeItem))，实际是 \(String(describing: expected))") }
        }
    }

    private func signature(_ list: [Annotation]) -> [String] {
        list.map { a in
            let c = a.color.usingColorSpace(.sRGB)!
            return "\(a.tool) \(a.points) \(a.text) \(a.fontSize) \(a.width) \(a.number) \(a.variant) \(a.rotation) \(a.textStyle.rawValue) \(a.alignment) \(c.redComponent),\(c.greenComponent),\(c.blueComponent)"
        }
    }

    /// 遮住的地方：换掉底下的内容，导出的图应当一个像素都不变；打码的地方不能留下原来的像素
    private func checkCovers(_ game: Game) {
        let canvas = game.canvas
        guard let view = canvas.views.first, let sel = canvas.selection, sel.width >= 8, sel.height >= 8, canvas.translation == nil,
              canvas.views.allSatisfy({ !$0.isScrolling }) else { return }
        let marks = canvas.outputAnnotations
        guard marks.contains(where: \.coversSource) else { return }
        guard let image = view.renderResult() else { game.fail("导出失败"); return }
        let (w, pixels) = SmartEditTests.rgba(image), scale = CGFloat(image.width) / sel.width
        let lenses = marks.filter { $0.tool == .magnifier || $0.tool == .stamp || $0.tool == .text }.map { $0.hitPath.boundingBoxOfPath.insetBy(dx: -4, dy: -4) }
        for mark in marks where mark.tool.hides && mark.isArea && !mark.isErase {
            let box = AnnotationRenderer.rect(mark.points[0], mark.points[1]).insetBy(dx: 3, dy: 3).intersection(sel)
            guard box.width > 2, box.height > 2, !lenses.contains(where: { $0.intersects(box) }) else { continue }
            for y in Int((sel.maxY - box.maxY) * scale)..<Int((sel.maxY - box.minY) * scale) {
                for x in Int((box.minX - sel.minX) * scale)..<Int((box.maxX - sel.minX) * scale) {
                    let i = (y * w + x) * 4
                    if pixels[i] > 235, pixels[i + 1] < 60, pixels[i + 2] > 235 { game.fail("\(mark.tool) 遮住的地方露出了原来的像素 (\(x), \(y))"); return }
                }
            }
        }
        // 填充和擦除：只看周围，不看底下。擦除按周围的颜色填，紧挨着的两块会互相取色；叠在上面的打码仍取原图，都不算
        func frame(_ mark: Annotation) -> CGRect { AnnotationRenderer.rect(mark.points[0], mark.points[mark.points.count - 1]).insetBy(dx: -4, dy: -4) }
        let erased = marks.indices.filter { marks[$0].isErase }
        let solid = marks.enumerated().filter { i, mark in
            (mark.isFilled || mark.isErase) && mark.rotation == 0 && mark.points.count >= 2 && !erased.contains { $0 != i && frame(marks[$0]).intersects(frame(mark)) }
                && !(mark.isErase && marks.contains { $0.tool.hides && !$0.isErase && $0.hitPath.boundingBoxOfPath.insetBy(dx: -30, dy: -30).intersects(frame(mark)) })
        }.map { _, mark -> CGRect in
            let box = AnnotationRenderer.rect(mark.points[0], mark.points[mark.points.count - 1])
            return mark.tool == .ellipse ? box.insetBy(dx: box.width * 0.16 + 2, dy: box.height * 0.16 + 2) : box.insetBy(dx: 2, dy: 2)
        }.filter { $0.width > 3 && $0.height > 3 }
        guard !solid.isEmpty, canvas.current == nil, canvas.previews.isEmpty, canvas.editingTextIndex == nil else { return }
        guard let same = twin(of: canvas, marks, changing: []), let other = twin(of: canvas, marks, changing: solid) else { game.fail("对照图导出失败"); return }
        let (_, original) = SmartEditTests.rgba(same), (_, changed) = SmartEditTests.rgba(other)
        let different = pixels.indices.filter { abs(Int(original[$0]) - Int(changed[$0])) > 1 }
        guard let i = different.first else { return }
        let xs = different.map { $0 / 4 % w }, ys = different.map { $0 / 4 / w }
        game.fail("改了遮挡底下的内容，导出图也变了：\(different.count) 处，横 \(xs.min()!)–\(xs.max()!) 竖 \(ys.min()!)–\(ys.max()!)，如 \(original[i]) → \(changed[i])，"
            + "选区 \(sel) 密度 \(scale)，盖住 \(solid)，标注 \(marks.map { "\($0.tool)/\($0.variant) \($0.points.first!) \($0.points.last!)" })")
    }

    /// 同样的屏幕、选区和标注再导出一张，boxes 里的画面换成别的颜色
    private func twin(of canvas: CaptureCanvas, _ marks: [Annotation], changing boxes: [CGRect]) -> CGImage? {
        let twin = CaptureCanvas(mode: .screenshot)
        defer { twin.detachViews() }
        for source in canvas.views {
            let k = source.pixelScale, area = source.imageRect, w = source.snapshot.image.width
            var data = SmartEditTests.rgba(source.snapshot.image).bytes
            for box in boxes.map({ $0.intersection(area) }) where !box.isNull && box.width > 1 && box.height > 1 {
                let left = Int(((box.minX - area.minX) * k).rounded(.up)), right = max(left, Int((box.maxX - area.minX) * k))
                for y in Int(((area.maxY - box.maxY) * k).rounded(.up))..<Int((area.maxY - box.minY) * k) {
                    for x in left..<right { (data[(y * w + x) * 4], data[(y * w + x) * 4 + 1], data[(y * w + x) * 4 + 2]) = (0, 160, 40) }
                }
            }
            let copy = SelectionView(snapshot: ScreenSnapshot(screen: source.snapshot.screen, image: Self.image(data, w, source.snapshot.image.height), area: area), canvas: twin)
            copy.frame = CGRect(origin: .zero, size: area.size)
            copy.setBoundsOrigin(area.origin)
        }
        twin.selection = canvas.selection
        twin.load(marks)
        return twin.views.first?.renderResult()
    }

    /// 每按一次 Esc 都要退掉一层，几次之内必须退出；标注在退出之前一个都不能少
    private func checkEscape(_ game: Game) {
        guard !game.host.isOver else { return }
        let marks = signature(game.canvas.annotations)
        for _ in 0..<6 {
            escape(game)
            if signature(game.canvas.annotations) != marks { game.fail("Esc 改动了已有的标注"); return }
            if game.host.isOver { return }
            check(game)
        }
        game.fail("连按 6 次 Esc 还没有退出")
    }

    private func checkUndo(_ game: Game) {
        guard !game.host.isOver, let view = game.canvas.views.first, !view.isScrolling else { return }
        let canvas = game.canvas
        canvas.commitPendingText()
        let last = signature(canvas.annotations)
        var count = 0
        while canvas.canUndo, count < 60 { view.undo(); count += 1 }
        if count < 50, !canvas.annotations.isEmpty { game.fail("撤销到底还剩 \(canvas.annotations.count) 个标注") }
        if count < 50, canvas.translation == nil, let sel = canvas.selection, sel.width >= 1, sel.height >= 1 {
            if view.renderResult().map({ SmartEditTests.rgba($0).bytes }) != view.renderResult(translated: false, annotated: false).map({ SmartEditTests.rgba($0).bytes }) { game.fail("撤销到底后和原图不一样") }
        }
        for _ in 0..<count { press(game, "z", 6, [.command, .shift]) }
        if canvas.selection != nil, signature(canvas.annotations) != last { game.fail("撤销再重做，和之前不一样：\(canvas.annotations.count) 个，原来 \(last.count) 个") }
    }

    private func play(seed: Int, steps: Int) throws -> Game {
        restoreSettings()
        let game = try Game(seed: seed)
        FuzzMenus.dice = Dice(seed &+ 7)
        defer { game.close() }
        for i in 0..<steps {
            step(game)
            check(game)
            if game.problem == nil, i % 9 == 8, !game.host.isOver { checkCovers(game) }
            if game.problem != nil || game.host.isOver { break }
        }
        if game.problem == nil, !game.host.isOver { checkCovers(game) }
        if game.problem == nil { checkUndo(game) }
        if game.problem == nil { check(game) }
        if game.problem == nil { checkEscape(game) }
        return game
    }

    /// 随机操作查出来的：拖着要剪掉的范围时按 Esc，继续拖再松手，照样会剪
    func testEscapeWhileDraggingCancelsTheCut() throws {
        let game = try Game(seed: 5), canvas = game.canvas, view = canvas.views[0]
        defer { game.close() }
        canvas.selection = CGRect(x: 100, y: 100, width: 400, height: 300)
        canvas.refreshBars()
        toolbar(game, .strip)
        view.mouseDown(with: mouse(.leftMouseDown, CGPoint(x: 200, y: 200), view))
        view.mouseDragged(with: mouse(.leftMouseDragged, CGPoint(x: 205, y: 260), view))
        XCTAssertNotNil(canvas.cut)
        escape(game)
        XCTAssertFalse(game.host.isOver, "先退出剪取，不退出截图")
        view.mouseDragged(with: mouse(.leftMouseDragged, CGPoint(x: 210, y: 300), view))
        view.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 210, y: 300), view))
        XCTAssertFalse(game.host.commands.contains { if case .cutStrip = $0 { return true } else { return false } })
        XCTAssertEqual(canvas.selection, CGRect(x: 100, y: 100, width: 400, height: 300))
        XCTAssertTrue(find(ToolbarView.self, in: view)?.isHidden == false)
    }

    /// 随机操作查出来的：背景卡片开着就进长截图，卡片只是藏起来，第一次 Esc 没有反应
    func testScrollingClosesEverythingElse() throws {
        for change in [ToolbarCommand.backdrop, .strip, .tool(.pen)] {
            let game = try Game(seed: 5), canvas = game.canvas
            defer { game.close() }
            canvas.selection = CGRect(x: 100, y: 100, width: 400, height: 300)
            canvas.refreshBars()
            toolbar(game, change)
            toolbar(game, .scroll)
            XCTAssertEqual(canvas.activity, .scrolling)
            XCTAssertNil(canvas.backdrop)
            escape(game)
            XCTAssertTrue(game.host.isOver, "\(change)")
        }
    }

    func testRandomOperationsKeepTheRules() async throws {
        let count = ProcessInfo.processInfo.environment["SNIPGO_FUZZ"].flatMap(Int.init) ?? 150
        let first = ProcessInfo.processInfo.environment["SNIPGO_FUZZ_SEED"].flatMap(Int.init) ?? 1
        var problems: [String: (count: Int, example: String)] = [:], played = 0
        let start = Date()
        for seed in first..<(first + count) {
            let game = try autoreleasepool { try play(seed: seed, steps: 70) }
            played += game.steps.count
            if let problem = game.problem {
                let kind = String(problem.prefix(while: { !"：(0123456789".contains($0) }))
                problems[kind, default: (0, "种子 \(seed)：\(problem)\n    " + game.steps.suffix(14).joined(separator: "\n    "))].count += 1
            }
            if seed % 20 == 0 { await Task.yield() }
        }
        print("随机操作：\(count) 局，\(played) 步，\(String(format: "%.1f", Date().timeIntervalSince(start))) 秒")
        for (_, value) in problems.sorted(by: { $0.value.count > $1.value.count }) { XCTFail("\(value.count) 局出现，例如 \(value.example)") }
        XCTAssertGreaterThan(played, count * 15, "大多数局很早就退出了，没测到东西")
    }
}

/// 弹出菜单会停在那里等人选。测试时改成直接随机选一项，或者不选
@MainActor
private enum FuzzMenus {
    static var dice: CaptureFuzzTests.Dice?
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        method_exchangeImplementations(class_getInstanceMethod(NSMenu.self, #selector(NSMenu.popUp(positioning:at:in:)))!,
                                       class_getInstanceMethod(NSMenu.self, #selector(NSMenu.fuzz_popUp(positioning:at:in:)))!)
        method_exchangeImplementations(class_getClassMethod(NSMenu.self, #selector(NSMenu.popUpContextMenu(_:with:for:)))!,
                                       class_getClassMethod(NSMenu.self, #selector(NSMenu.fuzz_popUpContextMenu(_:with:for:)))!)
    }

    static func choose(from menu: NSMenu) {
        guard dice != nil, !dice!.chance(30) else { return }
        let items = menu.items.filter { $0.action != nil && $0.title != "自定义…" }   // 这一项会再弹一个对话框
        guard !items.isEmpty else { return }
        let item = dice!.pick(items)
        _ = (item.target as? NSObject)?.perform(item.action!, with: item)
    }
}

extension NSMenu {
    @objc fileprivate func fuzz_popUp(positioning item: NSMenuItem?, at location: NSPoint, in view: NSView?) -> Bool {
        MainActor.assumeIsolated { FuzzMenus.choose(from: self) }
        return true
    }
    @objc fileprivate class func fuzz_popUpContextMenu(_ menu: NSMenu, with event: NSEvent, for view: NSView) {
        MainActor.assumeIsolated { FuzzMenus.choose(from: menu) }
    }
}
