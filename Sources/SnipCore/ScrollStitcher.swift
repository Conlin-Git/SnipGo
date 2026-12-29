import CoreGraphics
import CoreVideo
import Foundation

/// 一帧 BGRA 图像的抽象，便于用 CVPixelBuffer（实际采集）和 CGImage（单测）两种来源。
public protocol StitchFrame {
    var width: Int { get }
    var height: Int { get }
    /// 以 BGRA 8bit 形式访问像素，第 0 行为图像顶部。
    func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R
    /// 生成该帧的 CGImage（仅在帧被接受时调用）。
    func makeCGImage() -> CGImage?
    func makeCGImage(in rect: CGRect) -> CGImage?
}

public extension StitchFrame {
    func makeCGImage(in rect: CGRect) -> CGImage? {
        makeCGImage()?.cropping(to: rect)?.copyPixels()
    }
}

/// 滚动长图拼接器。非线程安全：所有调用须在同一串行队列上。
public final class ScrollStitcher: @unchecked Sendable {
    public enum Direction: Sendable { case unknown, forward, backward }

    public enum Result: Equatable {
        case first          // 第一帧
        case unchanged      // 未滚动
        case appended(Int)  // 追加了 n 行
        case rejected       // 无法匹配（滚动过快 / 向上滚 / 动态内容）
        case limitReached   // 达到高度上限
    }

    struct Features {
        static let blocks = 32
        let rows: Int
        var values: [Float]     // rows * blocks，每个列块的平均亮度
        var detail: [Bool]      // 该行是否“有内容”
        /// 有内容，或者和上一行明显不同（表格的横线、色块的上下边）
        lazy var structure: [Bool] = (0..<rows).map { y in
            detail[y] || y > 0 && (0..<Self.blocks).contains { abs(values[y * Self.blocks + $0] - values[(y - 1) * Self.blocks + $0]) > 4 }
        }
        var samples: [UInt8] = []  // 逐点核对底部遮挡，避免列块均值把悬浮按钮和背景混在一起
    }

    public let maxHeight: Int
    private let pixelBudget: Int
    public private(set) var heightLimit = 0
    public private(set) var frameWidth = 0
    public private(set) var frameHeight = 0
    public private(set) var fixedTop = 0
    public private(set) var fixedBottom = 0

    private var head: CGImage?
    private var strips: [CGImage] = []
    private var footer: CGImage?
    private var last: Features?
    // 页面回弹、来回滚动时，旧画面可能与下一个表单完全对齐。只记近期帧的行特征摘要，不保留整帧。
    private var recentFrames: [Int] = []
    private var stripRows = 0
    private var looseStrips = 0
    private var rejected = 0
    private var lastStep = 0
    private var sameStepCount = 0
    /// 最近一次接上的画面相对第一帧滚了多少行
    public private(set) var position = 0
    /// 连续几次都是逐行原样对上的
    private var exactStreak = 0
    private struct BorderStep {
        let period: Int
        let step: Int
        let count: Int
    }
    private var pendingBorder: BorderStep?
    /// 留白中孤立出现的小块，等下一次成功拼接再看是否跟随正文移动。坐标相对 last。
    private var pendingTail: Range<Int>?
    private var initialFooter = 0
    /// 最近一帧逐行看都和上一次接上的画面一样。整行内容只要动了就不算，包括只有一小块在横着滚
    public private(set) var isStill = false

    /// 行匹配阈值：各列块平均亮度差的均值
    private let rowThreshold: Float = 1.5
    /// 行“有内容”阈值：相邻采样点亮度差均值
    private let detailThreshold: Float = 1.2

    public init(maxHeight: Int = 50_000, pixelBudget: Int? = nil) {
        self.maxHeight = max(1, maxHeight)
        // 4K/5K 选区仅首帧和合成画布就可能占满原来的 128 MiB。
        // 默认按物理内存的 1/32 估算，最多使用 512 MiB，显式预算仍为硬上限。
        let automaticBudget = min(512 * 1_024 * 1_024, Int(ProcessInfo.processInfo.physicalMemory / 32))
        self.pixelBudget = max(1, pixelBudget ?? automaticBudget)
    }

    /// 当前拼接结果的总高度（像素）。
    public var totalHeight: Int {
        guard let head else { return 0 }
        return head.height - initialFooter + stripRows + fixedBottom
    }

    public var isEmpty: Bool { head == nil }

    // MARK: - 处理一帧

