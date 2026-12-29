import AppKit
import SnipCore
import WebKit
import XCTest
@testable import SnipGo

/// 长截图回放：用系统的网页引擎渲染几种典型页面，按不同速度滚动，逐帧交给拼接器。
/// 滚了多少由这里控制，拼出来的高度对不对有准确答案。任何一页变差都不能合入。
/// 遇到拼错的真实页面，照它的结构加一页到 Page.all。
@MainActor
final class ScrollReplayTests: XCTestCase {
    struct Page {
        let name: String
        let html: String

        private static func wrap(_ body: String, _ css: String = "") -> String {
            """
            <!doctype html><html><head><meta charset="utf-8"><style>
            *{box-sizing:border-box} body{margin:0;font:14px/1.6 -apple-system,"PingFang SC";color:#222;background:#fff}
            ::-webkit-scrollbar{display:none} \(css)</style></head><body>\(body)</body></html>
            """
        }
        private static let words = ["截图", "滚动", "拼接", "页面", "内容", "用户", "订单", "系统", "数据", "记录", "更新", "版本", "设置", "文件", "窗口", "显示器", "颜色", "声音", "录制", "翻译"]
        private static func text(_ seed: Int, _ count: Int) -> String { (0..<count).map { words[(seed &* 31 &+ $0 &* 17 &+ ($0 &* seed) % 7) % words.count] }.joined() }

