import Foundation
import SnipCore

/// 由滚轮事件推算页面滚到了哪里，给拼接器做参考。
/// 不预设滚轮和画面的关系，而是拿已经接上的画面来对：对得上才给出距离，对不上（应用放大了滚动量、
/// 滚到头、改用键盘）就重新对，期间返回 nil，拼接器照常只看画面。坐标以 pt 为单位，向下、向右为正。
struct ScrollTravel {
    /// 滚轮事件到画面真正移动、再到采下来，最多差这么久
    static let delay: TimeInterval = 0.12

    let horizontal: Bool
    /// 到各时刻为止滚轮的累计距离
    private var log: [(time: TimeInterval, total: CGFloat)] = [(-.infinity, 0)]
    /// 滚轮累计距离减去页面位置，滚到头或改用键盘之前是个常数
    private var gap: ClosedRange<CGFloat>?
    /// 从开始对到现在一直对得上的滚动距离，以及开始时有多大误差
    private var verified: CGFloat = 0
    private var uncertainty: CGFloat = 0
    /// 开始时误差很大，比例差一倍也能对上几帧。滚过的距离明显超过误差才算数
    private var isReliable: Bool { gap != nil && verified >= uncertainty * 3 + 60 }
    /// 最近几次画面比滚轮慢多久
    private var lags: [ClosedRange<TimeInterval>] = []
    private var position: CGFloat = 0
    /// 最近一次不知道实际滚了多少的事件
    private var vague = -TimeInterval.infinity

    init(horizontal: Bool = false) { self.horizontal = horizontal }

    /// precise：触控板这类按像素给出的距离；普通鼠标滚轮给的是格数，页面滚多少由应用决定
    mutating func note(dx: CGFloat, dy: CGFloat, at time: TimeInterval, precise: Bool) {
        let delta = horizontal ? dx : dy
        guard delta != 0 else { return }
        guard precise else { vague = time; forget(); return }
        log.append((time, log[log.count - 1].total - delta))
        if log.count > 600 { log.removeFirst(300) }
    }

    private mutating func forget() { (gap, verified, uncertainty, lags) = (nil, 0, 0, []) }

    /// 一段时间里累计距离的最小和最大
    private func totals(from start: TimeInterval, to end: TimeInterval) -> ClosedRange<CGFloat> {
        let first = log.lastIndex { $0.time <= start } ?? 0
        let values = log[first...].prefix { $0.time <= end }.map(\.total)
        return (values.min() ?? log[first].total)...(values.max() ?? log[first].total)
    }

    /// 从上一次接上的画面到 time 这一帧，页面滚了多少像素；没有把握时为 nil
    func distance(at time: TimeInterval, scale: CGFloat) -> ClosedRange<Int>? {
        guard let gap, isReliable, time - vague > 1 else { return nil }
        let fastest = max(0, (lags.map(\.lowerBound).min() ?? 0) - 0.008), slowest = min(Self.delay, (lags.map(\.upperBound).max() ?? Self.delay) + 0.008)
        let total = totals(from: time - slowest, to: time - fastest)
        return Int(((total.lowerBound - gap.upperBound - position) * scale).rounded(.down)) - 2...Int(((total.upperBound - gap.lowerBound - position) * scale).rounded(.up)) + 2
    }

    /// 拼接器处理完一帧。position 为它认定的页面位置（像素）
    mutating func settle(_ result: ScrollStitcher.Result, position pixels: Int, at time: TimeInterval, scale: CGFloat) {
        guard result != .rejected else { return }
        let next = CGFloat(pixels) / scale, moved = abs(next - position)
        position = next
        let total = totals(from: time - Self.delay, to: time), seen = (total.lowerBound - next - 1)...(total.upperBound - next + 1)
        guard let old = gap, old.overlaps(seen) else {
            forget()
            gap = seen
            uncertainty = seen.upperBound - seen.lowerBound
            return
        }
        let now = old.clamped(to: seen)
        gap = now
        guard moved > 0 else { return }
        verified += moved
        // 画面停在滚轮的哪个时刻
        let start = log.lastIndex { $0.time <= time - Self.delay } ?? 0
        var early: TimeInterval?, late: TimeInterval?
        for i in start..<log.count where log[i].time <= time && now.contains(log[i].total - next) {
            let from = max(log[i].time, time - Self.delay), to = i + 1 < log.count ? min(log[i + 1].time, time) : time
            late = late ?? time - from
            early = time - to
        }
        // 应用放大或缩小了滚动量时，算出来的延迟会越来越长或越来越短；滚轮从来没到过这个位置，也说明对不上
        guard let early, let late, (lags.map(\.lowerBound).max() ?? 0) - late < 0.03, early - (lags.map(\.upperBound).min() ?? .infinity) < 0.03 else {
            forget()
            return
        }
        lags.append(early...max(early, late))
        if lags.count > 12 { lags.removeFirst() }
    }
}