    /// travel：从上一次接上的画面到这一帧，页面大约滚了多少像素（向下为正），由滚轮推算并且已经和画面对过。
    /// 只用来在几个都说得通的位移里挑一个、排除不可能的，不会单凭它拼接
    @discardableResult
    public func process(_ frame: StitchFrame, direction: Direction = .unknown, travel: ClosedRange<Int>? = nil) -> Result {
        isStill = false
        let pending = pendingBorder
        pendingBorder = nil
        guard frame.width > 0, frame.height > 0 else { return .rejected }
        if head != nil, totalHeight >= heightLimit { return .limitReached }
        guard head == nil || (frame.width == frameWidth && frame.height == frameHeight) else { return .rejected }

        let feats = Self.extract(frame, detailThreshold: detailThreshold)
        let fingerprint = feats.values.withUnsafeBytes { bytes in
            var hasher = Hasher()
            hasher.combine(bytes: bytes)
            return hasher.finalize()
        }
        guard let prev = last, head != nil else {
            // 预算计入条带与完整合成画布，以及首帧里与吸底条带重复的行。
            let rowBytes = ((frame.width * 4 + 63) / 64) * 64
            let duplicateRows = min(frame.height, maxHeight) / 3
            let height = min(maxHeight, max(1, (pixelBudget / rowBytes - duplicateRows) / 2))
            let firstRows = min(frame.height, height)
            let region = CGRect(x: 0, y: 0, width: frame.width, height: firstRows)
            guard let first = frame.makeCGImage(in: region) else { return .rejected }
            head = first
            frameWidth = frame.width
            frameHeight = frame.height
            heightLimit = height
            last = feats
            recentFrames.append(fingerprint)
            return firstRows == height ? .limitReached : .first
        }

        let H = frameHeight
        var top = fixedTop, bottom = fixedBottom
        // 停在原处或回到最后一次接上的位置时，不要再从重复的表单中找另一处重叠。
        // 日志、终端正好滚过整行时，画面只差几个数字，要看是不是整体挪动了
        if (0..<H).allSatisfy({ rowDiff(prev, $0, feats, $0) < rowThreshold }),
           (exactMatch(prev, feats, top: top, bottom: bottom, travel: nil).unique ?? 0) == 0 {
            isStill = true
            rejected = 0
            return .unchanged
        }
        guard !recentFrames.contains(fingerprint) else { return .rejected }
        if stripRows == 0 {
            (top, bottom) = detectFixed(prev, feats)
        }

        if rejected >= 2 && stripRows > 0 {
            let candidate = detectFixed(prev, feats)
            // 上下各三分之一都没动，是中间有动画，不是多出来的固定栏
            if candidate.0 < H / 3 || candidate.1 < H / 3 {
                (top, bottom) = candidate
            }
        }
        let exact = exactMatch(prev, feats, top: top, bottom: bottom, travel: travel)
        if exact.isUndecided {
            rejected += 1
            return .rejected
        }
        let rowOffset = exact.unique == nil ? findOffset(prev, feats, top: top, bottom: bottom) : exact.isWholeRow ? exact.unique : nil
        var offset: Int?
        // 固定指针、悬浮按钮会破坏真实的整行匹配，远处相同的输入框却可能逐行对齐。
        // 位移超过可滚区域的三分之一时也要用变化的内容核对正反两个方向。
        if let dy = exact.unique {
            guard dy > 0 else {   // 明确是往回滚
                rejected += 1
                return .rejected
            }
            offset = dy
        } else if let rowOffset, rowOffset <= (H - top - bottom) / 3 {
            offset = rowOffset
        } else if let rowOffset, rowOffset * 2 <= H - top - bottom,
                  !prev.detail[(top + rowOffset)..<(H - bottom)].contains(true),
                  !feats.detail[top..<(H - bottom - rowOffset)].contains(true) {
            // 只有至少半屏留白且反向也找不到正文时才沿用最短空白拼接。短空白可能只是两个相似输入框。
            offset = findOffset(feats, prev, top: top, bottom: bottom) == nil ? rowOffset : nil
        } else {
            offset = contentOffset(prev, feats, top: top, bottom: bottom, rowOffset: rowOffset)
        }
        if let dy = offset, dy > 0, !isPlausible(dy, exact: exact, prev, feats, top: top, bottom: bottom, travel: travel) {
            rejected += 1
            return .rejected
        }
        if !exact.byTravel, stripRows == 0 || (offset ?? 0) > 0, let motion = borderMotion(prev, feats, candidate: offset, pending: pending, direction: direction) {
            switch motion {
            case .conflict:
                rejected += 1
                return .rejected
            case let .forward(start, tail, step):
                (top, bottom, offset) = (start, tail, step)
            }
        }
        guard let found = offset ?? emptyTableOffset(prev, feats, top: top, bottom: bottom) else {
            rejected += 1
            sameStepCount = 0
            return .rejected
        }
        if found == 0 { return .unchanged }
        let dy = refined(found, prev, feats, top: top, bottom: bottom)

        // 滚到一半才出现的固定栏。慢滚时可能只有几行对不上，仍在整行匹配的容差里。
        // 纯色底边没有纹理，不能据此缩小查找位移的范围。位移已知后，首对帧也要
        // 核对这段留白是否遮住了滚动正文，否则慢滚时会不断把空白接进长图。
        if rejected < 2 {
            let fixed = detectFixed(prev, feats, allowPlainBottom: true)
            if fixed.0 + fixed.1 <= H / 3, stripRows > 0, found != rowOffset { top = max(top, fixed.0) }
            if fixed.0 + fixed.1 <= H / 3 || (fixed.0 == top && fixed.1 < H / 3 && fixed.0 + fixed.1 <= H / 2) {
                bottom = max(bottom, fixed.1)
            }
        }
        // 滚动恰好一条记录时，空表格的横线在原处也完全相同。首对帧和中途新增的底栏
        // 都要有不随正文移动的证据，否则下一帧会把这部分真正滚动的内容排除在匹配区外。
        if bottom > fixedBottom {
            let extra = max(dy, H - bottom)..<(H - fixedBottom)
            if !extra.contains(where: { rowDiff(prev, $0, feats, $0 - dy) >= rowThreshold }) {
                bottom = fixedBottom
            }
        }

        let end = H - bottom
        // 吸底栏比之前高，说明上一段末尾这几行就是它（两帧里位置和内容都一样），撤下来从这一帧重新接。
        // 就算其实是普通内容，重新接上的也是同样的行
        let isFirst = stripRows == 0
        var revealed = 0, nextTail: Range<Int>?
        if !isFirst, fixedBottom == 0, bottom == 0 {
            revealed = revealedTail(prev, feats, top: top, dy: dy, pending: &nextTail)
            // 回填上一帧暂缓的部分时，中间已接好的行也会重新取样，必须逐行对齐。
            if let band = pendingTail, band.lowerBound >= top + dy, H - band.lowerBound <= stripRows,
               band.contains(where: { rowDiff(prev, $0, feats, $0) >= rowThreshold }),
               (band.lowerBound..<(H - revealed)).allSatisfy({ rowDiff(prev, $0, feats, $0 - dy) == 0 }) {
                revealed = H - band.lowerBound
            }
        }
        let baked = isFirst ? 0 : max(revealed, bottom - fixedBottom)
        let previousFooter = isFirst ? bottom : fixedBottom + baked
        let newRows = dy + previousFooter - bottom
        let add = min(newRows, heightLimit - totalHeight + previousFooter - bottom)
        guard add > 0, end >= newRows else {
            rejected += 1
            return .rejected
        }
        // 截到上限时只取新内容的开头，保持与上一段连续。
        let stripRect = CGRect(x: 0, y: end - newRows, width: frameWidth, height: add)
        guard let strip = frame.makeCGImage(in: stripRect) else { return .rejected }
        if bottom > 0 {
            guard let nextFooter = frame.makeCGImage(in: CGRect(x: 0, y: end, width: frameWidth, height: bottom))
            else { return .rejected }
            footer = nextFooter
        } else { footer = nil }
        sameStepCount = dy == lastStep && top == fixedTop && bottom == fixedBottom ? sameStepCount + 1 : 1
        lastStep = dy
        pendingTail = nextTail
        exactStreak = exact.unique == nil ? 0 : exactStreak + 1
        position += dy
        rejected = 0
        removeTail(baked)
        if isFirst { initialFooter = bottom }
        fixedTop = top
        fixedBottom = bottom
        strips.append(strip)
        stripRows += add
        looseStrips += 1
        if looseStrips == 24 {
            compactTail()
            looseStrips = 0
        }
        last = feats
        if recentFrames.count >= 32 { recentFrames.removeFirst() }
        recentFrames.append(fingerprint)
        return totalHeight == heightLimit ? .limitReached : .appended(add - revealed)
    }

    /// 首次拼接时，等色边栏可能把正文里的留白也算成固定内容。
    /// 用无误差的整段重叠交叉核对方向。只有唯一、分布足够广的正向位移才能补接。
    private enum BorderMotion {
        case conflict
        case forward(top: Int, bottom: Int, dy: Int)
    }

