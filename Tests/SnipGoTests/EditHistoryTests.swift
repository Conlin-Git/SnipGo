import AppKit
import XCTest
@testable import SnipGo

@MainActor
final class EditHistoryTests: XCTestCase {
    private var root: URL!
    private var previous: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        previous = ImageOutput.storeDirectory
        ImageOutput.storeDirectory = root
    }

    override func tearDown() async throws {
        ImageOutput.storeDirectory = previous
        try? FileManager.default.removeItem(at: root)
    }

    private func noise(_ w: Int, _ h: Int) -> CGImage {
        var seed: UInt64 = 11
        var data = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<data.count where i % 4 != 3 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; data[i] = UInt8(truncatingIfNeeded: seed >> 40) }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: CGDataProvider(data: Data(data) as CFData)!,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    func testAnnotationsSurviveOnDisk() async throws {
        let base = noise(400, 300)
        let list = [
            Annotation(tool: .text, color: NSColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 1), width: 0, points: [CGPoint(x: 10, y: 90)], text: "第一行\n第二行", fontSize: 22, variant: 1),
            Annotation(tool: .mosaic, color: .black, width: 0, points: [CGPoint(x: 20, y: 20), CGPoint(x: 80, y: 40)], variant: 1),
            Annotation(tool: .step, color: .red, width: 1, points: [CGPoint(x: 50, y: 50)], fontSize: 18, number: 3),
        ]
        var file: CaptureFile? = try await ImageOutput.prepare(noise(400, 300), pointSize: NSSize(width: 200, height: 150))
        let backdrop = Backdrop(preset: 3, padding: 20, radius: 4, shadow: false, ratio: .wide)
        await ImageOutput.attach(EditSource(base: base, record: EditRecord(size: CGSize(width: 200, height: 150), annotations: list, backdrop: backdrop)), to: file!)
        let loaded = await ImageOutput.editable(file!)
        let source = try XCTUnwrap(loaded)
        XCTAssertEqual(source.record.backdrop, backdrop)
        XCTAssertEqual(source.record.annotations.map(\.tool), [.text, .mosaic, .step])
        XCTAssertEqual(source.record.annotations.map(\.points), list.map(\.points))
        XCTAssertEqual(source.record.annotations[0].text, "第一行\n第二行")
        XCTAssertEqual(source.record.annotations[0].variant, 1)
        XCTAssertEqual(source.record.annotations[2].number, 3)
        XCTAssertEqual(SmartEditTests.rgba(source.base).bytes, SmartEditTests.rgba(base).bytes, "底图无损")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 3)
        file = nil
        ImageOutput.finishCleanup()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [], "截图移出历史时，未打码的底图必须一起删除")
    }

    func testPlainCaptureOpensWithItsPointSize() async throws {
        let file = try await ImageOutput.prepare(noise(300, 200), pointSize: NSSize(width: 150, height: 100))
        let loaded = await ImageOutput.editable(file)
        let source = try XCTUnwrap(loaded)
        XCTAssertEqual(source.record.size.width, 150, accuracy: 0.1)
        XCTAssertTrue(source.record.annotations.isEmpty)
    }

    func testOrphanedRecordsAreRemovedOnLaunch() async throws {
        let names = ["SnipGoEdit-A.png", "SnipGoEdit-A.json", "note.txt"]
        for name in names { try Data([1]).write(to: root.appending(path: name)) }
        _ = await ImageOutput.storedFiles(before: Date(timeIntervalSinceNow: 60), limit: 5)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["note.txt"])
    }

    private func editor(_ image: CGImage, size: CGSize) throws -> (SelectionView, CaptureCanvas, CGRect, CGFloat) {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let (area, zoom) = CaptureCoordinator.editorArea(image: CGSize(width: image.width, height: image.height), size: size, visible: CGRect(x: 0, y: 0, width: 1440, height: 875))
        let canvas = CaptureCanvas(mode: .screenshot)
        let view = SelectionView(snapshot: ScreenSnapshot(screen: screen, image: image, area: area, zoom: zoom), canvas: canvas)
        view.frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        canvas.selection = area
        return (view, canvas, area, zoom)
    }

    func testReexportKeepsEveryPixel() throws {
        for (w, h, scale) in [(400, 301, 2.0), (3841, 2161, 2.0), (1201, 9001, 2.0), (333, 77, 1.0)] {
            let image = noise(w, h)
            let (view, canvas, area, zoom) = try editor(image, size: CGSize(width: Double(w) / scale, height: Double(h) / scale))
            defer { canvas.detachViews() }
            XCTAssertLessThanOrEqual(area.height, 875 - 209)
            XCTAssertLessThanOrEqual(zoom, 1)
            let result = try XCTUnwrap(view.renderResult())
            XCTAssertEqual([result.width, result.height], [w, h])
            XCTAssertEqual(SmartEditTests.rgba(result).bytes, SmartEditTests.rgba(image).bytes, "\(w)×\(h) 重新导出不应重采样")
            XCTAssertEqual(canvas.unionRect, area, "选区只能在图片范围内调整")
        }
    }

    func testAnnotationKeepsPlaceThroughZoom() throws {
        let image = SmartEditTests.page(CGSize(width: 4000, height: 4000)) {}
        let (view, canvas, area, zoom) = try editor(image, size: CGSize(width: 2000, height: 2000))
        defer { canvas.detachViews() }
        XCTAssertLessThan(zoom, 0.5)
        let original = Annotation(tool: .rect, color: .red, width: 10, points: [CGPoint(x: 500, y: 500), CGPoint(x: 1500, y: 1000)], variant: 1)
        let shown = original.mapped(offset: .zero, scale: zoom).mapped(offset: area.origin, scale: 1)
        canvas.load([shown])
        XCTAssertFalse(canvas.canUndo)
        let back = shown.mapped(offset: CGPoint(x: -area.minX, y: -area.minY), scale: 1 / zoom)
        for (a, b) in zip(back.points, original.points) { XCTAssertEqual(a.x, b.x, accuracy: 0.001); XCTAssertEqual(a.y, b.y, accuracy: 0.001) }
        let (width, bytes) = SmartEditTests.rgba(try XCTUnwrap(view.renderResult()))
        func green(_ x: Int, _ y: Int) -> UInt8 { bytes[((3999 - y) * width + x) * 4 + 1] }
        XCTAssertLessThan(green(1010, 1010), 80)
        XCTAssertLessThan(green(2990, 1990), 80)
        XCTAssertEqual(green(980, 1010), 255)
        XCTAssertEqual(green(3020, 1990), 255)
    }

    func testBackdropLayoutAndRender() throws {
        let size = CGSize(width: 200, height: 100)
        XCTAssertEqual(Backdrop(padding: 20).layout(for: size).canvas, CGSize(width: 240, height: 140))
        let square = Backdrop(padding: 20, ratio: .square).layout(for: size)
        XCTAssertEqual(square.canvas, CGSize(width: 240, height: 240))
        XCTAssertEqual(square.content, CGRect(x: 20, y: 70, width: 200, height: 100))
        let image = SmartEditTests.page(CGSize(width: 400, height: 200), background: .red) {}
        let result = try XCTUnwrap(Backdrop(preset: 8, padding: 20, radius: 12, shadow: false).render(image, size: size))
        XCTAssertEqual([result.image.width, result.image.height], [480, 280])
        let (width, bytes) = SmartEditTests.rgba(result.image)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(bytes[(y * width + x) * 4..<(y * width + x) * 4 + 4]) }
        XCTAssertEqual(pixel(5, 5), [255, 255, 255, 255])
        XCTAssertEqual(pixel(41, 41), [255, 255, 255, 255], "圆角外露出背景")
        XCTAssertLessThan(pixel(240, 140)[1], 60)
    }

    func testBackdropCardControlsOutput() throws {
        let saved = AppSettings.defaults.data(forKey: SettingsKey.backdrop)
        defer { AppSettings.defaults.set(saved, forKey: SettingsKey.backdrop) }
        let (view, canvas, _, _) = try editor(noise(400, 300), size: CGSize(width: 200, height: 150))
        defer { canvas.detachViews() }
        canvas.refreshBars()
        view.toggleBackdrop()
        XCTAssertNotNil(canvas.backdrop)
        canvas.changeAnnotations { $0.append(Annotation(tool: .rect, color: .red, width: 2, points: [.zero, CGPoint(x: 9, y: 9)])) }
        canvas.refreshBars()
        XCTAssertTrue(view.hasBackdropCard, "继续标注时背景保留")
        XCTAssertTrue(canvas.closeTextCard(), "Esc 先关闭卡片")
        XCTAssertNil(canvas.backdrop)
        XCTAssertFalse(canvas.closeTextCard())
    }
}
