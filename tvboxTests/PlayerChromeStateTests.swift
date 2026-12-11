import XCTest
@testable import TVBox

/// 共享控制栏状态：单击显隐、锁定只留解锁钮、暂停不自动隐藏的同步部分。
/// 自动隐藏时长对齐 Android idleHideMillis=10s，锁定钮 3s，OSD 1s。
@MainActor
final class PlayerChromeStateTests: XCTestCase {
    func testAutoHideIntervalsAlignAndroid() {
        XCTAssertEqual(PlayerChromeState.autoHideInterval, 10)
        XCTAssertEqual(PlayerChromeState.lockButtonHideInterval, 3)
        XCTAssertEqual(PlayerChromeState.osdInterval, 1)
    }

    func testToggleControlsShowsAndHides() {
        let state = PlayerChromeState()
        XCTAssertTrue(state.showControls)
        state.toggleControls()
        XCTAssertFalse(state.showControls)
        state.toggleControls()
        XCTAssertTrue(state.showControls)
    }

    func testLockHidesControlsAndShowsUnlockButton() {
        let state = PlayerChromeState()
        state.lock()
        XCTAssertTrue(state.locked)
        XCTAssertFalse(state.showControls)
        XCTAssertTrue(state.lockButtonVisible)
        // 锁定态单击只闪现解锁钮，不显示控制栏。
        state.toggleControls()
        XCTAssertFalse(state.showControls)
        XCTAssertTrue(state.lockButtonVisible)
        state.unlock()
        XCTAssertFalse(state.locked)
        XCTAssertTrue(state.showControls)
    }

    func testPausedKeepsControlsVisible() {
        let state = PlayerChromeState()
        state.hide()
        XCTAssertFalse(state.showControls)
        state.setPlaying(false)
        XCTAssertTrue(state.showControls)
    }

    func testRateLabel() {
        XCTAssertEqual(PlayerChromeOverlay<EmptyView>.rateLabel(1), "1x")
        XCTAssertEqual(PlayerChromeOverlay<EmptyView>.rateLabel(1.5), "1.5x")
        XCTAssertEqual(PlayerChromeOverlay<EmptyView>.rateLabel(0.75), "0.75x")
    }
}
