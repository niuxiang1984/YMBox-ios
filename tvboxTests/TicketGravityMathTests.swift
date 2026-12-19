#if os(iOS)
import XCTest
@testable import TVBox

/// 收藏票根重力漂移的屏幕横轴映射：加速度计是设备坐标，
/// 横屏时重力落在设备 x 轴，恒取 x 会让票根恒往一侧跑满
/// （iPad 横屏只往左）。横屏须取 ±y，竖屏口径不变。
final class TicketGravityMathTests: XCTestCase {
    func testPortraitUsesDeviceX() {
        XCTAssertEqual(
            TicketGravityMath.screenHorizontalComponent(
                x: 0.3, y: -0.95, orientation: .portrait),
            0.3, accuracy: 0.0001)
        XCTAssertEqual(
            TicketGravityMath.screenHorizontalComponent(
                x: -0.3, y: -0.95, orientation: .portrait),
            -0.3, accuracy: 0.0001)
    }

    func testPortraitUpsideDownFlipsDeviceX() {
        XCTAssertEqual(
            TicketGravityMath.screenHorizontalComponent(
                x: 0.3, y: 0.95, orientation: .portraitUpsideDown),
            -0.3, accuracy: 0.0001)
    }

    func testLandscapeUprightIsNeutral() {
        // 横屏端正时重力全在设备 x 轴（约 ±1），屏幕横轴分量为 0，
        // 票根不应恒往一侧跑。
        XCTAssertEqual(
            TicketGravityMath.screenHorizontalComponent(
                x: -1, y: 0, orientation: .landscapeRight),
            0, accuracy: 0.0001)
        XCTAssertEqual(
            TicketGravityMath.screenHorizontalComponent(
                x: 1, y: 0, orientation: .landscapeLeft),
            0, accuracy: 0.0001)
    }

    func testLandscapeRightTiltFollowsScreenSide() {
        // 横屏右：机身顶部朝屏幕左，屏幕右侧低时重力朝机身底部，
        // 设备 y 为负，映射后为正（向右漂）；左侧低则为负。
        XCTAssertGreaterThan(
            TicketGravityMath.screenHorizontalComponent(
                x: -0.95, y: -0.3, orientation: .landscapeRight), 0)
        XCTAssertLessThan(
            TicketGravityMath.screenHorizontalComponent(
                x: -0.95, y: 0.3, orientation: .landscapeRight), 0)
    }

    func testLandscapeLeftTiltFollowsScreenSide() {
        // 横屏左：机身顶部朝屏幕右，屏幕右侧低时设备 y 为正，
        // 向右漂；左侧低则向左漂。
        XCTAssertGreaterThan(
            TicketGravityMath.screenHorizontalComponent(
                x: 0.95, y: 0.3, orientation: .landscapeLeft), 0)
        XCTAssertLessThan(
            TicketGravityMath.screenHorizontalComponent(
                x: 0.95, y: -0.3, orientation: .landscapeLeft), 0)
    }
}
#endif
