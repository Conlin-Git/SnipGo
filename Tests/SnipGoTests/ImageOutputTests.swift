import AppKit
import ImageIO
import SnipCore
import XCTest
@testable import SnipGo

final class ImageOutputTests: XCTestCase {
    @MainActor
    func testRetinaPNGPreservesAlphaAndCanBeReadFromPasteboard() async throws {
        let image = makeImage()
        let capture = try await ImageOutput.prepare(image, pointSize: NSSize(width: 32, height: 16))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        try await ImageOutput.copy(capture, to: pasteboard)
        let data = try XCTUnwrap(pasteboard.data(forType: .png))
        XCTAssertEqual(data, try Data(contentsOf: capture.url))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertTrue(decoded.alphaInfo == .last || decoded.alphaInfo == .premultipliedLast
                      || decoded.alphaInfo == .first || decoded.alphaInfo == .premultipliedFirst)
        XCTAssertEqual(pixel(decoded, x: 0), [0, 0, 0, 0])
        XCTAssertEqual(pixel(decoded, x: 48), [255, 0, 0, 255])
        XCTAssertEqual(decoded.width, 64)
        XCTAssertEqual(decoded.height, 32)
        let appKitImage = try XCTUnwrap(NSImage(pasteboard: pasteboard))
        XCTAssertEqual(appKitImage.size.width, 32, accuracy: 0.1)
        XCTAssertEqual(appKitImage.size.height, 16, accuracy: 0.1)
    }

    func testSaveRetriesWithSameFileAndDoesNotOverwrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appending(path: "not-a-directory")
        try Data([123]).write(to: blocked)
        let longImage = makeImage(height: 2048)
        let size = CGSize(width: 32, height: 1024)
        let capture = try await ImageOutput.prepare(longImage, pointSize: size)

        do {
            _ = try await ImageOutput.save(longImage, pointSize: size, prepared: capture, directory: blocked, jpg: false)
            XCTFail("Expected an error when saving inside a regular file")
        } catch {
            XCTAssertEqual(try Data(contentsOf: blocked), Data([123]))
        }

        let first = try await ImageOutput.save(longImage, pointSize: size, prepared: capture, directory: root, jpg: false)
        let second = try await ImageOutput.save(longImage, pointSize: size, prepared: capture, directory: root, jpg: false)
        XCTAssertNotEqual(first, second)
        let expected = try Data(contentsOf: capture.url)
        XCTAssertEqual(try Data(contentsOf: first), expected)
        XCTAssertEqual(try Data(contentsOf: second), expected)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 3)
    }

    func testJPEGUsesWhiteForTransparentPixels() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = makeImage()
        let url = try await ImageOutput.save(image, pointSize: CGSize(width: 64, height: 32),
                                             prepared: nil, directory: root, jpg: true)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(url.pathExtension, "jpg")
        XCTAssertEqual(pixel(decoded, x: 0), [255, 255, 255, 255])
    }

    func testHistoryEvictsAndClearsTemporaryFiles() async throws {
        let image = makeImage()
        let size = CGSize(width: 64, height: 32)
        let initial = try await ImageOutput.prepare(image, pointSize: size)
        var history = RecentCaptureHistory(byteLimit: initial.byteCount * 2)
        var urls: [URL] = []

        for _ in 0..<5 {
            let capture = try await ImageOutput.prepare(image, pointSize: size)
            history.add(capture)
            urls.append(capture.url)
            XCTAssertLessThanOrEqual(max(capture.preview.width, capture.preview.height), 224)
        }

        XCTAssertEqual(history.entries.map { $0.file.url }, Array(urls.suffix(2).reversed()))
        XCTAssertTrue(urls.prefix(3).allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(urls.suffix(2).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        history.clear()
        XCTAssertTrue(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @MainActor
    func testFrameProcessorPublishesLimitOnlyOnceAndKeepsFinalImage() async throws {
        let image = makeImage()
        let processor = ScrollFrameProcessor(stitcher: ScrollStitcher(maxHeight: 24))
        var notices: [Int] = []
        var previewHeight: Int?
        processor.onResult = { result, height in
            if result == .limitReached { notices.append(height) }
        }
        processor.onPreview = { height, _, _ in previewHeight = height }
        processor.queue.async {
            for _ in 0..<4 { processor.process(CGImageFrame(image)) }
        }
        let output = await withCheckedContinuation { continuation in
            processor.stopAndCompose(true) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(notices, [24])
        XCTAssertEqual(previewHeight, 24)
        XCTAssertEqual(try XCTUnwrap(output).height, 24)
    }

    private func makeImage(height: Int = 32) -> CGImage {
        let context = CGContext(data: nil, width: 64, height: height, bitsPerComponent: 8, bytesPerRow: 256,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 32, y: 0, width: 32, height: height))
        return context.makeImage()!
    }

    private func pixel(_ image: CGImage, x: Int) -> [UInt8] {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -x, y: 0, width: image.width, height: image.height))
        return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: 4))
    }
}