    private func borderMotion(_ a: Features, _ b: Features, candidate: Int?, pending: BorderStep?, direction: Direction) -> BorderMotion? {
        let h = a.rows
        func edge(_ y: Int) -> Bool {
            !a.detail[y] && !b.detail[y] && rowDiff(a, 0, a, y) == 0 && rowDiff(a, 0, b, y) == 0
        }
        guard h >= 64, edge(0), edge(h - 1) else { return nil }
        var top = 0, bottom = 0
        while top < h / 3, edge(top) { top += 1 }
        while bottom < h / 3, edge(h - bottom - 1) { bottom += 1 }
        let end = h - bottom, band = end - top
        guard top >= 2, bottom >= 2, top < h / 3, bottom < h / 3, band >= h / 2 else { return nil }

        // 如果任一帧的空白接着正文留白，边界可能只是两个段落之间的空隙。
        for row in [top, end - 1] {
            guard rowDiff(a, 0, a, row) > 4, rowDiff(a, 0, b, row) > 4 else { return nil }
        }
        // 纯色栏与正文间还可能有一层留白。仅用去掉共同留白后的内容判断是否有歧义。
        var start = top, stop = end
        if let candidate, candidate > 0 {
            while start < stop, !a.detail[start], !b.detail[start] { start += 1 }
            while start < stop, !a.detail[stop - 1], !b.detail[stop - 1] { stop -= 1 }
        }
        guard stop - start >= 24 else { return nil }
        let span = stop - start, limit = span * 3 / 4
        // 常规匹配允许重叠只有八分之一。也要在同一范围里排查竞争位移，
        // 否则快速滚动和回弹都可能被当成前进了若干条完全相同的记录。
        let search = min(span - 8, band - max(8, band / 8))
        var best: Int?, anchors: Int?
        var edgePeriod: Int?
        for dy in -search...search where dy != 0 {
            let indices = (start + max(0, -dy))..<(stop - max(0, dy))
            guard indices.allSatisfy({ rowDiff(a, $0 + dy, b, $0) == 0 }),
                  b.detail[indices].contains(true) else { continue }
            // 只有确实存在反向重叠时才采信回滚事件，不干预普通图像匹配。
            if dy < 0, direction == .backward { return .conflict }
            // 没有常规匹配时，远处的重叠也能否决补接，不能用它单独推断方向。
            if candidate == nil, abs(dy) > limit { return nil }
            if let edgePeriod, let candidate {
                // 同一段首尾重复可能在正反两端各命中一次；另有重复间距时仍拒绝。
                if dy != candidate, abs(dy - candidate) != edgePeriod { return .conflict }
                continue
            }
            if let candidate, candidate > 0, candidate != dy, anchors == nil {
                // 正反两个位移的间距达到整个正文高度时，单帧内根本看不到重复，
                // 此时即便每一行都只出现一次，也不能据此排除回滚。
                if dy < 0, candidate - dy >= span { return .conflict }
                // 两种位移都能对齐时，重叠区若只有重复行，就没有选择其中一种的依据。
                guard candidate < span else { return .conflict }
                let blocks = Features.blocks
                func row(_ y: Int) -> ArraySlice<Float> { a.values[(y * blocks)..<((y + 1) * blocks)] }
                var counts: [ArraySlice<Float>: Int] = [:]
                for y in start..<stop where a.detail[y] { counts[row(y), default: 0] += 1 }
                var unique = 0
                for y in start..<(stop - candidate) where b.detail[y] && rowDiff(a, y + candidate, b, y) == 0
                    && rowDiff(a, y, b, y) > 4 && counts[row(y + candidate)] == 1 {
                    unique += 1
                    if unique >= 12 { break }
                }
                // 反向重叠如果只来自两个边缘，仍可能是真的回滚。只有这些内容在
                // 正文中也多次出现时，才能凭唯一的中间行排除这个反向解。
                let reverseAmbiguous = dy < 0 && stripRows == 0 && indices.contains {
                    b.detail[$0] && (counts[row($0 + dy)] ?? 0) < 4
                }
                if unique == 0 || reverseAmbiguous {
                    // 正向滚轮能排除大幅回滚。没有方向时，周期本身也要有至少 1/8 屏
                    // 的重复内容可核实，否则连续回滚也可能被当成递增的小步前进。
                    guard direction == .forward || candidate - dy <= search,
                          candidate * 3 <= span, -dy * 2 > span,
                          (start..<(stop - candidate)).allSatisfy({ rowDiff(a, $0 + candidate, b, $0) == 0 })
                          else { return .conflict }
                    edgePeriod = candidate - dy
                    continue
                }
                // 已经拼接过的画面只排除无依据的歧义，不重新推断边栏和位移。
                if stripRows > 0 { return nil }
                anchors = unique
            }
            guard abs(dy) <= limit else { continue }
            if let previous = best {
                // 反向从大位移开始枚举，保留重叠最长的那个。
                if previous < 0, dy < 0 { best = dy; continue }
                if let candidate, candidate > 0, previous < 0, dy > 0 {
                    // 表格首尾可能重复，只有短短一截支持反向。若小步正向也通过了常规
                    // 匹配，且重叠正文中有足够多只出现一次的行，不能被两端的重复行否决。
                    if candidate == dy, dy * 3 <= span, -previous * 2 > span, (anchors ?? 0) >= 12 { return nil }
                    return .conflict
                }
                return nil
            }
            best = dy
        }
        if let edgePeriod, let candidate {
            // 周期画面的小步前进与大幅回滚可能逐像素相同。没有滚轮方向时，
            // 等连续三次位移都符合相同周期再补接，避免短暂的回滚误触发。
            if direction == .forward { return nil }
            var count = 1
            if let pending, pending.period == edgePeriod, candidate > pending.step { count += pending.count }
            if count >= 3 { return nil }
            pendingBorder = BorderStep(period: edgePeriod, step: candidate, count: count)
            return .conflict
        }
        guard let best else { return nil }
        if let candidate {
            guard best != candidate, candidate > 0, start < stop - candidate else { return nil }
            let indices = (start + max(0, -best))..<(stop - max(0, best))
            guard indices.filter({ b.detail[$0] && rowDiff(a, $0, b, $0) > 4 }).count >= 12,
                  (start..<(stop - candidate)).contains(where: { rowDiff(a, $0 + candidate, b, $0) > 4 }) else { return nil }
            return .conflict
        }
        guard best > 0, best <= band / 3 else { return nil }
        // 辅助匹配还须在接入的区域看到新内容，防止只移动了中间的控件而末尾仍是原文。
        let incoming = (end - best)..<end
        guard incoming.contains(where: { b.detail[$0] && rowDiff(a, $0, b, $0) > 4 }),
              !incoming.contains(where: { b.detail[$0] && rowDiff(a, $0, b, $0) == 0 }) else { return nil }
        let moving = (top..<(end - best)).filter { b.detail[$0] && rowDiff(a, $0, b, $0) > 4 }
        guard moving.count >= max(12, band / 8), let first = moving.first, let last = moving.last,
              (last - first) * 2 >= band - best else { return nil }
        let blocks = Features.blocks
        var wide = 0
        for x in 1..<(blocks - 1) where moving.contains(where: { abs(a.values[$0 * blocks + x] - b.values[$0 * blocks + x]) > 6 }) {
            wide += 1
        }
        guard wide >= blocks / 2 else { return nil }
        return .forward(top: top, bottom: bottom, dy: best)
    }

    /// 只出现了一帧的纯色底条：前一帧新接上的末尾可能被遮住。必须有紧邻底条的整段
    /// 正文随位移准确对齐，且同位置在新帧里已经露出，才用刚露出的内容替换那几行。
    private func revealedTail(_ prev: Features, _ cur: Features, top: Int, dy: Int, pending: inout Range<Int>?) -> Int {
        let h = prev.rows
        guard dy <= h / 3, !prev.detail[h - 1] else { return 0 }
        var tail = 0
        while tail < h / 3, !prev.detail[h - 1 - tail], rowDiff(prev, h - 1 - tail, prev, h - 1) == 0 {
            tail += 1
        }
        let end = h - dy - tail, replace = min(tail, lastStep)
        guard tail >= 2, tail < h / 3, end >= top + 24, replace > 0,
              ((end - 24)..<end).allSatisfy({ rowDiff(prev, $0 + dy, cur, $0) < rowThreshold }) else { return 0 }
        // 只看新出现的笔画。悬浮按钮在上一帧的相同屏幕坐标上也存在，
        // 真正被临时底栏遮住的文字即使只有一列，也可以从逐点亮度变化中确认。
        let count = cur.samples.count / h
        let band = (h - dy - replace)..<(h - dy)
        var moving = 0, stationary = 0, left = count, right = -1
        for y in band where cur.detail[y] && rowDiff(prev, y + dy, cur, y) >= rowThreshold {
            for i in (y * count)..<((y + 1) * count) {
                let value = Int(cur.samples[i])
                let contrast = abs(value - Int(prev.samples[i + dy * count]))
                guard contrast > 6 else { continue }
                left = min(left, i % count)
                right = max(right, i % count)
                if abs(value - Int(prev.samples[i])) > 6 { moving += contrast * contrast }
                else { stationary += contrast * contrast }
            }
        }
        guard moving > stationary else { return 0 }
        // 滚动到一定位置才出现的悬浮按钮没有上一帧可供比对。
        // 只有局部变化且上下仍是原来的留白时，先保留已有像素。
        if (right - left + 1) * 4 <= count,
           rowDiff(prev, band.lowerBound + dy, cur, band.lowerBound) == 0,
           rowDiff(prev, band.upperBound - 1 + dy, cur, band.upperBound - 1) == 0 {
            pending = band
            return 0
        }
        return replace
    }

