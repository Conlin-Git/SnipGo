import CoreGraphics

/// 荧光笔贴合文字行：手画的一笔基本是横的、又落在某一行文字上时，换成与这行等高的直线
enum HighlighterSnap {
    /// lines 为各行文字的外框，和笔迹用同一套坐标（左下角为原点）
    static func snap(_ points: [CGPoint], to lines: [CGRect]) -> (points: [CGPoint], width: CGFloat)? {
        guard let first = points.first, points.count > 1 else { return nil }
        let box = points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        let middle = points.reduce(0) { $0 + $1.y } / CGFloat(points.count)
        func shared(_ line: CGRect) -> CGFloat { min(line.maxX, box.maxX) - max(line.minX, box.minX) }
        let candidates = lines.filter { line in
            line.insetBy(dx: 0, dy: -line.height * 0.35).minY...line.insetBy(dx: 0, dy: -line.height * 0.35).maxY ~= middle
                && box.height < line.height * 1.6 && box.width > line.height * 0.6 && shared(line) > box.width * 0.5
        }
        guard let line = candidates.min(by: { abs($0.midY - middle) < abs($1.midY - middle) }) else { return nil }
        // 离行首行尾不到半个字时整行对齐
        let reach = line.height * 0.6
        let left = box.minX - line.minX < reach ? line.minX : box.minX, right = line.maxX - box.maxX < reach ? line.maxX : box.maxX
        let width = line.height * 1.12
        // 圆头会多出半个笔宽，往里收一些
        let a = left + width / 2 - 3, b = right - width / 2 + 3
        let ends = a < b ? (a, b) : ((left + right) / 2 - 0.5, (left + right) / 2 + 0.5)
        return ([CGPoint(x: ends.0, y: line.midY), CGPoint(x: ends.1, y: line.midY)], width)
    }
}
