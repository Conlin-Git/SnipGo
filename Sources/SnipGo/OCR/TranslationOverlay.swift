import AppKit
import SnipCore

/// 把译文画回原文所在的位置：先用周围的底色盖住原文，再按原来的字号和颜色排上译文。
/// 返回与原图同尺寸的透明图层，只有译文所在的地方有内容。
enum TranslationOverlay {
    /// 像素缓冲：第 0 行是图像顶部
    private struct Pixels {
        let width, height, rowBytes: Int
        let data: UnsafeMutablePointer<UInt8>

        subscript(x: Int, y: Int) -> SIMD3<Int> {
            let p = data + y * rowBytes + x * 4
            return SIMD3(Int(p[0]), Int(p[1]), Int(p[2]))
        }

        func set(_ x: Int, _ y: Int, _ c: SIMD3<Int>) {
            let p = data + y * rowBytes + x * 4
            p[0] = UInt8(clamping: c.x); p[1] = UInt8(clamping: c.y); p[2] = UInt8(clamping: c.z); p[3] = 255
        }
    }

    private struct Box {
        var x0, y0, x1, y1: Int   // 半开区间
        var width: Int { x1 - x0 }
        var height: Int { y1 - y0 }

        func union(_ o: Box) -> Box { Box(x0: min(x0, o.x0), y0: min(y0, o.y0), x1: max(x1, o.x1), y1: max(y1, o.y1)) }
        func intersects(_ o: Box) -> Bool { x0 < o.x1 && o.x0 < x1 && y0 < o.y1 && o.y0 < y1 }
    }

    private static let tolerance = 14

    static func render(_ units: [RecognizedText.Unit], on image: CGImage) -> CGImage? {
        let space = AnnotationRenderer.textureColorSpace(image)
        func context() -> CGContext? {
            CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        guard let input = context(), let output = context() else { return nil }
        input.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let source = pixels(input), let target = pixels(output) else { return nil }

        let items = units.compactMap { unit -> (text: String, lines: [Box], charWidth: CGFloat)? in
            let lines = unit.lines.compactMap { box($0, in: source) }
            return lines.isEmpty || unit.text.isEmpty ? nil : (unit.text, lines, unit.charWidth)
        }
        let originals = items.map { $0.lines.dropFirst().reduce($0.lines[0]) { $0.union($1) } }
        // 先全部擦掉再写字，避免后一段的底色盖住前一段的译文
        var styles: [(background: SIMD3<Int>, solid: Bool, ink: SIMD3<Int>)] = []
        styles.reserveCapacity(items.count)
        for item in items {
            guard !Task.isCancelled else { return nil }
            let (background, solid) = surroundings(of: item.lines, in: source)
            for line in item.lines { erase(line, background: background, solid: solid, from: source, to: target) }
            styles.append((background, solid, ink(of: item.lines, background: background, in: source)))
        }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: output, flipped: false)
        let sizes = fontSizes(items.map { ($0.lines, $0.charWidth) })
        var placed: [Box] = []
        for (i, item) in items.enumerated() {
            guard !Task.isCancelled else { return nil }
            let style = styles[i], original = originals[i]
            var (area, centered) = style.solid ? room(around: original, lines: item.lines.count, background: style.background, in: source)
                : (original, false)
            // 原文框自己必然与 original 相交，无需为每段重建排除它的完整数组。
            func obstructs(_ box: Box) -> Bool { box.intersects(area) && !box.intersects(original) }
            if placed.contains(where: obstructs) || originals.contains(where: obstructs) { area = original; centered = false }
            let c = [style.ink.x, style.ink.y, style.ink.z].map { CGFloat($0) / 255 } + [1]
            let color = CGColor(colorSpace: space, components: c).flatMap(NSColor.init(cgColor:)) ?? .black
            placed.append(draw(item.text, base: sizes[i], lines: item.lines, original: original, area: area, centered: centered,
                               color: color, imageHeight: image.height))
        }
        return output.makeImage()
    }

    private static func pixels(_ ctx: CGContext) -> Pixels? {
        guard let data = ctx.data else { return nil }
        return Pixels(width: ctx.width, height: ctx.height, rowBytes: ctx.bytesPerRow, data: data.assumingMemoryBound(to: UInt8.self))
    }