    /// 撤下已经拼好的最后几行
    private func removeTail(_ rows: Int) {
        guard rows > 0 else { return }
        var rows = rows
        while rows > 0, let last = strips.popLast() {
            looseStrips = max(0, looseStrips - 1)
            stripRows -= min(rows, last.height)
            if last.height > rows, let kept = last.cropping(to: CGRect(x: 0, y: 0, width: last.width, height: last.height - rows)) {
                strips.append(kept)
                looseStrips += 1
            }
            rows -= min(rows, last.height)
        }
        // 首帧之后的都撤完了还不够，首帧也少取几行
        if rows > 0 { initialFooter += rows; (thumbs, thumbRows) = ([], 0) }
        while thumbRows > stripRows, thumbs.count > 1 { thumbRows -= thumbs.removeLast().rows }
    }

    private func compactTail() {
        let tail = strips.suffix(looseStrips)
        var y = tail.reduce(0) { $0 + $1.height }
        guard y * frameWidth < 16_000_000, let ctx = canvas(frameWidth, y) else { return }
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        for image in tail {
            y -= image.height
            ctx.draw(image, in: CGRect(x: 0, y: y, width: frameWidth, height: image.height))
        }
        if let image = ctx.makeImage() { strips.replaceSubrange(tail.indices, with: [image]) }
    }

    // MARK: - 合成

