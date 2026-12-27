import AppKit
import XCTest
@testable import SnipGo

/// 仅使用程序绘制的图像和临时历史目录。配合仓库内的 SmartEditTests、QuietWindows 使用。
@MainActor
final class CaptureReviewTests: XCTestCase {
    private func makeView(_ canvas: CaptureCanvas, _ rect: CGRect, _ image: CGImage, editor: Bool = false) throws -> SelectionView {
        QuietWindows.install()
        let view = SelectionView(snapshot: .init(screen: try XCTUnwrap(NSScreen.main), image: image, area: editor ? rect : nil), canvas: canvas)
        view.frame = CGRect(origin: .zero, size: rect.size)
        view.setBoundsOrigin(rect.origin)
        return view
    }

    private func rgba(_ image: CGImage, _ x: Int, _ y: Int = 100) -> [UInt8] {
        let bytes = SmartEditTests.rgba(image).bytes
        let i = 4 * (x + y * image.width)
        return Array(bytes[i ..< (i + 4)])
    }

    private var lens: Annotation {
        .init(tool: .magnifier, color: .black, width: 2, points: [CGPoint(x: 40, y: 10), CGPoint(x: 260, y: 190)])
    }

    private var distantBlock: Annotation {
        .init(tool: .rect, color: .black, width: 1, points: [CGPoint(x: 330, y: 50), CGPoint(x: 355, y: 150)], variant: 1)
    }

    private func displays(_ canvas: CaptureCanvas) throws -> SelectionView {
        let size = CGSize(width: 200, height: 200)
        let left = SmartEditTests.page(size) {
            NSColor.red.setFill()
            CGRect(x: 170, y: 30, width: 25, height: 140).fill()
        }
        _ = try makeView(canvas, CGRect(origin: .zero, size: size), left)
        let right = SmartEditTests.page(size, background: .blue) {}
        return try makeView(canvas, CGRect(x: 200, y: 0, width: 200, height: 200), right)
    }

