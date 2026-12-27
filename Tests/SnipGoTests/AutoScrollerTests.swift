import CoreGraphics
import SnipCore
import XCTest
@testable import SnipGo

@MainActor
final class AutoScrollerTests: XCTestCase {
    /// 一张虚拟网页：滚动后立刻把当前画面交给真正的拼接器
    @MainActor private final class Page {
        let width = 320, height: Int, view: Int
        let pixels: [UInt8]
        var y = 0
        var maximum: Int
        let stitcher = ScrollStitcher()
        weak var scroller: AutoScroller?
        var inside = true
        var posted = 0

        init(height: Int, view: Int) {
            self.height = height
            self.view = view
            maximum = height - view
            var seed: UInt64 = 7
            var data = [UInt8](repeating: 255, count: 320 * height * 4)
            for row in 0..<height where row / 14 % 2 == 0 {
                for x in 0..<320 {
                    if x % 9 == 0 || row % 14 == 0 { seed = seed &* 6364136223846793005 &+ 1442695040888963407 }
                    let v = UInt8(truncatingIfNeeded: seed >> 40)
                    for c in 0..<3 { data[(row * 320 + x) * 4 + c] = v }
                }
            }
            pixels = data
        }

        func feed() {
            let bytes = Array(pixels[(y * width * 4)..<((y + view) * width * 4)])
            let image = CGImage(width: width, height: view, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
            let result = stitcher.process(CGImageFrame(image))
            scroller?.totalHeight = stitcher.totalHeight
            scroller?.missedFrames = result == .rejected ? (scroller?.missedFrames ?? 0) + 1 : 0
        }
    }

    private func run(_ page: Page, prepare: (AutoScroller) -> Void = { _ in }) async -> AutoScroller.Stop? {
        var reason: AutoScroller.Stop?
        let scroller = AutoScroller(viewHeight: CGFloat(page.view), environment: .init(scroll: { distance in
            page.posted += 1
            page.y = min(page.maximum, page.y + Int(distance))
            page.feed()
        }, pointerInside: { page.inside }, sleep: { _ in await Task.yield() }))
        page.scroller = scroller
        page.feed()
        scroller.onStop = { reason = $0 }
        prepare(scroller)
        scroller.start()
        let end = Date().addingTimeInterval(20)
        while reason == nil, Date() < end { await Task.yield() }
        return reason
    }

    func testScrollsToTheEndWithoutGaps() async {
        let page = Page(height: 4000, view: 400)
        let reason = await run(page)
        XCTAssertEqual(reason, .bottom)
        XCTAssertEqual(page.stitcher.totalHeight, 4000, "整页都要接上，不多不少")
    }

    func testPausesWhilePointerIsOutside() async {
        let page = Page(height: 3000, view: 400)
        page.inside = false
        let reason = await run(page) { scroller in
            Task {
                for _ in 0..<50 { await Task.yield() }
                XCTAssertEqual(page.posted, 0, "鼠标不在选区时不能滚动别的窗口")
                XCTAssertTrue(scroller.isRunning)
                page.inside = true
            }
        }
        XCTAssertEqual(reason, .bottom)
        XCTAssertEqual(page.stitcher.totalHeight, 3000)
    }

    func testStopsOnRequestAndAtLimit() async {
        let page = Page(height: 3000, view: 400)
        let user = await run(page) { scroller in Task { await Task.yield(); scroller.stop() } }
        XCTAssertEqual(user, .user)
        let other = Page(height: 3000, view: 400)
        let limit = await run(other) { scroller in Task { await Task.yield(); scroller.reachedLimit = true } }
        XCTAssertEqual(limit, .limit)
    }

    func testWaitsForFirstFrameAndKeepsConfirmedDirectionAtBottom() async {
        var sleeps = 0, down = 0, across = 0
        weak var current: AutoScroller?
        let scroller = AutoScroller(viewHeight: 400, viewWidth: 600, environment: .init(scroll: { _ in
            XCTAssertGreaterThanOrEqual(sleeps, 3)
            down += 1
        }, scrollSideways: { _ in across += 1 }, pointerInside: { true }, sleep: { _ in
            sleeps += 1
            if sleeps == 3 { current?.totalHeight = 400 }
            if sleeps == 4 {
                current?.confirmDirection(horizontal: false)
                current?.totalHeight = 430
                current?.stop()
                current?.start()
            }
            await Task.yield()
        }))
        current = scroller
        let stopped = expectation(description: "已有竖向内容，停止再启动仍只纵向滚动")
        scroller.onStop = { if $0 == .bottom { stopped.fulfill() } }
        scroller.start()
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertGreaterThan(down, 0)
        XCTAssertEqual(across, 0)
    }

    func testLimitStopsBeforeNextWheelEvent() async {
        var sent = 0
        weak var current: AutoScroller?
        let scroller = AutoScroller(viewHeight: 400, environment: .init(scroll: { _ in
            sent += 1
            current?.reachedLimit = true
        }, pointerInside: { true }, sleep: { _ in await Task.yield() }))
        current = scroller
        scroller.totalHeight = 400
        let stopped = expectation(description: "达到长度上限后立即停止")
        scroller.onStop = { reason in
            XCTAssertEqual(reason, .limit)
            stopped.fulfill()
        }
        scroller.start()
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertEqual(sent, 1)
    }

    func testRestartDoesNotResumeCancelledWheelEvents() async {
        var sent = 0
        weak var current: AutoScroller?
        let scroller = AutoScroller(viewHeight: 400, environment: .init(scroll: { _ in
            sent += 1
            if sent == 1 {
                current?.stop()
                current?.start()
            }
        }, pointerInside: { true }, sleep: { _ in await Task.yield() }))
        current = scroller
        scroller.totalHeight = 400
        let stopped = expectation(description: "新任务独立到底")
        scroller.onStop = { if $0 == .bottom { stopped.fulfill() } }
        scroller.start()
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertEqual(sent, 1 + 3 * 8)
    }

    /// 竖着滚不动时改试横向。横向的总长从选区宽度算起，比原来的高度小也算有进展；横向也滚不动时下次仍从竖向开始
    func testSwitchingToSideways() async {
        func run(sideways: Int) async -> (reason: AutoScroller.Stop?, scroller: AutoScroller, steps: Int) {
            var reason: AutoScroller.Stop?, x = 0, steps = 0
            weak var current: AutoScroller?
            let scroller = AutoScroller(viewHeight: 900, viewWidth: 300, environment: .init(scroll: { _ in }, scrollSideways: { distance in
                steps += 1
                guard sideways > 0 else { return }
                x = min(sideways, x + Int(distance))
                current?.totalHeight = 300 + x
            }, pointerInside: { true }, sleep: { _ in await Task.yield() }))
            current = scroller
            scroller.totalHeight = 900
            scroller.onStop = { reason = $0 }
            scroller.start()
            let end = Date().addingTimeInterval(10)
            while reason == nil, Date() < end { await Task.yield() }
            return (reason, scroller, steps)
        }
        let long = await run(sideways: 1000)
        XCTAssertEqual(long.reason, .bottom)
        XCTAssertEqual(long.scroller.totalHeight, 1300, "一直滚到头")
        XCTAssertTrue(long.scroller.horizontal)
        let stuck = await run(sideways: 0)
        XCTAssertEqual(stuck.reason, .bottom)
        XCTAssertGreaterThan(stuck.steps, 0)
        XCTAssertFalse(stuck.scroller.horizontal)
    }
}
