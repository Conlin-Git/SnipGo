import CoreGraphics

/// 移动标注时的对齐线：左中右、上中下与参照物对齐
struct AlignmentGuide: Equatable {
    var vertical: Bool
    var position: CGFloat

    static let distance: CGFloat = 5

    /// box 离参照物的边缘或中线足够近时，返回需要再移动的距离和对应的线；横竖各取最近的一条
    static func snap(_ box: CGRect, to targets: [CGRect]) -> (offset: CGPoint, guides: [AlignmentGuide]) {
        func nearest(_ edges: [CGFloat], _ lines: [CGFloat]) -> (delta: CGFloat, line: CGFloat)? {
            var best: (delta: CGFloat, line: CGFloat)?
            for line in lines { for edge in edges {
                let delta = line - edge
                if abs(delta) <= distance, abs(delta) < abs(best?.delta ?? .infinity) { best = (delta, line) }
            } }
            return best
        }
        let x = nearest([box.minX, box.midX, box.maxX], targets.flatMap { [$0.minX, $0.midX, $0.maxX] })
        let y = nearest([box.minY, box.midY, box.maxY], targets.flatMap { [$0.minY, $0.midY, $0.maxY] })
        return (CGPoint(x: x?.delta ?? 0, y: y?.delta ?? 0),
                [x.map { AlignmentGuide(vertical: true, position: $0.line) }, y.map { AlignmentGuide(vertical: false, position: $0.line) }].compactMap { $0 })
    }
}
