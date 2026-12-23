import AppKit
import CoreImage
import ScreenCaptureKit
import XCTest
@testable import SnipGo

final class CaptureExtrasTests: XCTestCase {
    // MARK: 最近截图

    @MainActor
    func testStoredCapturesSurviveAndOldOnesAreRemoved() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let previous = ImageOutput.storeDirectory
        ImageOutput.storeDirectory = root
        defer { ImageOutput.storeDirectory = previous; try? FileManager.default.removeItem(at: root) }

        let image = solid(width: 64, height: 32)
        var urls: [URL] = []
        for age in [30.0, 20, 10] {   // 模拟上次运行留下的文件：复制一份，避免随对象释放删除
            let file = try await ImageOutput.prepare(image, pointSize: NSSize(width: 32, height: 16))
            let url = root.appending(path: "SnipGo-\(Int(age)).png")
            try FileManager.default.copyItem(at: file.url, to: url)
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
            urls.append(url)
        }
        try Data([1, 2, 3]).write(to: root.appending(path: "SnipGo-broken.png"))
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -5)], ofItemAtPath: root.appending(path: "SnipGo-broken.png").path)
        try Data([1]).write(to: root.appending(path: "other.txt"))
        let now = Date()
        let fresh = try await ImageOutput.prepare(image, pointSize: NSSize(width: 32, height: 16))
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: fresh.url.path)

        ImageOutput.finishCleanup()
        let saved = await ImageOutput.storedFiles(before: now, limit: 2)
        XCTAssertEqual(saved.map { $0.file.url.lastPathComponent }, ["SnipGo-10.png", "SnipGo-20.png"])
        XCTAssertEqual(saved.first?.file.width, 64)
        XCTAssertGreaterThan(saved.first?.file.byteCount ?? 0, 0)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
        XCTAssertEqual(left, ["SnipGo-10.png", "SnipGo-20.png", "other.txt", fresh.url.lastPathComponent])

        var history = RecentCaptureHistory()
        history.add(fresh)
        history.restore(saved)
        XCTAssertEqual(history.entries.count, 3)
        XCTAssertTrue(history.entries.first?.file === fresh)
    }

    // MARK: 窗口样式

    func testWindowStyleCutsCornersAndAddsShadow() throws {
        // 内部不透明度 0.8 的圆角窗口：四角应透明，内部仍完整保留
        let shape = try draw(width: 200, height: 120) { ctx in
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.8))
            ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 200, height: 120), cornerWidth: 24, cornerHeight: 24, transform: nil))
            ctx.fillPath()
        }
        let mask = try XCTUnwrap(WindowShape.mask(from: shape))
        let plain = solid(width: 200, height: 120)
        let size = NSSize(width: 100, height: 60), rect = CGRect(origin: .zero, size: size)

        let rounded = try XCTUnwrap(WindowShape.apply(mask, windowRect: rect, to: plain, pointSize: size, style: .rounded))
        XCTAssertEqual(rounded.size, size)
        XCTAssertEqual(rounded.image.width, 200)
        XCTAssertEqual(pixel(rounded.image, x: 1, y: 1)[3], 0)
        XCTAssertEqual(pixel(rounded.image, x: 100, y: 60), [255, 0, 0, 255])

        let shadow = try XCTUnwrap(WindowShape.apply(mask, windowRect: rect, to: plain, pointSize: size, style: .shadow))
        XCTAssertEqual(shadow.size, NSSize(width: 180, height: 140))
        XCTAssertEqual(shadow.image.width, 360)
        XCTAssertEqual(shadow.image.height, 280)
        XCTAssertEqual(pixel(shadow.image, x: 180, y: 140), [255, 0, 0, 255])
        XCTAssertGreaterThan(pixel(shadow.image, x: 180, y: 70)[3], 40)    // 下方有阴影
        XCTAssertLessThan(pixel(shadow.image, x: 180, y: 0)[3], 8)         // 边缘已淡出，没有硬切口
        XCTAssertLessThan(pixel(shadow.image, x: 0, y: 140)[3], 8)

        let empty = try draw(width: 200, height: 120) { _ in }
        XCTAssertNil(WindowShape.mask(from: empty))
    }

    @MainActor
    func testRealWindowShapeHasTransparentCorners() async throws {
        QuietWindows.install()
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 200), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        let content = try await SCShareableContent.currentProcess
        guard let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { throw XCTSkip("当前环境没有可采集的窗口") }
        let captured = await WindowShape.capture(target, scale: 2)
        guard let mask = captured else { throw XCTSkip("当前环境不能采集窗口") }
        XCTAssertEqual(mask.width, Int(window.frame.width * 2))
        XCTAssertEqual(mask.height, Int(window.frame.height * 2))
        for (x, y) in [(1, 1), (mask.width - 2, 1), (1, mask.height - 2), (mask.width - 2, mask.height - 2)] {
            XCTAssertLessThan(pixel(mask, x: x, y: y)[0], 60)
        }
        XCTAssertEqual(pixel(mask, x: mask.width / 2, y: mask.height / 2)[0], 255)
        XCTAssertEqual(pixel(mask, x: mask.width / 2, y: 2)[0], 255)
    }

    // MARK: 二维码

    func testCodesAreReadOnceAndOnlyWebLinksOpen() async throws {
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        let link = "https://example.com/a?b=1"
        filter.setValue(Data(link.utf8), forKey: "inputMessage")
        let code = try XCTUnwrap(filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)))
        let qr = try XCTUnwrap(CIContext().createCGImage(code, from: code.extent))
        let page = try draw(width: 1000, height: 500) { ctx in
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 500))
            ctx.interpolationQuality = .none
            ctx.draw(qr, in: CGRect(x: 60, y: 120, width: qr.width, height: qr.height))
            ctx.draw(qr, in: CGRect(x: 600, y: 120, width: qr.width, height: qr.height))
        }
        let codes = await TextRecognizer.codes(in: page)
        XCTAssertEqual(codes, [link])
        let none = await TextRecognizer.codes(in: solid(width: 300, height: 300))
        XCTAssertEqual(none, [])

        XCTAssertEqual(TextRecognizer.link(in: " \(link)\n")?.absoluteString, link)
        for text in ["file:///etc/passwd", "javascript:alert(1)", "weixin://pay", "WIFI:S:home;", "https://", "你好"] {
            XCTAssertNil(TextRecognizer.link(in: text), text)
        }
    }

    // MARK: 剪贴板钉图

    @MainActor
    func testClipboardContentPrefersImageThenText() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertNil(ClipboardPin.contents(of: pasteboard).first)

        pasteboard.clearContents()
        pasteboard.setString("  \n", forType: .string)
        XCTAssertNil(ClipboardPin.contents(of: pasteboard).first)

        pasteboard.clearContents()
        pasteboard.setString("第一行\n第二行", forType: .string)
        let note = try XCTUnwrap(ClipboardPin.contents(of: pasteboard).first)
        XCTAssertEqual(CGFloat(note.image.width), ceil(note.size.width * 2))
        XCTAssertGreaterThan(note.size.height, 50)
        pasteboard.clearContents()
        pasteboard.setString(String(repeating: "很长的文字 ", count: 3000), forType: .string)
        let long = try XCTUnwrap(ClipboardPin.contents(of: pasteboard).first)
        XCTAssertLessThanOrEqual(long.size.width, 488)

        // 2 倍图按 pt 尺寸显示，保留全部像素
        let rep = NSBitmapImageRep(cgImage: solid(width: 64, height: 32))
        rep.size = NSSize(width: 32, height: 16)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        let image = try XCTUnwrap(ClipboardPin.contents(of: pasteboard).first)
        XCTAssertEqual(image.image.width, 64)
        XCTAssertEqual(image.size.width, 32, accuracy: 0.1)

        // 复制的是文件：图片文件取原图，其他文件不把图标当图片
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let picture = root.appending(path: "a.png"), document = root.appending(path: "b.txt")
        try png.write(to: picture)
        try Data("hi".utf8).write(to: document)
        pasteboard.clearContents()
        pasteboard.writeObjects([picture as NSURL])
        XCTAssertEqual(try XCTUnwrap(ClipboardPin.contents(of: pasteboard).first).image.width, 64)
        pasteboard.clearContents()
        pasteboard.writeObjects([document as NSURL])
        XCTAssertNil(ClipboardPin.contents(of: pasteboard).first)
    }

    // MARK: 工具

    private func solid(width: Int, height: Int) -> CGImage {
        try! draw(width: width, height: height) { ctx in
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func draw(width: Int, height: Int, _ body: (CGContext) -> Void) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        body(ctx)
        return try XCTUnwrap(ctx.makeImage())
    }

    /// 左下角原点
    private func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -x, y: -y, width: image.width, height: image.height))
        return Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: 4))
    }
}