    /// 与首帧同一色彩空间的画布；有的显示器色彩空间不能直接画，改用 sRGB
    private func canvas(_ width: Int, _ height: Int) -> CGContext? {
        head?.colorSpace.flatMap { CGImage.bitmap(width, height, $0) } ?? CGImage.bitmap(width, height, CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    /// 首帧去掉吸底的部分
    private var top: CGImage? { stripRows == 0 ? head : head?.cropping(to: CGRect(x: 0, y: 0, width: frameWidth, height: frameHeight - initialFooter)) }

    /// 合成完整长图；scale < 1 时缩小。transposed 时沿对角线翻转着画，横向长图不用先拼好再转，少占几份整图的内存
    public func compose(scale: CGFloat = 1, transposed: Bool = false) -> CGImage? {
        guard let top else { return nil }
        let pieces = stripRows == 0 ? [top] : [top] + strips + [footer].compactMap { $0 }
        return render(pieces.map { ($0, $0.height) }, width: max(1, Int((CGFloat(frameWidth) * scale).rounded())), height: max(1, Int((CGFloat(totalHeight) * scale).rounded())),
                      smooth: scale < 1, transposed: transposed)
    }

    /// 从上到下画各段；rows 为它对应的原图行数
    private func render(_ pieces: [(image: CGImage, rows: Int)], width: Int, height: Int, smooth: Bool, transposed: Bool = false) -> CGImage? {
        guard let ctx = transposed ? canvas(height, width) : canvas(width, height) else { return nil }
        ctx.interpolationQuality = smooth ? .medium : .none
        if transposed { ctx.concatenate(CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: CGFloat(height), ty: CGFloat(width))) }
        // 从顶部累计源图行数，共享取整后的目标边界，避免相邻条带各自覆盖半个像素。
        let total = pieces.reduce(0) { $0 + $1.rows }
        var sourceEnd = 0
        var targetEnd = 0
        for (image, rows) in pieces {
            sourceEnd += rows
            let start = targetEnd
            targetEnd = (sourceEnd * height + total / 2) / total
            guard targetEnd > start else { continue }
            ctx.draw(image, in: CGRect(x: 0, y: height - targetEnd, width: width, height: targetEnd - start))
        }
        return ctx.makeImage()
    }

    /// 已经接好的部分缩小后的样子，依次为首帧和之后各段
    private var thumbs: [(image: CGImage, rows: Int)] = []
    private var thumbScale: CGFloat = 0
    /// thumbs 盖到了第几行新内容
    private var thumbRows = 0

    /// 实时预览。接好的内容不会再变，缩小一次就留着，之后只处理新接上的，图再长也不会越来越慢。
    public func preview(scale: CGFloat, maxHeight: CGFloat, transposed: Bool = false) -> CGImage? {
        guard let top else { return nil }
        let fit = min(scale, maxHeight / CGFloat(totalHeight))
        guard scale < 1, stripRows > 0 else { return compose(scale: fit, transposed: transposed) }
        let width = max(1, Int((CGFloat(frameWidth) * scale).rounded()))
        func shrink(_ pieces: [CGImage]) -> Bool {
            let rows = pieces.reduce(0) { $0 + $1.height }
            guard rows > 0, let image = render(pieces.map { ($0, $0.height) }, width: width, height: max(1, Int((CGFloat(rows) * scale).rounded(.up))), smooth: true) else { return false }
            thumbs.append((image, rows))
            return true
        }
        if thumbScale != scale || thumbs.isEmpty {
            (thumbs, thumbRows, thumbScale) = ([], 0, scale)
            guard shrink([top]) else { return compose(scale: fit, transposed: transposed) }
        }
        var row = 0, fresh: [CGImage] = []
        for strip in strips {
            defer { row += strip.height }
            guard row + strip.height > thumbRows else { continue }
            let done = max(0, thumbRows - row)   // 几条合并成一条后，前面一截可能已经缩过
            guard let part = done == 0 ? strip : strip.cropping(to: CGRect(x: 0, y: done, width: strip.width, height: strip.height - done)) else { return compose(scale: fit, transposed: transposed) }
            fresh.append(part)
        }
        if !fresh.isEmpty {
            guard shrink(fresh) else { return compose(scale: fit, transposed: transposed) }
            thumbRows = stripRows
        }
        return render(thumbs + [footer].compactMap { $0.map { ($0, $0.height) } }, width: max(1, Int((CGFloat(frameWidth) * fit).rounded())),
                      height: max(1, Int((CGFloat(totalHeight) * fit).rounded())), smooth: true, transposed: transposed)
    }

    // MARK: - 逐行原样对照

    /// 滚动只是把每一行像素原样搬到别处。能让重叠部分几乎每一行都原样对上的位移只有一个时，它就是答案，不必再估计。
    private struct ExactMatch {
        /// 唯一的位移，负数是往回滚；没有或者有好几个都说得通时为 nil
        var unique: Int?
        /// 原样对上的比例
        var rate = 0.0
        /// 好几个位移都一行不差，靠滚动距离挑出来的
        var byTravel = false
        /// 知道大概滚了多远，仍有好几个位移一行不差。滚动停下来后距离会变准，等那时再接
        var isUndecided = false
        /// 比较时用上了整行，没有停在原处的侧栏
        var isWholeRow = false
        /// 参与比较的列；停在原处的（侧栏、悬浮控件）和最外侧的（可能有滚动条）不算
        var columns = [Float](repeating: 0, count: Features.blocks)
    }

    private func exactMatch(_ prev: Features, _ cur: Features, top: Int, bottom: Int, travel: ClosedRange<Int>?) -> ExactMatch {
        let blocks = Features.blocks, start = top, end = prev.rows - bottom, band = end - start
        var match = ExactMatch()
        guard band >= 24 else { return match }
        for x in 1..<(blocks - 1) where (start..<end).contains(where: { abs(prev.values[$0 * blocks + x] - cur.values[$0 * blocks + x]) > 0.02 }) { match.columns[x] = 1 }
        let used = Int(match.columns.reduce(0, +))
        guard used >= 1 else { return match }
        match.isWholeRow = used == blocks - 2
        let reach = band - max(8, band / 8)
        // 横线到处都一样，只有知道大概滚了多远时才能拿来核对
        var a = prev, b = cur
        let ink = travel == nil ? nil : (a.structure, b.structure)
        var found: [(dy: Int, rate: Double, rows: Int)] = []
        for dy in -reach...reach {
            if let (rate, rows) = sameRows(prev, cur, dy: dy, from: start, to: end, columns: match.columns, ink: ink, giveUp: 0.15) { found.append((dy, rate, rows)) }
        }
        guard let best = found.max(by: { $0.rate < $1.rate }) else { return match }
        // 原处几乎没变，只是光标在闪、数字在跳，不算滚动
        if found.contains(where: { $0.dy == 0 && $0.rate > 0.99 }) { return match }
        // 空表格这类每一行都一样的内容，好几个位移都一行不差，由滚动距离来挑；仍然不止一个就不挑
        if let travel {
            let fitting = found.filter { travel.contains($0.dy) && $0.rate > 0.99 }
            // 可能滚得更远，那里的重叠少得没法核对，就不能说只有这一个
            let far = max(start, end - max(0, travel.upperBound))
            let isCovered = (start..<far).reduce(0) { $0 + (b.structure[$1] ? 1 : 0) } >= 12
            if fitting.count >= 1, !isCovered { match.isUndecided = true; return match }
            if fitting.count == 1, fitting[0].dy != 0 {
                (match.unique, match.rate, match.byTravel) = (fitting[0].dy, fitting[0].rate, true)
                return match
            }
            if fitting.count > 1 { match.isUndecided = true; return match }
        }
        // 相似的表格、表单错开一组也有九成多对得上，要明显好过其他所有位移才算
        guard best.dy != 0,
              !found.contains(where: { $0.dy != best.dy && $0.rate > best.rate - max(0.02, 6 / Double(best.rows)) }) else { return match }
        // 对上的内容在上一帧里要有足够多只出现一次的段落。每一条都重复出现的列表，滚过整整一轮后画面也完全一样。
        // 单独一行的样式太少（日志里只有几个数字不同），连着看 16 行，大约是一行小字
        let columns = (0..<blocks).filter { match.columns[$0] > 0 }, size = 16
        func passage(_ y: Int) -> Int {
            var hasher = Hasher()
            for i in y..<(y + size) { for x in columns { hasher.combine(prev.values[i * blocks + x]) } }
            return hasher.finalize()
        }
        let inked = (start..<(end - size)).filter { prev.detail[$0] }, passages = inked.map(passage)
        let seen = Dictionary(passages.map { ($0, 1) }, uniquingKeysWith: +)
        let first = start + max(0, best.dy), overlap = first..<max(first, end + min(0, best.dy) - size)
        let single = zip(inked, passages).reduce(0) { $0 + (overlap.contains($1.0) && seen[$1.1] == 1 ? 1 : 0) }
        guard single >= 8 else { return match }
        match.unique = best.dy
        match.rate = best.rate
        return match
    }

    /// 当前帧第 i 行与上一帧第 i+dy 行原样相同的比例，只看有内容的行。对不上的超过 giveUp 就提前结束；内容太少时没有结论
    private func sameRows(_ prev: Features, _ cur: Features, dy: Int, from start: Int, to end: Int, columns: [Float], ink: (prev: [Bool], cur: [Bool])? = nil, giveUp: Double = 1) -> (rate: Double, rows: Int)? {
        let blocks = Features.blocks, first = start + max(0, -dy), last = end - max(0, dy)
        guard first < last else { return nil }
        let allowed = Int(Double(last - first) * giveUp)
        let ink2 = ink?.cur
        var rows = 0, different = 0
        let finished = prev.values.withUnsafeBytes { a in cur.values.withUnsafeBytes { b in columns.withUnsafeBytes { mask in
            (ink?.prev ?? prev.detail).withUnsafeBufferPointer { ink in (ink2 ?? cur.detail).withUnsafeBufferPointer { ink2 in
                var i = first
                while i < last {
                    if ink2[i] || ink[i + dy] {
                        rows += 1
                        var worst = SIMD8<Float>.zero, k = 0
                        while k < blocks {
                            let x = a.loadUnaligned(fromByteOffset: ((i + dy) * blocks + k) * 4, as: SIMD8<Float>.self)
                            let y = b.loadUnaligned(fromByteOffset: (i * blocks + k) * 4, as: SIMD8<Float>.self)
                            let d = (x - y) * mask.loadUnaligned(fromByteOffset: k * 4, as: SIMD8<Float>.self)
                            worst += d * d
                            k += 8
                        }
                        if worst.max() > 0.0004 {
                            different += 1
                            if different > allowed { return false }
                        }
                    }
                    i += 1
                }
                return true
            } }
        } } }
        guard finished, rows >= 12 else { return nil }
        let rate = 1 - Double(different) / Double(rows)
        return rate >= 1 - giveUp ? (rate, rows) : nil
    }

    /// 滚过头之后碰上相似的内容，接上就会悄悄少掉中间一大段。拿不准时不接，等用户滚回来
    private func isPlausible(_ dy: Int, exact: ExactMatch, _ prev: Features, _ cur: Features, top: Int, bottom: Int, travel: ClosedRange<Int>?) -> Bool {
        if exact.unique == dy, exact.rate > 0.99 { return true }   // 画面一行不差，可能是滚到头了，或者改用了键盘
        if let travel { return travel.contains(dy) }
        // 前面几帧都能逐行原样对上，说明这一页没有动画和重新渲染，现在却大半对不上
        if exact.unique == nil, exactStreak >= 2, let same = sameRows(prev, cur, dy: dy, from: top, to: prev.rows - bottom, columns: exact.columns), same.rate < 0.5 { return false }
        return true
    }

    // MARK: - 特征与匹配

    static func extract(_ frame: StitchFrame, detailThreshold: Float) -> Features {
        if let frame = frame as? TransposedFrame { return extract(columnsOf: frame.source, detailThreshold: detailThreshold) }
        let W = frame.width, H = frame.height
        let B = Features.blocks
        var values = [Float](repeating: 0, count: H * B)
        var detail = [Bool](repeating: false, count: H)
        let (step, columns, counts) = sampling(W)
        let (stride, count) = probeSampling(columns.count)
        var probes = [UInt8](repeating: 0, count: H * count)
        frame.withBGRA { base, bpr in
            values.withUnsafeMutableBufferPointer { values in columns.withUnsafeBufferPointer { columns in
                for y in 0..<H {
                    let row = base + y * bpr, out = values.baseAddress! + y * B
                    var prevL: Int = -1
                    var edge = 0
                    var samples = 0
                    var next = 0, probe = y * count
                    var x = 0
                    while x < W {
                        let l = luma(row + x * 4)
                        if samples == next {
                            probes[probe] = UInt8(l)
                            probe += 1
                            next += stride
                        }
                        out[columns[samples]] += Float(l)
                        if prevL >= 0 { edge += abs(l - prevL) }
                        prevL = l
                        samples += 1
                        x += step
                    }
                    for b in 0..<B {
                        if counts[b] > 0 { out[b] /= counts[b] }
                    }
                    detail[y] = samples > 1 && Float(edge) / Float(samples - 1) > detailThreshold
                }
            } }
        }
        return Features(rows: H, values: values, detail: detail, samples: probes)
    }

    @inline(__always)
    private static func luma(_ p: UnsafePointer<UInt8>) -> Int { (Int(p[2]) * 77 + Int(p[1]) * 150 + Int(p[0]) * 29) >> 8 }

    /// 复用已计算的亮度，每行最多额外保留 256 字节，横向和纵向采用相同的采样间隔。
    private static func probeSampling(_ samples: Int) -> (stride: Int, count: Int) {
        let stride = max(1, (samples + 255) / 256)
        return (stride, (samples + stride - 1) / stride)
    }

    /// 一行里隔几个像素取一点，各点归到哪个列块，每个列块有几点
    private static func sampling(_ width: Int) -> (step: Int, columns: [Int], counts: [Float]) {
        let step = width > 800 ? 3 : 2
        let columns = (0..<(width + step - 1) / step).map { $0 * step * Features.blocks / width }
        var counts = [Float](repeating: 0, count: Features.blocks)
        for column in columns { counts[column] += 1 }
        return (step, columns, counts)
    }

    /// 翻转后的帧的特征。翻转后的一行是原图的一列，按原图逐行读，不用先翻转整帧；取的点和结果都与翻转后再算相同
    private static func extract(columnsOf source: StitchFrame, detailThreshold: Float) -> Features {
        let W = source.height, H = source.width, B = Features.blocks
        var values = [Float](repeating: 0, count: H * B)
        let (step, columns, counts) = sampling(W)
        let (stride, count) = probeSampling(columns.count)
        var probes = [UInt8](repeating: 0, count: H * count)
        var previous = [Int](repeating: 0, count: H), edges = previous, sums = [Float](repeating: 0, count: H)
        source.withBGRA { base, bpr in
            values.withUnsafeMutableBufferPointer { values in previous.withUnsafeMutableBufferPointer { previous in
                edges.withUnsafeMutableBufferPointer { edges in sums.withUnsafeMutableBufferPointer { sums in
                    for (sample, block) in columns.enumerated() {
                        let row = base + sample * step * bpr
                        let probe = sample.isMultiple(of: stride) ? sample / stride : nil
                        for y in 0..<H {
                            let l = luma(row + y * 4)
                            if let probe { probes[y * count + probe] = UInt8(l) }
                            sums[y] += Float(l)
                            if sample > 0 { edges[y] += abs(l - previous[y]) }
                            previous[y] = l
                        }
                        guard sample == columns.count - 1 || columns[sample + 1] != block else { continue }
                        for y in 0..<H {
                            values[y * B + block] = sums[y] / counts[block]
                            sums[y] = 0
                        }
                    }
                } }
            } }
        }
        return Features(rows: H, values: values, detail: edges.map { columns.count > 1 && Float($0) / Float(columns.count - 1) > detailThreshold }, samples: probes)
    }

    @inline(__always)
    func rowDiff(_ a: Features, _ ia: Int, _ b: Features, _ ib: Int) -> Float {
        let B = Features.blocks
        var sum = SIMD8<Float>.zero
        a.values.withUnsafeBytes { av in
            b.values.withUnsafeBytes { bv in
                for k in stride(from: 0, to: B, by: 8) {
                    let x = av.loadUnaligned(fromByteOffset: (ia * B + k) * 4, as: SIMD8<Float>.self)
                    let y = bv.loadUnaligned(fromByteOffset: (ib * B + k) * 4, as: SIMD8<Float>.self)
                    let d = x - y
                    sum += d.replacing(with: -d, where: d .< .zero)
                }
            }
        }
        return sum.sum() / Float(B)
    }

    /// 首尾连续相同且含内容的行 → 吸顶 / 吸底区域
    func detectFixed(_ a: Features, _ b: Features, allowPlainBottom: Bool = false) -> (Int, Int) {
        let H = a.rows
        let cap = H / 3
        // 宽表单只动了一个字或计数器时，整行平均亮度差很小。不能把这段正文当成固定栏。
        func unchanged(_ y: Int) -> Bool {
            guard rowDiff(a, y, b, y) < rowThreshold else { return false }
            let start = y * Features.blocks
            for i in (start + 1)..<(start + Features.blocks - 1) {
                if abs(a.values[i] - b.values[i]) > 4 { return false }
            }
            return true
        }
        var top = 0, topInfo = false
        while top < cap, unchanged(top) {
            if a.detail[top] { topInfo = true }
            top += 1
        }
        var bottom = 0, bottomInfo = false
        while bottom < cap, unchanged(H - 1 - bottom) {
            let y = H - 1 - bottom
            // 带横向分隔线的纯色底栏每行都没有左右亮度差，栏内的上下亮度差也能作证。
            if a.detail[y] || (bottom > 0 && rowDiff(a, y, a, y + 1) > 4) { bottomInfo = true }
            bottom += 1
        }
        return (topInfo ? top : 0, bottomInfo || allowPlainBottom ? bottom : 0)
    }

    /// 匀速滚入空表格时，最后一条记录刚移出，重叠区可能只剩横线和不到三行文字。
    /// 仅在连续三次步长相同、重叠区每一块都完全吻合、且有连续等距横线时才继续。
    private func emptyTableOffset(_ prev: Features, _ cur: Features, top: Int, bottom: Int) -> Int? {
        let step = lastStep
        guard sameStepCount >= 3, top == 0, bottom == 0, fixedTop == 0, fixedBottom == 0,
              step >= 8, step * 4 <= prev.rows,
              prev.detail.prefix(step).contains(true),
              prev.detail.dropFirst(step).filter({ $0 }).count < 3 else { return nil }
        let cells = step * Features.blocks
        guard prev.values.dropFirst(cells).elementsEqual(cur.values.dropLast(cells)) else { return nil }
        // 首条横线及其后至少两条都要对上。纯空白不能提供位移依据。
        let end = prev.rows - step
        guard let edge = (1...step).first(where: { rowDiff(cur, $0 - 1, cur, $0) > 4 }),
              edge + 2 * step < end else { return nil }
        for y in stride(from: edge + step, to: end, by: step) {
            guard rowDiff(cur, y - 1, cur, y) > 4, rowDiff(cur, y, cur, edge) < rowThreshold else { return nil }
        }
        return step
    }

    /// 在中间带内寻找位移 dy：当前帧第 i 行 ↔ 上一帧第 i+dy 行
    func findOffset(_ prev: Features, _ cur: Features, top: Int, bottom: Int) -> Int? {
        let start = top, end = prev.rows - bottom
        let band = end - start
        guard band >= 24 else { return nil }
        let minOverlap = max(8, band / 8)
        // 选择不匹配行最少的位移；相同时取匹配到的“有内容行”最多者
        var best: (dy: Int, mis: Int, score: Int)? = nil
        var ambiguous: [Int] = []
        var exactMatches = 0

        for dy in 0...(band - minOverlap) {
            let overlap = band - dy
            var allowed = max(2, overlap / 50)
            if let b = best, b.mis < allowed { allowed = b.mis }
            var mismatched = 0, score = 0
            // Sample every fourth row first. Discard a candidate only when its full
            // mismatch budget is exhausted, preserving exact offsets for fine text.
            for phase in 0..<4 {
                var i = start + phase
                while i < end - dy {
                    let j = i + dy
                    if rowDiff(prev, j, cur, i) < rowThreshold {
                        if prev.detail[j] { score += 1 }
                    } else {
                        mismatched += 1
                        if mismatched > allowed { break }
                    }
                    i += 4
                }
                if mismatched > allowed { break }
            }
            guard mismatched <= allowed else { continue }
            if score == 0 {
                if mismatched == 0 { ambiguous.append(dy) }
            } else if score >= 3 {
                if mismatched == 0 { exactMatches += 1 }
                if let b = best, (mismatched > b.mis || (mismatched == b.mis && score <= b.score)) { continue }
                if dy > 0, conflicts(prev, cur, dy: dy, from: start, to: end - dy) { continue }
                best = (dy, mismatched, score)
            }
        }

        if let best {
            // 完全等距的重复行可能有多个零误差解。若反向更短且也完全匹配，不能把回弹接成下一组。
            if exactMatches > 1, best.dy > 1 {
                for back in 1..<best.dy {
                    if (start..<(end - back)).allSatisfy({ rowDiff(prev, $0, cur, $0 + back) < rowThreshold }) {
                        return nil
                    }
                }
            }
            return best.dy
        }
        // 重叠区全是空白：若当前帧带有新内容，取最小可行位移（压缩空白）
        if let dmin = ambiguous.first(where: { $0 > 0 }) {
            var curHasContent = false
            for i in start..<end where cur.detail[i] { curHasContent = true; break }
            if curHasContent { return dmin }
        }
        if ambiguous.first == 0 { return 0 }
        return nil
    }

    /// 渐变和照片上下错开一两行，每行的平均亮度差不了多少，都在匹配阈值以内，重叠多一行的错误位移反而占优，接缝处会少几行。
    /// 真正的位移上每一行都是原样照搬的，所以在附近逐步挪动，几乎处处更吻合才挪；挪完要几乎每一行都对得上才采用，否则维持原来的位移。
    private func refined(_ found: Int, _ prev: Features, _ cur: Features, top: Int, bottom: Int) -> Int {
        let end = prev.rows - bottom, blocks = Features.blocks
        /// 当前帧第 y 行与上一帧第 y+dy 行的差。停在原处没动的列（固定侧栏、按钮）不算，它们总是位移越小越吻合
        func difference(_ y: Int, _ dy: Int) -> Float {
            var sum: Float = 0
            for i in (y * blocks)..<((y + 1) * blocks) where abs(cur.values[i] - prev.values[i]) > 0.01 { sum += abs(cur.values[i] - prev.values[i + dy * blocks]) }
            return sum / Float(blocks)
        }
        func isBetter(_ next: Int, than now: Int) -> Bool {
            guard next > 0, end - max(next, now) - top >= 24 else { return false }
            var better = 0, worse = 0
            for y in top..<(end - max(next, now)) {
                let gain = difference(y, now) - difference(y, next)
                if gain > 0.05 { better += 1 } else if gain < -0.05 { worse += 1 }
            }
            return better >= 8 && worse * 10 <= better
        }
        guard (top..<(end - found)).contains(where: { difference($0, found) > 0.05 }) else { return found }
        var dy = found
        for _ in 0..<8 {
            // 渐变里的抖动纹每隔几行重复，只看相邻一两行会停在半路
            guard let next = (1...12).lazy.flatMap({ [dy + $0, dy - $0] }).first(where: { isBetter($0, than: dy) }) else { break }
            dy = next
        }
        guard dy != found else { return found }
        let rows = top..<(end - dy)
        guard rows.filter({ difference($0, dy) > 0.05 }).count * 10 <= rows.count else { return found }
        // 正文稀疏时整行的票数由别的内容决定，比如正在移动的侧栏。只要有一块原来原样吻合、换过去就对不上，原来的位移就是对的
        let broken = ((top * blocks)..<((end - max(dy, found)) * blocks)).contains {
            abs(cur.values[$0] - prev.values[$0 + found * blocks]) < 0.05 && abs(cur.values[$0] - prev.values[$0 + dy * blocks]) > 1
        }
        return broken ? found : dy
    }

    /// 表格各行往往只差编号、金额几个字，整行平均后看不出来。逐块再看一遍：对不上、又不是停在原处不动的内容，
    /// 超过一成半的行都有就不是同一段。正确的位移上几乎没有这样的行。
    private func conflicts(_ prev: Features, _ cur: Features, dy: Int, from start: Int, to end: Int, alternative: Int? = nil) -> Bool {
        let blocks = Features.blocks
        let a = prev.values, b = cur.values
        var rows = 0, strange = 0
        for i in start..<end where cur.detail[i] || prev.detail[i + dy] {
            rows += 1
            // 略去最外侧列块，避免滚动条影响判断
            for x in 1..<(blocks - 1) {
                let value = b[i * blocks + x]
                guard abs(value - a[(i + dy) * blocks + x]) > 6, abs(value - a[i * blocks + x]) > 6 else { continue }
                // 比较两个候选时，变色标记等局部动画可能两边都对不上，不能算作支持短位移的证据。
                if let alternative, abs(value - a[(i + alternative) * blocks + x]) > 6 { continue }
                strange += 1
                break
            }
        }
        return strange > 6 && strange * 100 > rows * 15
    }

    /// 选区内含固定侧栏、悬浮控件或滚动条时，整行不一定能对齐。
    /// 只用在原位置发生变化、且上下有亮度细节的列块独立核对位移。
    private func contentOffset(_ prev: Features, _ cur: Features, top: Int, bottom: Int, rowOffset: Int?) -> Int? {
        let blocks = Features.blocks
        let end = cur.rows - bottom
        let band = end - top
        guard band >= 24 else { return nil }
        let a = prev.values, b = cur.values
        let radius = 2 * blocks
        var changed = [Int]()
        for y in (top + 2)..<(end - 2) {
            // 略去最外侧列块，避免滚动条本身提供位移。
            for x in 1..<(blocks - 1) {
                let i = y * blocks + x
                guard abs(b[i] - a[i]) >= 4,
                      max(abs(b[i] - b[i - radius]), abs(b[i] - b[i + radius])) >= 4 else { continue }
                changed.append(i)
            }
        }
        guard changed.count >= 12 else { return nil }
        // 分段取样限制大选区的搜索成本。段内错开位置，避免等距采样总落在同一列。
        let count = min(192, changed.count)
        let probes = (0..<count).map { k in
            let start = k * changed.count / count
            let end = (k + 1) * changed.count / count
            return changed[start + k % (end - start)]
        }
        // 反向也参与比较，防止回滚时拼上重复内容。
        let maxShift = band - max(8, band / 8)
        var bestShift = 0, bestCount = 0
        var preciseShift = 0, preciseCount = 0
        var rates = [(dy: Int, matches: Int, available: Int)]()
        /// 能取到样本的范围
        func span(_ dy: Int) -> (lo: Int, hi: Int) { ((top + 2 + max(0, -dy)) * blocks, (end - 2 - max(0, dy)) * blocks) }
        func agrees(_ i: Int, _ dy: Int) -> Bool {
            let j = i + dy * blocks
            return abs(b[i] - a[j]) <= 2 && abs(b[i - radius] - a[j - radius]) <= 2 && abs(b[i + radius] - a[j + radius]) <= 2
        }
        for dy in -maxShift...maxShift where dy != 0 {
            let (lo, hi) = span(dy)
            var available = 0, matches = 0, columns: UInt32 = 0
            var first = end, last = top
            for i in probes {
                if i < lo { continue }
                if i >= hi { break }
                available += 1
                guard agrees(i, dy) else { continue }
                matches += 1
                columns |= 1 << (i % blocks)
                first = min(first, i / blocks)
                last = i / blocks
            }
            if available >= 12 { rates.append((dy, matches, available)) }
            // 至少六成样本同向移动，且分布在多列、跨越重叠画面的 1/5。
            // 按整帧计算跨度，避免局部动画两端的静止背景被误当成吸顶和吸底栏。
            // 正文可能只有一行或一列。整行也对得上且样本全匹配时，至少一个方向要有足够的跨度。
            let corroborated = dy == rowOffset && matches == available
            let wide = columns.nonzeroBitCount >= 3, tall = last - first >= (cur.rows - abs(dy)) / 5
            guard matches >= 12, matches * 5 >= available * 3,
                  (wide && tall) || (corroborated && (wide || tall)) else { continue }
            if matches > bestCount { bestShift = dy; bestCount = matches }
            if matches > preciseCount, matches * 100 >= available * 98 {
                preciseShift = dy
                preciseCount = matches
            }
        }
        // 两组表单相隔一个固定距离。反向错开一组可能重叠更长、匹配点更多，
        // 却对不上标题和编号。优先采用几乎全对且有足够样本的位移，保留其方向。
        if preciseCount >= 24, preciseCount * 3 >= bestCount {
            // 新底栏遮住部分正文时，错开数条记录的远处候选可能恰好避过不同的编号。
            // 它若要替换匹配点更多的短位移，先用整个重叠区核对，冲突时等下一帧。
            if bestShift > 0, preciseShift > bestShift,
               conflicts(prev, cur, dy: preciseShift, from: top, to: end - preciseShift, alternative: bestShift) { return nil }
            bestShift = preciseShift
        }
        guard bestShift > 0, let best = rates.first(where: { $0.dy == bestShift }) else { return nil }
        // 表格里每行都有相同的字，错开整数行也有六到九成对得上，要再看几样，都不满足就不拼，由用户滚回去重接：
        // 几乎全对得上；明显好过别的位移；或者对不上的集中在一处（动画、视频），别处连着一大片都对得上。
        // 重叠很少、样本不够时，要好过别的位移更多才算。界限取自文章、表格、日志配上侧栏、滚动条、动画的合成页面。
        let rate = Double(best.matches) / Double(best.available)
        let other = rates.filter { abs($0.dy - bestShift) > 3 && $0.available * 3 >= best.available }.map { Double($0.matches) / Double($0.available) }.max() ?? 0
        if other >= 0.95, rate < other { return nil }
        if rate >= 0.94 || rate - other >= (best.available < 64 ? 0.4 : 0.12) { return bestShift }
        let (lo, hi) = span(bestShift)
        var run = 0, longest = 0
        for i in probes where i >= lo && i < hi {
            run = agrees(i, bestShift) ? run + 1 : 0
            longest = max(longest, run)
        }
        return longest >= 24 && longest * 5 >= best.available ? bestShift : nil
    }
}

// MARK: - 帧来源实现

/// 实际采集：ScreenCaptureKit 输出的 BGRA CVPixelBuffer
public struct PixelBufferFrame: StitchFrame {
    public let buffer: CVPixelBuffer
    let makeImage: (CVPixelBuffer) -> CGImage?

