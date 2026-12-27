import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class CaptureAuditTests: XCTestCase {
    /// 旋转 90° 后，记录中的横框实际是一条竖向遮挡。剪掉中间一段不应露出两端的原图。
    func testStripCutKeepsRotatedSolidCover() throws {
        let area = CGRect(x: 0, y: 0, width: 300, height: 300)
        let source = SmartEditTests.page(area.size) {
            NSColor.red.setFill()
            NSRect(x: 140, y: 65, width: 20, height: 170).fill()
        }
        let cover = Annotation(tool: .rect, color: .black, width: 2,
                               points: [.init(x: 50, y: 130), .init(x: 250, y: 170)],
                               variant: 1, rotation: .pi / 2)
        let cut = try XCTUnwrap(StripCut(from: .init(x: 10, y: 120), to: .init(x: 10, y: 180), in: area))
        let trimmed = try XCTUnwrap(cut.apply(to: source, size: area.size))
        func visibleRed(in image: CGImage, marks: [Annotation]) -> Int {
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let rendered = SmartEditTests.page(bounds.size) {
                let context = NSGraphicsContext.current!.cgContext
                context.draw(image, in: bounds)
                AnnotationRenderer.draw(marks, in: context, selection: bounds,
                                        base: .init(image: image, rect: bounds, texture: { _ in nil }))
            }
            let bytes = SmartEditTests.rgba(rendered).bytes
            return stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0] > 200 && bytes[$0 + 1] < 80 }.count
        }
        XCTAssertEqual(visibleRed(in: source, marks: [cover]), 0)
        XCTAssertEqual(visibleRed(in: trimmed.image, marks: trimmed.cut.shift([cover])), 0)
        let low = cover.mapped(offset: .zero, scale: 0.25)
        let high = low.mapped(offset: .init(x: 0, y: 200), scale: 1)
        XCTAssertEqual(cut.shift([low, high]).map(\.points), [low.points, low.mapped(offset: .init(x: 0, y: 140), scale: 1).points])
        for tool in [AnnotationTool.rect, .mosaic, .blur] {
            let thin = Annotation(tool: tool, color: .black, width: 2,
                                  points: [.init(x: 40, y: 119.5), .init(x: 260, y: 155)], variant: 1)
            XCTAssertEqual(cut.shift([thin]).first?.frameBox.height, 0.5, "保留 Retina 上剩下的一行")
        }
    }

    /// 对照组先画后剪，测试组先剪再按可编辑记录作图。两次正交剪切后，遮挡内部和外部都要一致。
    func testClippedFillSurvivesReopenAndRepeatedCuts() throws {
        let area = CGRect(x: 0, y: 0, width: 240, height: 240)
        let rows = try XCTUnwrap(StripCut(from: .init(x: 0, y: 100), to: .init(x: 0, y: 128), in: area))
        let cols = try XCTUnwrap(StripCut(from: .init(x: 72, y: 0), to: .init(x: 90, y: 0), in: area))
        func render(_ item: Annotation, size: CGSize) -> CGImage {
            let white = SmartEditTests.page(size) {}
            let box = CGRect(origin: .zero, size: size)
            return SmartEditTests.page(size) {
                AnnotationRenderer.draw([item], in: NSGraphicsContext.current!.cgContext, selection: box,
                                        base: .init(image: white, rect: box, texture: { _ in nil }))
            }
        }
        for tool in [AnnotationTool.rect, .ellipse] {
            for degrees in [30, 45, 90, -60] {
                let original = Annotation(tool: tool, color: .black, width: 2,
                                          points: [.init(x: 20, y: 96), .init(x: 220, y: 144)],
                                          variant: 1, rotation: .pi * CGFloat(degrees) / 180)
                let first = try XCTUnwrap(rows.apply(to: render(original, size: area.size), size: area.size))
                let second = try XCTUnwrap(cols.apply(to: first.image, size: first.size))
                let record = EditRecord(size: first.size, annotations: rows.shift([original]), backdrop: nil)
                let restored = try JSONDecoder().decode(EditRecord.self, from: JSONEncoder().encode(record))
                let result = try XCTUnwrap(cols.shift(restored.annotations).first)
                let expected = SmartEditTests.rgba(second.image).bytes
                let actual = SmartEditTests.rgba(render(result, size: second.size)).bytes
                let mismatches = stride(from: 0, to: expected.count, by: 4).filter { abs(Int(expected[$0]) - Int(actual[$0])) > 128 }
                XCTAssertEqual(mismatches.count, 0, "\(tool) \(degrees)°")
                XCTAssertEqual(result.rotation, original.rotation)
                let inside = try XCTUnwrap(stride(from: 0, to: actual.count, by: 4).first { actual[$0] == 0 }) / 4
                let p = CGPoint(x: CGFloat(inside % second.image.width) + 0.5, y: second.size.height - CGFloat(inside / second.image.width) - 0.5)
                let canvas = CaptureCanvas(mode: .screenshot)
                canvas.load([result])
                XCTAssertEqual(canvas.annotationIndex(at: p), 0)
                canvas.changeAnnotations { $0[0] = result.mapped(offset: .init(x: 300, y: 0), scale: 1) }
                XCTAssertNil(canvas.annotationIndex(at: p))
                XCTAssertEqual(canvas.annotationIndex(at: .init(x: p.x + 300, y: p.y)), 0)
                canvas.undoAnnotationChange()
                XCTAssertEqual(canvas.annotationIndex(at: p), 0)
            }
        }
    }

    func testClippedFillSnapsToItsVisibleEdge() throws {
        let area = CGRect(x: 0, y: 0, width: 300, height: 300)
        let cut = try XCTUnwrap(StripCut(from: .init(x: 0, y: 120), to: .init(x: 0, y: 180), in: area))
        let ellipse = Annotation(tool: .ellipse, color: .black, width: 2,
                                 points: [.init(x: 50, y: 50), .init(x: 250, y: 250)], variant: 1)
        let item = try XCTUnwrap(cut.shift([ellipse]).first)
        let bounds = CaptureCanvas.bounds(of: [item])
        let selection = CGRect(x: 0, y: 0, width: 300, height: 240)
        // 拖到最左端先按命中框限位，吸附对齐时再扣除命中容差。
        let shift = selection.minX - bounds.minX
        let snap = AlignmentGuide.snap(bounds.insetBy(dx: 4, dy: 4).offsetBy(dx: shift, dy: 0), to: [selection])
        XCTAssertEqual(item.fillPath.boundingBoxOfPath.minX + shift + snap.offset.x, selection.minX, accuracy: 0.01)

        let diagonal = Annotation(tool: .rect, color: .black, width: 2,
                                  points: [.init(x: 25, y: 140), .init(x: 275, y: 160)], variant: 1, rotation: .pi / 4)
        let halves = try XCTUnwrap(cut.shift([diagonal]).first)
        XCTAssertFalse(halves.hitPath.contains(.init(x: 150, y: 120)), "两片之间的空白不应选中图形")
    }

    func testClippedFillKeepsItsContourWhenCutInOutlineStyle() throws {
        let area = CGRect(x: 0, y: 0, width: 300, height: 300)
        let rows = try XCTUnwrap(StripCut(from: .init(x: 0, y: 120), to: .init(x: 0, y: 180), in: area))
        let cols = try XCTUnwrap(StripCut(from: .init(x: 65, y: 0), to: .init(x: 125, y: 0), in: area))
        let ellipse = Annotation(tool: .ellipse, color: .black, width: 2,
                                 points: [.init(x: 50, y: 50), .init(x: 250, y: 250)], variant: 1)
        var first = try XCTUnwrap(rows.shift([ellipse]).first)
        let expected = try XCTUnwrap(cols.shift([first]).first)
        first.variant = 0
        var actual = try XCTUnwrap(cols.shift([first]).first)
        actual.variant = 1
        XCTAssertEqual(actual.fillPath, expected.fillPath)
        XCTAssertTrue(actual.fillPath.contains(.init(x: 76.5, y: 188.5)))
    }

    func testCutKeepsSlantedBrushCoverage() throws {
        let area = CGRect(x: 0, y: 0, width: 200, height: 200)
        let rows = try XCTUnwrap(StripCut(from: .init(x: 0, y: 80), to: .init(x: 0, y: 120), in: area))
        for tool in [AnnotationTool.mosaic, .blur] {
            let stroke = Annotation(tool: tool, color: .black, width: 12,
                                    points: [.init(x: 20, y: 20), .init(x: 20, y: 20), .init(x: 180, y: 180)])
            let moved = try XCTUnwrap(rows.shift([stroke]).first)
            let actual = AnnotationRenderer.smoothPath(moved.points).copy(strokingWithWidth: moved.width, lineCap: .round, lineJoin: .round, miterLimit: 10)
            XCTAssertTrue(actual.contains(.init(x: 64, y: 64)))
            XCTAssertTrue(actual.contains(.init(x: 136, y: 96)))
            XCTAssertFalse(actual.contains(.init(x: 46, y: 104)))
            let below = stroke.mapped(offset: .init(x: 0, y: -130), scale: 1)
            XCTAssertEqual(rows.shift([below]).first?.points, below.points)
            let narrow = try XCTUnwrap(StripCut(from: .init(x: 108, y: 0), to: .init(x: 112, y: 0), in: area))
            var edited = moved
            for _ in 0..<10 { edited = try XCTUnwrap(narrow.shift([edited]).first) }
            XCTAssertLessThan(edited.points.count, 100, "连续剪切不应让轨迹点数成倍增长")
            XCTAssertTrue(edited.hitPath.contains(.init(x: 120, y: 120)))
        }
    }

    /// 前两次重绘走直绘和缓存两条路径，接着打开和关闭译文覆盖。放大镜里应与导出图相同。
    func testMagnifierPreviewFollowsTranslationToggle() throws {
        let size = CGSize(width: 320, height: 240)
        let white = SmartEditTests.page(size) {}
        let black = SmartEditTests.page(size, background: .black) {}
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let view = SelectionView(snapshot: .init(screen: try XCTUnwrap(NSScreen.main), image: white), canvas: canvas)
        view.frame = CGRect(origin: .zero, size: size)
        canvas.selection = view.bounds
        canvas.load([Annotation(tool: .magnifier, color: .red, width: 2,
                                points: [.init(x: 100, y: 60), .init(x: 220, y: 180)])])
        func center(_ image: CGImage) -> UInt8 { SmartEditTests.rgba(image).bytes[(120 * 320 + 160) * 4] }
        func preview() -> UInt8 { center(SmartEditTests.page(size) { view.draw(view.bounds) }) }
        XCTAssertEqual(preview(), 255)
        XCTAssertEqual(preview(), 255)
        canvas.translation = (view.bounds, black)
        XCTAssertEqual(preview(), center(try XCTUnwrap(view.renderResult())))
        XCTAssertEqual(center(try XCTUnwrap(view.renderResult(translated: false))), 255, "识字时放大镜也取用原文")
        _ = preview()
        canvas.translation = nil
        XCTAssertEqual(preview(), center(try XCTUnwrap(view.renderResult())))
    }

    func testMagnifierRespectsSolidCoversInBothLayerOrders() throws {
        let area = CGRect(x: 0, y: 0, width: 240, height: 240)
        let source = SmartEditTests.page(area.size, background: .white) {
            NSColor.red.setFill()
            NSRect(x: 114, y: 114, width: 12, height: 12).fill()
        }
        let lens = Annotation(tool: .magnifier, color: .blue, width: 3,
                              points: [.init(x: 30, y: 30), .init(x: 210, y: 210)])
        let texture = SmartEditTests.page(.init(width: 1, height: 1), background: .black) {}
        for tool in [AnnotationTool.rect, .ellipse] {
            let cover = Annotation(tool: tool, color: .black, width: 2,
                                   points: [.init(x: 108, y: 108), .init(x: 132, y: 132)], variant: 1)
            let mosaic = Annotation(tool: .mosaic, color: .black, width: 0,
                                    points: [.init(x: 113, y: 113), .init(x: 127, y: 127)], variant: 1)
            for marks in [[cover, lens], [lens, cover], [mosaic, lens, cover], [cover, mosaic, lens]] {
                let image = SmartEditTests.page(area.size) {
                    let ctx = NSGraphicsContext.current!.cgContext
                    ctx.draw(source, in: area)
                    AnnotationRenderer.draw(marks, in: ctx, selection: area,
                                            base: .init(image: source, rect: area, texture: { _ in texture }))
                }
                let bytes = SmartEditTests.rgba(image).bytes
                XCTAssertEqual(bytes[(120 * 240 + 120) * 4], 0)
                XCTAssertEqual(bytes[(120 * 240 + 135) * 4], 0, "放大范围超出原色块时也不能露出底图")
                XCTAssertEqual(bytes[(120 * 240 + 175) * 4], 255)
            }
        }
    }

    /// 继续编辑图片时，灰色画布上的起点也要裁到图片范围内，否则导出会多出大片透明像素。
    func testReselectFromOutsideEditedImageClipsToImage() throws {
        QuietWindows.install()
        let ratio = CaptureCanvas.ratio
        CaptureCanvas.ratio = nil
        defer { CaptureCanvas.ratio = ratio }
        let canvas = CaptureCanvas(mode: .screenshot)
        let area = CGRect(x: 250, y: 100, width: 300, height: 400)
        let picture = SmartEditTests.page(area.size, background: .red) {}
        let view = SelectionView(snapshot: .init(screen: try XCTUnwrap(NSScreen.main), image: picture, area: area), canvas: canvas)
        let window = NSWindow(contentRect: CGRect(x: -9000, y: -9000, width: 800, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { canvas.detachViews(); window.close() }
        view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView?.addSubview(view)
        canvas.selection = area
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .init(x: x, y: y), modifierFlags: .command, timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, 50, 200))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 500, 350))
        view.mouseUp(with: try mouse(.leftMouseUp, 500, 350))
        let selection = try XCTUnwrap(canvas.selection)
        XCTAssertEqual(selection, CGRect(x: 250, y: 200, width: 250, height: 150))
        let result = try XCTUnwrap(view.renderResult())
        XCTAssertEqual(SmartEditTests.rgba(result).bytes[3], 255)
    }

    func testScrollingFreezesTheSelectedAreaAndEdits() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let image = SmartEditTests.page {}
        let view = SelectionView(snapshot: .init(screen: try XCTUnwrap(NSScreen.main), image: image), canvas: canvas)
        view.frame = CGRect(x: 0, y: 0, width: 1200, height: 600)
        let region = CGRect(x: 100, y: 100, width: 300, height: 160)
        canvas.selection = region
        canvas.changeAnnotations {
            $0.append(Annotation(tool: .rect, color: .red, width: 2,
                                 points: [.init(x: 200, y: 120), .init(x: 350, y: 220)]))
        }
        view.enterScrollingMode()
        func key(_ code: UInt16, _ text: String) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                           isARepeat: false, keyCode: code))
        }
        view.keyDown(with: try key(124, ""))
        XCTAssertEqual(canvas.selection, region)
        _ = view.performKeyEquivalent(with: try key(0, "a"))
        XCTAssertNil(canvas.selectedIndex)
        _ = view.performKeyEquivalent(with: try key(6, "z"))
        XCTAssertEqual(canvas.annotations.count, 1)
        XCTAssertTrue(view.performKeyEquivalent(with: try key(8, "c")))
        XCTAssertTrue(view.performKeyEquivalent(with: try key(1, "s")))
    }
}
