import AppKit
import SnipCore
import XCTest
@testable import SnipGo

/// 旋转、弯曲、贴纸、多选和图层
@MainActor
final class AnnotationEditingTests: XCTestCase {
    private func item(_ tool: AnnotationTool, _ points: [CGPoint], variant: Int = 0) -> Annotation {
        Annotation(tool: tool, color: AnnotationPalette.colors[0], width: 4, points: points, variant: variant)
    }

    func testRotatedShapeResizesAroundTheOppositeCorner() throws {
        var rect = item(.rect, [CGPoint(x: 100, y: 100), CGPoint(x: 300, y: 200)])
        rect.rotation = .pi / 6
        let before = rect.handles, target = CGPoint(x: before[2].x + 40, y: before[2].y + 25)
        let after = rect.resized(handle: 2, to: target).handles
        XCTAssertEqual(after[0].x, before[0].x, accuracy: 0.001, "对角不动")
        XCTAssertEqual(after[0].y, before[0].y, accuracy: 0.001)
        XCTAssertEqual(after[2].x, target.x, accuracy: 0.001, "拖动的角跟着鼠标")
        XCTAssertEqual(after[2].y, target.y, accuracy: 0.001)
        // 点击区域跟着转：原来的角上没有线了，转过去的角上有
        XCTAssertTrue(rect.hitPath.contains(before[2]))
        XCTAssertFalse(rect.hitPath.contains(CGPoint(x: 300, y: 200)))
    }

    func testRotationHandleSnaps() throws {
        let area = CGRect(x: 0, y: 0, width: 600, height: 400), rect = item(.rect, [CGPoint(x: 200, y: 150), CGPoint(x: 400, y: 250)])
        let handle = try XCTUnwrap(rect.rotationHandle(in: area))
        XCTAssertEqual(handle, CGPoint(x: 300, y: 274))
        XCTAssertEqual(rect.rotated(to: CGPoint(x: 100, y: 203), handle: handle, stepped: false).rotation, .pi / 2, accuracy: 0.0001, "接近 90° 时吸附")
        XCTAssertEqual(rect.rotated(to: CGPoint(x: 250, y: 280), handle: handle, stepped: true).rotation, .pi / 6, accuracy: 0.0001, "⇧ 每 15° 一档")
        XCTAssertNil(item(.line, [.zero, CGPoint(x: 9, y: 9)]).rotationHandle(in: area))
        let high = item(.rect, [CGPoint(x: 200, y: 300), CGPoint(x: 400, y: 390)])
        XCTAssertEqual(high.rotationHandle(in: area)?.y, 276, "上方放不下时在下方")
    }