    /// 不是 BGRA，或者读不到像素时返回 nil
    public init?(buffer: CVPixelBuffer, makeImage: @escaping (CVPixelBuffer) -> CGImage?) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetBaseAddress(buffer) != nil else { return nil }
        self.buffer = buffer
        self.makeImage = makeImage
    }

    public var width: Int { CVPixelBufferGetWidth(buffer) }
    public var height: Int { CVPixelBufferGetHeight(buffer) }

    public func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        return body(UnsafePointer(base), CVPixelBufferGetBytesPerRow(buffer))
    }

    public func makeCGImage() -> CGImage? { makeImage(buffer) }

    public func makeCGImage(in rect: CGRect) -> CGImage? {
        guard rect == rect.integral, !rect.isEmpty,
              CGRect(x: 0, y: 0, width: width, height: height).contains(rect),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        let w = Int(rect.width), h = Int(rect.height)
        let space = CVImageBufferGetColorSpace(buffer)?.takeUnretainedValue() ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: info), let dest = ctx.data else { return nil }
        withBGRA { src, stride in
            for row in 0..<h {
                let source = src + (Int(rect.minY) + row) * stride + Int(rect.minX) * 4
                memcpy(dest + row * ctx.bytesPerRow, source, w * 4)
            }
        }
        return ctx.makeImage()
    }
}

