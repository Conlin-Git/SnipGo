import AppKit
import SnipCore
import XCTest
@testable import SnipGo

@MainActor
final class SmartEditTests: XCTestCase {
    static func page(_ size: CGSize = CGSize(width: 1200, height: 600), background: NSColor = .white, _ body: () -> Void) -> CGImage {
        let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        background.setFill()
        NSRect(origin: .zero, size: size).fill()
        body()
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()!
    }

    static func text(_ s: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat = 28, color: NSColor = .black) {
        (s as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: color])
    }

    static func rgba(_ image: CGImage) -> (x: Int, bytes: [UInt8]) {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        CGContext(data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (image.width, data)
    }

    func testUndoSeparatesColorChangesOfDifferentAnnotations() {
        let canvas = CaptureCanvas(mode: .screenshot)
        for x in [0.0, 100] {
            canvas.changeAnnotations { $0.append(Annotation(tool: .rect, color: .red, width: 2, points: [CGPoint(x: x, y: 0), CGPoint(x: x + 50, y: 50)])) }
        }
        canvas.selectedIndex = 0
        canvas.restyleSelected(continuous: true) { $0.color = .green }
        canvas.restyleSelected(continuous: true) { $0.color = .blue }
        canvas.selectedIndex = 1
        canvas.restyleSelected(continuous: true) { $0.color = .yellow }
        canvas.undoAnnotationChange()
        XCTAssertEqual(canvas.annotations.map(\.color), [.blue, .red])
        canvas.undoAnnotationChange()
        XCTAssertEqual(canvas.annotations.map(\.color), [.red, .red], "同一个标注连续调色仍是一步")
    }

    func testSelectAllContinuesPendingAction() throws {
        final class Recorder: SelectionViewDelegate {
            var selected = 0
            func selectionViewDidBegin(_ view: SelectionView) {}
            func selectionViewDidSelect(_ view: SelectionView) { selected += 1 }
            func selectionView(_ view: SelectionView, perform command: ToolbarCommand) {}
        }
        _ = NSApplication.shared
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: Self.page {}), canvas: canvas)
        view.frame = CGRect(x: 0, y: 0, width: 600, height: 300)
        let recorder = Recorder()
        view.delegate = recorder
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                                   characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        XCTAssertTrue(view.performKeyEquivalent(with: event))
        XCTAssertEqual(canvas.selection, view.bounds)
        XCTAssertEqual(recorder.selected, 1)
    }

    func testClipboardPinsEveryImageFile() throws {
        let board = NSPasteboard(name: .init("snipgo-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try (0..<12).map { i in
            let url = folder.appending(path: "\(i).png")
            try XCTUnwrap(NSBitmapImageRep(cgImage: Self.page(CGSize(width: 20 + i, height: 20)) {}).representation(using: .png, properties: [:])).write(to: url)
            return url
        }
        board.clearContents()
        board.writeObjects(urls.prefix(3).map { $0 as NSURL })
        XCTAssertEqual(ClipboardPin.contents(of: board).map(\.image.width), [20, 21, 22])
        board.clearContents()
        board.writeObjects(urls.map { $0 as NSURL })
        XCTAssertEqual(ClipboardPin.contents(of: board).count, ClipboardPin.fileLimit)
    }

    func testRedactionCoversOnlyTheNumber() async throws {
        let image = Self.page {
            Self.text("联系电话：13800138000", 60, 460)
            Self.text("普通说明文字，不需要遮挡", 60, 300)
            Self.text("mail: someone@example.com", 60, 140)
        }
        let found = try await TextRecognizer.redactions(in: image, .sensitive)
        XCTAssertEqual(Set(found.kinds), ["电话", "邮箱"])
        XCTAssertEqual(found.rects.count, 2, "\(found.rects)")
        let phone = try XCTUnwrap(found.rects.min { $0.minY < $1.minY })
        XCTAssertTrue(phone.minY < 130 && phone.maxY > 110, "\(phone)")
        // 「联系电话：」五个字宽 140，号码从 200 开始
        XCTAssertEqual(phone.minX, 200, accuracy: 14, "标签保持可读：\(phone)")
        let everything = try await TextRecognizer.redactions(in: image, .allText)
        XCTAssertGreaterThanOrEqual(everything.rects.count, 3)
        let none = try await TextRecognizer.redactions(in: Self.page { Self.text("Nothing private here", 60, 300) }, .sensitive)
        XCTAssertTrue(none.rects.isEmpty)
    }

    func testTranslationReplacesTextInPlace() throws {
        let background = NSColor(srgbRed: 0.1, green: 0.2, blue: 0.4, alpha: 1)
        let image = Self.page(CGSize(width: 800, height: 200), background: background) { Self.text("Settings", 60, 90, color: .white) }
        let unit = RecognizedText.Unit(lead: "", text: "设置", lines: [TextBounds(minX: 60, minY: 78, maxX: 172, maxY: 108)])
        let layer = try XCTUnwrap(TranslationOverlay.render([unit], on: image))
        XCTAssertEqual([layer.width, layer.height], [800, 200])
        let (width, bytes) = Self.rgba(layer)
        func pixel(_ x: Int, _ y: Int) -> [Int] { (0..<4).map { Int(bytes[(y * width + x) * 4 + $0]) } }
        XCTAssertEqual(pixel(400, 180)[3], 0, "没有文字的地方保持透明")
        for (a, b) in zip(pixel(165, 93), [26, 51, 102, 255]) { XCTAssertEqual(a, b, accuracy: 3, "原文被底色盖住") }
        let bright = (60..<130).flatMap { x in (78..<108).map { y in pixel(x, y)[0] } }.filter { $0 > 200 }.count
        XCTAssertGreaterThan(bright, 40, "译文沿用原来的白色")
        XCTAssertNotNil(TranslationOverlay.render([.init(lead: "", text: "x")], on: image), "没有位置的段落直接跳过")
    }

    func testTranslationFollowsOriginalFontSize() throws {
        let image = Self.page(CGSize(width: 900, height: 300)) {}
        func unit(_ y: Double, size: Double, height: Double) -> RecognizedText.Unit {
            .init(lead: "", text: "标题文字", lines: [TextBounds(minX: 50, minY: y, maxX: 50 + size * 5, maxY: y + height)], charWidth: size / 2)
        }
        let layer = try XCTUnwrap(TranslationOverlay.render([unit(40, size: 52, height: 48), unit(200, size: 30, height: 32)], on: Self.page(CGSize(width: 900, height: 300)) {
            Self.text("X", 60, 220, size: 52); Self.text("X", 60, 70, size: 30) }))
        XCTAssertEqual(layer.width, image.width)
        let (width, bytes) = Self.rgba(layer)
        func inkHeight(_ rows: Range<Int>) -> Int { rows.filter { y in (50..<600).contains { x in bytes[(y * width + x) * 4 + 3] > 200 && bytes[(y * width + x) * 4] < 120 } }.count }
        let title = inkHeight(20..<120), body = inkHeight(180..<260)
        XCTAssertGreaterThan(Double(title), Double(body) * 1.4, "标题不能缩成正文大小：\(title) / \(body)")
    }

    func testEraseBlendsIntoBackground() throws {
        func gradient(_ body: @escaping () -> Void) -> CGImage {
            Self.page(CGSize(width: 600, height: 300)) {
                NSGradient(starting: NSColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1), ending: NSColor(srgbRed: 0.7, green: 0.8, blue: 0.9, alpha: 1))!
                    .draw(in: NSRect(x: 0, y: 0, width: 600, height: 300), angle: 0)
                body()
            }
        }
        let clean = gradient {}, dirty = gradient { Self.text("Secret 12345", 180, 130, size: 40) }
        let area = CGRect(x: 170, y: 100, width: 280, height: 90)
        let patch = try XCTUnwrap(ImageCompose.fill(dirty, area: area))
        XCTAssertEqual([patch.width, patch.height], [280, 90])
        let a = Self.rgba(patch).bytes, b = Self.rgba(try XCTUnwrap(clean.cropping(to: area))).bytes
        let worst = zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 255
        XCTAssertLessThan(worst, 14, "渐变上擦掉文字后应接近原来的底色")
        XCTAssertNil(ImageCompose.fill(clean, area: CGRect(x: 0, y: 0, width: 600, height: 300)), "整张图都要擦时没有可参考的颜色")
        XCTAssertNotNil(ImageCompose.fill(clean, area: CGRect(x: -20, y: -20, width: 100, height: 100)), "贴边的区域")
    }

    func testAlignmentSnapsToNearestLine() {
        let area = CGRect(x: 0, y: 0, width: 400, height: 300)
        let near = AlignmentGuide.snap(CGRect(x: 152, y: 100, width: 100, height: 40), to: [area])
        XCTAssertEqual(near.offset, CGPoint(x: -2, y: 0), "中线对齐")
        XCTAssertEqual(near.guides, [AlignmentGuide(vertical: true, position: 200)])
        let other = AlignmentGuide.snap(CGRect(x: 60, y: 203, width: 50, height: 20), to: [area, CGRect(x: 300, y: 200, width: 40, height: 60)])
        XCTAssertEqual(other.offset, CGPoint(x: 0, y: -3))
        XCTAssertTrue(AlignmentGuide.snap(CGRect(x: 60, y: 90, width: 50, height: 20), to: [area]).guides.isEmpty)
    }

    func testStampsKeepTheirPicture() throws {
        let stamp = Annotation(tool: .stamp, color: .black, width: 1, points: [CGPoint(x: 50, y: 50)], text: "✅", fontSize: 44, variant: 2)
        XCTAssertTrue(stamp.isMeaningful)
        XCTAssertTrue(stamp.hitPath.contains(CGPoint(x: 60, y: 60)))
        let record = EditRecord(size: CGSize(width: 100, height: 100), annotations: [stamp], backdrop: nil)
        let back = try JSONDecoder().decode(EditRecord.self, from: JSONEncoder().encode(record)).annotations
        XCTAssertEqual(back.first?.text, "✅")
        XCTAssertEqual(AnnotationTool.stamp.rawValue, 13, "写进历史的编号不能变")
    }

    func testNewToolsRenderAndHide() throws {
        let image = Self.page(CGSize(width: 200, height: 200), background: .white) { NSColor.red.setFill(); NSRect(x: 90, y: 90, width: 20, height: 20).fill() }
        let mosaic = Self.page(CGSize(width: 1, height: 1), background: .gray) {}
        let area = CGRect(x: 0, y: 0, width: 200, height: 200)
        func render(_ list: [Annotation]) -> (Int, [UInt8]) {
            let ctx = CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: area)
            AnnotationRenderer.draw(list, in: ctx, selection: area, base: .init(image: image, rect: area, texture: { _ in mosaic }))
            return Self.rgba(ctx.makeImage()!)
        }
        func at(_ r: (Int, [UInt8]), _ x: Int, _ y: Int) -> [UInt8] { Array(r.1[((199 - y) * r.0 + x) * 4..<((199 - y) * r.0 + x) * 4 + 3]) }
        func item(_ tool: AnnotationTool, _ a: CGPoint, _ b: CGPoint, width: CGFloat = 2, variant: Int = 0) -> Annotation {
            Annotation(tool: tool, color: .blue, width: width, points: [a, b], number: 200, variant: variant)
        }
        let light = render([item(.spotlight, CGPoint(x: 80, y: 80), CGPoint(x: 120, y: 120)), item(.spotlight, CGPoint(x: 110, y: 110), CGPoint(x: 160, y: 160))])
        XCTAssertEqual(at(light, 100, 100), [255, 0, 0])
        XCTAssertEqual(at(light, 115, 115), [255, 255, 255], "重叠处仍是亮的")
        XCTAssertLessThan(at(light, 10, 10)[0], 130)
        let zoom = [item(.magnifier, CGPoint(x: 50, y: 50), CGPoint(x: 150, y: 150), width: 3)]
        XCTAssertEqual(at(render(zoom), 125, 100), [255, 0, 0], "放大后红块变大")
        let covered = render([item(.mosaic, CGPoint(x: 80, y: 80), CGPoint(x: 120, y: 120), variant: 1)] + zoom)
        XCTAssertLessThan(at(covered, 100, 100)[0], 200, "放大镜不能露出打过码的内容")
        let filled = item(.rect, CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 60), variant: 1)
        XCTAssertEqual(at(render([filled]), 30, 30), [0, 0, 255])
        XCTAssertTrue(filled.hitPath.contains(CGPoint(x: 30, y: 30)))
        XCTAssertFalse(item(.rect, CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 60)).hitPath.contains(CGPoint(x: 30, y: 30)))
        XCTAssertEqual(item(.mosaic, .zero, CGPoint(x: 9, y: 9), variant: 1).handles.count, 4)
        XCTAssertEqual(Set(AnnotationTool.allCases.map(\.key)).count, AnnotationTool.allCases.count, "单键不能重复")
    }
}