    /// Vision 的框贴着笔画，四周略放宽才能把抗锯齿边缘一起盖住
    private static func box(_ b: TextBounds, in p: Pixels) -> Box? {
        let h = b.maxY - b.minY
        let result = Box(x0: max(0, Int((b.minX - h * 0.12).rounded(.down))), y0: max(0, Int((b.minY - h * 0.06).rounded(.down))),
                         x1: min(p.width, Int((b.maxX + h * 0.12).rounded(.up))), y1: min(p.height, Int((b.maxY + h * 0.06).rounded(.up))))
        return result.width > 1 && result.height > 1 ? result : nil
    }

    // MARK: - 取色

    private static func distance(_ a: SIMD3<Int>, _ b: SIMD3<Int>) -> Int {
        max(abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z))
    }

    /// 文字四周一圈的主要颜色，以及它是不是纯色
    private static func surroundings(of lines: [Box], in p: Pixels) -> (color: SIMD3<Int>, solid: Bool) {
        var ring: [SIMD3<Int>] = []
        for b in lines {
            for x in stride(from: b.x0, to: b.x1, by: 2) {
                ring.append(p[x, max(0, b.y0 - 1)])
                ring.append(p[x, min(p.height - 1, b.y1)])
            }
            for y in stride(from: b.y0, to: b.y1, by: 2) {
                ring.append(p[max(0, b.x0 - 1), y])
                ring.append(p[min(p.width - 1, b.x1), y])
            }
        }
        func median(_ values: [Int]) -> Int { values.sorted()[values.count / 2] }
        let color = SIMD3(median(ring.map(\.x)), median(ring.map(\.y)), median(ring.map(\.z)))
        let same = ring.filter { distance($0, color) <= tolerance }.count
        return (color, same * 4 >= ring.count * 3)
    }

    /// 原文的颜色：取与底色差得最远的那部分像素
    private static func ink(of lines: [Box], background: SIMD3<Int>, in p: Pixels) -> SIMD3<Int> {
        // 大字一行就有几十万像素，看两遍，不把每个像素都存下来
        func each(_ body: (SIMD3<Int>, Int) -> Void) {
            for b in lines.prefix(3) { for y in b.y0..<b.y1 { for x in b.x0..<b.x1 { let c = p[x, y]; body(c, distance(c, background)) } } }
        }
        var far = 0
        each { far = max(far, $1) }
        guard far > 30 else {
            let light = background.x * 3 + background.y * 6 + background.z > 1280
            return light ? SIMD3(repeating: 20) : SIMD3(repeating: 240)
        }
        var sum = SIMD3<Int>(repeating: 0), count = 0
        each { if $1 * 10 >= far * 8 { sum = sum &+ $0; count += 1 } }
        return SIMD3(sum.x / count, sum.y / count, sum.z / count)
    }

    // MARK: - 擦除与排字

    private static func erase(_ b: Box, background: SIMD3<Int>, solid: Bool, from p: Pixels, to out: Pixels) {
        for x in b.x0..<b.x1 {
            // 渐变或图片底：在上下两条边之间过渡
            let above = p[x, max(0, b.y0 - 1)], below = p[x, min(p.height - 1, b.y1)]
            for y in b.y0..<b.y1 {
                if solid { out.set(x, y, background); continue }
                let t = y - b.y0 + 1, n = b.height + 1
                out.set(x, y, SIMD3((above.x * (n - t) + below.x * t) / n, (above.y * (n - t) + below.y * t) / n,
                                    (above.z * (n - t) + below.z * t) / n))
            }
        }
    }

    /// 译文可以用到的空白：向右、向下延伸到遇见别的内容为止。左右留白相近时按居中排（按钮、标签）。
    private static func room(around b: Box, lines: Int, background: SIMD3<Int>, in p: Pixels) -> (area: Box, centered: Bool) {
        let unit = b.height / max(lines, 1), reach = b.width * 2 + unit * 6
        func cleanColumn(_ x: Int) -> Bool {
            stride(from: b.y0, to: b.y1, by: 2).allSatisfy { distance(p[x, $0], background) <= tolerance }
        }
        func cleanRow(_ y: Int) -> Bool {
            stride(from: b.x0, to: b.x1, by: 2).allSatisfy { distance(p[$0, y], background) <= tolerance }
        }
        var right = 0, left = 0, down = 0
        while right < reach, b.x1 + right < p.width, cleanColumn(b.x1 + right) { right += 1 }
        while left < reach, b.x0 - left > 0, cleanColumn(b.x0 - left - 1) { left += 1 }
        while down < b.height + unit, b.y1 + down < p.height, cleanRow(b.y1 + down) { down += 1 }
        let gap = max(2, unit / 3)
        var area = b
        area.y1 += max(0, down - gap)
        if lines == 1, left > gap, right > gap, left < reach, right < reach, abs(left - right) <= max(4, unit / 2) {
            let extra = max(0, min(left, right) - gap)
            area.x0 -= extra
            area.x1 += extra
            return (area, true)
        }
        area.x1 += max(0, right - gap)
        return (area, false)
    }

    /// 估算原来的字号。平均半角字宽约为字号的一半（英文小写略窄，所以系数取 2.1），比框高可靠：同字号的文字有没有上下伸笔画，框高能差三成。
    /// 字数少时字宽也不准，用框高限制范围，再让相近的段落统一取中位数。
    private static func fontSizes(_ items: [(lines: [Box], charWidth: CGFloat)]) -> [CGFloat] {
        let sizes = items.map { item -> CGFloat in
            let sorted = item.lines.map(\.height).sorted()
            let height = CGFloat(sorted[sorted.count / 2])
            return item.charWidth > 0 ? min(max(item.charWidth * 2.1, height * 0.68), height * 1.1) : height * 0.84
        }
        // 从小到大，相邻差得不多的连成一组；整组跨度有上限，免得把标题和正文连到一起
        var groups: [[CGFloat]] = []
        for size in sizes.sorted() {
            if let last = groups.last, size <= last[last.count - 1] * 1.16, size <= last[0] * 1.35 { groups[groups.count - 1].append(size) }
            else { groups.append([size]) }
        }
        return sizes.map { size in
            groups.first { $0[0] <= size && size <= $0[$0.count - 1] }.map { $0[$0.count / 2] } ?? size
        }
    }

    private static func draw(_ text: String, base: CGFloat, lines: [Box], original: Box, area: Box, centered: Bool,
                             color: NSColor, imageHeight: Int) -> Box {
        let style = NSMutableParagraphStyle()
        style.alignment = centered ? .center : .left
        style.lineBreakMode = .byWordWrapping
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        // 原文的框向外放宽过，左对齐时要收回来才和原文对齐
        let inset = centered ? 0 : (CGFloat(lines[0].height) * 0.1).rounded()
        let width = CGFloat(area.width) - inset, height = CGFloat(area.height)

        func string(_ size: CGFloat) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: color, .paragraphStyle: style])
        }
        var size = max(base, 7), chosen = string(size), measured = CGSize.zero
        while true {
            chosen = string(size)
            // 单行文字优先缩小字号保持一行，缩到六成还放不下才换行
            let single = lines.count == 1 && size > base * 0.6
            let limit = CGSize(width: single ? .greatestFiniteMagnitude : width, height: .greatestFiniteMagnitude)
            measured = chosen.boundingRect(with: limit, options: [.usesLineFragmentOrigin, .usesFontLeading]).size
            let fitsHeight = measured.height <= max(height, single ? CGFloat(original.height) * 1.3 : 0)
            if measured.width <= width + 0.5, fitsHeight { break }
            if size <= max(7, base * 0.4) { break }
            size *= 0.94
        }
        let drawnHeight = min(ceil(measured.height), max(height, ceil(measured.height) <= CGFloat(original.height) * 1.3 ? ceil(measured.height) : height))
        // 一行就放得下时与原文垂直居中，多行从原文顶端排起
        let top = drawnHeight <= CGFloat(original.height) || lines.count == 1 && drawnHeight <= CGFloat(original.height) * 1.3
            ? CGFloat(original.y0) + (CGFloat(original.height) - drawnHeight) / 2 : CGFloat(original.y0)
        chosen.draw(with: CGRect(x: CGFloat(area.x0) + inset, y: CGFloat(imageHeight) - top - drawnHeight, width: width, height: drawnHeight),
                    options: options)
        let used = Int(ceil(min(measured.width, width)))
        let x0 = centered ? (area.x0 + area.x1 - used) / 2 : area.x0
        return Box(x0: x0, y0: Int(top), x1: x0 + used, y1: Int(ceil(top + drawnHeight)))
    }
}
