import CoreGraphics

/// 剪掉图片中间的一条，两边接起来
struct StripCut: Equatable {
    /// 剪掉若干行（true）还是若干列
    var rows: Bool
    /// 以图片左下角为原点的范围（pt）
    var low: CGFloat
    var high: CGFloat
    var length: CGFloat { high - low }

    /// 拖动方向决定剪行还是剪列；area 为图片范围
    init?(from a: CGPoint, to b: CGPoint, in area: CGRect) {
        rows = abs(b.y - a.y) >= abs(b.x - a.x)
        let (p, q, start, end) = rows ? (a.y, b.y, area.minY, area.maxY) : (a.x, b.x, area.minX, area.maxX)
        low = max(min(p, q), start) - start
        high = min(max(p, q), end) - start
        // 至少剪 4 pt，也至少留下 16 pt
        guard length >= 4, end - start - length >= 16 else { return nil }
    }

    func band(in area: CGRect) -> CGRect {
        rows ? CGRect(x: area.minX, y: area.minY + low, width: area.width, height: length) : CGRect(x: area.minX + low, y: area.minY, width: length, height: area.height)
    }

    /// 对齐到像素后剪掉，返回新图和实际剪掉的范围
    func apply(to image: CGImage, size: CGSize) -> (image: CGImage, size: CGSize, cut: StripCut)? {
        let total = rows ? image.height : image.width, scale = CGFloat(total) / (rows ? size.height : size.width)
        let from = min(max(Int((low * scale).rounded()), 0), total), to = min(max(Int((high * scale).rounded()), from), total), removed = to - from
        guard removed > 0, removed < total else { return nil }
        let w = rows ? image.width : image.width - removed, h = rows ? image.height - removed : image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: AnnotationRenderer.textureColorSpace(image),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        // 前一半留在原处，后一半整体往回挪
        for (part, shift) in [(0..<from, 0), (to..<total, removed)] where !part.isEmpty {
            ctx.saveGState()
            let start = CGFloat(part.lowerBound - shift), count = CGFloat(part.count)
            ctx.clip(to: rows ? CGRect(x: 0, y: start, width: CGFloat(w), height: count) : CGRect(x: start, y: 0, width: count, height: CGFloat(h)))
            ctx.draw(image, in: CGRect(x: rows ? 0 : -CGFloat(shift), y: rows ? -CGFloat(shift) : 0, width: CGFloat(image.width), height: CGFloat(image.height)))
            ctx.restoreGState()
        }
        guard let result = ctx.makeImage() else { return nil }
        var cut = self
        cut.low = CGFloat(from) / scale
        cut.high = CGFloat(to) / scale
        return (result, CGSize(width: size.width - (rows ? 0 : cut.length), height: size.height - (rows ? cut.length : 0)), cut)
    }

    /// 标注跟着内容挪；完全在剪掉范围里的不要了
    func shift(_ list: [Annotation]) -> [Annotation] {
        list.compactMap { item in
            func value(_ p: CGPoint) -> CGFloat { rows ? p.y : p.x }
            guard !item.points.allSatisfy({ value($0) > low && value($0) < high }) else { return nil }
            var moved = item
            moved.points = item.points.map { p in
                let v = value(p), next = v >= high ? v - length : min(v, low)
                return rows ? CGPoint(x: p.x, y: next) : CGPoint(x: next, y: p.y)
            }
            return moved
        }
    }
}