        static let all: [Page] = [
            Page(name: "文章", html: wrap((0..<40).map { i in
                i % 5 == 3 ? "<div style='height:\(160 + i * 3)px;margin:16px 40px;border-radius:8px;background:linear-gradient(\(i * 37)deg,hsl(\(i * 50),60%,70%),hsl(\(i * 50 + 80),60%,40%))'></div>"
                    : "<h3 style='margin:18px 40px 4px'>第 \(i) 节 \(text(i, 4))</h3><p style='margin:0 40px'>\(text(i + 3, 60 + i % 4 * 25))</p>"
            }.joined())),
            Page(name: "吸顶表格", html: wrap("<table><thead><tr><th>编号<th>状态<th>负责人<th>金额<th>操作</tr></thead><tbody>" + (0..<150).map { i in
                "<tr><td>\(20_260_000 + i)<td>已完成<td>张三<td>¥1,\(200 + i % 9).00<td>查看</tr>"
            }.joined() + "</tbody></table>", "table{width:100%;border-collapse:collapse} th{position:sticky;top:0;background:#f4f5f7;height:44px;text-align:left;padding:0 12px} td{height:36px;border-bottom:1px solid #eee;padding:0 12px}")),
            Page(name: "几乎相同的表格", html: wrap("<table>" + (0..<150).map { i in
                "<tr><td>张三<td>已完成<td>2026-12-01<td>通过<td>\(i)</tr>"
            }.joined() + "</table>", "table{width:100%;border-collapse:collapse} td{height:40px;border-bottom:1px solid #e5e5e5;padding:0 12px}")),
            Page(name: "聊天", html: wrap("<div class=bar>项目群（128）</div>" + (0..<60).map { i in
                "<div class='m \(i % 3 == 0 ? "me" : "")'><i style='background:hsl(\(i % 4 * 90),50%,60%)'></i><p>\(text(i, 4 + i * 7 % 40))</p></div>"
            }.joined() + "<div class=input>输入消息…</div>", ".bar{position:sticky;top:0;height:48px;padding:12px 16px;background:#fafafa;border-bottom:1px solid #ddd} .m{display:flex;margin:14px 16px} .me{flex-direction:row-reverse} i{width:36px;height:36px;border-radius:50%;margin:0 10px;flex:none} p{margin:0;padding:8px 12px;border-radius:8px;background:#eef1f5;max-width:60%} .input{position:sticky;bottom:0;height:56px;padding:16px;background:#fff;border-top:1px solid #ddd;color:#999}")),
            Page(name: "固定侧栏", html: wrap("<nav>" + (0..<12).map { "<a>\(text($0, 3))</a>" }.joined() + "</nav><main>" + (0..<50).map { i in "<h4>\(i). \(text(i, 5))</h4><p>\(text(i + 9, 30 + i % 5 * 12))</p>" }.joined() + "</main>",
                                               "nav{position:fixed;left:0;top:0;bottom:0;width:180px;background:linear-gradient(#24324a,#4a6fa5);padding-top:20px} nav a{display:block;color:#fff;padding:9px 20px} main{margin-left:200px;padding:10px 24px}")),
            Page(name: "日志", html: wrap("<pre>" + (0..<260).map { i in "2026-12-29 10:\(String(format: "%02d:%02d", i / 60, i % 60)) INFO  request handled path=/api/v1/items status=200" }.joined(separator: "\n") + "</pre>",
                                             "body{background:#1e1e1e} pre{margin:0;padding:8px 14px;font:12px/18px Menlo;color:#d4d4d4}")),
            Page(name: "重复表单", html: wrap((0..<30).map { i in
                "<section><h4>联系人 \(i + 1)</h4><label>姓名</label><input><label>电话</label><input><label>备注</label><input></section>"
            }.joined(), "section{padding:12px 32px;border-bottom:1px solid #ddd} label{display:block;margin-top:8px;color:#666} input{width:100%;height:34px;border:1px solid #ccc;border-radius:4px}")),
            Page(name: "悬浮按钮和计数", html: wrap((0..<50).map { i in "<div class=card><b>\(text(i, 4))</b><p>\(text(i + 5, 24 + i % 6 * 8))</p></div>" }.joined() + "<div class=fab>＋</div><div class=tick id=tick>0</div>",
                                                  "body{background:#f2f3f5} .card{margin:12px 24px;padding:14px;background:#fff;border-radius:10px} p{margin:4px 0} .fab{position:fixed;right:28px;bottom:32px;width:52px;height:52px;border-radius:50%;background:#2d7ff9;color:#fff;text-align:center;line-height:52px;font-size:24px} .tick{position:fixed;right:20px;top:16px;padding:2px 10px;border-radius:10px;background:#e5484d;color:#fff}")),
            Page(name: "滚下来才出现的顶栏", html: wrap("<div class=hero>\(text(1, 8))</div><div class=top>\(text(2, 6))</div>" + (0..<45).map { i in "<p>\(i) \(text(i, 40 + i % 5 * 15))</p>" }.joined(),
                                                    ".hero{height:220px;padding:80px 40px;font-size:28px;background:linear-gradient(90deg,#ffd9a0,#ff9db0)} .top{position:sticky;top:0;height:46px;padding:11px 40px;background:#fff;border-bottom:1px solid #ddd} p{margin:0;padding:8px 40px}")),
            Page(name: "空表格", html: wrap("<table>" + (0..<130).map { i in "<tr><td>\(i < 14 || i % 40 == 0 ? "项目 \(i)" : "")<td><td><td></tr>" }.joined() + "</table>",
                                              "table{width:100%;border-collapse:collapse} td{height:38px;border:1px solid #ddd;padding:0 12px;width:25%}")),
            Page(name: "正文里有动画", html: wrap((0..<45).map { i in i % 6 == 2 ? "<div class=film data-i=\(i)></div>" : "<p>\(i) \(text(i, 40 + i % 5 * 15))</p>" }.joined(),
                                                 ".film{height:180px;margin:12px 40px;background:#456} p{margin:0;padding:8px 40px}")),
            Page(name: "侧栏加日志", html: wrap("<nav>" + (0..<14).map { "<a>\(text($0, 3))</a>" }.joined() + "</nav><pre>" + (0..<240).map { i in "10:\(String(format: "%02d:%02d", i / 60, i % 60)) INFO  handled path=/items status=200" }.joined(separator: "\n") + "</pre>",
                                                "nav{position:fixed;left:0;top:0;bottom:0;width:170px;background:#f5f6f8;border-right:1px solid #ddd} nav a{display:block;padding:9px 20px} pre{margin:0 0 0 190px;padding:8px 14px;font:12px/18px Menlo}")),
        ]
    }

