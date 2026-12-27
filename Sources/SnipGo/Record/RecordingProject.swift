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

    /// 画面上的文字
    struct Title: Codable, Equatable, Identifiable, Sendable {
        var id = UUID()
        var start: Double
        var end: Double
        var text = "文字"
        /// 中心位置，按画面比例，左下角为原点
        var x = 0.5
        var y = 0.8
        /// 字号占画面高度的比例
        var size = 0.07
        var color = "#FFFFFF"
        var filled = true
    }

    /// 单独录下的摄像头画面怎么摆
    struct Camera: Codable, Equatable, Sendable {
        enum Shape: String, Codable, CaseIterable, Sendable {
            case circle, rounded, square, wide

            var title: String {
                switch self {
                case .circle: return "圆形"
                case .rounded: return "圆角"
                case .square: return "方形"
                case .wide: return "原比例"
                }
            }
        }

        var x = 0.88
        var y = 0.16
        /// 边长占画面短边的比例
        var size = 0.28
        var shape = Shape.circle
        var mirrored = true
        var hidden = false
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
    var titles: [Title] = []
    var camera = Camera()
    /// 每条音轨的音量，1 为原始大小；没写的按 1 算
    var volumes: [Double] = []

    static let minimum = 0.1
    private static let speedRange = 0.5...8.0
    static let speeds = [speedRange.lowerBound, 0.75, 1, 1.25, 1.5, 2, 3, 4, speedRange.upperBound]

    init(length: Double) {
        self.length = length
        clips = [Clip(start: 0, end: length)]
    }

    /// 旧版本存下的工程没有后来新增的内容，缺的用默认值
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        length = try c.decode(Double.self, forKey: .length)
        clips = try c.decode([Clip].self, forKey: .clips)
        // 只接受编辑器支持的速度范围（允许中间值）。即使时长为有限数，也不能超出时间标签和媒体时间的范围。
        let total = duration
        guard length > 0, length <= Double(Int32.max), !clips.isEmpty,
              clips.allSatisfy({ Self.speedRange.contains($0.speed) && $0.start >= 0 && $0.end > $0.start && $0.end <= length + 0.000_001 }),
              total > 0, total <= Double(Int32.max) else {
            throw DecodingError.dataCorruptedError(forKey: .clips, in: c, debugDescription: "录屏片段的时间范围或速度无效。")
        }
        zooms = try c.decodeIfPresent([Zoom].self, forKey: .zooms) ?? []
        captions = try c.decodeIfPresent([Caption].self, forKey: .captions) ?? []
        showsCaptions = try c.decodeIfPresent(Bool.self, forKey: .showsCaptions) ?? true
        captionSize = try c.decodeIfPresent(Int.self, forKey: .captionSize) ?? 1
        cursor = try c.decodeIfPresent(Cursor.self, forKey: .cursor) ?? Cursor()
        backdrop = try c.decodeIfPresent(Backdrop.self, forKey: .backdrop)
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        titles = try c.decodeIfPresent([Title].self, forKey: .titles) ?? []
        camera = try c.decodeIfPresent(Camera.self, forKey: .camera) ?? Camera()
        volumes = try c.decodeIfPresent([Double].self, forKey: .volumes) ?? []
    }

    func volume(_ track: Int) -> Double { volumes.indices.contains(track) ? volumes[track] : 1 }

    mutating func setVolume(_ value: Double, track: Int) {
        while volumes.count <= track { volumes.append(1) }
        volumes[track] = value
    }

    var duration: Double { clips.reduce(0) { $0 + $1.duration } }

    /// 画面和声音都与原录像一致，可以直接复制文件
    var isUntouched: Bool {
        clips.count == 1 && clips[0].start == 0 && clips[0].end == length && clips[0].speed == 1
            && zooms.isEmpty && (captions.isEmpty || !showsCaptions) && backdrop == nil && !muted
            && titles.isEmpty && volumes.allSatisfy { $0 == 1 }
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
        var offset = 0.0, result: [(clip: Int, start: Double, end: Double)] = []
        for (i, clip) in clips.enumerated() {
            let a = max(start, clip.start), b = min(end, clip.end)
            if b > a { result.append((i, offset + (a - clip.start) / clip.speed, offset + (b - clip.start) / clip.speed)) }
            offset += clip.duration
        }
        return result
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

    /// 去掉原录像中的若干段，片段的顺序和速度不变；会全部去光时不动，返回去掉的成片时长
    @discardableResult
    mutating func remove(_ ranges: [ClosedRange<Double>]) -> Double {
        var kept: [Clip] = []
        for clip in clips {
            var parts = [(clip.start, clip.end)]
            for range in ranges where range.lowerBound < range.upperBound {
                parts = parts.flatMap { a, b -> [(Double, Double)] in
                    guard range.upperBound > a, range.lowerBound < b else { return [(a, b)] }
                    return [(a, range.lowerBound), (range.upperBound, b)].filter { $0.1 > $0.0 }
                }
            }
            // 加速后，摄像头出入、短字幕等有效内容可能不足 0.1 秒。少剪一点两旁的空闲，
            // 不能删掉有效内容，也不能越过用户原本的剪辑边界。补足后相接的片段只保留一份。
            let minimum = min(Self.minimum * clip.speed, clip.end - clip.start)
            let first = kept.count
            for (a, b) in parts {
                let padding = max(0, minimum - (b - a)) / 2
                let start = max(clip.start, min(a - padding, clip.end - minimum))
                let end = min(clip.end, max(b, start + minimum))
                if kept.count > first, start <= kept[kept.count - 1].end {
                    kept[kept.count - 1].end = max(kept[kept.count - 1].end, end)
                } else {
                    kept.append(Clip(id: kept.count == first ? clip.id : UUID(), start: start, end: end, speed: clip.speed))
                }
            }
        }
        guard !kept.isEmpty else { return 0 }
        let before = duration
        clips = kept
        return before - duration
    }

    /// 在原录像的某一刻加一段文字
    @discardableResult
    mutating func addTitle(at source: Double, in clipIndex: Int? = nil) -> UUID {
        // 片尾可能早于原片结尾，也可能是调换顺序后放到最后的片段。
        // 只在最后一段的末尾回退，不改变中间切点处文字跨片段显示的行为。
        var start = min(max(source, 0), max(0, length - 0.5))
        var end = min(length, start + 3)
        if let tail = clips.last, clipIndex == nil || clipIndex == clips.count - 1,
           source >= tail.start, source <= tail.end, tail.end - source < 0.5 {
            start = max(tail.start, tail.end - 0.5)
            end = tail.end
        }
        let title = Title(start: start, end: end)
        titles.append(title)
        titles.sort { $0.start < $1.start }
        return title.id
    }

    mutating func moveClip(_ id: UUID, to index: Int) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        let clip = clips.remove(at: i)
        clips.insert(clip, at: min(max(index, 0), clips.count))
    }

    /// 拖动片段的头或尾，source 为原录像时间；往外拖可以找回剪掉的内容
    mutating func trimClip(_ id: UUID, start: Double? = nil, end: Double? = nil) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        // 已经很短的片段仍可往外拖，但不能为凑足最小时长自动扩大片段。
        let gap = min(Self.minimum * clips[i].speed, clips[i].end - clips[i].start)
        if let start { clips[i].start = max(0, min(start, clips[i].end - gap)) }
        if let end { clips[i].end = min(length, max(end, clips[i].start + gap)) }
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
