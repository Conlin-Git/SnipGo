import AppKit
import CryptoKit
import XCTest
@testable import SnipGo

/// 截图、标注、钉图和设置的回归测试
@MainActor
final class CaptureFixTests: XCTestCase {
    private var anchor: NSWindow!

    /// 留一个看不见的窗口，截图结束时就不会去激活用户正在用的应用
    override func setUp() async throws {
        QuietWindows.install()
        anchor = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
        anchor.isReleasedWhenClosed = false
        anchor.alphaValue = 0
        anchor.orderFrontRegardless()
    }

    override func tearDown() async throws { anchor.close() }

    private func overlays() -> [OverlayWindow] { NSApp.windows.compactMap { $0 as? OverlayWindow }.filter(\.isVisible) }

    /// 截屏还没返回就再按一次标尺快捷键：迟到的画面不能再铺上来
    func testRulerClosedBeforeCaptureStaysClosed() throws {
        let shot = ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: SmartEditTests.page(CGSize(width: 200, height: 100)) {})
        let normal = ScreenRuler()
        normal.show([shot])
        XCTAssertEqual(overlays().count, 1, "平时照常显示")
        normal.close()
        XCTAssertEqual(overlays().count, 0)
        let ruler = ScreenRuler()
        ruler.close()
        ruler.show([shot])
        defer { overlays().forEach { $0.orderOut(nil) } }
        XCTAssertEqual(overlays().count, 0)
    }

    // MARK: 选区

    /// 800×600 pt 的一块屏幕，坐标原点在左下角
    private func makeView(windows: [CapturableWindow] = [], mode: CaptureMode = .screenshot, _ draw: @escaping () -> Void = {}) throws -> (NSWindow, SelectionView, CaptureCanvas) {
        let canvas = CaptureCanvas(mode: mode, windows: windows)
        let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: SmartEditTests.page(CGSize(width: 1600, height: 1200), draw)), canvas: canvas)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return (window, view, canvas)
    }

    private func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, _ view: SelectionView, _ flags: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: flags, timestamp: 0, windowNumber: try XCTUnwrap(view.window).windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: view.mouseMoved(with: event)
        }
    }

    private func drag(_ view: SelectionView, _ a: CGPoint, _ b: CGPoint) throws {
        try mouse(.leftMouseDown, a.x, a.y, view, .command)
        try mouse(.leftMouseDragged, b.x, b.y, view, .command)
        try mouse(.leftMouseUp, b.x, b.y, view, .command)
    }

    private func key(_ characters: String, _ flags: NSEvent.ModifierFlags, _ code: UInt16 = 0) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private func descendants<T: NSView>(_ type: T.Type, of view: NSView) -> [T] { view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + descendants(type, of: $0) } }

    /// 在识别结果里按 ⌘A 是全选文字，不改选区；焦点不在卡片里时仍选中所有屏幕
    func testSelectAllInsideResultCardStaysInTheCard() async throws {
        let (window, view, canvas) = try makeView { SmartEditTests.text("Quarterly report", 200, 900, size: 60) }
        defer { canvas.detachViews(); window.close() }
        try drag(view, CGPoint(x: 50, y: 400), CGPoint(x: 700, y: 560))
        let selection = canvas.selection
        view.recognizeText()
        let end = Date().addingTimeInterval(20)
        while descendants(NSTextView.self, of: view).isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        let text = try XCTUnwrap(descendants(NSTextView.self, of: view).first)
        window.makeFirstResponder(text)
        XCTAssertFalse(window.performKeyEquivalent(with: try key("a", .command)), "交给菜单的「全选」")
        XCTAssertEqual(canvas.selection, selection)
        XCTAssertTrue(view.hasTextCard)
        window.makeFirstResponder(view)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("a", .command)))
        XCTAssertEqual(canvas.selection, view.bounds)
    }

    /// 拖过选区后再单击，选中的是鼠标下的窗口，不是之前那个
    func testClickSelectsTheWindowUnderTheMouse() throws {
        let a = CGRect(x: 40, y: 40, width: 300, height: 500), b = CGRect(x: 420, y: 40, width: 300, height: 500), front = CGRect(x: 60, y: 60, width: 100, height: 100)
        for elements in [false, true] {
            UserDefaults.standard.set(elements, forKey: SettingsKey.picksElements)
            defer { UserDefaults.standard.removeObject(forKey: SettingsKey.picksElements) }
            let (window, view, canvas) = try makeView(windows: [CapturableWindow(id: 3, rect: front), CapturableWindow(id: 1, rect: a), CapturableWindow(id: 2, rect: b)])
            defer { canvas.detachViews(); window.close() }
            func click(_ x: CGFloat, _ y: CGFloat) throws { try mouse(.leftMouseDown, x, y, view); try mouse(.leftMouseUp, x, y, view) }
            try mouse(.mouseMoved, 200, 300, view)
            XCTAssertEqual(canvas.hoverRect, a)
            try drag(view, CGPoint(x: 200, y: 300), CGPoint(x: 280, y: 360))
            try mouse(.mouseMoved, 600, 300, view)
            try click(600, 300)
            XCTAssertEqual(canvas.selection, b, "单击另一个窗口")
            try click(200, 300)
            XCTAssertEqual(canvas.selection, a, "再单击回来")
            try drag(view, CGPoint(x: 500, y: 560), CGPoint(x: 600, y: 590))
            try click(100, 100)
            XCTAssertEqual(canvas.selection, front, "叠在前面的小窗口")
            try click(390, 300)
            XCTAssertEqual(canvas.selection, view.bounds, "没有窗口的地方选整屏")
        }
    }

    /// 录屏时在选区外单击仍是整屏，不去选窗口
    func testRecordRegionClickKeepsSelectingTheScreen() throws {
        let (window, view, canvas) = try makeView(windows: [CapturableWindow(id: 1, rect: CGRect(x: 40, y: 40, width: 300, height: 500))], mode: .record)
        defer { canvas.detachViews(); window.close() }
        view.preselectDefaultRecordRegion()
        XCTAssertFalse(try XCTUnwrap(canvas.selection).contains(CGPoint(x: 60, y: 60)))
        try mouse(.leftMouseDown, 60, 60, view)
        try mouse(.leftMouseUp, 60, 60, view)
        XCTAssertEqual(canvas.selection, view.bounds)
    }

    // MARK: 截图流程

    /// 各块屏幕的替身画面
    private func screens(_ size: CGSize = CGSize(width: 400, height: 250), _ draw: () -> Void = {}) -> [ScreenSnapshot] {
        NSScreen.screens.map { ScreenSnapshot(screen: $0, image: SmartEditTests.page(size, draw)) }
    }

    private func wait(_ what: String, _ seconds: Double = 5, until ready: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ready(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready(), what)
    }

    private func openedCanvas() -> CaptureCanvas? { (overlays().first?.contentView as? OverlayContentView)?.selectionView.canvas }

    /// 画面一出来，鼠标没动也已标出它下面的窗口
    func testHoverIsReadyBeforeTheMouseMoves() async throws {
        let capture = CaptureCoordinator.shared, shots = screens()
        capture.takeScreens = { shots }
        defer { capture.takeScreens = nil; capture.cancel() }
        capture.start(mode: .screenshot)
        try await wait("遮罩出现") { !overlays().isEmpty }
        let canvas = try XCTUnwrap(openedCanvas()), p = try XCTUnwrap(canvas.cursor)
        let expected = canvas.windows.first { $0.rect.contains(p) }?.rect.intersection(canvas.unionRect) ?? canvas.view(containing: p)?.imageRect
        XCTAssertEqual(canvas.hoverRect, expected)
        XCTAssertNil(canvas.selection)
        capture.cancel()
        // 录屏先给出选区，不标窗口
        capture.start(mode: .record)
        try await wait("录屏选区出现") { openedCanvas()?.selection != nil }
        XCTAssertNil(openedCanvas()?.hoverRect)
    }

    /// 有对话框开着时不铺遮罩（铺了也点不动），关掉对话框后照常
    func testCaptureWaitsForOpenDialogs() async throws {
        let capture = CaptureCoordinator.shared, shots = screens(), folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-dialog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let picture = folder.appending(path: "a.png")
        try NSBitmapImageRep(cgImage: shots[0].image).representation(using: .png, properties: [:])?.write(to: picture)
        let dialog = NSPanel(contentRect: CGRect(x: -5000, y: -5000, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        dialog.isReleasedWhenClosed = false
        dialog.alphaValue = 0
        capture.takeScreens = { shots }
        defer { capture.takeScreens = nil; capture.cancel(); dialog.close(); try? FileManager.default.removeItem(at: folder) }
        let session = NSApp.beginModalSession(for: dialog)
        capture.edit(imageAt: picture)
        XCTAssertFalse(capture.isActive, "编辑")
        capture.cancel()
        capture.start(mode: .screenshot)
        XCTAssertFalse(capture.isActive, "截图")
        capture.cancel()
        capture.start(mode: .record)
        XCTAssertFalse(capture.isActive, "录屏")
        capture.cancel()
        ScreenRuler.toggle()
        XCTAssertNil(ScreenRuler.current, "标尺")
        ScreenRuler.current?.close()
        XCTAssertTrue(overlays().isEmpty)
        NSApp.endModalSession(session)
        capture.edit(imageAt: picture)
        try await wait("对话框关掉后可以编辑") { !overlays().isEmpty }
    }

    // MARK: 重画范围

    private func pixels(_ view: SelectionView) throws -> [UInt32] {
        let w = Int(view.bounds.width), h = Int(view.bounds.height)
        var data = [UInt32](repeating: 0, count: w * h)
        try data.withUnsafeMutableBytes { raw in
            let ctx = try XCTUnwrap(CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue))
            ctx.translateBy(x: -view.bounds.minX, y: -view.bounds.minY)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
        return data
    }

    /// 改动选区时标记的重画范围要盖住所有变化的像素，没变化的屏幕不重画
    func testOnlyChangedPartsAreRedrawn() throws {
        let canvas = CaptureCanvas(mode: .screenshot), screen = try XCTUnwrap(NSScreen.main), image = SmartEditTests.page(CGSize(width: 800, height: 600)) {}
        var windows: [NSWindow] = []
        let views = [CGRect(x: 0, y: 0, width: 800, height: 600), CGRect(x: 800, y: -100, width: 800, height: 600)].map { frame -> SelectionView in
            let view = SelectionView(snapshot: ScreenSnapshot(screen: screen, image: image), canvas: canvas)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: frame.size), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView?.wantsLayer = true
            view.frame = CGRect(origin: .zero, size: frame.size)
            view.setBoundsOrigin(frame.origin)
            window.contentView?.addSubview(view)
            windows.append(window)
            return view
        }
        defer { canvas.detachViews(); CaptureCanvas.ratio = nil; windows.forEach { $0.close() } }
        canvas.selection = CGRect(x: 100, y: 100, width: 300, height: 200)
        canvas.load([Annotation(tool: .spotlight, color: .red, width: 2, points: [CGPoint(x: 150, y: 150), CGPoint(x: 260, y: 220)]),
                     Annotation(tool: .mosaic, color: .red, width: 26, points: [CGPoint(x: 120, y: 180), CGPoint(x: 380, y: 190)])])
        var shown = try views.map(pixels)
        let steps: [(CGRect, CGFloat?)] = [(CGRect(x: 110.5, y: 90.25, width: 300, height: 200), nil), (CGRect(x: 110, y: 90, width: 420, height: 320), 1.5), (CGRect(x: 110, y: 90, width: 420, height: 320.5), nil),
                                           (CGRect(x: 110, y: 90, width: 420, height: 508), nil), (CGRect(x: 600, y: 120, width: 500, height: 300), nil), (CGRect(x: 900, y: 0, width: 300, height: 200), 4 / 3),
                                           (CGRect(x: 20, y: 20, width: 60, height: 30), nil), (CGRect(x: 700, y: 560, width: 99, height: 40), nil)]
        for (next, ratio) in steps {
            let old = try XCTUnwrap(canvas.selection)
            views.forEach { $0.displayIfNeeded() }
            CaptureCanvas.ratio = ratio   // 标签文字变长变短，旧标签也要擦干净
            canvas.selection = next
            for (i, view) in views.enumerated() {
                let area = view.changedArea(from: old, to: next), after = try pixels(view), width = Int(view.bounds.width)
                let outside = after.indices.filter { shown[i][$0] != after[$0] && !area.contains(CGPoint(x: view.bounds.minX + CGFloat($0 % width) + 0.5, y: view.bounds.maxY - CGFloat($0 / width) - 0.5)) }
                XCTAssertEqual(outside.count, 0, "屏 \(i) \(old) → \(next) 有变化没有重画")
                if shown[i] == after, area.isNull { XCTAssertFalse(view.needsDisplay, "屏 \(i) 没有变化，不用重画") }
                shown[i] = after
            }
        }
        // 只在第一块屏幕上移动时，另一块不动；标记的范围也远小于整屏
        canvas.selection = CGRect(x: 100, y: 100, width: 100, height: 80)
        _ = try views.map(pixels)
        views.forEach { $0.displayIfNeeded() }
        canvas.selection = CGRect(x: 104, y: 100, width: 100, height: 80)
        XCTAssertTrue(views[0].needsDisplay)
        XCTAssertFalse(views[1].needsDisplay)
        XCTAssertLessThan(views[0].changedArea(from: CGRect(x: 100, y: 100, width: 100, height: 80), to: CGRect(x: 104, y: 100, width: 100, height: 80)).height, 140)
    }

    // MARK: 剪掉一段

    private func noise(_ w: Int, _ h: Int, alpha: Bool = false) -> CGImage {
        var seed: UInt64 = 7, data = [UInt8](repeating: 255, count: w * h * 4)
        for i in stride(from: 0, to: data.count, by: 4) {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let a = alpha ? UInt8(truncatingIfNeeded: seed >> 56) : 255
            data[i + 3] = a
            for n in 0..<3 { data[i + n] = UInt8(UInt32(UInt8(truncatingIfNeeded: seed >> (24 + n * 8))) * UInt32(a) / 255) }
        }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: CGDataProvider(data: Data(data) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    private func raw(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        CGContext(data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: image.colorSpace!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    /// 连剪几次（中间还裁过选区）再逐次撤销，画面逐像素还原，标注也回到原位
    func testUndoingCutsRestoresEveryPixel() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-cut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let capture = CaptureCoordinator.shared
        defer { capture.cancel(); try? FileManager.default.removeItem(at: folder) }
        for (n, image) in [noise(601, 903), noise(403, 377, alpha: true)].enumerated() {
            let url = folder.appending(path: "\(n).png")
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
            capture.edit(imageAt: url)
            try await wait("打开图片") { openedCanvas()?.selection != nil }
            var view: SelectionView { (overlays()[0].contentView as! OverlayContentView).selectionView }
            func marks() -> [[CGPoint]] {
                let sel = view.selection!, zoom = view.snapshot.zoom
                return view.annotations.map { $0.mapped(offset: CGPoint(x: -sel.minX, y: -sel.minY), scale: 1 / zoom).points.map { CGPoint(x: ($0.x * 100).rounded(), y: ($0.y * 100).rounded()) } }
            }
            let start = try XCTUnwrap(view.selection)
            view.canvas.changeAnnotations { $0 = [Annotation(tool: .rect, color: .red, width: 4, points: [CGPoint(x: start.minX + 20, y: start.minY + 30), CGPoint(x: start.maxX - 30, y: start.maxY - 40)])] }
            var states: [(bytes: [UInt8], marks: [[CGPoint]])] = []
            // 横着剪、竖着剪、贴边剪、裁过选区再剪
            for (step, (a, b)) in [(CGPoint(x: 0.5, y: 0.3), CGPoint(x: 0.5, y: 0.4)), (CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.45, y: 0.5)), (CGPoint(x: 0.5, y: 0.9), CGPoint(x: 0.5, y: 1.2)),
                                   (CGPoint(x: 0.5, y: 0.1), CGPoint(x: 0.5, y: 0.2)), (CGPoint(x: -0.1, y: 0.5), CGPoint(x: 0.1, y: 0.5))].enumerated() {
                if step == 3 { view.canvas.selection = view.selection!.insetBy(dx: 31, dy: 17).integral }
                let sel = view.selection!
                func at(_ p: CGPoint) -> CGPoint { CGPoint(x: sel.minX + sel.width * p.x, y: sel.minY + sel.height * p.y) }
                states.append((raw(try XCTUnwrap(view.renderResult(annotated: false))), marks()))
                let old = view
                capture.selectionView(old, perform: .cutStrip(try XCTUnwrap(StripCut(from: at(a), to: at(b), in: sel))))
                XCTAssertFalse(view === old, "第 \(step + 1) 次剪完换成新图")
            }
            while let state = states.popLast() {
                view.undo()
                XCTAssertTrue(raw(view.snapshot.image) == state.bytes, "撤销到第 \(states.count) 次之前")
                XCTAssertEqual(marks(), state.marks)
            }
            XCTAssertFalse(view.canvas.canRestoreCut)
            XCTAssertTrue(raw(view.snapshot.image) == raw(image), "撤到底就是原图")
            capture.cancel()
        }
    }

    /// 撤销记录只留剪掉的那一条，不攥着整张图
    func testCutHistoryKeepsOnlyTheStrip() throws {
        let image = noise(300, 1000), record = EditRecord(size: CGSize(width: 300, height: 1000), annotations: [], backdrop: nil)
        for (rows, pixels) in [(true, 400..<430), (false, 0..<20)] {
            let before = try XCTUnwrap(BeforeCut(image, pixels: pixels, rows: rows, record: record))
            let kept = try XCTUnwrap(Mirror(reflecting: before).children.first { $0.label == "picture" }?.value as! CGImage?)
            XCTAssertLessThan(try XCTUnwrap(kept.dataProvider?.data as Data?).count, rows ? 60_000 : 200_000)
        }
    }

    /// 只剪到涂抹的一部分时，剪口两边原来遮住的内容仍然遮住；文字和贴纸不会整个消失
    func testMarksPartlyInsideTheStripStay() throws {
        let area = CGRect(x: 0, y: 0, width: 400, height: 300), size = area.size
        // 白底，原来被遮住的一行是黑色
        let secret = CGRect(x: 40, y: 82, width: 320, height: 36)
        func covered(_ stroke: Annotation, _ cut: StripCut) throws -> Int {
            func render(_ list: [Annotation]) throws -> CGImage {
                let image = SmartEditTests.page(size) { NSColor.black.setFill(); secret.fill() }
                let result = try XCTUnwrap(cut.apply(to: image, size: size)), shifted = result.cut.shift(list)
                return SmartEditTests.page(CGSize(width: result.image.width, height: result.image.height)) {
                    let ctx = NSGraphicsContext.current!.cgContext, whole = CGRect(origin: .zero, size: result.size)
                    ctx.draw(result.image, in: whole)
                    // 用纯白当马赛克，露出来的黑色就是没遮住的原文
                    AnnotationRenderer.draw(shifted, in: ctx, selection: whole, base: .init(image: result.image, rect: whole, texture: { _ in SmartEditTests.page(CGSize(width: 8, height: 8)) {} }))
                }
            }
            return SmartEditTests.rgba(try render([stroke])).bytes.enumerated().filter { $0.offset % 4 == 0 && $0.element < 128 }.count
        }
        for tool in [AnnotationTool.mosaic, .blur] {
            let stroke = Annotation(tool: tool, color: .black, width: 42, points: stride(from: 20, through: 380, by: 10).map { CGPoint(x: $0, y: 100) })
            for (a, b) in [(95, 108), (60, 104), (98, 160), (70, 130)] as [(CGFloat, CGFloat)] {
                XCTAssertEqual(try covered(stroke, try XCTUnwrap(StripCut(from: CGPoint(x: 200, y: a), to: CGPoint(x: 200, y: b), in: area))), 0, "\(tool) 剪掉 \(a)–\(b)")
            }
            // 各点挤到剪口的同一处时仍画得出一个圆点
            let dot = Annotation(tool: tool, color: .black, width: 42, points: [CGPoint(x: 100, y: 98), CGPoint(x: 100, y: 101), CGPoint(x: 100, y: 104)])
            let whole = secret.width * secret.height * 23 / 36   // 剪掉 13 行后还剩 23 行黑色
            XCTAssertLessThan(CGFloat(try covered(dot, try XCTUnwrap(StripCut(from: CGPoint(x: 200, y: 95), to: CGPoint(x: 200, y: 108), in: area)))), whole - 23 * 30)
            let upright = Annotation(tool: tool, color: .black, width: 42, points: [CGPoint(x: 100, y: 20), CGPoint(x: 100, y: 280)])
            let columns = try XCTUnwrap(StripCut(from: CGPoint(x: 95, y: 100), to: CGPoint(x: 108, y: 101), in: area))
            XCTAssertEqual(columns.shift([upright]).count, 1)
        }
        let rows = try XCTUnwrap(StripCut(from: CGPoint(x: 10, y: 195), to: CGPoint(x: 10, y: 203), in: area)), all = try XCTUnwrap(StripCut(from: CGPoint(x: 10, y: 60), to: CGPoint(x: 10, y: 240), in: area))
        let text = Annotation(tool: .text, color: .red, width: 0, points: [CGPoint(x: 20, y: 200)], text: "第一行\n第二行\n第三行", fontSize: 32)
        let sticker = Annotation(tool: .stamp, color: .red, width: 1, points: [CGPoint(x: 200, y: 199)], text: "👍", fontSize: 44)
        let stroke = Annotation(tool: .mosaic, color: .black, width: 26, points: [CGPoint(x: 20, y: 150), CGPoint(x: 380, y: 150)])
        XCTAssertEqual(rows.shift([text, sticker]).map(\.points), [[CGPoint(x: 20, y: 195)], [CGPoint(x: 200, y: 195)]])
        XCTAssertTrue(all.shift([text, sticker, stroke]).isEmpty, "完全在剪掉范围里的照旧不要")
        // 画笔、编号和框选的不受影响
        let pen = Annotation(tool: .pen, color: .red, width: 7, points: [CGPoint(x: 20, y: 198), CGPoint(x: 90, y: 199)]), step = Annotation(tool: .step, color: .red, width: 1, points: [CGPoint(x: 50, y: 199)], number: 1)
        let box = Annotation(tool: .mosaic, color: .black, width: 0, points: [CGPoint(x: 20, y: 196), CGPoint(x: 90, y: 202)], variant: 1)
        XCTAssertTrue(rows.shift([pen, step, box]).isEmpty)
    }

    // MARK: 钉图

    /// 很长的图一开始不到 10%，缩放从这里接着走，也能缩回来；普通图仍是 10%–800%
    func testLongPinsZoomFromTheirInitialSize() {
        let image = SmartEditTests.page(CGSize(width: 8, height: 8)) {}
        func pin(_ base: NSSize, _ zoom: CGFloat) -> PinWindow {
            PinWindow(image: image, frame: NSRect(x: 0, y: 0, width: base.width * zoom, height: base.height * zoom), baseSize: base, zoom: zoom, lossless: true)
        }
        for width in [800.0, 300] {
            let long = pin(NSSize(width: width, height: 20_000), 0.045), first = long.frame.size
            long.zoom(by: 1.02)
            XCTAssertEqual(long.frame.height, first.height * 1.02, accuracy: 1, "滚一格只变一点")
            XCTAssertEqual(long.frame.width / long.frame.height, width / 20_000, accuracy: 0.0005, "不变形")
            long.zoom(by: 0.2)
            XCTAssertEqual(long.frame.height, first.height, accuracy: 1, "缩回一开始的大小")
            XCTAssertEqual(long.frame.width, first.width, accuracy: 1)
            long.setZoom(1)
            XCTAssertEqual(long.frame.height, 20_000, accuracy: 1)
        }
        let plain = pin(NSSize(width: 400, height: 300), 1)
        plain.setZoom(0.01)
        XCTAssertEqual(plain.zoom, 0.1)
        XCTAssertEqual(plain.frame.size, NSSize(width: 40, height: 30))
        plain.setZoom(100)
        XCTAssertEqual(plain.zoom, 8)
        let tiny = pin(NSSize(width: 50, height: 50), 1)
        tiny.setZoom(0.1)
        XCTAssertEqual(tiny.frame.size, NSSize(width: 20, height: 20), "小图最小 20 pt，还点得到")
    }

    // MARK: 编号

    /// 调过图层顺序后，删除、复制都不打乱编号
    func testStepNumbersSurviveLayerChanges() {
        let canvas = CaptureCanvas(mode: .screenshot)
        canvas.selection = CGRect(x: 0, y: 0, width: 600, height: 400)
        canvas.load((1...3).map { Annotation(tool: .step, color: .red, width: 1, points: [CGPoint(x: $0 * 100, y: 100)], fontSize: 22, number: $0) }
                    + [Annotation(tool: .ruler, color: .red, width: 4, points: [CGPoint(x: 10, y: 200), CGPoint(x: 90, y: 300)], number: 200)])
        func numbers() -> [Int: Int] { Dictionary(canvas.annotations.filter { $0.tool == .step }.map { (Int($0.points[0].x), $0.number) }, uniquingKeysWith: { a, _ in a }) }
        canvas.select([0])
        canvas.moveSelected(.front)
        XCTAssertEqual(numbers(), [100: 1, 200: 2, 300: 3])
        canvas.select([canvas.annotations.firstIndex { $0.points[0].x == 200 }!])
        canvas.duplicateSelected()
        XCTAssertEqual(numbers(), [100: 1, 200: 2, 300: 3, 214: 4], "复制出来的接在最后")
        canvas.deleteSelected()
        canvas.select([canvas.annotations.firstIndex { $0.tool == .ruler }!])
        canvas.deleteSelected()
        XCTAssertEqual(numbers(), [100: 1, 200: 2, 300: 3], "删掉别的标注，编号不变")
        canvas.select([canvas.annotations.firstIndex { $0.number == 2 }!])
        canvas.deleteSelected()
        XCTAssertEqual(numbers(), [100: 1, 300: 2], "后面的前移")
        canvas.undoAnnotationChange()
        XCTAssertEqual(numbers(), [100: 1, 200: 2, 300: 3])
        // 几个一起拷贝粘贴，保持它们之间的先后
        canvas.select(Array(canvas.annotations.indices))
        canvas.copySelected()
        canvas.paste()
        CaptureCanvas.clipboard = []
        XCTAssertEqual(numbers(), [100: 1, 200: 2, 300: 3, 114: 4, 214: 5, 314: 6])
    }

    // MARK: 设置

    /// 系统不会告诉我们其他应用占用了快捷键，提示里只说重复
    func testShortcutNoteOnlyTalksAboutDuplicates() {
        let note = PreferencesView.conflictNote("录屏 ⌘⇧1")
        XCTAssertTrue(note.contains("重复") && note.hasSuffix("录屏 ⌘⇧1"), note)
        XCTAssertFalse(note.contains("占用"), note)
    }

    /// 损坏的设置文件不会导入，已经写进去的也不会让应用崩溃
    func testDamagedShortcutsAreIgnored() throws {
        let name = "snipgo.test.damaged.\(UUID().uuidString)", target = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { target.removePersistentDomain(forName: name) }
        func file(_ shortcut: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: ["SnipGoSettings": 1, "values": [HotKeyAction.ruler.defaultsKey: shortcut]], format: .xml, options: 0)
        }
        let bad: [[String: Any]] = [["keyCode": -1, "modifiers": 1_179_648, "key": "1"], ["keyCode": 18, "modifiers": -5, "key": "1"], ["keyCode": 1 << 40, "modifiers": 0, "key": "1"], ["keyCode": 18, "key": "1"]]
        for shortcut in bad {
            XCTAssertEqual(try SettingsTransfer.import(file(shortcut), into: target), 0, "\(shortcut)")
            AppSettings.defaults.set(shortcut, forKey: HotKeyAction.ruler.defaultsKey)
            defer { AppSettings.defaults.removeObject(forKey: HotKeyAction.ruler.defaultsKey) }
            XCTAssertNil(HotKeyAction.ruler.shortcut)
        }
        XCTAssertEqual(try SettingsTransfer.import(file(["keyCode": 18, "modifiers": 1_179_648, "key": "1"]), into: target), 1)
        defer { AppSettings.defaults.removeObject(forKey: HotKeyAction.ruler.defaultsKey) }
        let shortcut = Shortcut(keyCode: 18, modifiers: [.command, .shift], key: "1")
        HotKeyAction.ruler.shortcut = shortcut
        XCTAssertEqual(HotKeyAction.ruler.shortcut, shortcut, "正常的照样读回")
        HotKeyAction.capture.shortcut = nil
        defer { AppSettings.defaults.removeObject(forKey: HotKeyAction.capture.defaultsKey) }
        XCTAssertNil(HotKeyAction.capture.shortcut, "清除过的保持清除")
    }

    /// 标注粗细超出范围时取最近的一档，画标注不会崩溃
    func testDamagedAnnotationSizeIsClamped() {
        let saved = AppSettings.defaults.object(forKey: SettingsKey.annotationSize)
        defer { AppSettings.defaults.set(saved, forKey: SettingsKey.annotationSize) }
        for (value, expected) in [(-1, 0), (0, 0), (1, 1), (2, 2), (3, 2), (99, 2)] {
            AppSettings.defaults.set(value, forKey: SettingsKey.annotationSize)
            XCTAssertEqual(AppSettings.annotationSize, expected, "\(value)")
        }
        for tool in AnnotationTool.allCases { XCTAssertTrue(AnnotationPalette.sizes(for: tool).isEmpty || AnnotationPalette.sizes(for: tool).indices.contains(AppSettings.annotationSize), "\(tool)") }
    }

    /// 标尺铺满屏幕时不弹更新提示，否则提示被盖住，标尺也点不动
    func testUpdatesWaitForTheRuler() {
        XCTAssertFalse(Updater.shared.activeCapture)
        let ruler = ScreenRuler()
        ScreenRuler.current = ruler
        XCTAssertTrue(Updater.shared.activeCapture)
        ruler.close()
        XCTAssertFalse(Updater.shared.activeCapture)
    }

    /// 导入设置后，偏好设置里的快捷键框跟着换
    func testShortcutBoxesFollowImportedSettings() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let box = ShortcutRecorderControl(action: .ruler)
        window.contentView?.addSubview(box)
        window.contentView?.display()
        XCTAssertFalse(box.needsDisplay)
        NotificationCenter.default.post(name: .shortcutsChanged, object: nil)
        XCTAssertTrue(box.needsDisplay)
    }

    // MARK: 撤销和擦除

    /// 剪掉一段后还没画新标注，换颜色时撤销按钮仍可用
    func testUndoButtonStaysEnabledAfterCutting() throws {
        let (window, view, canvas) = try makeView()
        let color = AppSettings.annotationColorIndex
        defer { canvas.detachViews(); window.close(); AppSettings.annotationColorIndex = color }
        canvas.selection = CGRect(x: 100, y: 200, width: 500, height: 300)
        canvas.tool = .rect
        canvas.refreshBars()
        let undo = try XCTUnwrap(descendants(HoverButton.self, of: view).first { $0.toolTip == "撤销 ⌘Z" }), bar = try XCTUnwrap(descendants(StyleBarView.self, of: view).first)
        bar.onCommand?(.color(3))
        XCTAssertFalse(undo.isEnabled, "没有可撤销的")
        canvas.canRestoreCut = true
        canvas.refreshBars()
        XCTAssertTrue(undo.isEnabled)
        bar.onCommand?(.color(4))
        XCTAssertTrue(undo.isEnabled)
    }

    /// 输入文字标注时可以重做；没在输入时 ⇧⌘Z 仍归标注
    func testRedoWhileTypingText() throws {
        let old = NSApp.mainMenu
        defer { NSApp.mainMenu = old }
        AppDelegate().setupMainMenu()
        let item = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.title == "重做" })
        XCTAssertEqual([item.keyEquivalent.lowercased()], ["z"])
        XCTAssertTrue(item.keyEquivalent == "Z" || item.keyEquivalentModifierMask.contains(.shift))
        XCTAssertTrue(item.keyEquivalentModifierMask.contains(.command))
        let (window, view, canvas) = try makeView()
        defer { canvas.detachViews(); window.close() }
        canvas.selection = CGRect(x: 100, y: 200, width: 500, height: 300)
        canvas.tool = .text
        try mouse(.leftMouseDown, 200, 400, view)
        let input = try XCTUnwrap(window.firstResponder as? NSTextView)
        input.insertText("你好", replacementRange: input.selectedRange())
        input.breakUndoCoalescing()
        input.insertText("世界", replacementRange: input.selectedRange())
        input.undoManager?.undo()
        XCTAssertNotEqual(input.string, "你好世界")
        XCTAssertFalse(window.performKeyEquivalent(with: try key("Z", [.command, .shift], 6)), "输入时交给菜单")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: window, from: nil))
        XCTAssertEqual(input.string, "你好世界")
        canvas.commitPendingText()
        XCTAssertEqual(canvas.annotations.map(\.text), ["你好世界"])
        canvas.undoAnnotationChange()
        XCTAssertTrue(window.performKeyEquivalent(with: try key("Z", [.command, .shift], 6)))
        XCTAssertEqual(canvas.annotations.map(\.text), ["你好世界"], "没在输入时重做标注")
    }

    /// 擦除分给多个核心计算，结果与逐行计算时完全一样（摘要由改动前的代码算出）
    func testErasedAreaIsUnchangedByParallelWork() throws {
        let image = noise(601, 403)
        for (area, expected) in [(CGRect(x: 50, y: 40, width: 300, height: 200), "f054de0c412ff896"), (CGRect(x: 0, y: 0, width: 200, height: 403), "338233e76f4662a4"),
                                 (CGRect(x: 500, y: 300, width: 300, height: 300), "793ecf8fcea7b414"), (CGRect(x: 10, y: 10, width: 1, height: 390), "97aa48da12448afc")] {
            let filled = try XCTUnwrap(ImageCompose.fill(image, area: area)?.dataProvider?.data as Data?)
            XCTAssertEqual(SHA256.hash(data: filled).prefix(8).map { String(format: "%02x", $0) }.joined(), expected, "\(area)")
        }
        XCTAssertNil(ImageCompose.fill(image, area: CGRect(x: 0, y: 0, width: 601, height: 403)), "四周没有可取的颜色")
    }

    // MARK: 连续截图

    /// 上一张还在编码就再按截图键：不会没反应，剪贴板里按先后变化，最后是最近一次的
    func testRapidCapturesKeepClipboardOrder() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-rapid-\(UUID().uuidString)"), store = ImageOutput.storeDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let board = NSPasteboard(name: .init("snipgo-test-\(UUID().uuidString)")), sound = AppSettings.defaults.object(forKey: SettingsKey.playSound), capture = CaptureCoordinator.shared
        ImageOutput.storeDirectory = folder
        ImageOutput.pasteboard = board
        AppSettings.defaults.set(false, forKey: SettingsKey.playSound)
        defer {
            capture.takeScreens = nil
            capture.cancel()
            RecentCaptures.shared.dismissThumbnail()
            ImageOutput.storeDirectory = store
            ImageOutput.pasteboard = .general
            AppSettings.defaults.set(sound, forKey: SettingsKey.playSound)
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
        }
        func copied() -> Int? { board.data(forType: .png).flatMap(NSBitmapImageRep.init(data:))?.pixelsWide }
        func shots(_ image: CGImage) -> [ScreenSnapshot] { NSScreen.screens.map { ScreenSnapshot(screen: $0, image: image) } }
        // 第一张大而杂，编码明显比后面的慢
        let big = noise(3600, 2400), sizes = [3600, 120, 90, 60]
        let before = board.changeCount
        var seen: [Int] = [], changes = before
        func look() { if board.changeCount != changes, let width = copied() { changes = board.changeCount; if seen.last != width { seen.append(width) } } }
        for width in sizes {
            let next = shots(width == 3600 ? big : noise(width, 40))
            capture.takeScreens = { next }
            capture.start(mode: .screenshot, intent: .fullScreen)
            XCTAssertTrue(capture.isActive, "第 \(width) 宽的那张没有被忽略")
            let end = Date().addingTimeInterval(20)
            while capture.isActive, Date() < end { look(); try await Task.sleep(for: .milliseconds(2)) }
        }
        try await wait("最后一张放进剪贴板", 20) { look(); return seen.last == sizes.last }
        XCTAssertEqual(seen, sizes.filter(seen.contains), "按截图的先后，小图之间隔得太近时可能看不到中间那张")
        XCTAssertEqual(seen.first, 3600)
        XCTAssertGreaterThanOrEqual(board.changeCount - before, sizes.count, "每一张都放过")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(copied(), 60, "不会被前面的晚写入盖掉")
    }

    /// 上一张还没放完时开始选区：画面当场冻结，等上一张放完才出现；这时按 Esc 能取消，也不影响上一张
    func testSelectionAppearsAfterThePreviousCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-queue-\(UUID().uuidString)"), store = ImageOutput.storeDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let board = NSPasteboard(name: .init("snipgo-test-\(UUID().uuidString)")), sound = AppSettings.defaults.object(forKey: SettingsKey.playSound), capture = CaptureCoordinator.shared
        ImageOutput.storeDirectory = folder
        ImageOutput.pasteboard = board
        AppSettings.defaults.set(false, forKey: SettingsKey.playSound)
        defer {
            capture.takeScreens = nil
            capture.cancel()
            RecentCaptures.shared.dismissThumbnail()
            ImageOutput.storeDirectory = store
            ImageOutput.pasteboard = .general
            AppSettings.defaults.set(sound, forKey: SettingsKey.playSound)
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
        }
        let big = NSScreen.screens.map { ScreenSnapshot(screen: $0, image: noise(3600, 2400)) }, small = screens()
        for cancels in [true, false] {
            board.clearContents()
            capture.takeScreens = { big }
            capture.start(mode: .screenshot, intent: .fullScreen)
            try await wait("第一张截完") { !capture.isActive }
            var taken: Date?
            capture.takeScreens = { taken = Date(); return small }
            capture.start(mode: .screenshot)
            try await wait("马上截下第二张") { taken != nil }
            XCTAssertNil(board.data(forType: .png), "第一张还在编码")
            XCTAssertTrue(overlays().isEmpty)
            if cancels {
                XCTAssertTrue(capture.isPreparingSelection)
                capture.cancel()
                XCTAssertFalse(capture.isActive, "Esc 照常取消")
            } else {
                try await wait("选区出现", 20) { !overlays().isEmpty }
                XCTAssertNotNil(board.data(forType: .png), "这时第一张已经放好")
                capture.cancel()
            }
            try await wait("第一张放进剪贴板", 20) { board.data(forType: .png) != nil }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(overlays().isEmpty, "取消后不再出现")
        }
    }

    // MARK: 显示器变化

    /// 选区打开时显示器真的变了：没画过标注的退出，画过的换到现有屏幕上接着改，内容不丢；没真变的不打扰
    func testDisplayChangesKeepAnnotatedWork() async throws {
        let capture = CaptureCoordinator.shared, now = NSScreen.screens.map(ScreenPlace.init), first = try XCTUnwrap(now.first)
        let shots = NSScreen.screens.enumerated().map { i, screen in ScreenSnapshot(screen: screen, image: noise(Int(screen.frame.width), Int(screen.frame.height) + i)) }
        capture.takeScreens = { shots }
        defer { capture.takeScreens = nil; capture.cancel() }
        func moved(_ place: ScreenPlace, _ change: (inout CGRect) -> Void) -> ScreenPlace { var frame = place.frame; change(&frame); return ScreenPlace(id: place.id, frame: frame, scale: place.scale) }
        let others = Array(now.dropFirst())
        let changes = [others + [moved(first) { $0.origin.x += 1920 }], others + [moved(first) { $0.size.height -= 200 }], others + [ScreenPlace(id: first.id, frame: first.frame, scale: first.scale + 1)],
                       others + [ScreenPlace(id: 999, frame: first.frame, scale: first.scale)]]
        var canvas: CaptureCanvas { openedCanvas()! }
        // 没有标注
        for change in changes {
            capture.start(mode: .screenshot)
            try await wait("遮罩出现") { !overlays().isEmpty }
            let windows = overlays()
            canvas.selection = first.frame.insetBy(dx: 300, dy: 200)
            for same in [now, now + [ScreenPlace(id: 77, frame: CGRect(x: 9000, y: 0, width: 800, height: 600), scale: 1)], []] {
                capture.adapt(to: same)
                XCTAssertTrue(capture.isActive && overlays() == windows, "通知来了但用到的显示器没变")
            }
            capture.adapt(to: change)
            XCTAssertFalse(capture.isActive)
            XCTAssertTrue(overlays().isEmpty)
        }
        // 画过标注
        capture.start(mode: .screenshot)
        try await wait("遮罩出现") { !overlays().isEmpty }
        // 进出全屏、改程序坞大小也会发这个通知
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(1400))
        XCTAssertEqual(overlays().count, shots.count, "显示器没变，遮罩照旧")
        let sel = first.frame.insetBy(dx: 300, dy: 200), view = try XCTUnwrap(canvas.views.first)
        canvas.selection = sel
        canvas.changeAnnotations { $0 = [Annotation(tool: .arrow, color: .red, width: 4, points: [CGPoint(x: sel.minX + 20, y: sel.minY + 30), CGPoint(x: sel.midX, y: sel.midY)]),
                                         Annotation(tool: .text, color: .blue, width: 0, points: [CGPoint(x: sel.minX + 90, y: sel.maxY - 40)], text: "留着", fontSize: 22)] }
        let base = raw(try XCTUnwrap(view.renderResult(annotated: false)))
        capture.adapt(to: changes[3])
        XCTAssertTrue(capture.isActive)
        XCTAssertEqual(overlays().count, 1, "旧的遮罩都撤下了")
        let editor = try XCTUnwrap(canvas.views.first), zoom = editor.snapshot.zoom, area = try XCTUnwrap(canvas.selection)
        XCTAssertTrue(raw(editor.snapshot.image) == base, "画面逐像素不变")
        XCTAssertEqual(canvas.annotations.map(\.text), ["", "留着"])
        for (mark, expected) in zip(canvas.annotations.flatMap(\.points), [CGPoint(x: 20, y: 30), CGPoint(x: sel.width / 2, y: sel.height / 2), CGPoint(x: 90, y: sel.height - 40)]) {
            XCTAssertEqual((mark.x - area.minX) / zoom, expected.x, accuracy: 0.01)
            XCTAssertEqual((mark.y - area.minY) / zoom, expected.y, accuracy: 0.01)
        }
        // 剪过一段、裁过选区后再变，仍能撤销剪取
        let before = raw(try XCTUnwrap(editor.renderResult(annotated: false)))
        capture.selectionView(editor, perform: .cutStrip(try XCTUnwrap(StripCut(from: CGPoint(x: area.midX, y: area.minY + 60), to: CGPoint(x: area.midX, y: area.minY + 120), in: area))))
        canvas.selection = try XCTUnwrap(canvas.selection).insetBy(dx: 40, dy: 30).integral
        let place = ScreenPlace(try XCTUnwrap(canvas.views.first).snapshot.screen)
        capture.adapt(to: [moved(place) { $0.origin.y += 50 }])
        XCTAssertEqual(overlays().count, 1)
        XCTAssertTrue(canvas.canRestoreCut)
        while canvas.canUndo { canvas.undoAnnotationChange() }
        capture.selectionView(try XCTUnwrap(canvas.views.first), perform: .restoreCut)
        XCTAssertTrue(raw(try XCTUnwrap(canvas.views.first).snapshot.image) == before)
        XCTAssertEqual(canvas.annotations.count, 2)
        capture.cancel()
        XCTAssertTrue(overlays().isEmpty)
        // 录屏选区直接退出
        capture.start(mode: .record)
        try await wait("录屏选区出现") { openedCanvas()?.selection != nil }
        capture.adapt(to: changes[0])
        XCTAssertFalse(capture.isActive)
    }
}