    private struct Dice {
        var state: UInt64
        mutating func roll(_ range: ClosedRange<Int>) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return range.lowerBound + Int((state >> 33) % UInt64(range.count))
        }
    }

    private static let size = CGSize(width: 760, height: 620)
    private var window: NSWindow!
    private var web: WKWebView!

    override func setUp() async throws {
        QuietWindows.install()
        web = WKWebView(frame: CGRect(origin: .zero, size: Self.size))
        window = NSWindow(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.orderFrontRegardless()
    }

    override func tearDown() async throws { window.close() }

    private func load(_ page: Page) async throws {
        web.loadHTMLString(page.html, baseURL: nil)
        for _ in 0..<200 {
            try await Task.sleep(for: .milliseconds(20))
            if !web.isLoading, try await web.evaluateJavaScript("document.readyState") as? String == "complete" { return }
        }
        XCTFail("\(page.name) 没有加载出来")
    }

    /// 滚到 y，返回实际位置和画面
    private func frame(at y: Int, tick: Int) async throws -> (y: Int, image: CGImage) {
        let actual = try await web.evaluateJavaScript("""
        (() => {
            scrollTo(0, \(y));
            const tick = document.getElementById('tick');
            if (tick) tick.textContent = '\(tick / 4)';
            document.querySelectorAll('.film').forEach(e => e.style.background = 'linear-gradient(\(tick * 23)deg,hsl(\(tick * 40),60%,50%),#234)');
            return Math.round(scrollY);
        })()
        """) as? Int
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        let image = try await web.takeSnapshot(configuration: config)
        return (try XCTUnwrap(actual), try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
    }

    /// wrong：悄悄拼错的次数；missed：没接到最后的段数
    struct Outcome: Sendable { var wrong = 0, missed = 0, frames = 0, detail: [String] = [] }

    /// 一帧画面，和它采下来的时间
    private struct Shot: @unchecked Sendable { let y: Int; let time: TimeInterval; let image: CGImage }

    /// 每次接上的高度应当正好等于这段时间滚动的距离。wheel 为应用对滚动量的放大倍数，nil 表示没用滚轮
    nonisolated private static func replay(_ shots: [Shot], scale: Int, wheel: Double?) -> Outcome {
        let stitcher = ScrollStitcher()
        var result = Outcome(), last = shots[0].y, before = shots[0].y, travel = ScrollTravel()
        for shot in shots {
            result.frames += 1
            if let wheel { travel.note(dx: 0, dy: CGFloat(before - shot.y) / wheel, at: shot.time - 0.03, precise: true) }
            let height = stitcher.totalHeight, moved = (shot.y - last) * scale
            let outcome = stitcher.process(CGImageFrame(shot.image), direction: shot.y > before ? .forward : shot.y < before ? .backward : .unknown,
                                           travel: travel.distance(at: shot.time, scale: CGFloat(scale)))
            travel.settle(outcome, position: stitcher.position, at: shot.time, scale: CGFloat(scale))
            before = shot.y
            guard height > 0 else { continue }
            switch outcome {
            case .appended:
                let grown = stitcher.totalHeight - height
                if abs(grown - moved) > 1 { result.wrong += 1; result.detail.append("\(last)→\(shot.y) 应接 \(moved)，接了 \(grown)") }
                last = shot.y
            default: break
            }
        }
        // 中途等一两帧再接没有关系，最后停住时还差着才算没接上
        if before > last { result.missed = 1; result.detail.append("停在 \(last)，之后没接上") }
        return result
    }

    private struct Run: Sendable { let name: String; let frames: [Shot] }

    private func record() async throws -> [Run] {
        var runs: [Run] = []
        for page in Page.all {
            try await load(page)
            let limit = try await web.evaluateJavaScript("document.documentElement.scrollHeight - innerHeight") as? Int ?? 0
            for (speed, range) in [("慢", 6...40), ("中", 60...150), ("快", 180...330), ("来回", 40...160), ("停顿", 60...250)] {
                for seed in 0..<2 {
                    var dice = Dice(state: UInt64(range.upperBound + seed * 991)), y = seed * 137, frames: [Shot] = [], time = 0.0
                    for tick in 0..<22 {
                        let shot = try await frame(at: y, tick: tick)
                        time += 1.0 / 30
                        frames.append(Shot(y: shot.y, time: time, image: shot.image))
                        if speed == "停顿" {   // 停下来以后，同一帧会再核对一次
                            time += 0.2
                            frames.append(Shot(y: shot.y, time: time, image: shot.image))
                        }
                        let step = dice.roll(range)
                        y = min(limit, max(0, y + (speed == "来回" && dice.roll(0...2) == 0 ? -step : step)))
                    }
                    runs.append(Run(name: "\(page.name) \(speed)\(seed)", frames: frames))
                }
            }
        }
        return runs
    }

    /// 不允许悄悄拼错；没接上时界面会提示往回滚。数字只能调小：改完拼接器变差了，要么修好，要么不合入。
    /// 空表格的每一行都一样，不知道滚了多远时画面本身没有答案，单独计数。
    func testRealPagesAreStitchedExactly() async throws {
        let runs = try await record()
        // wheel 为应用对滚动量的放大倍数。没有滚轮（键盘、滚动条）或者倍数不对时，只能靠画面
        typealias Limit = (wrong: Int, missed: Int)
        let cases: [(title: String, wheel: Double?, normal: Limit, blank: Limit)] = [
            ("没有滚轮", nil, (1, 1), (20, 6)), ("有滚轮", 1, (0, 0), (0, 7)), ("滚轮差一倍", 2, (1, 1), (20, 6)), ("滚轮只有一半", 0.5, (1, 1), (20, 6))]
        for (title, wheel, normal, blank) in cases {
            nonisolated(unsafe) var outcomes = [Outcome](repeating: Outcome(), count: runs.count)
            let lock = NSLock(), start = Date()
            DispatchQueue.concurrentPerform(iterations: runs.count) { i in
                let result = Self.replay(runs[i].frames, scale: runs[i].frames[0].image.width / 760, wheel: wheel)
                lock.withLock { outcomes[i] = result }
            }
            let time = String(format: "%.1f", Date().timeIntervalSince(start))
            for (isBlank, limit) in [(false, normal), (true, blank)] {
                let part = zip(runs, outcomes).filter { $0.0.name.hasPrefix("空表格") == isBlank }
                let sum = part.reduce(into: Outcome()) { $0.wrong += $1.1.wrong; $0.missed += $1.1.missed; $0.frames += $1.1.frames }
                let bad = part.filter { !$0.1.detail.isEmpty }.map { "\($0.0.name)：\($0.1.detail.prefix(3).joined(separator: "；"))" }.joined(separator: "\n    ")
                print("回放 \(title)\(isBlank ? "（空表格）" : "")：\(part.count) 段 \(sum.frames) 帧，拼错 \(sum.wrong)，没接上 \(sum.missed)，共 \(time) 秒")
                XCTAssertLessThanOrEqual(sum.wrong, limit.wrong, "\(title) 拼错：\n    \(bad)")
                XCTAssertLessThanOrEqual(sum.missed, limit.missed, "\(title) 没接上：\n    \(bad)")
            }
        }
    }

    /// 真实的滚轮事件经过网页引擎，走完整的采帧处理：滚了多少、接了多少都要对得上
    func testWheelEventsReachTheStitcher() async throws {
        try await load(Page.all[6])   // 重复表单，最容易认错
        let processor = ScrollFrameProcessor(), now = { ProcessInfo.processInfo.systemUptime }
        var total = 0, sent = 0
        processor.onResult = { _, height in total = height }
        func capture() async throws {
            let time = now(), config = WKSnapshotConfiguration()
            let image = try await web.takeSnapshot(configuration: config)
            let shot = CGImageFrame(try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
            processor.queue.sync { processor.pixelScale = CGFloat(shot.width) / Self.size.width; processor.process(shot, at: time) }
        }
        func wheel(_ step: Int) throws -> NSEvent {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-step), wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
            web.scrollWheel(with: event)
            return event
        }
        func position() async throws -> Int { try await web.evaluateJavaScript("Math.round(scrollY)") as? Int ?? 0 }
        // 刚加载完的页面会丢掉最初的几个滚轮事件，机器忙时更久。等它真的能滚了，停稳后再开始算
        for _ in 0..<100 where try await position() == 0 {
            _ = try wheel(4)
            try await Task.sleep(for: .milliseconds(30))
        }
        var origin = -1
        for _ in 0..<50 {
            let now = try await position()
            if now > 0, now == origin { break }
            origin = now
            try await Task.sleep(for: .milliseconds(150))
        }
        XCTAssertGreaterThan(origin, 0, "页面滚不动")
        try await capture()
        var dice = Dice(state: 9)
        for _ in 0..<60 {
            let step = dice.roll(15...70), event = try wheel(step)
            XCTAssertTrue(event.hasPreciseScrollingDeltas)
            let time = now()
            processor.queue.sync { processor.noteScroll(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, at: time, precise: event.hasPreciseScrollingDeltas) }
            sent += step
            try await Task.sleep(for: .milliseconds(16))
            try await capture()
        }
        try await Task.sleep(for: .milliseconds(200))
        try await capture()
        let y = try await position() - origin
        XCTAssertEqual(Double(y), Double(sent), accuracy: 2, "滚轮给的距离就是页面滚过的距离")
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        let scale = processor.queue.sync { Int(processor.pixelScale) }
        XCTAssertEqual(Double(total), Double((Int(Self.size.height) + y) * scale), accuracy: 2)
    }

    /// 画面比滚轮慢 40 毫秒的一页。factor 为页面实际滚动量和滚轮的比
    func testScrollTravelIsCheckedAgainstThePage() {
        func run(_ factor: CGFloat = 1, precise: Bool = true, after: (inout ScrollTravel) -> Void = { _ in }) -> ScrollTravel {
            var travel = ScrollTravel()
            travel.settle(.first, position: 0, at: 0, scale: 2)
            for i in 1...12 {
                let time = Double(i) / 30
                travel.note(dx: 0, dy: -30, at: time - 0.04, precise: precise)
                travel.settle(.appended(60), position: Int(CGFloat(i) * 60 * factor), at: time, scale: 2)
            }
            after(&travel)
            return travel
        }
        let time = 13.0 / 30
        let good = run { $0.note(dx: 0, dy: -50, at: time - 0.04, precise: true) }.distance(at: time, scale: 2)
        XCTAssertEqual(good?.contains(100), true, "\(String(describing: good))")
        XCTAssertLessThan(good?.count ?? .max, 120, "慢多少已经学到了，范围应当很窄")
        XCTAssertEqual(run().distance(at: 2, scale: 2), -4...4, "停下来以后没有误差")
        XCTAssertNil(run(2).distance(at: time, scale: 2), "应用放大了滚动量")
        XCTAssertNil(run(0.5).distance(at: time, scale: 2))
        XCTAssertNil(run(precise: false).distance(at: time, scale: 2), "鼠标滚轮给的是格数，不能当成距离")
        XCTAssertNil(run { $0.settle(.appended(900), position: 1620, at: 2, scale: 2) }.distance(at: 2.1, scale: 2), "改用键盘翻页后要重新对")
        XCTAssertNil(ScrollTravel().distance(at: 1, scale: 2))
    }
}
