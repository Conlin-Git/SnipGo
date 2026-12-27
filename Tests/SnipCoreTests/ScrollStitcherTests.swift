import CoreGraphics
import CoreVideo
import XCTest
@testable import SnipCore

final class ScrollStitcherTests: XCTestCase {
    func testPixelBufferStripIsIndependentAndTopDown() throws {
        var pb: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 32, 16, kCVPixelFormatType_32BGRA, nil, &pb), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        for y in 0..<16 { memset(bytes + y * CVPixelBufferGetBytesPerRow(buffer), Int32(y), 32 * 4) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let frame = try XCTUnwrap(PixelBufferFrame(buffer: buffer) { _ in XCTFail("unexpected full frame conversion"); return nil })
        let strip = try XCTUnwrap(frame.makeCGImage(in: CGRect(x: 3, y: 5, width: 10, height: 2)))
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(bytes, 0, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let data = try XCTUnwrap(strip.dataProvider?.data) as Data
        XCTAssertEqual(data[0], 5)
        XCTAssertEqual(data[strip.bytesPerRow], 6)
    }

    let W = 400

    // 伪随机，保证可复现
    struct LCG {
        var s: UInt64
        mutating func next() -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) & 0x7fffffff) }
    }

    /// 生成类似网页的内容：白底 + 文字行（含空白段落）
    func makeContent(height: Int, seed: UInt64) -> [UInt8] {
        var rng = LCG(s: seed)
        var px = [UInt8](repeating: 255, count: W * height * 4)
        var y = 10
        while y < height - 20 {
            if rng.next() % 9 == 0 { y += 60 + rng.next() % 80; continue } // 段落空白
            let lineH = 10 + rng.next() % 6
            var x = 12
            while x < W - 30 {
                let wordW = 8 + rng.next() % 50
                let tone = UInt8(20 + rng.next() % 120)
                for yy in y..<min(height, y + lineH) {
                    for xx in x..<min(W, x + wordW) where (xx * 7 + yy * 3 + rng.next()) % 3 != 0 {
                        let o = (yy * W + xx) * 4
                        px[o] = tone; px[o + 1] = tone &+ 10; px[o + 2] = tone &+ 20; px[o + 3] = 255
                    }
                }
                x += wordW + 6 + rng.next() % 8
            }
            y += lineH + 8 + rng.next() % 10
        }
        return px
    }

    func bar(height: Int, tone: UInt8) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: W * height * 4)
        for y in 0..<height {
            for x in 0..<W {
                let o = (y * W + x) * 4
                let v: UInt8 = (x / 20 + y / 10) % 2 == 0 ? tone : tone &+ 60
                px[o] = v; px[o + 1] = v; px[o + 2] = v &+ 30; px[o + 3] = 255
            }
        }
        return px
    }

    func rows(_ src: [UInt8], _ from: Int, _ count: Int) -> [UInt8] {
        Array(src[(from * W * 4)..<((from + count) * W * 4)])
    }

    func image(_ px: [UInt8], height: Int) -> CGImage {
        let data = Data(px) as CFData
        return CGImage(width: W, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    func pixels(_ img: CGImage) -> [UInt8] {
        let f = CGImageFrame(img)
        return f.withBGRA { p, bpr in
            var out = [UInt8](); out.reserveCapacity(img.width * img.height * 4)
            for y in 0..<img.height { out.append(contentsOf: UnsafeBufferPointer(start: p + y * bpr, count: img.width * 4)) }
            return out
        }
    }

    func testStitchWithStickyHeaderAndFooter() throws {
        let contentH = 3000, headerH = 40, footerH = 30, frameH = 300
        let band = frameH - headerH - footerH
        let content = makeContent(height: contentH, seed: 42)
        let header = bar(height: headerH, tone: 60)
        let footer = bar(height: footerH, tone: 120)

        func frame(at offset: Int) -> CGImage {
            image(header + rows(content, offset, band) + footer, height: frameH)
        }

        let st = ScrollStitcher()
        XCTAssertEqual(st.process(CGImageFrame(frame(at: 0))), .first)
        XCTAssertEqual(st.process(CGImageFrame(frame(at: 0))), .unchanged)

        var offset = 0
        // 真实采集为 30fps，单帧位移远小于可视高度；重叠区需大于最长空白段落
        let steps = [37, 90, 3, 80, 61, 88, 1, 88, 70, 85, 75, 60, 89, 50, 90, 40, 77, 66, 90, 12, 85, 90, 64]
        for s in steps {
            offset += s
            if offset + band > contentH { break }
            let r = st.process(CGImageFrame(frame(at: offset)))
            XCTAssertEqual(r, .appended(s), "offset \(offset)")
        }
        // 向上滚：拒绝；再滚回原处：无变化
        XCTAssertNotEqual(st.process(CGImageFrame(frame(at: offset - 50))), .appended(50))
        XCTAssertEqual(st.process(CGImageFrame(frame(at: offset))), .unchanged)

        XCTAssertEqual(st.fixedTop, headerH)
        XCTAssertEqual(st.fixedBottom, footerH)

        let out = try XCTUnwrap(st.compose())
        let expectedH = headerH + offset + band + footerH
        XCTAssertEqual(out.height, expectedH)
        XCTAssertEqual(out.width, W)
        let expected = header + rows(content, 0, offset + band) + footer
        XCTAssertTrue(pixels(out) == expected, "像素不一致")

        let preview = try XCTUnwrap(st.compose(scale: 0.25))
        XCTAssertEqual(preview.width, W / 4)
    }

    func testPreviewHasNoSeamsBetweenThinStrips() throws {
        let content = makeContent(height: 1000, seed: 7)
        let stitcher = ScrollStitcher()
        let frameHeight = 360
        var offset = 0
        stitcher.process(CGImageFrame(image(rows(content, offset, frameHeight), height: frameHeight)))
        for step in [3, 7, 13, 4, 1, 8, 19, 2, 12, 5, 11, 23, 1] {
            offset += step
            XCTAssertEqual(stitcher.process(CGImageFrame(image(rows(content, offset, frameHeight), height: frameHeight))), .appended(step))
        }
        // 源图有不透明的白边，缩小后每一行仍应完全覆盖。
        for scale in [0.17, 0.253, 0.55] {
            let preview = try XCTUnwrap(stitcher.compose(scale: scale))
            let data = pixels(preview)
            let gaps = (0..<preview.height).filter { row in
                let index = (row * preview.width + 1) * 4
                return data[index + 3] != 255
            }
            XCTAssertTrue(gaps.isEmpty, "scale=\(scale), uncovered rows=\(gaps)")
        }
    }

    func testStitchPlainContent() throws {
        let contentH = 2400, frameH = 360
        let content = makeContent(height: contentH, seed: 7)
        let st = ScrollStitcher()
        var offset = 0
        st.process(CGImageFrame(image(rows(content, 0, frameH), height: frameH)))
        while offset + 110 + frameH <= contentH {
            offset += 110
            XCTAssertEqual(st.process(CGImageFrame(image(rows(content, offset, frameH), height: frameH))), .appended(110))
        }
        let out = try XCTUnwrap(st.compose())
        XCTAssertTrue(pixels(out) == rows(content, 0, offset + frameH), "像素不一致")
    }

    /// 超过可视高度的大段空白：无法判断位移时压缩空白，但必须能继续拼接后续内容
    func testLongBlankGapDoesNotStall() throws {
        var content = makeContent(height: 1000, seed: 11)
        content += [UInt8](repeating: 255, count: W * 600 * 4)
        content += makeContent(height: 1000, seed: 12)
        let st = ScrollStitcher()
        st.process(CGImageFrame(image(rows(content, 0, 300), height: 300)))
        var offset = 0
        var appendedAfterGap = false
        while offset + 60 + 300 <= 2600 {
            offset += 60
            if case .appended = st.process(CGImageFrame(image(rows(content, offset, 300), height: 300))), offset > 1700 {
                appendedAfterGap = true
            }
        }
        XCTAssertTrue(appendedAfterGap)
        XCTAssertGreaterThan(st.totalHeight, 2000)
    }

    func testTooFastScrollIsRejected() {
        let content = makeContent(height: 2000, seed: 3)
        let st = ScrollStitcher()
        st.process(CGImageFrame(image(rows(content, 0, 300), height: 300)))
        // 跳过整整一屏，没有重叠
        let r = st.process(CGImageFrame(image(rows(content, 600, 300), height: 300)))
        XCTAssertEqual(r, .rejected)
    }

    func testHeightLimitPreservesFirstPartOfNewRows() throws {
        let content = makeContent(height: 2000, seed: 9)
        let st = ScrollStitcher(maxHeight: 500)
        st.process(CGImageFrame(image(rows(content, 0, 300), height: 300)))
        XCTAssertEqual(st.process(CGImageFrame(image(rows(content, 150, 300), height: 300))), .appended(150))
        XCTAssertEqual(st.process(CGImageFrame(image(rows(content, 300, 300), height: 300))), .limitReached)
        XCTAssertEqual(st.totalHeight, 500)
        XCTAssertEqual(pixels(try XCTUnwrap(st.compose())), rows(content, 0, 500))
    }

    func testByteBudgetStopsAtExactHeight() throws {
        let content = makeContent(height: 1200, seed: 9)
        let stitcher = ScrollStitcher(pixelBudget: W * 4 * (2 * 450 + 100))
        XCTAssertEqual(stitcher.process(CGImageFrame(image(rows(content, 0, 300), height: 300))), .first)
        XCTAssertEqual(stitcher.heightLimit, 450)
        XCTAssertEqual(stitcher.process(CGImageFrame(image(rows(content, 150, 300), height: 300))), .limitReached)
        XCTAssertEqual(pixels(try XCTUnwrap(stitcher.compose())), rows(content, 0, 450))
    }

    func testFirstFrameIsCroppedIfItFillsBudget() throws {
        let content = makeContent(height: 600, seed: 23)
        let stitcher = ScrollStitcher(maxHeight: 250)
        XCTAssertEqual(stitcher.process(CGImageFrame(image(rows(content, 0, 300), height: 300))), .limitReached)
        XCTAssertEqual(stitcher.totalHeight, 250)
        XCTAssertEqual(pixels(try XCTUnwrap(stitcher.compose())), rows(content, 0, 250))
    }

    // MARK: 表格：每行只有几个字不同

    /// 5×7 点阵数字，放大 3 倍；足够让各行只在编号、金额几处不同
    private static let digits: [[UInt8]] = [[14, 17, 19, 21, 25, 17, 14], [4, 12, 4, 4, 4, 4, 14], [14, 17, 1, 2, 4, 8, 31], [31, 2, 4, 2, 1, 17, 14], [2, 6, 10, 18, 31, 2, 2],
                                            [31, 16, 30, 1, 1, 17, 14], [6, 8, 16, 30, 17, 17, 14], [31, 1, 2, 4, 8, 8, 8], [14, 17, 17, 14, 17, 17, 14], [14, 17, 17, 15, 1, 2, 12]]

    private struct Table {
        static let width = 800, pitch = 48
        let height: Int
        let pixels: [UInt32]

        init(rows: Int, seed: UInt64) {
            height = rows * Table.pitch
            var rng = LCG(s: seed), px = [UInt32](repeating: 0xFFFFFFFF, count: Table.width * height)
            func put(_ number: Int, _ x: Int, _ y: Int) {
                for (n, c) in String(number).enumerated() { for (row, bits) in ScrollStitcherTests.digits[Int(c.wholeNumberValue!)].enumerated() { for column in 0..<5 where bits >> (4 - column) & 1 == 1 {
                    for dy in 0..<3 { for dx in 0..<3 { px[(y + row * 3 + dy) * Table.width + x + n * 18 + column * 3 + dx] = 0xFF202020 } }
                } } }
            }
            for row in 0..<rows {
                let y = row * Table.pitch
                put(20260000 + row, 20, y + 12)          // 编号
                put(20261222, 260, y + 12)               // 每行都一样的日期
                put(100 + rng.next() % 900, 560, y + 12) // 金额
                for x in 0..<Table.width { px[y * Table.width + x] = 0xFFE0E0E0 }
            }
            pixels = px
        }

        /// 可视区域；sidebar：左边是不跟着滚的侧栏
        func frame(_ y: Int, _ height: Int, sidebar: Bool = false) -> StitchFrame {
            var px = Array(pixels[(y * Table.width)..<((y + height) * Table.width)])
            if sidebar { for row in 0..<height { for x in 0..<100 { px[row * Table.width + x] = row % 60 > 20 && row % 60 < 40 && x > 20 && x < 40 + row / 60 * 7 ? 0xFF8890A0 : 0xFFF5F6F8 } } }
            return Frame(width: Table.width, height: height, pixels: px)
        }
    }

    private struct Frame: StitchFrame {
        let width, height: Int
        let pixels: [UInt32]
        func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R { pixels.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress!, width * 4) } }
        func makeCGImage() -> CGImage? {
            pixels.withUnsafeBytes { raw in
                CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                        provider: CGDataProvider(data: Data(raw) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            }
        }
    }

    func testTableRowsAreNotJoinedWrongly() {
        let table = Table(rows: 200, seed: 5), height = 720
        var rng = LCG(s: 77), wrong: [String] = [], missed: [String] = []
        for sidebar in [false, true] {
            for n in 0..<60 {
                let y = 1500 + rng.next() % 1500, stitcher = ScrollStitcher()
                stitcher.process(table.frame(y, height, sidebar: sidebar))
                guard case .appended(130) = stitcher.process(table.frame(y + 130, height, sidebar: sidebar)) else { missed.append("起步 \(y)"); continue }
                // 正常往下、滚过头、往回滚
                let step = n % 3 == 0 ? 1 + rng.next() % 450 : n % 3 == 1 ? height + rng.next() % height : -(20 + rng.next() % 500)
                let result = stitcher.process(table.frame(y + 130 + step, height, sidebar: sidebar))
                if n % 3 == 0, result == .appended(step) { continue }
                if case .appended = result { wrong.append("\(sidebar ? "侧栏 " : "")\(step) → \(result)") }
                else if n % 3 == 0, !sidebar { missed.append("\(step) → \(result)") }   // 有侧栏时一次滚很远本来就可能接不上，接错才算问题
            }
        }
        XCTAssertEqual(missed, [], "正常往下滚都要接上")
        XCTAssertEqual(wrong, [], "滚过头和往回滚时宁可不拼")
    }

    /// 滚过头后往回滚，接上了再往下：成图与原表逐像素一致
    func testTableRecoversAfterScrollingTooFar() throws {
        let table = Table(rows: 160, seed: 9), height = 720, stitcher = ScrollStitcher()
        var y = 96
        stitcher.process(table.frame(y, height))
        func go(_ step: Int, _ count: Int) { for _ in 0..<count { y += step; stitcher.process(table.frame(y, height)) } }
        go(35, 10)
        let reached = stitcher.totalHeight
        go(1100, 1)
        go(30, 3)
        XCTAssertEqual(stitcher.totalHeight, reached, "接不上时不拼")
        go(-60, 21)   // 途中回到有重叠的位置时会接上
        go(40, 40)
        XCTAssertEqual(stitcher.totalHeight, y - 96 + height)
        let out = try XCTUnwrap(stitcher.compose())
        XCTAssertEqual(CGImageFrame(out).withBGRA { data, stride in
            (0..<out.height).filter { row in (0..<Table.width).contains { x in data[row * stride + x * 4] != UInt8(truncatingIfNeeded: table.pixels[(96 + row) * Table.width + x]) } }.count
        }, 0, "没有重复或缺失的行")
    }

    /// 重复的输入框和上传区，只有靠中间的标题不同。选区上还悬着一个不随页面动的指针。
    private func form(_ offset: Int, height: Int = 420, pointer: Bool = true) -> Frame {
        var data = [UInt32](repeating: 0xffffffff, count: W * height)
        for y in 0..<height {
            let row = (y + offset) % 260, section = (y + offset) / 260
            let label = (182..<198).contains(row)
            if row < 12 || (50..<62).contains(row) || (109..<122).contains(row) || (151..<166).contains(row) || label {
                let end = label ? 88 + section * 20 : 238
                for x in 22..<end where (x / 3 + row * 7 + x / 11 * row) % 7 < 4 {
                    data[y * W + x] = 0xff454545
                }
            }
            if pointer && (202..<223).contains(y) {
                for x in 306..<322 { data[y * W + x] = 0xff101010 }
            }
        }
        return Frame(width: W, height: height, pixels: data)
    }

    func testRepeatedFormWithStationaryPointerDoesNotLoop() throws {
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(form(0)), .first)
        for y in stride(from: 20, through: 780, by: 20) {
            XCTAssertEqual(stitcher.process(form(y)), .appended(20), "第 \(y) 行不能多拼一组表单")
            XCTAssertEqual(stitcher.process(form(y)), .unchanged)
            XCTAssertEqual(stitcher.totalHeight, 420 + y)
            _ = stitcher.preview(scale: 0.3, maxHeight: 900)
        }
        let output = try XCTUnwrap(stitcher.compose())
        let expected = try XCTUnwrap(form(0, height: 1200).makeCGImage())
        XCTAssertTrue(pixels(output) == pixels(expected), "标题、输入框和指针都应只出现一次")
    }

    func testScrollingBackOnRepeatedFormPreservesLastGoodFrame() throws {
        for pointer in [true, false] {
            let stitcher = ScrollStitcher()
            XCTAssertEqual(stitcher.process(form(20, pointer: pointer)), .first)
            for _ in 0..<4 {
                XCTAssertEqual(stitcher.process(form(0, pointer: pointer)), .rejected)
            }
            XCTAssertEqual(stitcher.process(form(20, pointer: pointer)), .unchanged)
            XCTAssertEqual(stitcher.process(form(40, pointer: pointer)), .appended(20))
            XCTAssertEqual(stitcher.totalHeight, 440)
        }
    }

    func testBouncingBetweenPreviouslyAcceptedViewsDoesNotAddRows() throws {
        // 等距列表往回弹两个条目，与向下滚一个条目的重叠内容相同。
        let page = makeContent(height: 300, seed: 314)
        let repeated = page + page + page
        func frame(_ y: Int) -> CGImageFrame {
            CGImageFrame(image(rows(repeated, y, 480), height: 480))
        }
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(frame(0)), .first)
        XCTAssertEqual(stitcher.process(frame(100)), .appended(100))
        XCTAssertEqual(stitcher.process(frame(200)), .appended(100))
        for _ in 0..<3 {
            XCTAssertEqual(stitcher.process(frame(0)), .rejected)
            XCTAssertEqual(stitcher.process(frame(100)), .rejected)
            XCTAssertEqual(stitcher.process(frame(200)), .unchanged)
        }
        XCTAssertEqual(stitcher.process(frame(240)), .appended(40))
        XCTAssertTrue(pixels(try XCTUnwrap(stitcher.compose())) == rows(repeated, 0, 720))
    }

    func testSmallMovingCountersAreNotStickyBars() {
        let stitcher = ScrollStitcher()
        var a = ScrollStitcher.Features(rows: 300, values: .init(repeating: 255, count: 300 * 32),
                                       detail: .init(repeating: true, count: 300))
        let b = a
        for i in 0..<300 { a.values[i * 32 + 10] = 234 }
        let fixed = stitcher.detectFixed(a, b)
        XCTAssertEqual(fixed.0, 0)
        XCTAssertEqual(fixed.1, 0)
    }

    func testFastScrollWithOnlyOneNarrowColumnOfContent() throws {
        let height = 420, step = 160
        var rng = LCG(s: 38)
        var page = [UInt32](repeating: 0xffffffff, count: W * (height + step))
        for y in 0..<(height + step) {
            let value = UInt32(rng.next() % 180)
            for x in 100..<124 { page[y * W + x] = 0xff000000 | value * 0x010101 }
        }
        let stitcher = ScrollStitcher()
        let first = Frame(width: W, height: height, pixels: Array(page.prefix(W * height)))
        let second = Frame(width: W, height: height, pixels: Array(page.suffix(W * height)))
        XCTAssertEqual(stitcher.process(first), .first)
        XCTAssertEqual(stitcher.process(second), .appended(step))
        XCTAssertEqual(try XCTUnwrap(stitcher.compose()).height, height + step)
    }

    func testFirstBounceOnPeriodicRowsDoesNotAdvance() {
        let block = makeContent(height: 120, seed: 903)
        let page = Array(repeating: block, count: 5).flatMap { $0 }
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(CGImageFrame(image(rows(page, 20, 480), height: 480))), .first)
        XCTAssertEqual(stitcher.process(CGImageFrame(image(rows(page, 0, 480), height: 480))), .rejected)
        XCTAssertEqual(stitcher.totalHeight, 480)
    }

    func testLargeBlankOverlapStillConnectsDifferentParagraphs() throws {
        let a = rows(makeContent(height: 240, seed: 9), 10, 120)
        let b = rows(makeContent(height: 240, seed: 11), 10, 120)
        let blank = [UInt8](repeating: 255, count: W * 180 * 4)
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.process(CGImageFrame(image(a + blank, height: 300))), .first)
        _ = stitcher.process(CGImageFrame(image(blank + b, height: 300)))
        let output = try XCTUnwrap(stitcher.compose())
        XCTAssertGreaterThan(output.height, 300)
        XCTAssertTrue(pixels(output).suffix(b.count).elementsEqual(b))
    }

    // MARK: 滚到一半才出现的固定栏

    /// 每步滚动后取一帧；cover 决定那一帧顶部和底部盖着什么
    private func stitch(_ content: [UInt8], frame height: Int, steps: [Int], cover: (Int) -> (top: [UInt8], bottom: [UInt8])) -> (ScrollStitcher, Int) {
        let stitcher = ScrollStitcher()
        var offset = 0
        for (n, step) in ([0] + steps).enumerated() {
            offset += step
            let (top, bottom) = cover(n), row = W * 4
            var px = rows(content, offset, height)
            px.replaceSubrange(0..<top.count, with: top)
            px.replaceSubrange((height * row - bottom.count)..<(height * row), with: bottom)
            _ = stitcher.process(CGImageFrame(image(px, height: height)))
            _ = stitcher.preview(scale: 0.3, maxHeight: 900)
        }
        return (stitcher, offset)
    }

    /// 吸底栏中途出现：正文一行不少，底栏只在最后出现一次；预览和成图一致
    func testFooterThatAppearsLaterIsKeptOnce() throws {
        let height = 400, content = makeContent(height: 6000, seed: 21)
        for (size, seed) in [(36, 1), (60, 2), (80, 6)] {
            var rng = LCG(s: UInt64(seed)), steps: [Int] = []
            for _ in 0..<40 { steps.append(20 + rng.next() % 100) }
            let footer = bar(height: size, tone: 90)
            for start in [1, 2, 9, 30] {   // 30：合并过一次条带之后
                let (stitcher, offset) = stitch(content, frame: height, steps: steps) { ($0 == 0 ? [] : [], $0 >= start ? footer : []) }
                let out = try XCTUnwrap(stitcher.compose())
                XCTAssertEqual(out.height, offset + height, "底栏 \(size)，第 \(start) 帧出现")
                XCTAssertTrue(pixels(out) == rows(content, 0, offset + height - size) + footer, "底栏 \(size)，第 \(start) 帧出现")
                XCTAssertGreaterThanOrEqual(stitcher.fixedBottom, size)   // 底栏上方正好是空白时会多算几行，不影响成图
                let preview = try XCTUnwrap(stitcher.preview(scale: 0.3, maxHeight: 900)), whole = try XCTUnwrap(stitcher.compose(scale: 900 / CGFloat(stitcher.totalHeight)))
                XCTAssertEqual(preview.height, 900)
                XCTAssertEqual(preview.width, whole.width)
                let a = pixels(preview), b = pixels(whole)
                XCTAssertLessThan(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } / a.count, 14, "预览内容没有错位")
            }
        }
    }

    /// 吸顶栏中途出现，底栏中途消失，都不影响正文
    func testHeadersAndFootersMayComeAndGo() throws {
        let height = 400, content = makeContent(height: 6000, seed: 33), header = bar(height: 48, tone: 70), footer = bar(height: 44, tone: 130)
        var rng = LCG(s: 8), steps: [Int] = []
        for _ in 0..<36 { steps.append(15 + rng.next() % 95) }
        let (stitcher, offset) = stitch(content, frame: height, steps: steps) { ($0 >= 6 ? header : [], $0 >= 10 && $0 < 24 ? footer : []) }
        let out = try XCTUnwrap(stitcher.compose())
        XCTAssertEqual(out.height, offset + height)
        XCTAssertTrue(pixels(out) == rows(content, 0, offset + height), "吸顶栏不进正文，消失的底栏不留痕迹")
    }

    /// 页面停着，中间三分之一在动：不能把上下两块静止的背景当成固定栏
    func testMovingMiddleDoesNotLockTheRest() throws {
        let height = 480, content = makeContent(height: 5000, seed: 51), film = makeContent(height: 3000, seed: 52)
        let stitcher = ScrollStitcher()
        for y in [0, 60, 120, 180] { _ = stitcher.process(CGImageFrame(image(rows(content, y, height), height: height))) }
        XCTAssertEqual(stitcher.totalHeight, 180 + height)
        for k in 1...8 {
            var px = rows(content, 180, height)
            px.replaceSubrange((160 * W * 4)..<(230 * W * 4), with: rows(film, k * 13, 70))
            _ = stitcher.process(CGImageFrame(image(px, height: height)))
        }
        XCTAssertLessThan(stitcher.fixedTop + stitcher.fixedBottom, height / 3)
        for y in [230, 290, 350] { _ = stitcher.process(CGImageFrame(image(rows(content, y, height), height: height))) }
        XCTAssertTrue(pixels(try XCTUnwrap(stitcher.compose())) == rows(content, 0, 350 + height))
    }

    /// 横向长图直接翻转着画，和先拼好再翻转逐像素相同；只取列的特征与真翻转后相同
    func testSidewaysComposeMatchesTransposing() throws {
        let content = makeContent(height: 1500, seed: 61), stitcher = ScrollStitcher()
        for y in stride(from: 0, through: 1000, by: 77) { _ = stitcher.process(CGImageFrame(image(rows(content, y, 400), height: 400))) }
        let direct = try XCTUnwrap(stitcher.compose(transposed: true)), after = try XCTUnwrap(stitcher.compose()?.transposed())
        XCTAssertEqual([direct.width, direct.height], [stitcher.totalHeight, W])
        XCTAssertTrue(pixels(direct) == pixels(after))
        let frame = CGImageFrame(image(rows(content, 0, 333), height: 333)), turned = CGImageFrame(try XCTUnwrap(frame.image.transposed()))
        let a = ScrollStitcher.extract(TransposedFrame(frame), detailThreshold: 1.2), b = ScrollStitcher.extract(turned, detailThreshold: 1.2)
        XCTAssertEqual(a.values, b.values)
        XCTAssertEqual(a.detail, b.detail)
        XCTAssertTrue(pixels(try XCTUnwrap(TransposedFrame(frame).makeCGImage(in: CGRect(x: 20, y: 31, width: 300, height: 90)))) == pixels(try XCTUnwrap(turned.image.cropping(to: CGRect(x: 20, y: 31, width: 300, height: 90)))))
        XCTAssertTrue(TransposedFrame(frame).withBGRA { x, xs in turned.withBGRA { y, ys in (0..<W).allSatisfy { memcmp(x + $0 * xs, y + $0 * ys, 333 * 4) == 0 } } })
    }

    /// 画面没动才算停住；整行内容只要有一处在横着滚就不算
    func testStillness() {
        let stitcher = ScrollStitcher()
        var px = [UInt8](repeating: 255, count: W * 600 * 4)
        px.replaceSubrange((300 * W * 4)..<(311 * W * 4), with: rows(makeContent(height: 60, seed: 3), 10, 11))
        stitcher.process(CGImageFrame(image(px, height: 600)))
        XCTAssertFalse(stitcher.isStill)
        XCTAssertEqual(stitcher.process(CGImageFrame(image(px, height: 600))), .unchanged)
        XCTAssertTrue(stitcher.isStill)
        for y in 300..<311 { let row = y * W * 4; let line = Array(px[row..<(row + W * 4)]); px.replaceSubrange(row..<(row + W * 4), with: line[160...] + line[..<160]) }
        _ = stitcher.process(CGImageFrame(image(px, height: 600)))
        XCTAssertFalse(stitcher.isStill, "一行字在横着滚，还要交给横向拼接判断")
    }
}
