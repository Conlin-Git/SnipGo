import AppKit
import AVFoundation
import XCTest
@testable import SnipGo

/// 几个功能碰到一起时的回归测试：识字占满线程、剪取时改用别的工具、叠在一起的窗口、钉图开着时的焦点、鼠标顶在屏幕最上沿等
@MainActor
final class InteractionFixTests: XCTestCase {
    private final class Recorder: SelectionViewDelegate {
        var commands: [ToolbarCommand] = []
        var cuts: Int { commands.filter { if case .cutStrip = $0 { return true } else { return false } }.count }
        func selectionViewDidBegin(_ view: SelectionView) {}
        func selectionViewDidSelect(_ view: SelectionView) {}
        func selectionView(_ view: SelectionView, perform command: ToolbarCommand) { commands.append(command) }
    }

    private let recorder = Recorder()
    private var anchor: NSWindow!
    private var folder: URL!

    override func setUp() async throws {
        QuietWindows.install()
        // 留一个看不见的窗口，截图结束时应用不会被隐藏
        anchor = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
        anchor.isReleasedWhenClosed = false
        anchor.alphaValue = 0
        anchor.orderFrontRegardless()
        folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-interaction-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDown() async throws {
        anchor.close()
        try? FileManager.default.removeItem(at: folder)
    }

    /// 800×600 pt 的一块屏幕，坐标原点在左下角
    private func makeView(windows: [CapturableWindow] = [], _ draw: @escaping () -> Void = {}) throws -> (NSWindow, SelectionView, CaptureCanvas) {
        let canvas = CaptureCanvas(mode: .screenshot, windows: windows)
        let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: SmartEditTests.page(CGSize(width: 1600, height: 1200), draw)), canvas: canvas)
        view.delegate = recorder
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return (window, view, canvas)
    }

    private func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, _ view: SelectionView) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: try XCTUnwrap(view.window).windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: view.mouseMoved(with: event)
        }
    }

    private func key(_ text: String, _ flags: NSEvent.ModifierFlags = [], _ code: UInt16 = 0) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? { view.subviews.lazy.compactMap { ($0 as? T) ?? self.find(type, in: $0) }.first }

    private func wait(_ what: String, _ seconds: Double = 5, until ready: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ready(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready(), what)
    }

    // MARK: 识字

    /// 同时识字的张数达到核数时，识字和其他后台任务（复制、保存用的就是这种）都要照常完成，不能互相等死
    func testManyRecognitionsLeaveOtherWorkRunning() async throws {
        let image = SmartEditTests.page(CGSize(width: 900, height: 500)) { SmartEditTests.text("Quarterly report 2026", 60, 300, size: 40) }
        _ = try await TextRecognizer.recognize(image)
        let count = ProcessInfo.processInfo.activeProcessorCount + 2, done = expectation(description: "识字都有结果"), alive = expectation(description: "其他后台任务照常执行")
        done.expectedFulfillmentCount = count
        for _ in 0..<count { Task { if let found = try? await TextRecognizer.recognize(image), !found.isEmpty { done.fulfill() } } }
        try await Task.sleep(for: .milliseconds(200))
        Task { _ = await Task.detached(priority: .userInitiated) { 1 }.value; alive.fulfill() }
        await fulfillment(of: [done, alive], timeout: 60)
    }

    /// 反复开关荧光笔，同一个选区只认一次；换了选区重新认，截图结束就停下
    func testHighlighterLooksForLinesOnce() async throws {
        let (window, view, canvas) = try makeView { SmartEditTests.text("Quarterly report", 200, 700, size: 60) }
        defer { canvas.detachViews(); window.close() }
        canvas.selection = CGRect(x: 0, y: 0, width: 800, height: 600)
        view.keyDown(with: try key("h"))
        let first = try XCTUnwrap(canvas.lineSearch)
        for _ in 0..<8 { view.keyDown(with: try key("h")) }
        XCTAssertEqual(canvas.lineSearch?.task, first.task, "还在认，不重复开始")
        try await wait("认出各行", 30) { canvas.textLines(in: canvas.selection)?.isEmpty == false }
        XCTAssertNil(canvas.lineSearch)
        canvas.tool = nil
        view.keyDown(with: try key("h"))
        XCTAssertNil(canvas.lineSearch, "已经认过")
        canvas.tool = nil
        canvas.selection = CGRect(x: 100, y: 300, width: 600, height: 200)
        view.keyDown(with: try key("h"))
        let second = try XCTUnwrap(canvas.lineSearch)
        canvas.detachViews()
        XCTAssertTrue(second.task.isCancelled)
        XCTAssertNil(canvas.lineSearch)
    }

    // MARK: 截图界面

    /// 点了「剪掉一段」又改用别的功能，之后在图上拖动不能再剪掉内容
    func testChoosingAnotherFeatureLeavesCutting() throws {
        for change in ["工具栏", "快捷键", "识字", "背景"] {
            let (window, view, canvas) = try makeView()
            defer { canvas.detachViews(); window.close() }
            canvas.selection = CGRect(x: 100, y: 200, width: 500, height: 300)
            canvas.refreshBars()
            let bar = try XCTUnwrap(find(TextToolBarView.self, in: view)), saved = AppSettings.defaults.object(forKey: SettingsKey.backdrop)
            defer { AppSettings.defaults.set(saved, forKey: SettingsKey.backdrop) }
            bar.onCommand?(.strip)
            XCTAssertTrue(canvas.isCutting)
            switch change {
            case "工具栏": try XCTUnwrap(find(ToolbarView.self, in: view)).onCommand?(.tool(.rect))
            case "快捷键": view.keyDown(with: try key("r"))
            case "识字": bar.onCommand?(.recognizeText)
            default: bar.onCommand?(.backdrop)
            }
            XCTAssertFalse(canvas.isCutting, change)
            try mouse(.leftMouseDown, 200, 300, view)
            try mouse(.leftMouseDragged, 260, 420, view)
            try mouse(.leftMouseUp, 260, 420, view)
            XCTAssertEqual(recorder.cuts, 0, change)
            if change == "工具栏" || change == "快捷键" { XCTAssertEqual(canvas.annotations.map(\.tool), [.rect], change) }
        }
        // 剪取本身照常
        let (window, view, canvas) = try makeView()
        defer { canvas.detachViews(); window.close() }
        canvas.selection = CGRect(x: 100, y: 200, width: 500, height: 300)
        canvas.tool = .rect
        canvas.refreshBars()
        try XCTUnwrap(find(TextToolBarView.self, in: view)).onCommand?(.strip)
        XCTAssertNil(canvas.tool)
        try mouse(.leftMouseDown, 200, 300, view)
        try mouse(.leftMouseDragged, 210, 420, view)
        try mouse(.leftMouseUp, 210, 420, view)
        XCTAssertEqual(recorder.cuts, 1)
        XCTAssertFalse(canvas.isCutting)
    }

    /// 文字工具开着时，点已有文字是接着改它，点空白处才新建
    func testTextToolReopensExistingText() throws {
        let (window, view, canvas) = try makeView()
        defer { canvas.detachViews(); window.close() }
        canvas.selection = CGRect(x: 100, y: 200, width: 500, height: 300)
        canvas.load([Annotation(tool: .text, color: .red, width: 0, points: [CGPoint(x: 200, y: 400)], text: "已有文字", fontSize: 32)])
        canvas.tool = .text
        try mouse(.leftMouseDown, 220, 385, view)
        try mouse(.leftMouseUp, 220, 385, view)
        let input = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(input.string, "已有文字")
        input.string = "改过的文字"
        canvas.commitPendingText()
        XCTAssertEqual(canvas.annotations.map(\.text), ["改过的文字"])
        XCTAssertEqual(canvas.tool, .text, "改完还能接着写")
        try mouse(.leftMouseDown, 220, 260, view)
        let other = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(other.string, "")
        other.string = "新的"
        canvas.commitPendingText()
        XCTAssertEqual(canvas.annotations.map(\.text), ["改过的文字", "新的"])
    }

    /// ⇧⌘C 是拷贝标注。没选中标注时不能当成 ⌘C 把整张图复制走并退出截图
    func testCopyingNoAnnotationKeepsTheCapture() throws {
        let (window, view, canvas) = try makeView()
        defer { canvas.detachViews(); window.close(); CaptureCanvas.clipboard = [] }
        canvas.selection = CGRect(x: 100, y: 200, width: 500, height: 300)
        canvas.load([Annotation(tool: .rect, color: .red, width: 4, points: [CGPoint(x: 200, y: 300), CGPoint(x: 300, y: 400)])])
        XCTAssertTrue(view.performKeyEquivalent(with: try key("c", [.command, .shift], 8)))
        XCTAssertTrue(recorder.commands.isEmpty)
        XCTAssertNotNil(canvas.message)
        canvas.selectedIndex = 0
        XCTAssertTrue(view.performKeyEquivalent(with: try key("c", [.command, .shift], 8)))
        XCTAssertEqual(CaptureCanvas.clipboard.count, 1)
        XCTAssertTrue(recorder.commands.isEmpty)
        XCTAssertTrue(view.performKeyEquivalent(with: try key("c", .command, 8)))
        XCTAssertEqual(recorder.commands.count, 1, "⌘C 照常复制整张图")
    }

    /// 单击被挡住一部分的窗口，贴出来的是点中的那个，不是盖住它中心的那个
    func testClickedWindowWinsOverTheOneCoveringItsCenter() throws {
        let front = CapturableWindow(id: 1, rect: CGRect(x: 200, y: 150, width: 400, height: 300)), back = CapturableWindow(id: 2, rect: CGRect(x: 100, y: 100, width: 600, height: 400))
        let (window, view, canvas) = try makeView(windows: [front, back])
        defer { canvas.detachViews(); window.close() }
        func click(_ x: CGFloat, _ y: CGFloat) throws {
            canvas.selection = nil
            try mouse(.mouseMoved, x, y, view)
            try mouse(.leftMouseDown, x, y, view)
            try mouse(.leftMouseUp, x, y, view)
        }
        try click(120, 120)
        XCTAssertEqual(canvas.selection, back.rect)
        XCTAssertEqual(canvas.windowForSelection?.id, 2)
        try click(400, 300)
        XCTAssertEqual(canvas.windowForSelection?.id, 1)
        try click(30, 30)
        XCTAssertNil(canvas.clickedWindow, "点在没有窗口的地方")
        // 拖出一块区域时仍取区域所在的窗口，不受上一次单击影响
        canvas.selection = nil
        try mouse(.leftMouseDown, 300, 200, view)
        try mouse(.leftMouseDragged, 500, 400, view)
        try mouse(.leftMouseUp, 500, 400, view)
        XCTAssertEqual(canvas.windowForSelection?.id, 1)
    }

    // MARK: 剪掉一段之后的撤销

    /// 随意画几笔、剪几次，再一路撤销：每一步都回到之前的画面和标注
    func testUndoWalksBackThroughCutsAndAnnotations() async throws {
        let capture = CaptureCoordinator.shared, image = SmartEditTests.page(CGSize(width: 500, height: 700)) {
            for i in 0..<35 { NSColor(hue: CGFloat(i) / 35, saturation: 0.7, brightness: 0.9, alpha: 1).setFill(); NSRect(x: i * 9, y: i * 20, width: 180, height: 20).fill() }
        }
        let url = folder.appending(path: "a.png")
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
        defer { capture.cancel() }
        func shown() -> SelectionView? { NSApp.windows.compactMap { $0 as? OverlayWindow }.filter(\.isVisible).compactMap { ($0.contentView as? OverlayContentView)?.selectionView }.first }
        func view() throws -> SelectionView { try XCTUnwrap(shown()) }
        func state() throws -> (Data, [[CGPoint]]) {
            let view = try view(), sel = try XCTUnwrap(view.selection), zoom = view.snapshot.zoom
            let marks = view.annotations.map { $0.mapped(offset: CGPoint(x: -sel.minX, y: -sel.minY), scale: 1 / zoom).points.map { CGPoint(x: ($0.x * 50).rounded(), y: ($0.y * 50).rounded()) } }
            return (try XCTUnwrap(view.renderResult(annotated: false)?.dataProvider?.data as Data?), marks)
        }
        for order in ["画画剪画剪", "剪画画画", "画剪剪画", "画剪画屏画"] {
            capture.edit(imageAt: url)
            try await wait("打开图片") { shown()?.selection != nil }
            var states: [(Data, [[CGPoint]])] = []
            for (n, step) in order.enumerated() {
                let sel = try XCTUnwrap(try view().selection)
                if step == "屏" {   // 显示器有变化，换到现有屏幕上接着改
                    capture.adapt(to: [ScreenPlace(id: 999, frame: CGRect(x: 0, y: 0, width: 640, height: 480), scale: 1)])
                    continue
                }
                states.append(try state())
                if step == "画" {
                    try view().canvas.changeAnnotations { $0.append(Annotation(tool: .rect, color: .red, width: 4, points: [CGPoint(x: sel.minX + 10 + CGFloat(n) * 12, y: sel.minY + 20), CGPoint(x: sel.midX, y: sel.midY)])) }
                } else {
                    let cut = try XCTUnwrap(StripCut(from: CGPoint(x: sel.midX, y: sel.maxY - 60), to: CGPoint(x: sel.midX, y: sel.maxY - 20), in: sel))
                    capture.selectionView(try view(), perform: .cutStrip(cut))
                }
            }
            while let old = states.popLast() {
                try view().undo()
                let now = try state()
                XCTAssertTrue(now.0 == old.0, "\(order)：撤到第 \(states.count) 步，画面")
                XCTAssertEqual(now.1, old.1, "\(order)：撤到第 \(states.count) 步，标注")
            }
            XCTAssertFalse(try view().canvas.canUndo || view().canvas.canRestoreCut, order)
            capture.cancel()
        }
    }

    // MARK: 焦点

    /// 桌面上有钉图，或者 SnipGo 还开着别的窗口时，截完图焦点也要还给原来的应用
    func testFocusReturnsWhilePinsAreOnScreen() async throws {
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { throw XCTSkip("需要有别的应用在前面") }
        let capture = CaptureCoordinator.shared, shots = NSScreen.screens.map { ScreenSnapshot(screen: $0, image: SmartEditTests.page(CGSize(width: 40, height: 30)) {}) }, old = capture.activate
        var returned: [pid_t] = []
        capture.activate = { returned.append($0.processIdentifier) }
        capture.takeScreens = { shots }
        PinManager.pin(SmartEditTests.page(CGSize(width: 40, height: 40)) {}, frame: CGRect(x: 100, y: 100, width: 40, height: 40), pointSize: CGSize(width: 40, height: 40), remember: false)
        defer { capture.takeScreens = nil; capture.cancel(); capture.activate = old; PinManager.closeAll() }
        let pin = try XCTUnwrap(NSApp.windows.compactMap { $0 as? PinWindow }.last)
        XCTAssertTrue(pin.isVisible)
        XCTAssertFalse(pin.canHide, "应用被隐藏时钉图仍留在桌面上")
        capture.start(mode: .screenshot)
        try await wait("遮罩出现") { NSApp.windows.contains { $0 is OverlayWindow && $0.isVisible } }
        capture.cancel()
        XCTAssertEqual(returned.count, 1)
        XCTAssertTrue(pin.isVisible)
    }

    /// 标尺铺满屏幕时，Esc 先关标尺，轮不到停止录屏
    func testEscapeClosesTheRulerFirst() throws {
        let ruler = ScreenRuler(), delegate = AppDelegate()
        ScreenRuler.current = ruler
        ruler.show([ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: SmartEditTests.page(CGSize(width: 200, height: 100)) {})])
        XCTAssertTrue(delegate.handleEscape())
        XCTAssertNil(ScreenRuler.current)
        XCTAssertFalse(NSApp.windows.contains { $0 is OverlayWindow && $0.isVisible })
        XCTAssertFalse(delegate.handleEscape(), "没有别的可关")
    }

    /// 开着标尺时去编辑图片，标尺要先收起，否则它留在编辑界面底下，第一次 Esc 关的是看不见的标尺
    func testEditingClosesTheRuler() async throws {
        let url = folder.appending(path: "a.png"), capture = CaptureCoordinator.shared, ruler = ScreenRuler()
        try NSBitmapImageRep(cgImage: SmartEditTests.page(CGSize(width: 200, height: 100)) {}).representation(using: .png, properties: [:])?.write(to: url)
        ScreenRuler.current = ruler
        ruler.show([ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: SmartEditTests.page(CGSize(width: 200, height: 100)) {})])
        defer { ScreenRuler.current?.close(); capture.cancel() }
        capture.edit(imageAt: url)
        try await wait("打开图片") { !capture.isPreparingSelection && NSApp.windows.contains { $0.isVisible && ($0.contentView as? OverlayContentView)?.selectionView.selection != nil } }
        XCTAssertNil(ScreenRuler.current)
        XCTAssertTrue(AppDelegate().handleEscape())
        XCTAssertFalse(capture.isActive, "按一次 Esc 就退出编辑")
    }

    // MARK: 屏幕最上沿

    /// 鼠标顶到最上沿时，系统给出的位置正好等于屏幕上边界；上下叠放的屏幕也不能认错
    func testTopEdgeBelongsToTheScreenUnderIt() throws {
        for screen in NSScreen.screens {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: screen.frame.midX, y: NSScreen.screens[0].frame.maxY - screen.frame.maxY), mouseButton: .left).flatMap(NSEvent.init(cgEvent:)))
            XCTAssertEqual(event.locationInWindow.y, screen.frame.maxY)
            XCTAssertEqual(NSScreen.with(event.locationInWindow), screen)
        }
        let canvas = CaptureCanvas(mode: .screenshot), main = try XCTUnwrap(NSScreen.main)
        var windows: [NSWindow] = []
        let views = [CGFloat(600), 0].map { y -> SelectionView in   // 上面的屏幕排在前面
            let image = SmartEditTests.page(CGSize(width: 800, height: 600)) { NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill(); NSRect(x: 0, y: 599, width: 800, height: 1).fill() }
            let view = SelectionView(snapshot: ScreenSnapshot(screen: main, image: image), canvas: canvas), window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            view.setBoundsOrigin(CGPoint(x: 0, y: y))
            window.contentView?.addSubview(view)
            windows.append(window)
            return view
        }
        defer { canvas.detachViews(); windows.forEach { $0.close() } }
        let top = CGPoint(x: 300, y: 600)
        XCTAssertTrue(canvas.view(containing: top) === views[1])
        XCTAssertTrue(canvas.view(containing: CGPoint(x: 300, y: 600.5)) === views[0])
        XCTAssertEqual(views[1].sample(at: top)?.color.hex, "#FF0000", "取得到最上面一行的颜色")
        canvas.cursor = top
        XCTAssertEqual(views.map { $0.subviews.first?.isHidden }, [true, false], "放大镜只出现在下面那块屏幕")
        // 录全屏时点菜单栏
        let pointer = RecordingPointer(region: CGRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertEqual(pointer.state(at: top).position, top)
        XCTAssertNil(pointer.state(at: CGPoint(x: 300, y: 600.5)).position)
    }

    // MARK: 快捷键名称

    /// 重新录一遍默认的快捷键，显示和原来一样；没有字符的键也有名字
    func testShortcutsAreNamedByKey() throws {
        func event(_ code: CGKeyCode, _ flags: CGEventFlags) throws -> NSEvent {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            event.flags = flags
            return try XCTUnwrap(NSEvent(cgEvent: event))
        }
        for action in [HotKeyAction.capture, .record, .recent] {
            let shortcut = try XCTUnwrap(action.defaultShortcut)
            var flags: CGEventFlags = []
            if shortcut.modifiers.contains(.command) { flags.insert(.maskCommand) }
            if shortcut.modifiers.contains(.shift) { flags.insert(.maskShift) }
            if shortcut.modifiers.contains(.option) { flags.insert(.maskAlternate) }
            if shortcut.modifiers.contains(.control) { flags.insert(.maskControl) }
            XCTAssertEqual(Shortcut(recorded: try event(CGKeyCode(shortcut.keyCode), flags)), shortcut)
        }
        for (code, name) in [(115, "↖"), (119, "↘"), (116, "⇞"), (121, "⇟"), (117, "⌦"), (76, "⌅"), (105, "F13"), (90, "F20"), (0, "A"), (27, "-")] as [(CGKeyCode, String)] {
            XCTAssertEqual(Shortcut(recorded: try event(code, .maskCommand))?.displayString, "⌘" + name)
            XCTAssertEqual(Shortcut(recorded: try event(code, [.maskCommand, .maskShift]))?.displayString, "⇧⌘" + name)
        }
        XCTAssertEqual(KeystrokeOverlay.text(for: try event(21, [.maskCommand, .maskShift])), "⇧⌘4", "录屏里的按键提示也一样")
    }

    // MARK: 录屏

    /// 范围收到偶数像素后，输出和采集范围一一对应，系统不用缩放；最多少录一个像素，左上角不动
    func testRecordedRegionIsNeverRescaled() {
        for scale in [CGFloat(1), 2] {
            for w in stride(from: CGFloat(4), to: 1200, by: 37.5) {
                for h in stride(from: CGFloat(4.5), to: 800, by: 41) {
                    let rect = CGRect(x: 12.5, y: 30, width: (w * scale).rounded() / scale, height: (h * scale).rounded() / scale), even = RecordingResolution.evenRegion(rect, scale: scale)
                    let pixels = CGSize(width: even.width * scale, height: even.height * scale)
                    XCTAssertEqual(RecordingResolution.original.outputSize(for: pixels), pixels)
                    XCTAssertEqual(CGPoint(x: even.minX, y: even.maxY), CGPoint(x: rect.minX, y: rect.maxY))
                    XCTAssertTrue(rect.contains(even))
                    XCTAssertLessThanOrEqual(max(rect.width - even.width, rect.height - even.height) * scale, 1)
                }
            }
        }
        let full = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        XCTAssertEqual(RecordingResolution.evenRegion(full, scale: 2), full)
        let dot = CGRect(x: 0, y: 0, width: 1, height: 1)
        XCTAssertEqual(RecordingResolution.evenRegion(dot, scale: 1), dot, "不能放大到屏幕外")
    }

    /// 没有改动时按 ⌘S 不重新导出，也不把现有视频移到废纸篓
    func testSaveShortcutDoesNothingWithoutChanges() async throws {
        let oldProjects = RecordingStore.directory, oldRecent = RecentRecordings.file
        RecordingStore.directory = folder.appending(path: "Projects")
        RecentRecordings.file = folder.appending(path: "recordings.json")
        defer { (RecordingStore.directory, RecentRecordings.file) = (oldProjects, oldRecent) }
        let url = folder.appending(path: "成片.mp4"), writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<10 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            adaptor.append(RecordingLayersTests.buffer(160, 90) { $0.setFillColor(CGColor(gray: CGFloat(i) / 10, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 160, height: 90)) }, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        RecordingEditor.open(try await RecordingStore.forEditing(url, info: RecordingInfo()), url: url)
        let window = try XCTUnwrap(NSApp.windows.first { $0.representedURL == url })
        defer { window.close() }
        let before = try XCTUnwrap(ControlFileIdentity(url.path))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("s", .command, 1)))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(ControlFileIdentity(url.path), before, "还是原来那个文件")
        // 成片被删掉以后，没有改动也能重新存回来
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("s", .command, 1)))
        try await wait("重新存出成片", 10) { FileManager.default.fileExists(atPath: url.path) }
    }
}
