import AppKit
import SnipCore
import XCTest
@testable import SnipGo

/// 截图界面的关闭顺序、误触、撤销合并、擦除预览和多屏
@MainActor
final class CaptureEditFixTests: XCTestCase {
    private final class Recorder: SelectionViewDelegate {
        var commands: [ToolbarCommand] = []
        var cancels: Int { commands.filter { if case .cancel = $0 { return true } else { return false } }.count }
        func selectionViewDidBegin(_ view: SelectionView) {}
        func selectionViewDidSelect(_ view: SelectionView) {}
        func selectionView(_ view: SelectionView, perform command: ToolbarCommand) { commands.append(command) }
    }

    private var windows: [NSWindow] = []
    private var canvases: [CaptureCanvas] = []
    private var saved: [String: Any?] = [:]

    override func setUp() async throws {
        QuietWindows.install()
        saved[SettingsKey.backdrop] = AppSettings.defaults.object(forKey: SettingsKey.backdrop)
    }

    override func tearDown() async throws {
        for (key, value) in saved { AppSettings.defaults.set(value, forKey: key) }
        canvases.forEach { $0.detachViews() }
        windows.forEach { $0.close() }
        windows = []
        canvases = []
    }

    /// 一块虚拟屏幕；x 为它在全局坐标里的左边，scale 为像素密度
    private func screen(_ canvas: CaptureCanvas, x: CGFloat = 0, size: CGSize = CGSize(width: 800, height: 600), scale: CGFloat = 2, image: CGImage? = nil) throws -> (SelectionView, Recorder) {
        let picture = image ?? SmartEditTests.page(CGSize(width: size.width * scale, height: size.height * scale)) {}
        let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: picture, area: CGRect(x: x, y: 0, width: size.width, height: size.height)), canvas: canvas)
        let window = NSWindow(contentRect: CGRect(x: -9000, y: -9000, width: size.width, height: size.height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = CGRect(origin: .zero, size: size)
        view.setBoundsOrigin(CGPoint(x: x, y: 0))
        window.contentView?.addSubview(view)
        let recorder = Recorder()
        view.delegate = recorder
        windows.append(window)
        if !canvases.contains(where: { $0 === canvas }) { canvases.append(canvas) }
        objc_setAssociatedObject(view, "recorder", recorder, .OBJC_ASSOCIATION_RETAIN)
        return (view, recorder)
    }

    private func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, _ view: SelectionView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x - view.bounds.minX, y: y), modifierFlags: .command, timestamp: 0, windowNumber: try XCTUnwrap(view.window).windowNumber, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private var escape: NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
    }

    private func box(_ tool: AnnotationTool, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, variant: Int = 0) -> Annotation {
        Annotation(tool: tool, color: .red, width: 4, points: [CGPoint(x: x, y: y), CGPoint(x: x + w, y: y + h)], variant: variant)
    }

    // MARK: 关闭顺序和误触

    func testEscapeClosesTheBackdropFirst() throws {
        let canvas = CaptureCanvas(mode: .screenshot), (left, recorder) = try screen(canvas), (right, other) = try screen(canvas, x: 800)
        canvas.selection = CGRect(x: 100, y: 100, width: 300, height: 200)
        left.toggleBackdrop()
        XCTAssertNotNil(canvas.backdrop)
        right.keyDown(with: escape)   // 焦点在另一块屏幕
        XCTAssertNil(canvas.backdrop, "先关卡片")
        XCTAssertEqual(recorder.cancels + other.cancels, 0)
        left.keyDown(with: escape)
        XCTAssertEqual(recorder.cancels, 1, "再按才退出")
    }

    func testRightClickDoesNotThrowWorkAway() throws {
        let canvas = CaptureCanvas(mode: .screenshot), (view, recorder) = try screen(canvas)
        canvas.selection = CGRect(x: 100, y: 100, width: 400, height: 300)
        view.toggleBackdrop()
        view.rightMouseDown(with: try event(.rightMouseDown, 200, 200, view))
        XCTAssertNil(canvas.backdrop)
        canvas.begin(.cutting(nil))
        view.rightMouseDown(with: try event(.rightMouseDown, 200, 200, view))
        XCTAssertFalse(canvas.isCutting)
        // 左键拖着选区时误触右键
        view.mouseDown(with: try event(.leftMouseDown, 300, 250, view))
        view.mouseDragged(with: try event(.leftMouseDragged, 340, 260, view))
        view.rightMouseDown(with: try event(.rightMouseDown, 340, 260, view))
        XCTAssertEqual(recorder.cancels, 0)
        view.mouseDragged(with: try event(.leftMouseDragged, 350, 270, view))
        view.mouseUp(with: try event(.leftMouseUp, 350, 270, view))
        XCTAssertEqual(canvas.selection, CGRect(x: 150, y: 120, width: 400, height: 300), "拖动照常完成")
        view.rightMouseDown(with: try event(.rightMouseDown, 300, 250, view))
        XCTAssertEqual(recorder.cancels, 1, "没有别的可关时照旧退出")
    }

    /// 停止之前发出的查询，结果不能再盖回来
    func testLateElementResultsAreDropped() async throws {
        let picker = ElementPicker(), window = CapturableWindow(id: 1, rect: CGRect(x: 0, y: 0, width: 300, height: 300), pid: ProcessInfo.processInfo.processIdentifier)
        var results = 0
        picker.onChange = { _ in results += 1 }
        picker.look(at: CGPoint(x: 10, y: 10), in: window)
        picker.stop()
        picker.onChange = { _ in results += 1 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(results, 0)
        picker.look(at: CGPoint(x: 10, y: 10), in: window)
        let end = Date().addingTimeInterval(3)
        while results == 0, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(results, 1, "之后照常工作")
    }

    // MARK: 标注

    /// 连续调色只在选中的是同样几个标注时合并成一步
    func testColorDragsOnDifferentSelectionsUndoSeparately() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        _ = try screen(canvas)
        canvas.selection = CGRect(x: 0, y: 0, width: 800, height: 600)
        canvas.load([box(.rect, 10, 10, 80, 60), box(.rect, 200, 10, 80, 60)])
        canvas.select([0, 1], primary: 1)
        for color in [NSColor.blue, .green] { canvas.restyleSelected(continuous: true) { $0.color = color } }
        canvas.select([1])
        canvas.restyleSelected(continuous: true) { $0.color = .black }
        canvas.undoAnnotationChange()
        XCTAssertEqual(canvas.annotations.map { AnnotationPalette.hex($0.color) }, [NSColor.green, .green].map(AnnotationPalette.hex), "只撤销后一次")
        canvas.undoAnnotationChange()
        XCTAssertEqual(canvas.annotations.map { AnnotationPalette.hex($0.color) }, [NSColor.red, .red].map(AnnotationPalette.hex), "前一次连续调整算一步")
    }

    /// 拖动时的低清预览与最终画面几乎一样；松手后导出的是原尺寸
    func testEraseIsPreviewedThenRenderedExactly() throws {
        let page = SmartEditTests.page(CGSize(width: 2400, height: 1800)) {
            for i in 0..<60 { NSColor(hue: CGFloat(i) / 60, saturation: 0.4, brightness: 0.9, alpha: 1).setFill(); NSRect(x: i * 40, y: 0, width: 40, height: 1800).fill() }
        }
        let area = CGRect(x: 300, y: 200, width: 1500, height: 1200), exact = try XCTUnwrap(ImageCompose.fill(page, area: area)), draft = try XCTUnwrap(ImageCompose.fill(page, area: area, reduce: 4))
        XCTAssertEqual([exact.width, exact.height, draft.width, draft.height], [1500, 1200, 375, 300])
        let a = CGImageFrame(try XCTUnwrap(AnnotationRenderer.resized(exact, scale: 0.25))), b = CGImageFrame(draft)
        let difference = a.withBGRA { x, xs in b.withBGRA { y, ys in (0..<300).reduce(0) { sum, r in sum + (0..<(375 * 4)).reduce(0) { $0 + abs(Int(x[r * xs + $1]) - Int(y[r * ys + $1])) } } } }
        XCTAssertLessThan(Double(difference) / Double(375 * 300 * 4), 1.5)

        let canvas = CaptureCanvas(mode: .screenshot), (view, _) = try screen(canvas, size: CGSize(width: 1200, height: 900), image: page)
        canvas.selection = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let variant = AppSettings.annotationVariant(.mosaic)
        AppSettings.setAnnotationVariant(2, for: .mosaic)
        defer { AppSettings.setAnnotationVariant(variant, for: .mosaic) }
        canvas.tool = .mosaic
        view.mouseDown(with: try event(.leftMouseDown, 150, 200, view))
        view.mouseDragged(with: try event(.leftMouseDragged, 900, 800, view))
        view.mouseUp(with: try event(.leftMouseUp, 900, 800, view))
        XCTAssertEqual(canvas.annotations.count, 1)
        let result = try XCTUnwrap(view.renderResult()?.cropping(to: CGRect(x: 300, y: 200, width: 1500, height: 1200)))
        let p = CGImageFrame(result), q = CGImageFrame(exact)
        XCTAssertTrue(p.withBGRA { x, xs in q.withBGRA { y, ys in (0..<1200).allSatisfy { r in (0..<6000).allSatisfy { abs(Int(x[r * xs + $0]) - Int(y[r * ys + $0])) <= 2 } } } }, "导出的是原尺寸的结果")
        // 移动到一半就导出，也和松手之后一样
        canvas.tool = nil
        view.mouseDown(with: try event(.leftMouseDown, 500, 500, view))
        view.mouseDragged(with: try event(.leftMouseDragged, 530, 520, view))
        XCTAssertFalse(canvas.previews.isEmpty)
        let midway = CGImageFrame(try XCTUnwrap(view.renderResult()))
        view.mouseUp(with: try event(.leftMouseUp, 530, 520, view))
        let moved = CGImageFrame(try XCTUnwrap(view.renderResult()))
        XCTAssertTrue(midway.withBGRA { x, xs in moved.withBGRA { y, ys in (0..<1800).allSatisfy { memcmp(x + $0 * xs, y + $0 * ys, 9600) == 0 } } })
    }

    /// 直接画和存成图之后再画，看起来一样
    func testCachedAnnotationsLookTheSame() throws {
        let canvas = CaptureCanvas(mode: .screenshot), (view, _) = try screen(canvas)
        canvas.selection = CGRect(x: 50, y: 40, width: 700, height: 500)
        canvas.load([box(.rect, 100, 100, 200, 120), box(.mosaic, 400, 100, 120, 90, variant: 1), box(.ellipse, 300, 300, 160, 100, variant: 1), box(.spotlight, 120, 280, 140, 90)])
        func paint() throws -> CGImageFrame {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 1600, height: 1200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.scaleBy(x: 2, y: 2)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            return CGImageFrame(try XCTUnwrap(ctx.makeImage()))
        }
        let direct = try paint(), stored = try paint(), again = try paint()
        for other in [stored, again] {
            let worst = direct.withBGRA { x, xs in other.withBGRA { y, ys in (0..<1200).map { r in (0..<6400).map { abs(Int(x[r * xs + $0]) - Int(y[r * ys + $0])) }.max() ?? 0 }.max() ?? 0 } }
            XCTAssertLessThanOrEqual(worst, 3)
        }
    }

    /// 剪掉一条之后，被压扁成一条线的图形不留残影；涂抹和文字还在
    func testStripCutLeavesNoFlattenedShapes() {
        let cut = StripCut(from: CGPoint(x: 10, y: 100), to: CGPoint(x: 90, y: 200), in: CGRect(x: 0, y: 0, width: 400, height: 400))
        XCTAssertEqual([cut?.low, cut?.high], [100, 200])
        guard let cut else { return }
        XCTAssertTrue(cut.shift([box(.rect, 20, 100, 200, 60), box(.ellipse, 20, 140, 200, 60), box(.mosaic, 20, 100, 200, 100, variant: 1), box(.arrow, 50, 100, 0, 100)]).isEmpty)
        XCTAssertEqual(cut.shift([box(.rect, 20, 300, 200, 0.5)]).count, 1, "本来就画得很扁、又不在剪掉范围里的不动")
        var brush = box(.mosaic, 20, 100, 200, 0)
        brush.width = 40
        XCTAssertEqual(cut.shift([brush, box(.rect, 20, 60, 200, 100), box(.line, 20, 60, 200, 100)]).count, 3, "涂抹有笔宽，露在外面的还在；还有高度的方框和斜线照留")
    }

    // MARK: 多屏、窗口轮廓和背景图

    /// 横跨两块密度不同的屏幕时，「固定尺寸」和尺寸标签、导出用同一个密度
    func testFixedSizeUsesTheExportDensity() throws {
        let canvas = CaptureCanvas(mode: .screenshot), (low, _) = try screen(canvas, size: CGSize(width: 1600, height: 1200), scale: 1), _ = try screen(canvas, x: 1600, size: CGSize(width: 1600, height: 1200), scale: 2)
        canvas.selection = CGRect(x: 1500, y: 300, width: 300, height: 200)
        let item = NSMenuItem()
        item.tag = 0
        low.perform(NSSelectorFromString("pickSize:"), with: item)
        let size = SelectionShape.sizes[0]
        XCTAssertEqual(low.renderResult()?.width, size.0)
        XCTAssertEqual(low.renderResult()?.height, size.1)
    }

    func testAnyTransparentCornerCounts() throws {
        for (x, y) in [(0, 0), (39, 0), (0, 29), (39, 29)] {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(.white)
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
            XCTAssertEqual(ctx.makeImage()?.hasTransparentCorner, false)
            ctx.clear(CGRect(x: x, y: y, width: 1, height: 1))
            XCTAssertEqual(ctx.makeImage()?.hasTransparentCorner, true, "\(x),\(y)")
        }
    }

    func testRemovedBackdropPictureIsGoneEverywhere() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-backdrop-\(UUID().uuidString)"), old = BackdropPicture.directory
        BackdropPicture.directory = folder
        defer { BackdropPicture.directory = old; try? FileManager.default.removeItem(at: folder) }
        let id = try BackdropPicture.add(SmartEditTests.page(CGSize(width: 2600, height: 1300)) {})
        XCTAssertEqual(BackdropPicture.thumbnail(id)?.width, 120)
        XCTAssertEqual(BackdropPicture.draft(id)?.width, 1280)
        XCTAssertEqual(BackdropPicture.image(id)?.width, 2600)
        BackdropPicture.remove(id)
        XCTAssertNil(BackdropPicture.thumbnail(id))
        XCTAssertNil(BackdropPicture.draft(id))
        XCTAssertNil(BackdropPicture.image(id))
    }

    /// 剪辑预览缓存着图片背景；图片在别处删掉后，预览和导出一样退回预设颜色
    func testCachedFrameFollowsRemovedPicture() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-backdrop-\(UUID().uuidString)"), old = BackdropPicture.directory
        BackdropPicture.directory = folder
        defer { BackdropPicture.directory = old; try? FileManager.default.removeItem(at: folder) }
        var backdrop = Backdrop(preset: 11)
        backdrop.picture = try BackdropPicture.add(SmartEditTests.page(CGSize(width: 300, height: 200)) {})
        let cache = RenderingCache(), render = CGSize(width: 300, height: 200), content = CGRect(x: 40, y: 40, width: 220, height: 120)
        var made = 0
        func frame() { _ = cache.frame(backdrop, render: render, content: content) { made += 1; return RecordingCompositor.frame(backdrop, render: render, content: content, density: 1) } }
        frame()
        frame()
        XCTAssertEqual(made, 1)
        BackdropPicture.remove(try XCTUnwrap(backdrop.picture))
        frame()
        XCTAssertEqual(made, 2)
    }

    /// 截不到任何屏幕时标尺自己收场，下次按快捷键能正常打开
    func testRulerWithoutScreensClosesItself() {
        let ruler = ScreenRuler()
        ScreenRuler.current = ruler
        ruler.show([])
        XCTAssertNil(ScreenRuler.current)
    }

    func testRulerCopiesByLetterNotByKeyPosition() async throws {
        let page = SmartEditTests.page(CGSize(width: 400, height: 300)) { NSColor.black.setFill(); NSRect(x: 100, y: 0, width: 20, height: 300).fill() }
        let view = RulerView(image: page, frame: CGRect(x: 0, y: 0, width: 200, height: 150)), board = NSPasteboard(name: .init("snipgo.test.ruler.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        view.pasteboard = board
        let end = Date().addingTimeInterval(5)
        while !view.isReady, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        view.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: 20, y: 50), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
        func press(_ text: String, _ code: UInt16) { view.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!) }
        let before = board.changeCount
        press("c", 34)   // 德沃夏克布局的 C 在 I 的位置
        XCTAssertGreaterThan(board.changeCount, before)
        let second = board.changeCount
        press("с", 8)   // 俄文布局，同一个键位给出的是西里尔字母
        XCTAssertGreaterThan(board.changeCount, second)
        XCTAssertNotNil(board.string(forType: .string))
    }
}
