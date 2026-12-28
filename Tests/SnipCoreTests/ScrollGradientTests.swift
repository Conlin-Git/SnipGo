import CoreGraphics
import XCTest
@testable import SnipCore

/// 渐变和照片里相邻几行的平均亮度几乎一样，位移差一两行也在匹配阈值以内。拼好的长图要和原页面逐行一致，接缝处不能少几行
final class ScrollGradientTests: XCTestCase {
    private struct Page: StitchFrame {
        let width: Int, height: Int
        var pixels: [UInt32]
        func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R { pixels.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress!, width * 4) } }
        func makeCGImage() -> CGImage? {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                    provider: CGDataProvider(data: pixels.withUnsafeBytes { Data($0) } as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }

    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func gray(_ value: Int) -> UInt32 { let c = UInt32(max(0, min(255, value))); return 0xFF00_0000 | c << 16 | c << 8 | c }

    /// 渐变图和一行行文字交替；渐变带三行一循环的抖动
    private static func page(width: Int, height: Int, using random: inout Random) -> [UInt32] {
        var pixels = [UInt32](repeating: gray(255), count: width * height), y = 0
        while y < height {
            let length = Int.random(in: 80...260, using: &random), from = Int.random(in: 20...230, using: &random), to = Int.random(in: 20...230, using: &random)
            for row in y..<min(height, y + length) { for x in 10..<(width - 10) { pixels[row * width + x] = gray(from + (to - from) * (row - y) / length + (x * 13 + row * 7) % 3) } }
            y += length + 14
            guard y < height else { break }
            for row in y..<min(height, y + 10) { for x in 14..<174 where x % 8 < 6 && Int.random(in: 0..<5, using: &random) < 2 { pixels[row * width + x] = gray(20) } }
            y += 26
        }
        return pixels
    }

    /// 侧栏固定不动又带渐变时，位移越小它越吻合。正文稀疏也不能因此把对的位移改小，漏掉正文
    func testFixedGradientSidebarKeepsTheRightOffset() {
        for seed in 1...12 {
            var random = Random(state: UInt64(seed) &* 7919)
            let width = 480, height = 600, side = [80, 120, 160][seed % 3], long = height + 1200, shade = [40, 80, 110][seed / 3 % 3]
            var content = [UInt32](repeating: Self.gray(255), count: width * long), y = 6
            while y < long - 10 {
                for row in y..<(y + 10) { for x in (side + 14)..<(width - 30) where x % 8 < 6 && Int.random(in: 0..<5, using: &random) < 2 { content[row * width + x] = Self.gray(20) } }
                y += Int.random(in: 100...220, using: &random)
            }
            func frame(_ top: Int) -> Page {
                var pixels = Array(content[(top * width)..<((top + height) * width)])
                for row in 0..<height { for x in 0..<side { pixels[row * width + x] = Self.gray(60 + shade * row / height) } }
                return Page(width: width, height: height, pixels: pixels)
            }
            let stitcher = ScrollStitcher()
            XCTAssertEqual(stitcher.process(frame(0)), .first)
            var at = 0, last = 0, joined = 0
            while at < long - height {
                at = min(long - height, at + Int.random(in: 10...80, using: &random))
                if case .appended(let rows) = stitcher.process(frame(at)) { XCTAssertEqual(rows, at - last, "种子 \(seed) 位置 \(at)"); last = at; joined += 1 }
            }
            XCTAssertGreaterThan(joined, 3, "种子 \(seed)")
        }
    }

    /// sticky 侧栏跟着正文滚一段后吸住，吸住的那一帧它只走了一部分。不能把正文的位移改成侧栏的
    func testStickyPhotoSidebarDoesNotStealTheOffset() {
        var stuck = 0
        for seed in 1...60 {
            var random = Random(state: UInt64(seed) &* 31_337)
            let width = 480, height = 500, side = 120, before = Int.random(in: 60...120, using: &random), step = Int.random(in: 24...70, using: &random), own = step - Int.random(in: 3...12, using: &random)
            let phase = Double.random(in: 0...6, using: &random), long = height + before + step
            var content = [UInt32](repeating: Self.gray(255), count: width * long), y = 40
            while y < long - 10 {
                for row in y..<(y + 10) { for x in (side + 14)..<330 where x % 8 < 6 && Int.random(in: 0..<5, using: &random) < 2 { content[row * width + x] = Self.gray(20) } }
                y += Int.random(in: 130...260, using: &random)
            }
            func frame(_ top: Int, _ sideTop: Int) -> Page {
                var pixels = Array(content[(top * width)..<((top + height) * width)])
                for row in 0..<height { for x in 0..<side {
                    let u = Double(row + sideTop), v = Double(x)
                    pixels[row * width + x] = Self.gray(Int(125 + 55 * sin(u / 40 + phase) + 20 * sin(v / 23 + u / 31)))
                } }
                return Page(width: width, height: height, pixels: pixels)
            }
            let stitcher = ScrollStitcher()
            XCTAssertEqual(stitcher.process(frame(0, 0)), .first)
            guard stitcher.process(frame(before, before)) == .appended(before) else { continue }
            if case .appended(let rows) = stitcher.process(frame(before + step, before + own)) { XCTAssertEqual(rows, step, "种子 \(seed)"); stuck += 1 }
        }
        XCTAssertEqual(stuck, 60)
    }

    func testSeamsInsideGradientsLoseNoRows() throws {
        for seed in 1...24 {
            var random = Random(state: UInt64(seed) &* 104_729)
            let width = 220 + seed * 7, height = 240 + seed * 11, long = height + 1400, content = Self.page(width: width, height: long, using: &random)
            let stitcher = ScrollStitcher()
            func frame(_ top: Int) -> Page { Page(width: width, height: height, pixels: Array(content[(top * width)..<((top + height) * width)])) }
            XCTAssertEqual(stitcher.process(frame(0)), .first)
            var at = 0, reached = 0
            while at < long - height {
                at = min(long - height, at + Int.random(in: 8...(height / 3), using: &random))
                if case .appended = stitcher.process(frame(at)) { reached = at }
            }
            let image = try XCTUnwrap(stitcher.compose())
            XCTAssertEqual(image.height, reached + height, "种子 \(seed)")
            let result = CGImageFrame(image)
            let wrong = result.withBGRA { base, stride in
                (0..<min(image.height, long)).first { row in
                    let line = UnsafeRawPointer(base + row * stride).assumingMemoryBound(to: UInt32.self)
                    return (0..<width).contains { line[$0] != content[row * width + $0] }
                }
            }
            XCTAssertNil(wrong, "种子 \(seed) 从这一行起对不上")
        }
    }
}
