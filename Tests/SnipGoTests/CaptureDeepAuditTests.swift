import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class CaptureDeepAuditTests: XCTestCase {
    private func view(_ canvas: CaptureCanvas, _ rect: CGRect, _ image: CGImage) throws -> SelectionView {
        QuietWindows.install()
        let view = SelectionView(snapshot: .init(screen: try XCTUnwrap(NSScreen.main), image: image, area: rect), canvas: canvas)
        view.frame = CGRect(origin: .zero, size: rect.size)
        view.setBoundsOrigin(rect.origin)
        return view
    }

    /// 冻结图与透明的标注层分别绘制，再合成到编辑器的灰色背景上。
    func testTransparentMasksMatchTheExportOnFirstDrawAndCachedRedraw() throws {
        let area = CGRect(x: 0, y: 0, width: 256, height: 200)
        let source = SmartEditTests.page(area.size, background: .clear) {
            NSColor.red.setFill()
            CGRect(x: 127, y: 80, width: 2, height: 40).fill()
        }
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let editor = try view(canvas, area, source)
        canvas.selection = area
        func center(_ images: [CGImage]) -> [UInt8] {
            let composed = SmartEditTests.page(area.size) {
                let ctx = NSGraphicsContext.current!.cgContext
                ctx.setFillColor(CGColor(gray: 0.16, alpha: 1))
                ctx.fill(area)
                for image in images { ctx.draw(image, in: area) }
            }
            let i = (100 * 256 + 128) * 4
            return Array(SmartEditTests.rgba(composed).bytes[i..<(i + 3)])
        }
        for (tool, variant) in [(AnnotationTool.mosaic, 2), (.mosaic, 1), (.blur, 1), (.mosaic, 0), (.blur, 0)] {
            let start = CGPoint(x: 72, y: 60), end = CGPoint(x: 184, y: 140)
            let mark = Annotation(tool: tool, color: .black, width: 20, points: [start, end], variant: variant)
            canvas.load([mark])
            let expected = center([try XCTUnwrap(editor.renderResult())])
            XCTAssertLessThan(expected[0], 180)
            for _ in 0..<2 {
                let layer = SmartEditTests.page(area.size, background: .clear) { editor.draw(editor.bounds) }
                let preview = center([source, layer])
                XCTAssertLessThanOrEqual(zip(preview, expected).map { abs(Int($0) - Int($1)) }.max()!, 2,
                                         "\(tool) \(variant) 预览 \(preview)，导出 \(expected)")
            }
        }
    }

    func testPaintingAndReorderingMasksKeepTheEntireCoveredRegionOpaque() throws {
        let area = CGRect(x: 0, y: 0, width: 240, height: 240)
        let source = SmartEditTests.page(area.size, background: .red) {}
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let editor = try view(canvas, area, source)
        canvas.selection = area
        let cover = Annotation(tool: .rect, color: .black, width: 2, points: [.init(x: 32, y: 32), .init(x: 208, y: 208)], variant: 1)
        func check(_ image: CGImage, _ label: String) {
            let bytes = SmartEditTests.rgba(image).bytes
            var worst = 0
            for y in 33...206 {
                for x in 33...206 {
                    let i = (y * 240 + x) * 4
                    worst = max(worst, Int(bytes[i]), 255 - Int(bytes[i + 3]))
                }
            }
            XCTAssertLessThanOrEqual(worst, 1, label)
        }
        for (tool, variant) in [(AnnotationTool.mosaic, 2), (.mosaic, 1), (.blur, 0), (.magnifier, 0)] {
            let mark = Annotation(tool: tool, color: .black, width: tool == .magnifier ? 2 : 18,
                                  points: [.init(x: 40.25, y: 40.25), .init(x: 199.5, y: 199.5)], variant: variant)
            canvas.load([cover])
            canvas.current = mark
            check(SmartEditTests.page(area.size, background: .clear) { editor.draw(editor.bounds) }, "拖动 \(tool) \(variant)")
            check(try XCTUnwrap(editor.renderResult()), "松手前导出 \(tool) \(variant)")
            canvas.current = nil
            canvas.load([cover, mark])
            canvas.select([0])
            canvas.moveSelected(.front)
            check(try XCTUnwrap(editor.renderResult()), "置顶 \(tool) \(variant)")
            canvas.moveSelected(.back)
            check(try XCTUnwrap(editor.renderResult()), "置底 \(tool) \(variant)")
            canvas.undoAnnotationChange()
            check(try XCTUnwrap(editor.renderResult()), "撤销 \(tool) \(variant)")
        }
    }

    /// 放大镜里的透明补丁要替换目标像素，不能透出未放大时的蓝色图案。
    func testMagnifiedTransparentPatchDoesNotShowUnmagnifiedContent() throws {
        let area = CGRect(x: 0, y: 0, width: 256, height: 200)
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let lens = Annotation(tool: .magnifier, color: .black, width: 2, points: [.init(x: 48, y: 20), .init(x: 208, y: 180)])
        let erase = Annotation(tool: .mosaic, color: .black, width: 2, points: [.init(x: 138, y: 90), .init(x: 156, y: 110)], variant: 2)
        let source = SmartEditTests.page(area.size, background: .clear) {
            NSColor.red.setFill()
            CGRect(x: 142, y: 93, width: 10, height: 14).fill()
            NSColor.blue.setFill()
            CGRect(x: 166, y: 90, width: 10, height: 20).fill()
        }
        let editor = try view(canvas, area, source)
        canvas.selection = area
        for list in [[lens, erase], [erase, lens]] {
            canvas.load(list)
            let output = SmartEditTests.rgba(try XCTUnwrap(editor.renderResult())).bytes
            let i = (100 * 256 + 168) * 4
            XCTAssertEqual(output[i + 3], 0)
            let layer = SmartEditTests.rgba(SmartEditTests.page(area.size, background: .clear) { editor.draw(editor.bounds) }).bytes
            XCTAssertEqual(layer[i], layer[i + 2])
            XCTAssertEqual(layer[i + 3], 255)
        }
    }

    func testSemitransparentPreviewMatchesBrushEdges() throws {
        let area = CGRect(x: 0, y: 0, width: 240, height: 240)
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let source = SmartEditTests.page(area.size, background: .clear) {
            NSColor.red.withAlphaComponent(0.61).setFill()
            for x in stride(from: 60, to: 180, by: 12) { CGRect(x: x, y: 40, width: 4, height: 160).fill() }
        }
        let editor = try view(canvas, area, source)
        canvas.selection = area
        func composite(_ images: [CGImage]) -> [UInt8] {
            let image = SmartEditTests.page(area.size) {
                let ctx = NSGraphicsContext.current!.cgContext
                ctx.setFillColor(CGColor(gray: 0.16, alpha: 1))
                ctx.fill(area)
                for image in images { ctx.draw(image, in: area) }
            }
            return SmartEditTests.rgba(image).bytes
        }
        for tool in [AnnotationTool.mosaic, .blur] {
            canvas.load([Annotation(tool: tool, color: .black, width: 24, points: [.init(x: 48.5, y: 50.25), .init(x: 185.25, y: 155.5)])])
            let expected = composite([try XCTUnwrap(editor.renderResult())])
            for _ in 0..<2 {
                let layer = SmartEditTests.page(area.size, background: .clear) { editor.draw(editor.bounds) }
                let actual = composite([source, layer])
                var worst = 0
                for y in 40..<210 {
                    for x in 40..<210 {
                        let i = (y * 240 + x) * 4
                        worst = max(worst, abs(Int(expected[i]) - Int(actual[i])))
                    }
                }
                XCTAssertLessThanOrEqual(worst, 3, "\(tool) 边缘")
            }
        }
    }

    /// 先用不透明色块盖住图案，再在旁边打码。取样工具的交叠处不能把原来的图案画回来。
    func testOverlappingMaskCannotExposePixelsUnderSolidCover() throws {
        let area = CGRect(x: 0, y: 0, width: 256, height: 200)
        let source = SmartEditTests.page(area.size) {
            NSColor.red.setFill()
            CGRect(x: 92, y: 70, width: 72, height: 60).fill()
        }
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let editor = try view(canvas, area, source)
        canvas.selection = area
        let lens = Annotation(tool: .magnifier, color: .black, width: 2, points: [.init(x: 48, y: 20), .init(x: 208, y: 180)])
        for shape in [AnnotationTool.rect, .ellipse] {
            let cover = Annotation(tool: shape, color: .black, width: 3, points: [.init(x: 52, y: 42), .init(x: 204, y: 158)], variant: 1, rotation: .pi / 5)
            for (tool, variant) in [(AnnotationTool.mosaic, 2), (.mosaic, 1), (.blur, 1), (.mosaic, 0), (.blur, 0)] {
                let mask = Annotation(tool: tool, color: .black, width: 24, points: [.init(x: 100, y: 80), .init(x: 180, y: 140)], variant: variant)
                for marks in [[cover, mask], [mask, cover], [lens, cover, mask], [cover, mask, lens]] {
                    canvas.load(marks)
                    let result = SmartEditTests.rgba(try XCTUnwrap(editor.renderResult()))
                    let i = (100 * result.x + 128) * 4
                    XCTAssertEqual(result.bytes[i], 0, "\(shape) \(marks.map(\.tool)) \(variant)")
                }
            }
        }
    }

    /// 选区缩小时可能不再跨屏，扩展时可能刚好伸到高清屏上。用新选区的密度核对固定尺寸。
    func testChangingFixedSizeRechecksWhichDisplaysAreIncluded() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        let ratio = CaptureCanvas.ratio
        defer { canvas.detachViews(); CaptureCanvas.ratio = ratio }
        let left = try view(canvas, CGRect(x: 0, y: 0, width: 1000, height: 720), SmartEditTests.page(CGSize(width: 1000, height: 720)) {})
        _ = try view(canvas, CGRect(x: 1000, y: 0, width: 1000, height: 720), SmartEditTests.page(CGSize(width: 2000, height: 1440)) {})
        let item = NSMenuItem()
        item.tag = try XCTUnwrap(SelectionShape.sizes.firstIndex { $0 == (640, 480) })
        for previous in [CGRect(x: 100, y: 100, width: 1100, height: 500), CGRect(x: 900, y: 100, width: 50, height: 500)] {
            canvas.selection = previous
            left.perform(NSSelectorFromString("pickSize:"), with: item)
            XCTAssertEqual(canvas.selection?.minX, previous.minX)
            XCTAssertEqual(canvas.selection?.maxY, previous.maxY)
            let image = try XCTUnwrap(left.renderResult())
            XCTAssertEqual([image.width, image.height], [640, 480])
        }
    }

    /// 跨屏放大镜中心在左屏，右屏靠近接缝的位置仍应来自左屏。
    func testMagnifierSamplesTheOtherScreenAcrossASeam() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let left = try view(canvas, CGRect(x: 0, y: 0, width: 200, height: 200), SmartEditTests.page(CGSize(width: 200, height: 200), background: .red) {})
        _ = try view(canvas, CGRect(x: 200, y: 0, width: 200, height: 200), SmartEditTests.page(CGSize(width: 400, height: 400), background: .blue) {})
        canvas.selection = canvas.unionRect
        canvas.load([.init(tool: .magnifier, color: .white, width: 2, points: [.init(x: 90, y: 20), .init(x: 250, y: 180)])])
        let image = SmartEditTests.rgba(try XCTUnwrap(left.renderResult()))
        for x in [180, 210, 220, 240, 270] {
            let i = (200 * image.x + 2 * x) * 4
            XCTAssertEqual(image.bytes[i], x < 230 ? 255 : 0, "x = \(x)")
        }
    }

    func testResizingOntoOppositeEdgeStillAllowsCopying() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        let ratio = CaptureCanvas.ratio
        CaptureCanvas.ratio = nil
        defer { canvas.detachViews(); CaptureCanvas.ratio = ratio }
        let area = CGRect(x: 0, y: 0, width: 640, height: 480)
        let editor = try view(canvas, area, SmartEditTests.page(area.size) {})
        let window = NSWindow(contentRect: area.offsetBy(dx: -9000, dy: -9000), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(editor)
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .init(x: x, y: y), modifierFlags: .command, timestamp: 0,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for horizontal in [true, false] {
            canvas.selection = CGRect(x: 100, y: 100, width: 300, height: 200)
            editor.mouseDown(with: try mouse(.leftMouseDown, horizontal ? 400 : 250, horizontal ? 200 : 300))
            editor.mouseDragged(with: try mouse(.leftMouseDragged, horizontal ? 100 : 250, horizontal ? 200 : 100))
            editor.mouseUp(with: try mouse(.leftMouseUp, horizontal ? 100 : 250, horizontal ? 200 : 100))
            XCTAssertNotNil(editor.renderResult())
            XCTAssertGreaterThanOrEqual(canvas.selection?.width ?? 0, 4)
            XCTAssertGreaterThanOrEqual(canvas.selection?.height ?? 0, 4)
        }
    }
}