/// 沿对角线翻转的帧：左右滚动变成上下滚动，可以用同一套拼接。只翻转真正要取的那一条，不翻转整帧
public struct TransposedFrame: StitchFrame {
    public let width: Int
    public let height: Int
    let source: StitchFrame
    private let space: CGColorSpace

    public init(_ frame: StitchFrame, colorSpace: CGColorSpace? = nil) {
        width = frame.height
        height = frame.width
        source = frame
        space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
    }

    /// 把 w × h 的画面翻转成 h × w。分块处理，避免逐列跳读内存
    static func transpose(_ source: UnsafeRawPointer, stride: Int, width w: Int, height h: Int, to target: UnsafeMutableRawPointer, stride targetStride: Int) {
        let block = 32
        for top in Swift.stride(from: 0, to: h, by: block) {
            for left in Swift.stride(from: 0, to: w, by: block) {
                for y in top..<min(top + block, h) {
                    let row = (source + y * stride).assumingMemoryBound(to: UInt32.self)
                    for x in left..<min(left + block, w) { (target + x * targetStride).assumingMemoryBound(to: UInt32.self)[y] = row[x] }
                }
            }
        }
    }

    public func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R {
        var pixels = [UInt32](repeating: 0, count: width * height)
        return pixels.withUnsafeMutableBytes { raw in
            if let target = raw.baseAddress { source.withBGRA { Self.transpose($0, stride: $1, width: height, height: width, to: target, stride: width * 4) } }
            return body(raw.bindMemory(to: UInt8.self).baseAddress!, width * 4)
        }
    }

