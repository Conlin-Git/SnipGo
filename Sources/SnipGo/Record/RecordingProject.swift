import CoreGraphics
import Foundation

/// 一段录屏的剪辑方案。片段按播放顺序排列；缩放和字幕按原录像的时间记录，跟着内容走，切开、删除或换顺序都不会错位。
struct RecordingProject: Codable, Equatable, Sendable {
    struct Clip: Codable, Equatable, Identifiable, Sendable {
        var id = UUID()
        /// 原录像中的范围（秒）
        var start: Double
        var end: Double
        var speed = 1.0
        /// 播放时长
        var duration: Double { (end - start) / speed }
    }

    struct Zoom: Codable, Equatable, Identifiable, Sendable {
        var id = UUID()
        var start: Double
        var end: Double
        var scale = AutoZoom.scale
        /// 画面中心（0...1，左下角为原点）；nil 表示跟随点击和鼠标
        var center: CGPoint?
    }

    struct Caption: Codable, Equatable, Identifiable, Sendable {
        var id = UUID()
        var start: Double
        var end: Double
        var text: String
    }

    struct Cursor: Codable, Equatable, Sendable {
        var size = 1.0
        var smooth = true
        var hidden = false
        var showsClicks = true
    }

    /// 原录像时长
    var length: Double
    var clips: [Clip]
    var zooms: [Zoom] = []
    var captions: [Caption] = []
    var showsCaptions = true
    /// 0 小、1 中、2 大
    var captionSize = 1
    var cursor = Cursor()
    var backdrop: Backdrop?
    var muted = false

    static let minimum = 0.1

    init(length: Double) {
        self.length = length
        clips = [Clip(start: 0, end: length)]
    }

    var duration: Double { clips.reduce(0) { $0 + $1.duration } }

    /// 画面和声音都与原录像一致，可以直接复制文件
    var isUntouched: Bool {
        clips.count == 1 && abs(clips[0].start) < 0.02 && abs(clips[0].end - length) < 0.02 && clips[0].speed == 1
            && zooms.isEmpty && (captions.isEmpty || !showsCaptions) && backdrop == nil && !muted
    }

    // MARK: 时间换算

    /// 每个片段在成片中的开始时间
    var starts: [Double] {
        var t = 0.0
        return clips.map { clip in defer { t += clip.duration }; return t }
    }

    /// 成片时间 → 所在片段和原录像时间
    func locate(_ time: Double) -> (index: Int, source: Double) {
        var t = 0.0
        for (i, clip) in clips.enumerated() {
            if time < t + clip.duration || i == clips.count - 1 {
                return (i, min(clip.end, max(clip.start, clip.start + (time - t) * clip.speed)))
            }
            t += clip.duration
        }
        return (0, 0)
    }

    /// 原录像的一段在成片中出现的位置；被剪掉的部分不出现，重复使用的片段会出现多次
    func places(from start: Double, to end: Double) -> [(clip: Int, start: Double, end: Double)] {
        zip(clips.indices, starts).compactMap { i, offset in
            let clip = clips[i], a = max(start, clip.start), b = min(end, clip.end)
            return b > a ? (i, offset + (a - clip.start) / clip.speed, offset + (b - clip.start) / clip.speed) : nil
        }
    }

    // MARK: 编辑

    /// 在成片的某一刻切开；离片段边缘太近时不切
    @discardableResult
    mutating func split(at time: Double) -> Bool {
        let (i, source) = locate(time)
        let clip = clips[i]
        guard (source - clip.start) / clip.speed >= Self.minimum, (clip.end - source) / clip.speed >= Self.minimum else { return false }
        clips[i].end = source
        clips.insert(Clip(start: source, end: clip.end, speed: clip.speed), at: i + 1)
        return true
    }

    /// 至少保留一个片段
    @discardableResult
    mutating func removeClip(_ id: UUID) -> Bool {
        guard clips.count > 1, let i = clips.firstIndex(where: { $0.id == id }) else { return false }
        clips.remove(at: i)
        return true
    }

