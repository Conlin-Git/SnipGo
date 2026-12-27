import SnipCore
import XCTest
@testable import SnipGo

final class ScrollDirectionTests: XCTestCase {
    func testWheelDirectionOnlyAppliesToRecentFramesOnTheSameAxis() {
        let processor = ScrollFrameProcessor()
        processor.queue.sync {
            XCTAssertEqual(processor.direction(horizontal: false, at: 1), .unknown)
            processor.noteScroll(dx: 0.1, dy: -4, at: 2)
            XCTAssertEqual(processor.direction(horizontal: false, at: 2.1), .forward)
            XCTAssertEqual(processor.direction(horizontal: true, at: 2.1), .unknown)
            processor.noteScroll(dx: 0, dy: 4, at: 2.2)
            XCTAssertEqual(processor.direction(horizontal: false, at: 2.15), .unknown, "不能使用比采帧时间更晚的滚轮方向")
            XCTAssertEqual(processor.direction(horizontal: false, at: 2.3), .backward)
            processor.noteScroll(dx: 8, dy: -2, at: 3)
            processor.noteScroll(dx: 0, dy: 0, at: 3.01)
            XCTAssertEqual(processor.direction(horizontal: true, at: 3.1), .backward)
            XCTAssertEqual(processor.direction(horizontal: false, at: 3.1), .unknown)
            XCTAssertEqual(processor.direction(horizontal: true, at: 3.5), .unknown)
            processor.noteScroll(dx: -4, dy: 0, at: 4)
            XCTAssertEqual(processor.direction(horizontal: true, at: 4), .forward)
        }
    }
}
