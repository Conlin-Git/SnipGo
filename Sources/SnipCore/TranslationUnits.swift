import Foundation

/// 一段文字在图中的位置（像素，左上角为原点，y 向下）
public struct TextBounds: Equatable, Sendable {
    public var minX, minY, maxX, maxY: Double

    public init(minX: Double, minY: Double, maxX: Double, maxY: Double) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }

    public func union(_ other: TextBounds) -> TextBounds {
        TextBounds(minX: min(minX, other.minX), minY: min(minY, other.minY), maxX: max(maxX, other.maxX), maxY: max(maxY, other.maxY))
    }
}

/// 识别出的文字，以及翻译时的拆分方式。
/// 显示和复制用 text；翻译用 units：一句话折成的多行合并成一段，标题、菜单项、按钮各自独立，避免拼成一句翻错。
public struct RecognizedText: Equatable, Sendable {

    /// 单独翻译的一段文字；lead 是它与前一段之间的分隔（空格、换行或空行）
    public struct Unit: Equatable, Sendable {
        public var lead: String
        public var text: String
        /// 这段文字在图中占的每一行；文字增删过行、对不上位置时为空
        public var lines: [TextBounds]
        /// 原文的平均半角字宽（像素），约为字号的一半；不知道位置时为 0
        public var charWidth: Double

        public init(lead: String, text: String, lines: [TextBounds] = [], charWidth: Double = 0) {
            self.lead = lead
            self.text = text
            self.lines = lines
            self.charWidth = charWidth
        }
    }

    struct Piece: Equatable, Sendable {
        var line: Int
        var cell: Int
    }

    public static let empty = RecognizedText(text: "", lines: [], cells: [], bounds: [], blocks: [])

    public let text: String
    /// text 中的非空行
    let lines: [String]
    /// 每一行里互不相关的标签（如导航栏的各个入口），按从左到右排列
    let cells: [[String]]
    /// 与 cells 一一对应的位置
    let bounds: [[TextBounds]]
    let blocks: [[Piece]]

    /// 当前文字的翻译单元。改过个别行时沿用识别时的拆分；增删过行就只按文字判断。
    public func units(for current: String) -> [Unit] {
        let (now, blankBefore) = Self.contentLines(current)
        guard now.count == lines.count else { return Self.units(plain: current) }
        var result: [Unit] = []
        var previous: Int?
        for block in blocks {
            let parts = block.compactMap { piece -> String? in
                if now[piece.line] == lines[piece.line] { return cells[piece.line][piece.cell] }
                return piece.cell == 0 ? now[piece.line] : nil   // 改过的行不再区分标签，整行归第一段
            }
            // 开头几段并进了别的行时，从真正留下的第一段算行号
            guard let start = block.first(where: { now[$0.line] == lines[$0.line] || $0.cell == 0 })?.line, !parts.isEmpty else { continue }
            let text = TextLayout.reflow(parts.joined(separator: "\n"))
            guard !text.isEmpty else { continue }
            let places = block.compactMap { piece -> TextBounds? in
                if now[piece.line] == lines[piece.line] { return bounds[piece.line][piece.cell] }
                let row = bounds[piece.line]
                return piece.cell == 0 ? row.dropFirst().reduce(row[0]) { $0.union($1) } : nil
            }
            let length = parts.map(TextLayout.visualLength).reduce(0, +)
            let width = places.map { $0.maxX - $0.minX }.reduce(0, +)
            result.append(Unit(lead: Self.lead(from: previous, to: start, blankBefore: blankBefore), text: text, lines: places,
                               charWidth: width / Double(max(length, 1))))
            previous = start
        }
        return result
    }

    private static func lead(from previous: Int?, to line: Int, blankBefore: [Bool]) -> String {
        guard let previous else { return "" }
        guard line > previous else { return "  " }
        return blankBefore[(previous + 1)...line].contains(true) ? "\n\n" : "\n"
    }

    static func contentLines(_ text: String) -> (lines: [String], blankBefore: [Bool]) {
        var lines: [String] = [], blankBefore: [Bool] = []
        var blank = false
        // 按字符分行，粘贴的 CRLF 是一次换行，不应额外分段。
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { blank = true; continue }
            lines.append(line)
            blankBefore.append(blank && lines.count > 1)
            blank = false
        }
        return (lines, blankBefore)
    }

    /// 没有坐标可用时，按行长和行首判断是否为同一句话
    static func units(plain text: String) -> [Unit] {
        let (lines, blankBefore) = contentLines(text)
        var result: [Unit] = []
        var i = 0
        while i < lines.count {
            var end = i + 1
            while end < lines.count, !blankBefore[end] { end += 1 }
            let group = Array(lines[i..<end])
            let longest = group.map(TextLayout.visualLength).max() ?? 0
            var current = group[0]
            var lead = result.isEmpty ? "" : "\n\n"
            for (a, b) in zip(group, group.dropFirst()) {
                let room = longest - TextLayout.visualLength(a)
                if TextLayout.wraps(from: a, to: b, short: longest < 28, fits: TextLayout.firstWordLength(b) + 1 < room) {
                    current = TextLayout.reflow(current + "\n" + b)
                } else {
                    result.append(Unit(lead: lead, text: current))
                    lead = "\n"
                    current = b
                }
            }
            result.append(Unit(lead: lead, text: current))
            i = end
        }
        return result
    }
}

extension TextLayout {

