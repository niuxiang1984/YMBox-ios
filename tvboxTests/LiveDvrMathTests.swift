import XCTest
@testable import TVBox

final class LiveDvrMathTests: XCTestCase {
    func testSeekableNeedsThirtySecondWindow() {
        XCTAssertFalse(LiveDvrMath.isSeekable(start: 100, edge: 120))
        XCTAssertTrue(LiveDvrMath.isSeekable(start: 100, edge: 600))
        XCTAssertFalse(LiveDvrMath.isSeekable(start: 0, edge: .nan))
    }

    func testLagAndText() {
        XCTAssertEqual(LiveDvrMath.lag(edge: 600, current: 540), 60)
        XCTAssertEqual(LiveDvrMath.lag(edge: 600, current: 610), 0)
        XCTAssertEqual(LiveDvrMath.lagText(45), "45秒")
        XCTAssertEqual(LiveDvrMath.lagText(125), "2:05")
    }

    func testOverWindowJumpsToEdge() {
        XCTAssertTrue(LiveDvrMath.shouldJumpToEdge(current: 100, start: 200))
        XCTAssertFalse(LiveDvrMath.shouldJumpToEdge(current: 199, start: 200))
        XCTAssertFalse(LiveDvrMath.shouldJumpToEdge(current: 0, start: 0))
    }

    func testClampSeekInsideWindow() {
        XCTAssertEqual(
            LiveDvrMath.clampSeek(50, start: 100, edge: 600), 100)
        XCTAssertEqual(
            LiveDvrMath.clampSeek(600, start: 100, edge: 600), 598)
        XCTAssertEqual(
            LiveDvrMath.clampSeek(300, start: 100, edge: 600), 300)
    }
}
