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

    func testPausedDoesNotPopControls() {
        // 自动切集/缓冲停顿走 setPlaying(false)，不主动
        // 弹出控制栏（用户 2026-12-15）；点按才出。
        let state = PlayerChromeState()
        state.hide()
        XCTAssertFalse(state.showControls)
        state.setPlaying(false)
        XCTAssertFalse(state.showControls)
    }

    func testPauseOSDKeepsCenterPlayButtonUntilResume() {
        // 双击暂停：中间播放圆钮常驻，不走 OSD 计时消失。
        let state = PlayerChromeState()
        state.showOSD(icon: "pause.fill")
        XCTAssertTrue(state.centerPlayButtonVisible)
        XCTAssertNil(state.osdIcon)
        state.clearOSD()
        XCTAssertTrue(state.centerPlayButtonVisible)
        // 点圆钮/双击续播：play OSD 闪现并收起圆钮。
        state.showOSD(icon: "play.fill")
        XCTAssertFalse(state.centerPlayButtonVisible)
        XCTAssertEqual(state.osdIcon, "play.fill")
    }

    func testResumeViaSetPlayingClearsCenterPlayButton() {
        let state = PlayerChromeState()
        state.showOSD(icon: "pause.fill")
        XCTAssertTrue(state.centerPlayButtonVisible)
        state.setPlaying(true)
        XCTAssertFalse(state.centerPlayButtonVisible)
    }

    func testPetalGateResolveActiveToggles() {
        // 解析/缓冲双花瓣互斥门：解析期 resolveActive
        // 为真抑制缓冲花瓣，结束放行（测试后恢复默认）。
        let gate = PlaybackPetalGate.shared
        gate.resolveActive = true
        XCTAssertTrue(gate.resolveActive)
        gate.resolveActive = false
        XCTAssertFalse(gate.resolveActive)
    }

    func testRateLabel() {
        XCTAssertEqual(PlayerChromeOverlay<EmptyView>.rateLabel(1), "1x")
        XCTAssertEqual(PlayerChromeOverlay<EmptyView>.rateLabel(1.5), "1.5x")
        XCTAssertEqual(PlayerChromeOverlay<EmptyView>.rateLabel(0.75), "0.75x")
    }
}
