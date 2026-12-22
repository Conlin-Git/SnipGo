import AppKit
import XCTest
@testable import SnipGo

/// 当前窗口、保存后复制、圆角矩形、编号箭头、图片背景和遮人
@MainActor
final class EverydayTests: XCTestCase {
    private func item(_ tool: AnnotationTool, _ points: [CGPoint], variant: Int = 0) -> Annotation {
        Annotation(tool: tool, color: AnnotationPalette.colors[4], width: 4, points: points, variant: variant)
    }

    func testCurrentWindowPrefersTheFrontApp() {
        let list = [CapturableWindow(id: 1, rect: .zero, pid: 10), CapturableWindow(id: 2, rect: .zero, pid: 20), CapturableWindow(id: 3, rect: .zero, pid: 20)]
        XCTAssertEqual(CaptureCoordinator.currentWindow(list, front: 20)?.id, 2, "当前应用最前面的那个")
        XCTAssertEqual(CaptureCoordinator.currentWindow(list, front: 99)?.id, 1, "当前应用没有窗口时取最前面的")
        XCTAssertNil(CaptureCoordinator.currentWindow([], front: 20))
        XCTAssertEqual(AppDelegate.action(for: URL(string: "snipgo://currentWindow")!), .currentWindow)
    }

    func testCopyAfterSaving() {
        let url = URL(fileURLWithPath: "/Users/me/截图 夹/SnipGo (1).png"), board = NSPasteboard(name: .init("snipgo-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        XCTAssertEqual(SavedCopy.path.text(for: url), "/Users/me/截图 夹/SnipGo (1).png")
        let markdown = SavedCopy.markdown.text(for: url) ?? ""
        XCTAssertTrue(markdown.hasPrefix("![SnipGo (1)](/Users/me/"), markdown)
        XCTAssertFalse(markdown.dropFirst(14).dropLast().contains { " ()".contains($0) }, "路径里的空格和括号要转义：\(markdown)")
        board.setString("原来的内容", forType: .string)
        UserDefaults.standard.set("none", forKey: SettingsKey.savedCopy)
        XCTAssertNil(SavedCopy.apply(url, to: board))
        XCTAssertEqual(board.string(forType: .string), "原来的内容", "没开启时不动剪贴板")
        UserDefaults.standard.set("path", forKey: SettingsKey.savedCopy)
        defer { UserDefaults.standard.removeObject(forKey: SettingsKey.savedCopy) }
        XCTAssertEqual(SavedCopy.apply(url, to: board), "已保存并复制文件路径")
        XCTAssertEqual(board.string(forType: .string), url.path)
    }

    func testRoundedRectangle() {
        let round = item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 100)], variant: 3)
        XCTAssertEqual(round.cornerRadius, 16)
        XCTAssertFalse(round.hitPath.contains(.zero), "角上没有线")
        XCTAssertTrue(round.hitPath.contains(CGPoint(x: 100, y: 0)))
        XCTAssertTrue(item(.rect, [CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 100)]).hitPath.contains(.zero))
        XCTAssertEqual(item(.rect, [.zero, CGPoint(x: 200, y: 10)], variant: 3).cornerRadius, 5, "很矮时不超过一半")
    }

    func testStepPointer() {
        let plain = item(.step, [CGPoint(x: 100, y: 100)])
        XCTAssertNil(plain.pointer)
        let handle = plain.handles[0]
        XCTAssertGreaterThan(hypot(handle.x - 100, handle.y - 100), plain.stepDiameter / 2, "手柄在圆外面")
        let pointed = plain.resized(handle: 0, to: CGPoint(x: 260, y: 40))
        XCTAssertEqual(pointed.pointer, CGPoint(x: 260, y: 40))
        XCTAssertEqual(pointed.handles, [CGPoint(x: 260, y: 40)])
        XCTAssertTrue(pointed.hitPath.contains(CGPoint(x: 180, y: 70)), "箭头也能点中")
        XCTAssertNil(pointed.resized(handle: 0, to: CGPoint(x: 104, y: 98)).pointer, "拖回编号上去掉箭头")
        XCTAssertEqual(pointed.resized(handle: 0, to: CGPoint(x: 104, y: 98)).points.count, 1)
        XCTAssertEqual(pointed.mapped(offset: CGPoint(x: 10, y: 0), scale: 1).pointer, CGPoint(x: 270, y: 40), "跟着编号一起移动")
    }

    /// 单击只放编号，拖出去带箭头
    func testStepIsPlacedByClickOrDrag() throws {
        QuietWindows.install()
        let screen = try XCTUnwrap(NSScreen.main), canvas = CaptureCanvas(mode: .screenshot)
        let image = SmartEditTests.page(CGSize(width: 800, height: 600)) {}
        let view = SelectionView(snapshot: ScreenSnapshot(screen: screen, image: image), canvas: canvas)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { canvas.detachViews(); window.close() }
        canvas.selection = CGRect(x: 50, y: 50, width: 700, height: 500)
        canvas.tool = .step
        func event(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 200, y: 300)))
        view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 200, y: 300)))
        view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 400, y: 300)))
        view.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 520, y: 360)))
        view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 520, y: 360)))
        XCTAssertEqual(canvas.annotations.map(\.number), [1, 2])
        XCTAssertEqual(canvas.annotations.map(\.pointer), [nil, CGPoint(x: 520, y: 360)])
        XCTAssertEqual(canvas.annotations[0].points.count, 1)
    }

    func testPictureBackdrop() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-backdrop-\(UUID().uuidString)"), old = BackdropPicture.directory
        BackdropPicture.directory = folder
        defer { BackdropPicture.directory = old; try? FileManager.default.removeItem(at: folder) }
        // 左绿右蓝的宽图，铺满时左右各裁掉一部分
        let picture = SmartEditTests.page(CGSize(width: 800, height: 200), background: .green) { NSColor.blue.setFill(); NSRect(x: 400, y: 0, width: 400, height: 200).fill() }
        let id = try BackdropPicture.add(picture)
        XCTAssertEqual(try BackdropPicture.add(picture), id, "同一张只存一份")
        XCTAssertEqual(BackdropPicture.all(), [id])
        XCTAssertNil(BackdropPicture.image("../../etc/passwd"))
        var backdrop = Backdrop(preset: 8, padding: 50, radius: 0, shadow: false)
        backdrop.picture = id
        let shot = SmartEditTests.page(CGSize(width: 200, height: 100), background: .red) {}
        func pixel(_ b: Backdrop, _ x: Int, _ y: Int) throws -> [UInt8] {
            let (width, bytes) = SmartEditTests.rgba(try XCTUnwrap(b.render(shot, size: CGSize(width: 200, height: 100))).image)
            return Array(bytes[(y * width + x) * 4..<(y * width + x) * 4 + 3])
        }
        XCTAssertGreaterThan(try pixel(backdrop, 10, 100)[1], 150, "左边是绿色")
        XCTAssertGreaterThan(try pixel(backdrop, 290, 100)[2], 200, "右边是蓝色")
        XCTAssertLessThan(try pixel(backdrop, 290, 100)[1], 60)
        let copy = try JSONDecoder().decode(Backdrop.self, from: JSONEncoder().encode(backdrop))
        XCTAssertEqual(copy, backdrop)
        BackdropPicture.remove(id)
        XCTAssertEqual(try pixel(backdrop, 10, 100), [255, 255, 255], "图片删掉后回到预设颜色")
        let legacy = try JSONDecoder().decode(Backdrop.self, from: Data(#"{"preset":2,"padding":30,"radius":8,"shadow":true,"ratio":"自动"}"#.utf8))
        XCTAssertNil(legacy.picture, "旧设置照常读取")
    }

    func testRedactingPeopleRunsOnAnyImage() async throws {
        let page = SmartEditTests.page(CGSize(width: 600, height: 400)) { SmartEditTests.text("没有人", 100, 200, size: 40) }
        let found = try await TextRecognizer.redactions(in: page, .people)
        XCTAssertTrue(found.rects.isEmpty)
    }
}
