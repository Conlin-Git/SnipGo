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

    /// 对齐到像素后剪掉，返回新图和实际剪掉的范围（pt 和像素）
    func apply(to image: CGImage, size: CGSize) -> (image: CGImage, size: CGSize, cut: StripCut, pixels: Range<Int>)? {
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
        return (result, CGSize(width: size.width - (rows ? 0 : cut.length), height: size.height - (rows ? cut.length : 0)), cut, from..<to)
    }

    /// 各点都在剪掉的范围里时，画面是否也都在里面。涂抹有笔宽，文字和贴纸只记了一个点，露在外面的部分要留着遮住内容
    private func staysInside(_ item: Annotation) -> Bool {
        let box: CGRect
        switch item.tool {
        case .mosaic where item.brush, .blur where item.brush: box = AnnotationRenderer.smoothPath(item.points).boundingBoxOfPath.insetBy(dx: -item.width / 2, dy: -item.width / 2)
        case .text: box = item.labelBounds
        case .stamp: box = item.stampBounds
        default: return true
        }
        let shown = item.spin.map(box.applying) ?? box
        return rows ? shown.minY >= low && shown.maxY <= high : shown.minX >= low && shown.maxX <= high
    }

    /// 旋转后的框不能按未旋转的两个对角点判断。实心图形按实际轮廓剪开，保留两侧原有的遮挡。
    private func shiftShape(_ item: Annotation) -> Annotation? {
        // 已经剪开的填充轮廓在切换到描边后仍会保留。继续剪切时要同步更新，否则切回填充会拉伸旧轮廓。
        let clipsFill = item.isFilled || item.clippedFill != nil
        let shape = clipsFill ? item.fillPath : CGPath(rect: item.frameBox, transform: nil)
        let path = CGMutablePath()
        path.addPath(shape, transform: item.spin ?? .identity)
        let bounds = path.boundingBoxOfPath
        let start = rows ? bounds.minY : bounds.minX, end = rows ? bounds.maxY : bounds.maxX
        let offset = CGPoint(x: rows ? 0 : -length, y: rows ? -length : 0)
        if end <= low { return item }
        if start >= high { return item.mapped(offset: offset, scale: 1) }
        if start >= low && end <= high { return nil }

        // 两段分别平移，再沿原角度求出新的外框，拖动、缩放和继续旋转时仍以同一标注为单位。
        let local = CGMutablePath(), back = CGAffineTransform(rotationAngle: -item.rotation)
        for upper in [false, true] {
            let a = upper ? high : start - 1, b = upper ? end + 1 : low
            guard b > a else { continue }
            let clip = rows ? CGRect(x: bounds.minX - 1, y: a, width: bounds.width + 2, height: b - a)
                            : CGRect(x: a, y: bounds.minY - 1, width: b - a, height: bounds.height + 2)
            let part = path.intersection(CGPath(rect: clip, transform: nil))
            local.addPath(part, transform: upper ? back.translatedBy(x: offset.x, y: offset.y) : back)
        }
        let box = local.boundingBoxOfPath
        guard !box.isEmpty else { return nil }
        let center = CGPoint(x: box.midX, y: box.midY).applying(back.inverted())
        let frame = box.offsetBy(dx: center.x - box.midX, dy: center.y - box.midY)
        var result = item
        result.points = [CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.maxY)]
        if clipsFill {
            var polygons: [[CGPoint]] = []
            local.flattened(threshold: 0.02).applyWithBlock { element in
                let e = element.pointee
                if e.type == .moveToPoint { polygons.append([]) }
                guard e.type != .closeSubpath, !polygons.isEmpty else { return }
                let p = e.points[0]
                polygons[polygons.count - 1].append(CGPoint(x: (p.x - box.minX) / box.width, y: (p.y - box.minY) / box.height))
            }
            result.clippedFill = polygons
        }
        return result
    }

    /// 斜着打码时剪口可能在两个采样点之间。先在实际笔迹上补齐交点，否则压缩端点会改变两侧的斜率。
    private func brushPoints(_ points: [CGPoint]) -> [CGPoint] {
        let path = AnnotationRenderer.smoothPath(points)
        let bounds = path.boundingBoxOfPath
        let a = rows ? bounds.minY : bounds.minX, b = rows ? bounds.maxY : bounds.maxX
        guard a < low && b > low || a < high && b > high else { return points }
        // 直线上只保留起止点，以免连续剪切时反复细分同一笔。
        var line: [CGPoint] = []
        path.flattened(threshold: 0.02).applyWithBlock { element in
            guard element.pointee.type != .closeSubpath else { return }
            let p = element.pointee.points[0]
            guard p != line.last else { return }
            if line.count >= 2 {
                let a = line[line.count - 2], b = line[line.count - 1]
                let dx = b.x - a.x, dy = b.y - a.y, ex = p.x - b.x, ey = p.y - b.y
                if abs(dx * ey - dy * ex) < 1e-7, dx * ex + dy * ey > 0 { line.removeLast() }
            }
            line.append(p)
        }
        var samples: [CGPoint] = []
        for p in line {
            if let last = samples.last {
                let start = rows ? last.y : last.x, end = rows ? p.y : p.x
                for edge in (start < end ? [low, high] : [high, low]) where min(start, end) < edge && edge < max(start, end) {
                    let t = (edge - start) / (end - start)
                    samples.append(rows ? CGPoint(x: last.x + (p.x - last.x) * t, y: edge)
                                        : CGPoint(x: edge, y: last.y + (p.y - last.y) * t))
                }
            }
            if p != samples.last { samples.append(p) }
        }
        // 重复折点让 smoothPath 精确通过它们，剪口两侧不会被重新抹成弧线。
        return samples.count > 1 ? samples.flatMap { [$0, $0] } : points
    }

    /// 标注跟着内容挪；完全在剪掉范围里的不要了
    func shift(_ list: [Annotation]) -> [Annotation] {
        var kept: [Annotation] = list.compactMap { item in
            if (item.tool == .rect || item.tool == .ellipse) && (item.rotation != 0 || item.clippedFill != nil || item.tool == .ellipse && item.isFilled) {
                return shiftShape(item)
            }
            func value(_ p: CGPoint) -> CGFloat { rows ? p.y : p.x }
            guard !(item.points.allSatisfy { value($0) > low && value($0) < high } && staysInside(item)) else { return nil }
            var moved = item
            let points = item.tool.hides && item.brush ? brushPoints(item.points) : item.points
            moved.points = points.map { p in
                let v = value(p), next = v >= high ? v - length : min(v, low)
                return rows ? CGPoint(x: p.x, y: next) : CGPoint(x: next, y: p.y)
            }
            // 露在外面的部分被压没了就不要了。涂抹、文字和贴纸只记了点，压到一起也还有内容
            func thickness(_ a: Annotation) -> CGFloat { let box = AnnotationRenderer.rect(a.points.first ?? .zero, a.points.last ?? .zero); return min(box.width, box.height) }
            switch item.tool {
            case .rect, .ellipse, .spotlight, .magnifier,
                 .mosaic where item.isArea, .blur where item.isArea:
                // Retina 上剩下不到 1 pt 也可能是一整行需要保护的像素。
                if item.coversSource { return thickness(moved) > 0 ? moved : nil }
                return thickness(moved) >= 1 || thickness(item) < 1 ? moved : nil   // 本来就画得很扁的不算
            case .line, .arrow, .ruler: return moved.isMeaningful ? moved : nil
            default: return moved
            }
        }
        if kept.count != list.count { CaptureCanvas.renumber(&kept) }
        return kept
    }
}

