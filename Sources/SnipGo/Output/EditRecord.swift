import AppKit

/// 历史截图的编辑记录：未标注的底图另存一份，标注单独记下，之后可以接着改。
/// 坐标以底图左下角为原点，单位 pt。
struct EditRecord: Codable {
    struct Item: Codable {
        var tool: AnnotationTool
        var color: String
        var width: CGFloat
        var points: [CGPoint]
        var text: String
        var fontSize: CGFloat
        var number: Int
        var variant: Int
    }

    var size: CGSize
    var items: [Item]
    var backdrop: Backdrop?

    init(size: CGSize, annotations: [Annotation], backdrop: Backdrop?) {
        self.size = size
        self.backdrop = backdrop
        items = annotations.map {
            Item(tool: $0.tool, color: AnnotationPalette.hex($0.color), width: $0.width, points: $0.points, text: $0.text,
                 fontSize: $0.fontSize, number: $0.number, variant: $0.variant)
        }
    }

    var annotations: [Annotation] {
        items.map {
            Annotation(tool: $0.tool, color: AnnotationPalette.color(hex: $0.color) ?? .red, width: $0.width, points: $0.points, text: $0.text,
                       fontSize: $0.fontSize, number: $0.number, variant: $0.variant)
        }.filter { !$0.points.isEmpty }
    }
}

extension Annotation {
    /// 先平移再缩放；放大倍数和步骤编号不随尺寸变化
    func mapped(offset: CGPoint, scale: CGFloat) -> Annotation {
        var result = self
        result.points = points.map { CGPoint(x: ($0.x + offset.x) * scale, y: ($0.y + offset.y) * scale) }
        if tool != .magnifier { result.width = width * scale }
        result.fontSize = fontSize * scale
        if tool == .ruler { result.number = Int((CGFloat(number) / scale).rounded()) }
        return result
    }
}

/// 截图完成时留给历史记录的素材
struct EditSource {
    let base: CGImage
    let record: EditRecord
}