    public func makeCGImage() -> CGImage? { makeCGImage(in: CGRect(x: 0, y: 0, width: width, height: height)) }

    public func makeCGImage(in rect: CGRect) -> CGImage? {
        guard rect == rect.integral, !rect.isEmpty, CGRect(x: 0, y: 0, width: width, height: height).contains(rect) else { return nil }
        let w = Int(rect.width), h = Int(rect.height)
        guard let ctx = CGImage.bitmap(w, h, space), let dest = ctx.data else { return nil }
        // 翻转后的第 y 行是原图的第 y 列
        source.withBGRA { Self.transpose($0 + Int(rect.minX) * $1 + Int(rect.minY) * 4, stride: $1, width: h, height: w, to: dest, stride: ctx.bytesPerRow) }
        return ctx.makeImage()
    }
}

/// 单测 / 通用：CGImage 帧
public struct CGImageFrame: StitchFrame {
    public let image: CGImage
    private let bytes: [UInt8]
    private let bpr: Int

    public init(_ image: CGImage) {
        self.image = image
        let w = image.width, h = image.height
        bpr = w * 4
        var data = [UInt8](repeating: 0, count: bpr * h)
        data.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        bytes = data
    }

    public var width: Int { image.width }
    public var height: Int { image.height }

    public func withBGRA<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R {
        bytes.withUnsafeBufferPointer { body($0.baseAddress!, bpr) }
    }

    public func makeCGImage() -> CGImage? { image }
}

extension CGImage {
    static func bitmap(_ width: Int, _ height: Int, _ space: CGColorSpace) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    /// 沿对角线翻转，把横向拼好的长图转回来
    public func transposed() -> CGImage? {
        let space = colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let input = Self.bitmap(width, height, space), let source = input.data, let output = Self.bitmap(height, width, space), let dest = output.data else { return nil }
        input.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        TransposedFrame.transpose(source, stride: input.bytesPerRow, width: width, height: height, to: dest, stride: output.bytesPerRow)
        return output.makeImage()
    }

    /// 深拷贝像素，释放对原始整帧缓冲的引用。
    func copyPixels() -> CGImage? {
        let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: info)
            ?? CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)
        else { return nil }
        ctx.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}