/// 剪之前的样子，供撤销。整张图很占内存，只留剪掉的那一条，撤销时和剪完的图拼回去
struct BeforeCut {
    let record: EditRecord
    /// 剪之前还能撤销的各步标注，坐标与 record 一致；撤销剪取后接着往前撤
    var undo: [[Annotation]] = []
    private let rows: Bool
    /// 剪掉的那一条在原图里的位置（像素，左下角为原点）；nil 表示 picture 就是整张
    private let start: Int?
    private let picture: CGImage

    /// image 为剪之前的整图，pixels 为剪掉的范围
    init?(_ image: CGImage, pixels: Range<Int>, rows: Bool, record: EditRecord) {
        let w = rows ? image.width : pixels.count, h = rows ? pixels.count : image.height
        // 复制出来，不引用整张图
        guard let copy = Self.compose(w, h, like: image, [(image, rows ? 0 : -pixels.lowerBound, rows ? -pixels.lowerBound : 0)]) else { return nil }
        (self.record, self.rows, start, picture) = (record, rows, pixels.lowerBound, copy)
    }

    private init(whole: CGImage, record: EditRecord) { (self.record, rows, start, picture) = (record, true, nil, whole) }

    /// 与剪之前逐像素一致；after 为剪完的整图
    func image(after: CGImage) -> CGImage? {
        guard let start else { return picture }
        let total = rows ? after.height : after.width, removed = rows ? picture.height : picture.width
        guard start <= total, rows ? picture.width == after.width : picture.height == after.height else { return nil }
        // 裁剪以左上角为原点
        func part(_ range: Range<Int>) -> CGImage? {
            after.cropping(to: rows ? CGRect(x: 0, y: total - range.upperBound, width: after.width, height: range.count) : CGRect(x: range.lowerBound, y: 0, width: range.count, height: after.height))
        }
        let pieces = [(part(0..<start), 0), (picture, start), (part(start..<total), start + removed)].compactMap { piece, at in piece.map { ($0, rows ? 0 : at, rows ? at : 0) } }
        return Self.compose(rows ? after.width : total + removed, rows ? total + removed : after.height, like: after, pieces)
    }

    /// 剪完的图即将换掉，趁现在拼好留整张
    func whole(after: CGImage) -> BeforeCut? {
        image(after: after).map {
            var kept = BeforeCut(whole: $0, record: record)
            kept.undo = undo
            return kept
        }
    }

    private static func compose(_ w: Int, _ h: Int, like image: CGImage, _ pieces: [(image: CGImage, x: Int, y: Int)]) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: AnnotationRenderer.textureColorSpace(image),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        for piece in pieces { ctx.draw(piece.image, in: CGRect(x: piece.x, y: piece.y, width: piece.image.width, height: piece.image.height)) }
        return ctx.makeImage()
    }
}
