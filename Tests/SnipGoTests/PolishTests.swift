import AppKit
import AVFoundation
import XCTest
@testable import SnipGo

/// 窗口录制的四角、录制时画标注、剪掉一段、文字样式、压缩和设置迁移
@MainActor
final class PolishTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "snipgo-polish-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func buffer(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer!), width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer!),
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        draw(ctx)
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        return buffer!
    }

    private func pixel(_ b: CVPixelBuffer, _ x: Int, _ y: Int) -> [Int] {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self) + y * CVPixelBufferGetBytesPerRow(b) + x * 4
        return [Int(p[2]), Int(p[1]), Int(p[0]), Int(p[3])]
    }

    func testTransparentCornersAreFilled() {
        // 上半蓝下半橙的圆角窗口
        let window = buffer(400, 300) { ctx in
            ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 400, height: 300), cornerWidth: 40, cornerHeight: 40, transform: nil))
            ctx.clip()
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 150))
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 150, width: 400, height: 150))
        }
        XCTAssertEqual(pixel(window, 0, 0)[3], 0)
        CornerFill.fill(window)
        for (x, y, color) in [(0, 0, [0, 0, 255]), (399, 0, [0, 0, 255]), (0, 299, [255, 128, 0]), (399, 299, [255, 128, 0]), (5, 12, [0, 0, 255]), (200, 150, [255, 128, 0])] {
            let p = pixel(window, x, y)
            XCTAssertEqual(p[3], 255, "(\(x), \(y)) 不再透明")
            for (a, b) in zip(p, color) { XCTAssertEqual(Double(a), Double(b), accuracy: 3, "(\(x), \(y)) \(p)") }
        }
        // 本来就是直角的窗口一个像素都不动
        let square = buffer(200, 200) { $0.setFillColor(CGColor(gray: 0.4, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 200, height: 200)); $0.setFillColor(CGColor(gray: 0.9, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 1, height: 200)) }
        let edge = pixel(square, 0, 100)
        CornerFill.fill(square)
        XCTAssertEqual(pixel(square, 0, 100), edge)
        XCTAssertEqual(pixel(square, 0, 0), edge)
    }

    func testDoodlesAreWrittenIntoStillVideo() async throws {
        QuietWindows.install()
        let writer = try RecordingWriter(url: folder.appending(path: "a.mp4"), width: 640, height: 360, fps: 30, color: .rec709, pointer: nil, systemAudio: false, microphone: false) { XCTFail("\($0)") }
        let doodle = RecordingDoodle(region: CGRect(x: 100, y: 100, width: 320, height: 180), scale: 2) { writer.setOverlay($0) }
        defer { doodle.close() }
        XCTAssertFalse(doodle.isActive)
        XCTAssertTrue(doodle.windows.allSatisfy(\.ignoresMouseEvents), "没开始画时鼠标照常操作下面的应用")
        // 只来过一帧画面，之后桌面一直静止
        let still = buffer(640, 360) { $0.setFillColor(CGColor(gray: 1, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 640, height: 360)) }
        let start = CMClockGetTime(CMClockGetHostTimeClock())
        writer.queue.sync { writer.appendScreen(still, at: start) }
        doodle.start()
        XCTAssertTrue(doodle.isActive)
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: doodle.windows[0].windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        try await Task.sleep(for: .milliseconds(300))
        doodle.surface.mouseDown(with: try event(.leftMouseDown, 40, 90))
        for x in stride(from: 40, through: 280, by: 20) { doodle.surface.mouseDragged(with: try event(.leftMouseDragged, CGFloat(x), 90)) }
        doodle.surface.mouseUp(with: try event(.leftMouseUp, 280, 90))
        XCTAssertEqual(doodle.strokes.count, 1)
        try await Task.sleep(for: .milliseconds(500))
        doodle.stop()
        XCTAssertTrue(doodle.strokes.isEmpty, "结束时擦干净")
        try await Task.sleep(for: .milliseconds(400))
        try await writer.finish(at: CMClockGetTime(CMClockGetHostTimeClock()))
        func center(_ time: Double) async throws -> [Int] {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: folder.appending(path: "a.mp4")))
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let (width, bytes) = SmartEditTests.rgba(try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image)
            return bytes[(180 * width + 320) * 4..<(180 * width + 320) * 4 + 3].map(Int.init)
        }
        let before = try await center(0.15), drawn = try await center(0.6), after = try await center(1.1)
        XCTAssertGreaterThan(before.min()!, 240, "\(before)")
        XCTAssertTrue(drawn[0] > 200 && drawn[1] < 110, "画面静止时也能看到刚画的红线：\(drawn)")
        XCTAssertGreaterThan(after.min()!, 240, "擦掉后恢复：\(after)")
    }

    func testDoodlesDrawnWhilePausedAppearAfterResuming() async throws {
        let url = folder.appending(path: "b.mp4"), writer = try RecordingWriter(url: url, width: 320, height: 200, fps: 30, color: .rec709, pointer: nil, systemAudio: false, microphone: false) { XCTFail("\($0)") }
        func now() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
        let still = buffer(320, 200) { $0.setFillColor(CGColor(gray: 1, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 320, height: 200)) }
        writer.queue.sync { writer.appendScreen(still, at: now()) }
        try await Task.sleep(for: .milliseconds(300))
        writer.pause(true, at: now())
        writer.setOverlay(CIImage(color: .red).cropped(to: CGRect(x: 100, y: 60, width: 120, height: 80)))
        try await Task.sleep(for: .milliseconds(400))
        writer.pause(false, at: now())
        try await Task.sleep(for: .milliseconds(500))
        try await writer.finish(at: now())
        let asset = AVURLAsset(url: url), length = try await asset.load(.duration).seconds, generator = AVAssetImageGenerator(asset: asset)
        XCTAssertEqual(length, 0.8, accuracy: 0.15, "暂停的时间不算")
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (width, bytes) = SmartEditTests.rgba(try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image), i = (100 * width + 160) * 4
        XCTAssertTrue(bytes[i] > 200 && bytes[i + 1] < 90, "画面静止时也要补出来：\(bytes[i..<i + 3])")
    }

    func testStripIsCutOutAndMarksFollow() throws {
        // 从上到下：红 100、绿 60、蓝 140（像素），2 倍图
        let image = SmartEditTests.page(CGSize(width: 200, height: 300), background: .blue) {
            NSColor.red.setFill(); NSRect(x: 0, y: 200, width: 200, height: 100).fill()
            NSColor.green.setFill(); NSRect(x: 0, y: 140, width: 200, height: 60).fill()
        }
        let area = CGRect(x: 1000, y: 500, width: 100, height: 150)
        let cut = try XCTUnwrap(StripCut(from: CGPoint(x: 1040, y: 600), to: CGPoint(x: 1050, y: 570), in: area))
        XCTAssertTrue(cut.rows, "上下拖是剪行")
        XCTAssertEqual([cut.low, cut.high], [70, 100])
        XCTAssertEqual(cut.band(in: area), CGRect(x: 1000, y: 570, width: 100, height: 30))
        let result = try XCTUnwrap(cut.apply(to: image, size: CGSize(width: 100, height: 150)))
        XCTAssertEqual([result.image.width, result.image.height], [200, 240])
        XCTAssertEqual(result.size, CGSize(width: 100, height: 120))
        let (width, bytes) = SmartEditTests.rgba(result.image)
        func color(_ y: Int) -> [UInt8] { Array(bytes[(y * width + 50) * 4..<(y * width + 50) * 4 + 3]) }
        XCTAssertGreaterThan(color(99)[0], 200, "红色保留到最后一行")
        XCTAssertGreaterThan(color(100)[2], 200, "下面紧接着蓝色，没有绿色残留")
        XCTAssertLessThan(color(100)[1], 80)
        func mark(_ a: CGFloat, _ b: CGFloat) -> Annotation { Annotation(tool: .rect, color: .red, width: 2, points: [CGPoint(x: 10, y: a), CGPoint(x: 60, y: b)]) }
        let moved = cut.shift([mark(110, 140), mark(80, 95), mark(20, 50), mark(60, 120)])
        XCTAssertEqual(moved.map { $0.points.map(\.y) }, [[80, 110], [20, 50], [60, 90]], "上面的往下挪，剪掉范围里的不要，跨过的收短")
        let columns = try XCTUnwrap(StripCut(from: CGPoint(x: 1020, y: 560), to: CGPoint(x: 1060, y: 565), in: area))
        XCTAssertFalse(columns.rows)
        XCTAssertEqual(columns.apply(to: image, size: CGSize(width: 100, height: 150))?.image.width, 120)
        XCTAssertNil(StripCut(from: CGPoint(x: 1040, y: 600), to: CGPoint(x: 1040, y: 602), in: area), "太窄不剪")
        XCTAssertNil(StripCut(from: CGPoint(x: 1040, y: 480), to: CGPoint(x: 1040, y: 900), in: area), "不能整张剪光")
    }

    func testTextStyles() throws {
        func text(_ style: Annotation.TextStyle, _ alignment: Annotation.Alignment = .left) -> Annotation {
            var a = Annotation(tool: .text, color: .black, width: 0, points: [CGPoint(x: 20, y: 150)], fontSize: 40)
            a.text = "长一点的第一行\n短"
            a.textStyle = style
            a.alignment = alignment
            return a
        }
        func ink(_ a: Annotation) -> (count: Int, left: Int, bytes: [UInt8]) {
            let image = SmartEditTests.page(CGSize(width: 400, height: 160)) { a.drawText() }, (width, bytes) = SmartEditTests.rgba(image)
            var count = 0, left = Int.max
            for y in 85..<160 { for x in 0..<width where bytes[(y * width + x) * 4] < 100 { count += 1; left = min(left, x) } }   // 只看第二行
            return (count, left, bytes)
        }
        let bold = ink(text([])), regular = ink(text(.regular)), italic = ink(text(.italic))
        XCTAssertGreaterThan(Double(bold.count), Double(regular.count) * 1.15, "默认是粗体，常规明显更细")
        XCTAssertNotEqual(italic.bytes, bold.bytes, "中文也会倾斜")
        XCTAssertEqual(Double(italic.count), Double(bold.count), accuracy: Double(bold.count) * 0.15, "倾斜不改变大小")
        let center = ink(text([], .center)), right = ink(text([], .right))
        XCTAssertGreaterThan(center.left, bold.left + 80)
        XCTAssertGreaterThan(right.left, center.left + 80)
        XCTAssertEqual(text(.italic).textBounds.height, text([]).textBounds.height, accuracy: 2)
        // 写进历史再读出来
        let record = EditRecord(size: CGSize(width: 400, height: 160), annotations: [text([.regular, .italic], .right)], backdrop: nil)
        let copy = try JSONDecoder().decode(EditRecord.self, from: JSONEncoder().encode(record)).annotations[0]
        XCTAssertEqual(copy.textStyle, [.regular, .italic])
        XCTAssertEqual(copy.alignment, .right)
        // 编辑时换样式
        let editor = AnnotationTextEditor(annotation: text([]), at: CGPoint(x: 20, y: 150), in: CGRect(x: 0, y: 0, width: 400, height: 160), isNew: false)
        editor.textStyle = [.italic]
        editor.fontSize = 32
        editor.alignment = .center
        let result = editor.result()
        XCTAssertEqual(result.textStyle, .italic)
        XCTAssertEqual(result.fontSize, 32, "斜体时字号也要准确")
        XCTAssertEqual(result.alignment, .center)
    }

    func testQualityAndCompression() async throws {
        var seed: UInt64 = 9
        func random() -> CGFloat { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(seed >> 40) / CGFloat(1 << 24) }
        let image = SmartEditTests.page(CGSize(width: 1400, height: 900)) {
            for _ in 0..<6000 { NSColor(hue: random(), saturation: 0.6, brightness: random(), alpha: 1).setFill(); NSRect(x: random() * 1400, y: random() * 900, width: 24, height: 18).fill() }
        }
        defer { UserDefaults.standard.removeObject(forKey: SettingsKey.imageQuality) }
        func size(_ format: ImageFormat, _ quality: Double) async throws -> Int {
            UserDefaults.standard.set(quality, forKey: SettingsKey.imageQuality)
            let url = try await ImageOutput.save(image, pointSize: NSSize(width: 700, height: 450), prepared: nil, directory: folder, format: format)
            XCTAssertEqual(url.pathExtension, format.rawValue)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil)), back = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual([back.width, back.height], [1400, 900], "\(format) 能打开")
            return try Data(contentsOf: url).count
        }
        for format in [ImageFormat.jpg, .heic, .avif] {
            let low = try await size(format, 0.35), high = try await size(format, 0.95)
            XCTAssertLessThan(Double(low), Double(high) * 0.7, "\(format) 画质越低文件越小")
        }
        let limits = [600_000, 150_000]
        for limit in limits {
            let result = try XCTUnwrap(ImageCompressor.fit(image, within: limit))
            XCTAssertLessThanOrEqual(result.data.count, limit)
            XCTAssertGreaterThan(result.data.count, limit / 3, "不要压得过头")
            XCTAssertNotNil(NSBitmapImageRep(data: result.data))
        }
        XCTAssertEqual(ImageCompressor.fit(image, within: 50_000_000)?.width, 1400, "本来就够小时不缩")
        XCTAssertNil(ImageCompressor.fit(image, within: 50))
    }

    func testSettingsMoveBetweenMacs() throws {
        let from = "snipgo.test.from.\(UUID().uuidString)", to = "snipgo.test.to.\(UUID().uuidString)"
        let source = try XCTUnwrap(UserDefaults(suiteName: from)), target = try XCTUnwrap(UserDefaults(suiteName: to))
        defer { source.removePersistentDomain(forName: from); target.removePersistentDomain(forName: to) }
        source.set("avif", forKey: SettingsKey.imageFormat)
        source.set(120, forKey: SettingsKey.recordFPS)
        source.set(["keyCode": 18, "modifiers": 1_179_648, "key": "1"], forKey: HotKeyAction.currentWindow.defaultsKey)
        source.set([String: Any](), forKey: HotKeyAction.recent.defaultsKey)
        source.set(3, forKey: "annotationVariant.0")
        source.set(try JSONEncoder().encode(Backdrop(preset: 4)), forKey: SettingsKey.backdrop)
        source.set("/Users/me/Secret", forKey: SettingsKey.saveDirectory)
        source.set(true, forKey: SettingsKey.allowsAutomation)
        source.set("mic-1", forKey: SettingsKey.recordMicrophoneID)
        let data = try SettingsTransfer.export(from: source, domain: from)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("Secret") || text.contains(SettingsKey.allowsAutomation) || text.contains("mic-1"), "本机路径、设备和安全开关不带走")
        target.set("别动", forKey: "somethingElse")
        XCTAssertEqual(try SettingsTransfer.import(data, into: target), 6)
        XCTAssertEqual(target.string(forKey: SettingsKey.imageFormat), "avif")
        XCTAssertEqual(target.integer(forKey: SettingsKey.recordFPS), 120)
        XCTAssertEqual(target.dictionary(forKey: HotKeyAction.currentWindow.defaultsKey)?["key"] as? String, "1")
        XCTAssertEqual(target.dictionary(forKey: HotKeyAction.recent.defaultsKey)?.count, 0, "清除过的快捷键保持清除")
        XCTAssertEqual(target.string(forKey: "somethingElse"), "别动")
        // 手工改过的文件：不认识的键、错误的类型和安全开关都不写入
        let bad = try PropertyListSerialization.data(fromPropertyList: ["SnipGoSettings": 1, "values": [SettingsKey.allowsAutomation: true, SettingsKey.imageFormat: "exe", SettingsKey.filePrefix: "../../x",
            "NSQuitAlwaysKeepsWindows": true, HotKeyAction.record.defaultsKey: "x", SettingsKey.backdrop: "x"]], format: .xml, options: 0)
        XCTAssertEqual(try SettingsTransfer.import(bad, into: target), 0)
        XCTAssertFalse(target.bool(forKey: SettingsKey.allowsAutomation))
        XCTAssertThrowsError(try SettingsTransfer.import(Data("你好".utf8), into: target))
    }

    /// 拖选区时贴到界面边缘，按住 ⌘ 时不贴
    func testSelectionSnapsWhileDragging() async throws {
        QuietWindows.install()
        UserDefaults.standard.set(true, forKey: SettingsKey.snapsSelection)
        defer { UserDefaults.standard.removeObject(forKey: SettingsKey.snapsSelection) }
        let image = SmartEditTests.page(CGSize(width: 800, height: 600)) { NSColor.darkGray.setFill(); NSRect(x: 100, y: 150, width: 400, height: 300).fill() }
        let canvas = CaptureCanvas(mode: .screenshot), view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: image), canvas: canvas)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { canvas.detachViews(); window.close() }
        for _ in 0..<100 where view.fitted(CGRect(x: 102, y: 152, width: 396, height: 296)).minX != 100 { try await Task.sleep(for: .milliseconds(20)) }
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for (flags, expected) in [(NSEvent.ModifierFlags(), CGRect(x: 100, y: 150, width: 400, height: 300)), (.command, CGRect(x: 98, y: 153, width: 405, height: 294))] {
            canvas.selection = nil
            view.mouseDown(with: try event(.leftMouseDown, 98, 447, flags))
            view.mouseDragged(with: try event(.leftMouseDragged, 300, 300, flags))
            view.mouseDragged(with: try event(.leftMouseDragged, 503, 153, flags))
            view.mouseUp(with: try event(.leftMouseUp, 503, 153, flags))
            XCTAssertEqual(canvas.selection, expected)
        }
    }

    func testEscapeLeavesCuttingFirst() throws {
        let canvas = CaptureCanvas(mode: .screenshot)
        canvas.begin(.cutting(nil))
        canvas.cut = StripCut(from: CGPoint(x: 0, y: 10), to: CGPoint(x: 0, y: 50), in: CGRect(x: 0, y: 0, width: 100, height: 100))
        let view = SelectionView(snapshot: ScreenSnapshot(screen: try XCTUnwrap(NSScreen.main), image: SmartEditTests.page(CGSize(width: 100, height: 100)) {}), canvas: canvas)
        defer { canvas.detachViews() }
        withExtendedLifetime(view) {
            XCTAssertTrue(canvas.closeTextCard(), "第一次 Esc 只退出剪取")
            XCTAssertFalse(canvas.isCutting)
            XCTAssertNil(canvas.cut)
            XCTAssertFalse(canvas.closeTextCard())
        }
    }
}