    mutating func moveClip(_ id: UUID, to index: Int) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        let clip = clips.remove(at: i)
        clips.insert(clip, at: min(max(index, 0), clips.count))
    }

    /// 拖动片段的头或尾，source 为原录像时间；往外拖可以找回剪掉的内容
    mutating func trimClip(_ id: UUID, start: Double? = nil, end: Double? = nil) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        let gap = Self.minimum * clips[i].speed
        if let start { clips[i].start = min(max(start, 0), clips[i].end - gap) }
        if let end { clips[i].end = max(min(end, length), clips[i].start + gap) }
    }

    /// 在原录像的某一刻加一段缩放；与已有的缩放不重叠，放不下时返回 nil
    @discardableResult
    mutating func addZoom(at source: Double, length wanted: Double = 2.4) -> UUID? {
        guard !zooms.contains(where: { $0.start <= source && source <= $0.end }) else { return nil }
        let low = zooms.map(\.end).filter { $0 <= source }.max() ?? 0
        let high = zooms.map(\.start).filter { $0 >= source }.min() ?? length
        guard high - low >= 0.8 else { return nil }
        let span = min(wanted, high - low)
        let start = min(max(source - span * 0.25, low), high - span)
        let zoom = Zoom(start: start, end: start + span)
        zooms.append(zoom)
        zooms.sort { $0.start < $1.start }
        return zoom.id
    }

    /// 调整缩放的范围，夹在相邻的缩放之间
    mutating func setZoom(_ id: UUID, start: Double, end: Double) {
        guard let i = zooms.firstIndex(where: { $0.id == id }) else { return }
        let low = i > 0 ? zooms[i - 1].end : 0, high = i + 1 < zooms.count ? zooms[i + 1].start : length
        let a = min(max(start, low), high - 0.4)
        zooms[i].start = a
        zooms[i].end = min(max(end, a + 0.4), high)
    }
}

/// 每一刻的镜头位置：缩放段内推近，段内的多次点击之间平移，边缘不露出画面外
struct ZoomTrack: Sendable {
    let zooms: [RecordingProject.Zoom]
    let clicks: [RecordedClick]
    /// 没有点击时跟随鼠标
    var pointer: (@Sendable (Double) -> CGPoint)?
    static let ramp = 0.6, lead = 0.6

    static func smooth(_ v: Double) -> Double { let t = min(1, max(0, v)); return t * t * (3 - 2 * t) }

    func state(at time: Double) -> (scale: Double, center: CGPoint) {
        guard let zoom = zooms.first(where: { $0.start <= time && time <= $0.end }) else { return (1, CGPoint(x: 0.5, y: 0.5)) }
        // 很短的缩放段也要有完整的推近和拉回
        let ramp = min(Self.ramp, (zoom.end - zoom.start) * 0.4)
        let amount = min(Self.smooth((time - zoom.start) / ramp), Self.smooth((zoom.end - time) / ramp))
        let scale = 1 + (zoom.scale - 1) * amount
        let focus = zoom.center ?? target(in: zoom, at: time)
        let half = 0.5 / scale
        return (scale, CGPoint(x: min(max(focus.x, half), 1 - half), y: min(max(focus.y, half), 1 - half)))
    }

    private func target(in zoom: RecordingProject.Zoom, at time: Double) -> CGPoint {
        let inside = clicks.filter { zoom.start <= $0.time && $0.time <= zoom.end }
        guard var focus = inside.first?.point else { return pointer?(time) ?? CGPoint(x: 0.5, y: 0.5) }
        for click in inside.dropFirst() {
            let t = Self.smooth((time - (click.time - Self.lead)) / Self.ramp)
            focus = CGPoint(x: focus.x + (click.point.x - focus.x) * t, y: focus.y + (click.point.y - focus.y) * t)
        }
        return focus
    }
}