    func testArrowBendsAndStraightens() throws {
        let line = item(.arrow, [CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 0)])
        XCTAssertNil(line.bend)
        let bent = line.resized(handle: 2, to: CGPoint(x: 100, y: 60))
        XCTAssertEqual(bent.curve?.point(0.5).y ?? 0, 60, accuracy: 0.001, "弧线经过拖到的位置")
        XCTAssertTrue(bent.hitPath.contains(CGPoint(x: 100, y: 60)))
        XCTAssertFalse(bent.hitPath.contains(CGPoint(x: 100, y: 0)))
        XCTAssertEqual(AnnotationRenderer.arrowParts(bent).heads.count, 1)
        // 端点移动时弧度跟着缩放和转向
        let turned = bent.resized(handle: 1, to: CGPoint(x: 0, y: 400))
        XCTAssertEqual(turned.bend?.x ?? 0, -120, accuracy: 0.001)
        XCTAssertEqual(turned.bend?.y ?? 0, 200, accuracy: 0.001)
        XCTAssertNil(bent.resized(handle: 2, to: CGPoint(x: 90, y: 2)).bend, "拖回连线附近恢复成直线")
        XCTAssertNotNil(item(.arrow, [.zero, CGPoint(x: 100, y: 0)], variant: 3).bend, "「弯曲」画法直接画出弧线")
    }

    func testRecordKeepsNewFieldsAndReadsOldOnes() throws {
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: SmartEditTests.page(CGSize(width: 60, height: 30)) {}).representation(using: .png, properties: [:]))
        var text = item(.text, [CGPoint(x: 5, y: 50)])
        text.text = "倾斜"
        text.rotation = 0.4
        var sticker = item(.stamp, [CGPoint(x: 40, y: 40)])
        sticker.stamp = .picture(try XCTUnwrap(StickerImage(png: png)))
        let record = EditRecord(size: CGSize(width: 100, height: 100), annotations: [text, sticker], backdrop: nil)
        let copy = try JSONDecoder().decode(EditRecord.self, from: JSONEncoder().encode(record)).annotations
        XCTAssertEqual(copy[0].rotation, 0.4, accuracy: 0.0001)
        XCTAssertEqual(copy[1].picture?.image.width, 60)
        XCTAssertEqual(copy[1].stampBounds.width / copy[1].stampBounds.height, 2, accuracy: 0.01, "图片贴纸保持比例")
        let old = ##"{"size":[10,10],"items":[{"tool":0,"color":"#FF0000","width":2,"points":[[1,1],[5,5]],"text":"","fontSize":22,"number":0,"variant":0}]}"##
        let legacy = try JSONDecoder().decode(EditRecord.self, from: Data(old.utf8)).annotations
        XCTAssertEqual(legacy.first?.rotation, 0)
        XCTAssertNil(legacy.first?.picture)
    }

    func testStickersAndEmojiCatalog() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-stickers-\(UUID().uuidString)"), old = StickerStore.directory
        StickerStore.directory = folder.appending(path: "Stickers")
        defer { StickerStore.directory = old; try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appending(path: "logo.png")
        try NSBitmapImageRep(cgImage: SmartEditTests.page(CGSize(width: 1600, height: 400)) {}).representation(using: .png, properties: [:])?.write(to: source)
        let sticker = try StickerStore.add(source)
        XCTAssertEqual(sticker.image.width, 1000, "太大的图片缩小保存")
        XCTAssertEqual(StickerStore.all().map(\.id), [sticker.id])
        XCTAssertEqual(StickerStore.picture(sticker.id), sticker)
        XCTAssertNil(StickerStore.picture("../logo"), "只认自己生成的编号")
        StickerStore.remove(sticker)
        XCTAssertTrue(StickerStore.all().isEmpty)
        let all = EmojiCatalog.groups.flatMap(\.items)
        XCTAssertGreaterThan(all.count, 1000)
        XCTAssertEqual(Set(all).count, all.count, "不重复")
        for emoji in StampChoice.common { XCTAssertTrue(all.contains(emoji), emoji) }
    }

    private func canvas(_ list: [Annotation]) -> CaptureCanvas {
        let canvas = CaptureCanvas(mode: .screenshot)
        canvas.selection = CGRect(x: 0, y: 0, width: 600, height: 400)
        canvas.changeAnnotations { $0 = list }
        return canvas
    }

    func testMultipleSelectionMovesLayersAndDeletes() {
        let list = (0..<4).map { item(.rect, [CGPoint(x: 100 * $0, y: 100), CGPoint(x: 100 * $0 + 50, y: 150)]) }
        let canvas = canvas(list)
        func order() -> [Int] { canvas.annotations.map { Int($0.points[0].x) / 100 } }
        canvas.selectedIndex = 0
        canvas.toggleSelection(2)
        XCTAssertEqual(canvas.selectedIndices, [0, 2])
        canvas.moveSelected(.front)
        XCTAssertEqual(order(), [1, 3, 0, 2], "移到最前，彼此次序不变")
        XCTAssertEqual(canvas.selectedIndices, [2, 3])
        canvas.moveSelected(.backward)
        XCTAssertEqual(order(), [1, 0, 2, 3])
        canvas.moveSelected(.back)
        XCTAssertEqual(order(), [0, 2, 1, 3])
        canvas.moveSelected(.forward)
        XCTAssertEqual(order(), [1, 0, 2, 3])
        // 一起改颜色，一起删除，各为一步撤销
        canvas.restyleSelected { $0.color = AnnotationPalette.colors[4] }
        XCTAssertEqual(canvas.annotations.filter { $0.color == AnnotationPalette.colors[4] }.count, 2)
        XCTAssertEqual(canvas.selectedIndices.count, 2)
        canvas.deleteSelected()
        XCTAssertEqual(order(), [1, 3])
        canvas.undoAnnotationChange()
        XCTAssertEqual(order(), [1, 0, 2, 3])
        canvas.toggleSelection(1)
        canvas.toggleSelection(1)
        XCTAssertNil(canvas.selectedIndex, "再点一次取消选中")
    }

    func testCopyAndPasteAcrossScreenshots() {
        let first = canvas([item(.rect, [CGPoint(x: 500, y: 300), CGPoint(x: 560, y: 350)]), item(.step, [CGPoint(x: 400, y: 200)])])
        first.select([0, 1])
        first.copySelected()
        first.paste()
        XCTAssertEqual(first.annotations.count, 4)
        XCTAssertEqual(first.annotations[2].points[0], CGPoint(x: 514, y: 286), "错开一点")
        XCTAssertEqual(first.annotations.filter { $0.tool == .step }.map(\.number), [1, 2])
        first.paste()
        XCTAssertNotEqual(first.annotations[4].points[0], first.annotations[2].points[0], "连续粘贴不会叠在一起")
        // 另一张截图更小，放到中间
        let second = CaptureCanvas(mode: .screenshot)
        second.selection = CGRect(x: 1000, y: 0, width: 260, height: 260)
        second.paste()
        XCTAssertEqual(second.annotations.count, 2)
        XCTAssertTrue(CGRect(x: 1000, y: 0, width: 260, height: 260).contains(CaptureCanvas.bounds(of: second.annotations)))
        CaptureCanvas.clipboard = []
    }

    /// 放大只影响显示：导出的图不变，放大后画的标注落在鼠标指着的内容上
    func testMagnifiedEditingKeepsOutput() throws {
        QuietWindows.install()
        let screen = try XCTUnwrap(NSScreen.main), frame = screen.frame
        let image = SmartEditTests.page(CGSize(width: frame.width, height: frame.height)) { SmartEditTests.text("放大", 300, 300, size: 80) }
        let canvas = CaptureCanvas(mode: .screenshot)
        let content = OverlayContentView(snapshot: ScreenSnapshot(screen: screen, image: image), canvas: canvas), view = content.selectionView
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        defer { canvas.detachViews(); window.close() }
        let sel = CGRect(x: frame.minX + 100, y: frame.minY + 100, width: 600, height: 400)
        canvas.selection = sel
        canvas.changeAnnotations { $0 = [self.item(.rect, [CGPoint(x: sel.minX + 50, y: sel.minY + 50), CGPoint(x: sel.minX + 150, y: sel.minY + 120)])] }
        let plain = try XCTUnwrap(view.renderResult()?.dataProvider?.data as Data?)
        let anchor = CGPoint(x: sel.minX + 200, y: sel.minY + 200)
        view.magnify(to: 4, at: anchor)
        XCTAssertEqual(view.magnification, 4)
        XCTAssertEqual(view.toView(anchor).x, anchor.x, accuracy: 0.001, "鼠标处的画面不动")
        XCTAssertEqual(view.renderResult()?.dataProvider?.data as Data?, plain, "导出不受影响")
        // 在放大的画面上画一个矩形
        canvas.tool = .rect
        func event(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let from = CGPoint(x: anchor.x - 80, y: anchor.y - 40), to = CGPoint(x: anchor.x + 80, y: anchor.y + 40)
        view.mouseDown(with: try event(.leftMouseDown, from))
        view.mouseDragged(with: try event(.leftMouseDragged, to))
        view.mouseUp(with: try event(.leftMouseUp, to))
        let drawn = try XCTUnwrap(canvas.annotations.last)
        XCTAssertEqual(drawn.points[0].x, anchor.x - 20, accuracy: 0.01)
        XCTAssertEqual(drawn.points[1].y, anchor.y + 10, accuracy: 0.01)
        view.magnify(to: 0.2, at: anchor)
        XCTAssertEqual(view.magnification, 1, "不能缩得比原图还小")
        XCTAssertEqual(view.toView(anchor), anchor)
    }

    func testOpeningFilesKeepsPointSize() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-open-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rep = NSBitmapImageRep(cgImage: SmartEditTests.page(CGSize(width: 400, height: 200)) {})
        rep.size = NSSize(width: 200, height: 100)
        let retina = folder.appending(path: "a.png"), broken = folder.appending(path: "b.png")
        try rep.representation(using: .png, properties: [:])?.write(to: retina)
        try Data("不是图片".utf8).write(to: broken)
        XCTAssertEqual(FileOpener.load(retina)?.size, CGSize(width: 200, height: 100))
        XCTAssertEqual(FileOpener.load(retina)?.image.width, 400)
        XCTAssertNil(FileOpener.load(broken))
    }

    /// 左右滚动的页面自动识别方向，拼出来与原图逐像素一致
    func testSidewaysScrollingIsStitched() async throws {
        let width = 1500, height = 300, view = 500
        let page = SmartEditTests.page(CGSize(width: width, height: height)) {
            for column in 0..<15 {
                SmartEditTests.text("第\(column + 1)列", CGFloat(column * 100 + 8), 240, size: 22)
                for row in 0..<7 { SmartEditTests.text("\((column * 37 + row * 101) % 997)", CGFloat(column * 100 + 8), CGFloat(200 - row * 30), size: 18) }
            }
        }
        for vertical in [false, true] {
            let source = vertical ? try XCTUnwrap(page.transposed()) : page, processor = ScrollFrameProcessor()
            let sideways = expectation(description: "识别为横向")
            sideways.isInverted = vertical
            processor.onHorizontal = { sideways.fulfill() }
            for offset in [0, 90, 260, 430, 600, 770, 940, 1000] {
                let part = try XCTUnwrap(source.cropping(to: vertical ? CGRect(x: 0, y: offset, width: height, height: view) : CGRect(x: offset, y: 0, width: view, height: height)))
                processor.queue.async { processor.process(CGImageFrame(part)) }
            }
            let output = await withCheckedContinuation { done in processor.stopAndCompose(true) { done.resume(returning: $0) } }
            await fulfillment(of: [sideways], timeout: 1)
            let image = try XCTUnwrap(output)
            XCTAssertEqual([image.width, image.height], [source.width, source.height])
            let a = CGImageFrame(image), b = CGImageFrame(source)
            let same = a.withBGRA { p, stride in b.withBGRA { q, other in (0..<image.height).allSatisfy { memcmp(p + $0 * stride, q + $0 * other, image.width * 4) == 0 } } }
            XCTAssertTrue(same, "逐像素一致")
        }
    }

    func testAutoScrollTriesSideways() async {
        var x = 0, down = 0, reason: AutoScroller.Stop?
        weak var running: AutoScroller?
        let scroller = AutoScroller(viewHeight: 200, viewWidth: 400, environment: .init(scroll: { _ in down += 1 }, scrollSideways: { distance in
            x = min(1000, x + Int(distance))
            running?.totalHeight = 400 + x
        }, pointerInside: { true }, sleep: { _ in await Task.yield() }))
        running = scroller
        scroller.totalHeight = 400
        scroller.onStop = { reason = $0 }
        scroller.start()
        let end = Date().addingTimeInterval(10)
        while reason == nil, Date() < end { await Task.yield() }
        XCTAssertGreaterThan(down, 0, "先试竖向")
        XCTAssertEqual(reason, .bottom)
        XCTAssertEqual(x, 1000)
        XCTAssertTrue(scroller.horizontal)
    }
}