    func testCrossDisplayMagnifierDoesNotReintroduceCroppedPixels() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let view = try displays(canvas)
        canvas.selection = canvas.unionRect
        canvas.load([lens])
        canvas.selection = CGRect(x: 198, y: 0, width: 202, height: 200)
        let base = try XCTUnwrap(view.renderResult(annotated: false))
        XCTAssertEqual(rgba(base, 22), [0, 0, 255, 255])
        // 右屏全局 x=220 对应放大镜源 x=185。左屏红条已完整裁掉，成图不应再次出现红条。
        let output = try XCTUnwrap(view.renderResult())
        XCTAssertNotEqual(rgba(output, 22), [255, 0, 0, 255])
        XCTAssertEqual(rgba(output, 22), rgba(base, 22))
    }

    func testCroppingOnOtherDisplayInvalidatesCachedLensPreview() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let view = try displays(canvas)
        canvas.selection = canvas.unionRect
        canvas.load([lens])
        func preview() -> [UInt8] {
            let layer = SmartEditTests.page(view.bounds.size, background: .blue) {
                NSGraphicsContext.current!.cgContext.translateBy(x: -view.bounds.minX, y: 0)
                view.draw(view.bounds)
            }
            return rgba(layer, 20)
        }
        for _ in 0..<2 { XCTAssertEqual(preview(), [255, 0, 0, 255]) }
        // 右屏的可见区域没变，左屏取样范围变了。
        canvas.selection = CGRect(x: 198, y: 0, width: 202, height: 200)
        for _ in 0..<2 { XCTAssertEqual(preview(), [0, 0, 255, 255]) }
    }

    func testSingleDisplayMagnifierCropsBeforeInterpolation() throws {
        for density in [1, 2] {
            let canvas = CaptureCanvas(mode: .screenshot)
            defer { canvas.detachViews() }
            let frame = CGRect(x: -200, y: 10, width: 400, height: 200)
            let image = SmartEditTests.page(CGSize(width: 400 * density, height: 200 * density)) {
                NSColor.red.setFill()
                CGRect(x: 0, y: 0, width: 160 * density, height: 200 * density).fill()
            }
            let view = try makeView(canvas, frame, image)
            canvas.selection = CGRect(x: -40, y: 10, width: 240, height: 200)
            for zoom: CGFloat in [1.5, 2, 3] {
                var mark = lens.mapped(offset: frame.origin, scale: 1)
                mark.width = zoom
                canvas.load([mark])
                let output = try XCTUnwrap(view.renderResult())
                let bytes = SmartEditTests.rgba(output).bytes
                for x in 0..<(60 * density) {
                    let i = 4 * (x + 100 * density * output.width)
                    XCTAssertEqual(bytes[i], bytes[i + 1], "不可混入已裁掉的红色像素，密度 \(density)、放大 \(zoom)、位置 \(x)")
                    XCTAssertEqual(bytes[i + 3], 255)
                }
            }
        }
    }

    func testUnrelatedFillDoesNotPunchHoleInCrossDisplayMagnifier() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let view = try displays(canvas)
        canvas.selection = canvas.unionRect
        canvas.load([lens])
        canvas.selection = CGRect(x: 200, y: 0, width: 200, height: 200)
        let before = try XCTUnwrap(view.renderResult())
        XCTAssertEqual(rgba(before, 20)[3], 255)
        canvas.load([lens, distantBlock])
        let after = try XCTUnwrap(view.renderResult())
        XCTAssertEqual(rgba(after, 20), rgba(before, 20), "远处标注不应改变放大镜内部像素")
    }

    func testCroppedLensRemainsOpaqueWhenEditingHistory() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let size = CGSize(width: 400, height: 200)
        let source = SmartEditTests.page(size, background: .blue) {}
        let view = try makeView(canvas, CGRect(origin: .zero, size: size), source)
        canvas.selection = canvas.unionRect
        canvas.load([lens, distantBlock])
        let cropped = CGRect(x: 200, y: 0, width: 200, height: 200)
        canvas.selection = cropped
        let output = try XCTUnwrap(view.renderResult())
        let base = try XCTUnwrap(view.renderResult(annotated: false))
        // 按 takeShot 和 presentEditor 的规则重建标注，省去写入实际历史记录的步骤。
        let record = EditRecord(size: cropped.size, annotations: canvas.outputAnnotations.map {
            $0.mapped(offset: CGPoint(x: -cropped.minX, y: -cropped.minY), scale: 1)
        }, backdrop: nil)
        let reopened = CaptureCanvas(mode: .screenshot)
        defer { reopened.detachViews() }
        let editor = try makeView(reopened, CGRect(origin: .zero, size: cropped.size), base, editor: true)
        reopened.selection = reopened.unionRect
        reopened.load(record.annotations)
        let again = try XCTUnwrap(editor.renderResult())
        XCTAssertEqual(rgba(again, 20), rgba(output, 20), "纯色不透明底图重新编辑时不应出现透明洞")
    }

    func testAdjacentMasksDoNotSampleBeneathSolidFill() throws {
        // 只改变黑色遮挡下的底图颜色。若遮挡外的结果也变化，说明取样仍依赖被覆盖内容。
        func sample(_ hidden: NSColor, tool: AnnotationTool, variant: Int) throws -> [UInt8] {
            let canvas = CaptureCanvas(mode: .screenshot)
            defer { canvas.detachViews() }
            let size = CGSize(width: 200, height: 200)
            let source = SmartEditTests.page(size, background: .white) {
                hidden.setFill()
                CGRect(x: 55, y: 30, width: 25, height: 140).fill()
            }
            let view = try makeView(canvas, CGRect(origin: .zero, size: size), source)
            canvas.selection = canvas.unionRect
            let cover = Annotation(tool: .rect, color: .black, width: 1,
                                   points: [CGPoint(x: 45, y: 25), CGPoint(x: 81, y: 175)], variant: 1)
            let patch = Annotation(tool: tool, color: .black, width: 2,
                                   points: [CGPoint(x: 76, y: 20), CGPoint(x: 135, y: 180)], variant: variant)
            canvas.load([cover, patch])
            return rgba(try XCTUnwrap(view.renderResult()), 83)
        }
        for (tool, variant) in [(AnnotationTool.mosaic, 1), (.mosaic, 2), (.blur, 1)] {
            let a = try sample(.red, tool: tool, variant: variant)
            let b = try sample(.white, tool: tool, variant: variant)
            XCTAssertEqual(a, b, "\(tool) 样式 \(variant) 仍将色块下的颜色扩散到色块外")
        }
    }

    func testSamplingCacheTracksFillPlacementAndUndo() throws {
        let size = CGSize(width: 200, height: 200)
        let source = SmartEditTests.page(size, background: .white) {
            NSColor.red.setFill()
            CGRect(x: 55, y: 30, width: 25, height: 140).fill()
        }
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let view = try makeView(canvas, CGRect(origin: .zero, size: size), source)
        canvas.selection = canvas.unionRect
        let cover = Annotation(tool: .rect, color: .black, width: 1,
                               points: [CGPoint(x: 45, y: 25), CGPoint(x: 81, y: 175)], variant: 1)
        for (tool, variant) in [(AnnotationTool.mosaic, 1), (.mosaic, 2), (.blur, 1)] {
            let patch = Annotation(tool: tool, color: .black, width: 2,
                                   points: [CGPoint(x: 76, y: 20), CGPoint(x: 135, y: 180)], variant: variant)
            canvas.load([patch])
            let exposed = rgba(try XCTUnwrap(view.renderResult()), 83)
            XCTAssertGreaterThan(exposed[0], exposed[1])
            canvas.current = cover
            let masked = rgba(try XCTUnwrap(view.renderResult()), 83)
            XCTAssertEqual(masked[0], masked[1])
            canvas.current = nil
            canvas.changeAnnotations { $0.append(cover) }
            XCTAssertEqual(rgba(try XCTUnwrap(view.renderResult()), 83), masked)
            canvas.changeAnnotations { $0[1] = cover.mapped(offset: CGPoint(x: 110, y: 0), scale: 1) }
            XCTAssertEqual(rgba(try XCTUnwrap(view.renderResult()), 83), exposed)
            canvas.undoAnnotationChange()
            XCTAssertEqual(rgba(try XCTUnwrap(view.renderResult()), 83), masked)
        }
    }

    func testMasksCoverPartialSourcePixelOnLowerDensityScreen() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        let left = SmartEditTests.page(frame.size) {
            NSColor.red.setFill()
            for y in stride(from: 0, to: 200, by: 2) { CGRect(x: 100, y: y, width: 1, height: 1).fill() }
        }
        let view = try makeView(canvas, frame, left)
        let right = SmartEditTests.page(CGSize(width: 400, height: 400)) {}
        _ = try makeView(canvas, frame.offsetBy(dx: 200, dy: 0), right)
        // 左屏 1× 的一列只有右半颗像素落进选区，按右屏 2× 导出后仍占一列。
        canvas.selection = CGRect(x: 100.5, y: 0, width: 260, height: 200)
        func firstColumn(_ image: CGImage) -> [[UInt8]] {
            let bytes = SmartEditTests.rgba(image).bytes
            return (96...105).map { y in
                let i = 4 * y * image.width
                return Array(bytes[i..<(i + 4)])
            }
        }
        let original = firstColumn(try XCTUnwrap(view.renderResult(annotated: false)))
        XCTAssertGreaterThan(Set(original).count, 1)
        for (tool, variant) in [(AnnotationTool.mosaic, 1), (.mosaic, 2), (.blur, 1)] {
            let mark = Annotation(tool: tool, color: .black, width: 2,
                                  points: [CGPoint(x: 90, y: 0), CGPoint(x: 148, y: 200)], variant: variant)
            canvas.load([mark])
            let after = firstColumn(try XCTUnwrap(view.renderResult()))
            XCTAssertNotEqual(original, after)
            XCTAssertEqual(Set(after).count, 1, "\(tool) 样式 \(variant) 不应保留红白条纹")
            XCTAssertTrue(after.allSatisfy { $0[3] == 255 && $0[0] == $0[1] })
        }
    }

    func testCrossDisplayMagnifierPreservesOpaqueSeamAtFractionalCenters() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        defer { canvas.detachViews() }
        let frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        let view = try makeView(canvas, frame, SmartEditTests.page(frame.size, background: .blue) {})
        let right = SmartEditTests.page(CGSize(width: 400, height: 400), background: .blue) {}
        _ = try makeView(canvas, frame.offsetBy(dx: 200, dy: 0), right)
        canvas.selection = canvas.unionRect
        for center: CGFloat in [199.25, 199.75, 200.25] {
            let mark = Annotation(tool: .magnifier, color: .black, width: 2,
                                  points: [CGPoint(x: center - 80, y: 20), CGPoint(x: center + 80, y: 180)])
            for marks in [[mark], [mark, distantBlock]] {
                canvas.load(marks)
                let image = try XCTUnwrap(view.renderResult())
                let bytes = SmartEditTests.rgba(image).bytes
                for x in 394...406 {
                    let i = 4 * (x + 200 * image.width)
                    XCTAssertEqual(Array(bytes[i..<(i + 4)]), [0, 0, 255, 255], "镜心 \(center)，位置 \(x)")
                }
            }
        }
    }

    func testClearDoesNotResurrectPendingPinOrOriginal() async throws {
        QuietWindows.install()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let oldStore = ImageOutput.storeDirectory, oldRecordings = RecentRecordings.file
        ImageOutput.storeDirectory = root
        RecentRecordings.file = root.appending(path: "recordings.json")
        let history = RecentCaptures.shared
        defer {
            history.clear()
            ImageOutput.finishCleanup()
            ImageOutput.storeDirectory = oldStore
            RecentRecordings.file = oldRecordings
            try? FileManager.default.removeItem(at: root)
        }
        let size = CGSize(width: 1024, height: 680)
        let original = SmartEditTests.page(size, background: .red) {}
        let image = SmartEditTests.page(size, background: .black) {}
        let cover = Annotation(tool: .rect, color: .black, width: 2, points: [.zero, CGPoint(x: size.width, y: size.height)], variant: 1)
        let edit = EditSource(base: original, record: EditRecord(size: size, annotations: [cover], backdrop: nil))
        let pin = PinWindow(image: image, frame: CGRect(origin: .zero, size: size), baseSize: size, zoom: 1, lossless: false)
        pin.orderFrontRegardless()
        defer { pin.close() }
        XCTAssertTrue(pin.isVisible)
        // 模拟已有一条历史，钉图准备文件期间执行清空。清空后仍允许从现有钉图主动复制或保存。
        let prior = try await ImageOutput.prepare(image, pointSize: size)
        history.add(prior, showsThumbnail: false)
        let preparing = pin.addToHistory(edit)
        history.clear()
        let late = await preparing.value
        XCTAssertNil(late)
        ImageOutput.finishCleanup()
        let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(remaining.contains { $0.hasPrefix("SnipGo-") }, "清空后先前钉图重新写回历史")
        XCTAssertFalse(remaining.contains { $0.hasPrefix("SnipGoEdit-") && $0.hasSuffix(".png") }, "清空后未加遮挡的底图被重新写回")
        let next = await pin.addToHistory().value
        XCTAssertNotNil(next, "用户新发起的操作仍应正常写入")
    }

    func testClearingPendingPinsAlsoRemovesFilesAwaitingMainThread() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let oldStore = ImageOutput.storeDirectory
        ImageOutput.storeDirectory = root
        defer {
            ImageOutput.storeDirectory = oldStore
            try? FileManager.default.removeItem(at: root)
        }
        let pending = ImageOutput.PendingPins(), size = CGSize(width: 120, height: 60)
        let image = SmartEditTests.page(size) {}
        let file = try await ImageOutput.prepare(image, pointSize: size, pendingPins: pending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        pending.invalidate()
        ImageOutput.finishCleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertFalse(pending.finish(file.url))
        do {
            _ = try await ImageOutput.prepare(image, pointSize: size, pendingPins: pending)
            XCTFail("已清空的批次不应生成新文件")
        } catch is CancellationError {}
    }
}