    /// 排版并记下翻译时的拆分方式；text 与 compose 的结果一致
    public static func analyze(_ fragments: [TextFragment]) -> RecognizedText {
        let rows = composedRows(fragments)
        var cells: [[String]] = []
        var bounds: [[TextBounds]] = []
        var boxes: [Box] = []
        for (line, row) in rows.enumerated() {
            let groups = splitCells(row.fragments)
            cells.append(groups.map(joinLine))
            bounds.append(groups.map { group in
                TextBounds(minX: group.map(\.minX).min()!, minY: group.map(\.minY).min()!,
                           maxX: group.map(\.maxX).max()!, maxY: group.map(\.maxY).max()!)
            })
            for (cell, group) in groups.enumerated() {
                boxes.append(Box(group, text: joinLine(group), column: row.column, piece: .init(line: line, cell: cell)))
            }
        }
        return RecognizedText(text: text(of: rows), lines: rows.map(\.text), cells: cells, bounds: bounds,
                              blocks: sentenceBlocks(boxes).map { $0.map(\.piece) })
    }

    private struct Box {
        let text: String
        let minX, maxX, minY, maxY: Double
        let column: Int
        let piece: RecognizedText.Piece
        var height: Double { maxY - minY }
        /// 平均半角字宽。Vision 给出的框高受上下伸笔画影响，同字号能差出一半，字宽更能反映字号
        var charWidth: Double { (maxX - minX) / Double(max(visualLength(text), 1)) }

        init(_ group: [TextFragment], text: String, column: Int, piece: RecognizedText.Piece) {
            self.text = text
            self.column = column
            self.piece = piece
            minX = group.map(\.minX).min()!
            maxX = group.map(\.maxX).max()!
            minY = group.map(\.minY).min()!
            maxY = group.map(\.maxY).max()!
        }
    }

    /// 同一行里间距明显大于字高的片段是互不相关的标签（导航栏、按钮、表格单元）
    private static func splitCells(_ row: [TextFragment]) -> [[TextFragment]] {
        var result: [[TextFragment]] = []
        for fragment in row {
            if let last = result.last?.last, fragment.minX - last.maxX <= 1.2 * min(last.height, fragment.height) {
                result[result.count - 1].append(fragment)
            } else {
                result.append([fragment])
            }
        }
        return result
    }

    /// 先把左对齐、字号相近、行距正常的行连成一串，再按「下一个词本来放得下却换了行」断开
    private static func sentenceBlocks(_ boxes: [Box]) -> [[Box]] {
        var used = Set<Int>()
        var blocks: [[Box]] = []
        for i in boxes.indices where used.insert(i).inserted {
            var run = [boxes[i]]
            while let last = run.last,
                  let j = boxes.indices.first(where: { !used.contains($0) && follows(last, boxes[$0], isFirst: run.count == 1) }),
                  !startsWithBullet(boxes[j].text), sameSize(last, boxes[j]) {
                used.insert(j)
                run.append(boxes[j])
            }
            blocks += splitRun(run)
        }
        return blocks.sorted { ($0[0].piece.line, $0[0].piece.cell) < ($1[0].piece.line, $1[0].piece.cell) }
    }

    private static func follows(_ a: Box, _ b: Box, isFirst: Bool) -> Bool {
        let height = (a.height + b.height) / 2
        guard b.column == a.column, b.piece.line > a.piece.line, b.minY > a.minY + height * 0.5,
              b.minY - a.maxY < height * 0.9 else { return false }
        let indent = a.minX - b.minX
        return abs(indent) < height * 1.2 || (isFirst && indent > 0 && indent < height * 2.6)   // 中文段落首行缩进两字
    }

    private static func sameSize(_ a: Box, _ b: Box) -> Bool {
        max(a.charWidth, b.charWidth) < 1.35 * min(a.charWidth, b.charWidth)
            || min(visualLength(a.text), visualLength(b.text)) < 8   // 段落末行可能只剩一两个词，字宽不准
    }

    private static func splitRun(_ run: [Box]) -> [[Box]] {
        guard run.count > 1 else { return [run] }
        let right = run.map(\.maxX).max()!, left = run.map(\.minX).min()!
        let short = right - left < 13 * median(run.map(\.height))
        var result = [[run[0]]]
        for (a, b) in zip(run, run.dropFirst()) {
            let needed = Double(firstWordLength(b.text) + 1) * b.charWidth * 1.15
            if wraps(from: a.text, to: b.text, short: short, fits: a.maxX + needed < right) {
                result[result.count - 1].append(b)
            } else {
                result.append([b])
            }
        }
        return result
    }

    // MARK: - 换行判断

    /// b 是否接着 a 说同一句话。short：整串都很短（菜单、标签）；fits：b 的第一个词放得进 a 的行尾，说明是主动换行
    static func wraps(from a: String, to b: String, short: Bool, fits: Bool) -> Bool {
        guard let last = a.last, let first = b.first, !startsWithBullet(b), !"?!？！".contains(last) else { return false }
        if "-,，、（(".contains(last) { return true }
        if fits { return false }
        return !short || first.isLowercase
    }

    static func startsWithBullet(_ text: String) -> Bool { bullet.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
    private static let bullet = try! NSRegularExpression(pattern: #"^([•·●○▪◦‣*–—-]\s*|\d{1,3}([.)](?!\d)|、)\s*|[a-zA-Z][.)]\s+|[（(]\d{1,3}[）)]\s*)\S"#)

    /// 半角宽度：中日韩文字算 2，其他算 1
    public static func visualLength(_ text: String) -> Int { text.reduce(0) { $0 + (isCJK($1) ? 2 : 1) } }

    static func firstWordLength(_ text: String) -> Int {
        guard let first = text.first else { return 0 }
        if isCJK(first) && !isHangul(first) { return 2 }
        return visualLength(String(text.prefix { !$0.isWhitespace && (!isCJK($0) || isHangul($0)) }))
    }
}
