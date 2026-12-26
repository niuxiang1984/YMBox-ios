import XCTest
@testable import TVBox

/// 共享控制栏状态：单击显隐、锁定只留解锁钮、暂停不自动隐藏的同步部分。
/// 自动隐藏时长 5s（用户定版，与音频模式同口径），锁定钮 3s，OSD 1s。
@MainActor
final class PlayerChromeStateTests: XCTestCase {
    func testAutoHideIntervals() {
        XCTAssertEqual(PlayerChromeState.autoHideInterval, 5)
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

    func testPreloadProgressMathCapsBelowHundred() {
        // 预拉满目标封顶 99.99%，拉满判定置真 100%。
        XCTAssertEqual(
            PreloadProgressMath.fraction(
                fetchedBytes: 200, targetBytes: 200, totalBytes: 5000),
            0.9999, accuracy: 0.00001)
        XCTAssertEqual(
            PreloadProgressMath.fraction(
                fetchedBytes: 100, targetBytes: 200, totalBytes: 5000),
            0.5, accuracy: 0.00001)
        // 短集总长小于目标：按总长为分母能到封顶。
        XCTAssertEqual(
            PreloadProgressMath.fraction(
                fetchedBytes: 80, targetBytes: 200, totalBytes: 80),
            0.9999, accuracy: 0.00001)
        XCTAssertEqual(PreloadProgressMath.text(fraction: 1), "100.00%")
        XCTAssertEqual(PreloadProgressMath.text(fraction: 0.5), "50.00%")
        // 无备机：预拉 0KB 永不报满，走重备/正式解析。
        XCTAssertFalse(PreloadProgressMath.isReady(
            fraction: 0, fetchedBytes: 0))
        XCTAssertFalse(PreloadProgressMath.isReady(
            fraction: 0.9999, fetchedBytes: 0))
        // 首段拉满即 100%，半拉不报满。
        XCTAssertFalse(PreloadProgressMath.isReady(
            fraction: 0.5, fetchedBytes: 100))
        XCTAssertTrue(PreloadProgressMath.isReady(
            fraction: 0.9999, fetchedBytes: 200))
    }

    func testZeroKBPreloadRetryPolicyBudgetAndBackoff() {
        // HLS 0KB 死预备：首备后重备 2 次封顶，
        // 退避 30→120 秒，耗尽放弃不再无限循环。
        XCTAssertEqual(ZeroKBPreloadRetryPolicy.maxReprepares, 2)
        XCTAssertEqual(
            ZeroKBPreloadRetryPolicy.cooldown(repreparesDone: 0), 30)
        XCTAssertEqual(
            ZeroKBPreloadRetryPolicy.cooldown(repreparesDone: 1), 120)
        XCTAssertNil(
            ZeroKBPreloadRetryPolicy.cooldown(repreparesDone: 2))
        XCTAssertFalse(
            ZeroKBPreloadRetryPolicy.shouldGiveUp(repreparesDone: 0))
        XCTAssertFalse(
            ZeroKBPreloadRetryPolicy.shouldGiveUp(repreparesDone: 1))
        XCTAssertTrue(
            ZeroKBPreloadRetryPolicy.shouldGiveUp(repreparesDone: 2))
        XCTAssertTrue(
            ZeroKBPreloadRetryPolicy.shouldGiveUp(repreparesDone: 3))
    }

    func testPreloadPercentDisplayWindow() {
        XCTAssertEqual(
            StandbyDeferPolicy.standbyStartRemaining(
                outroSeconds: 143), 743)
        XCTAssertTrue(StandbyDeferPolicy.shouldDefer(
            remaining: 2088, outroSeconds: 143))
        XCTAssertFalse(StandbyDeferPolicy.shouldDefer(
            remaining: 743, outroSeconds: 143))
        XCTAssertFalse(StandbyDeferPolicy.shouldDefer(
            remaining: 60, outroSeconds: 0))
    }

    func testStandbyBufferPolicyKeepsEngineBuffering() {
        // 备机不拆：6 秒首查无缓冲不判失败，
        // 同引擎继续缓冲到 120 秒，watchdog 盖住
        // load 耗时+缓冲窗，不提前拆机清零。
        XCTAssertEqual(StandbyBufferPolicy.initialCheckSeconds, 6)
        XCTAssertEqual(StandbyBufferPolicy.keepBufferingSeconds, 120)
        XCTAssertGreaterThan(
            StandbyBufferPolicy.watchdogSeconds,
            StandbyBufferPolicy.keepBufferingSeconds)
        // 手动等备机无缓冲早放弃：启动满 4 秒领先
        // 0 放弃；有领先/可接管不放弃；已失败立即。
        XCTAssertTrue(StandbyBufferPolicy
            .shouldAbandonManualWait(
                standbyElapsed: 4, leadSeconds: 0,
                adoptable: false, failed: false))
        XCTAssertFalse(StandbyBufferPolicy
            .shouldAbandonManualWait(
                standbyElapsed: 4, leadSeconds: 3,
                adoptable: false, failed: false))
        XCTAssertFalse(StandbyBufferPolicy
            .shouldAbandonManualWait(
                standbyElapsed: 2, leadSeconds: 0,
                adoptable: false, failed: false))
        XCTAssertTrue(StandbyBufferPolicy
            .shouldAbandonManualWait(
                standbyElapsed: 0, leadSeconds: 0,
                adoptable: false, failed: true))
    }

    func testEpisodeStartPolicyIdentityGuard() {
        // 换集首帧：旧集片尾位置不进新集，起播片头。
        XCTAssertEqual(EpisodeStartPolicy.resolve(
            identityMatches: false, retrying: true,
            playbackStarted: true, lastKnownPosition: 2576,
            startPosition: 0, introSeconds: 139), 139)
        // 同址重试：续播当前位置。
        XCTAssertEqual(EpisodeStartPolicy.resolve(
            identityMatches: true, retrying: true,
            playbackStarted: true, lastKnownPosition: 2576,
            startPosition: 0, introSeconds: 139), 2576)
        // 自动切集钳片头，手动不钳。
        XCTAssertEqual(EpisodeStartPolicy.autoSwitchStart(
            startPosition: 2576, introSeconds: 139,
            isAutoSwitch: true), 139)
        // 社区片头尾作起播点：换集首帧直达 94s，
        // 自动切集钳制认有效片头不回文件头。
        XCTAssertEqual(EpisodeStartPolicy.resolve(
            identityMatches: false, retrying: false,
            playbackStarted: false, lastKnownPosition: 2576,
            startPosition: 0, introSeconds: 94), 94)
        XCTAssertEqual(EpisodeStartPolicy.autoSwitchStart(
            startPosition: 94, introSeconds: 94,
            isAutoSwitch: true), 94)
        XCTAssertEqual(EpisodeStartPolicy.autoSwitchStart(
            startPosition: 2576, introSeconds: 94,
            isAutoSwitch: true), 94)
        XCTAssertEqual(EpisodeStartPolicy.autoSwitchStart(
            startPosition: 2576, introSeconds: 139,
            isAutoSwitch: false), 2576)
        // 宿主给 0、手动片头 139：抬到片头作 load
        // 初始位置，不文件头起播再 seek（自动标记
        // 关时手动片头同路）。
        XCTAssertEqual(EpisodeStartPolicy.autoSwitchStart(
            startPosition: 0, introSeconds: 139,
            isAutoSwitch: true), 139)
        // 无片头标记：续播点不被钳回文件头。
        XCTAssertEqual(EpisodeStartPolicy.autoSwitchStart(
            startPosition: 500, introSeconds: 0,
            isAutoSwitch: true), 500)
        // 备机同点判定：±2s 内接管，错位不补 seek。
        XCTAssertTrue(EpisodeStartPolicy.standbyMatchesStart(
            standbyStart: 139, startPosition: 140))
        XCTAssertFalse(EpisodeStartPolicy.standbyMatchesStart(
            standbyStart: 0, startPosition: 139))
        XCTAssertFalse(EpisodeStartPolicy.standbyMatchesStart(
            standbyStart: 139, startPosition: 2284))
    }

    func testPreloadProgressModelKeyGuardAndMonotonic() {
        let model = PreloadProgressModel.shared
        model.clear()
        XCTAssertNil(model.fraction)
        model.begin(key: "a")
        XCTAssertEqual(model.fraction, 0)
        model.update(key: "b", fraction: 0.5)
        XCTAssertEqual(model.fraction, 0)
        model.update(key: "a", fraction: 0.5)
        XCTAssertEqual(model.fraction, 0.5)
        // 百分比正常显示推进。
        XCTAssertEqual(model.visibleFraction, 0.5)
        // 乱序回调不回退。
        model.update(key: "a", fraction: 0.3)
        XCTAssertEqual(model.fraction, 0.5)
        model.finish(key: "b")
        XCTAssertEqual(model.fraction, 0.5)
        model.finish(key: "a")
        XCTAssertEqual(model.fraction, 1)
        XCTAssertEqual(model.visibleFraction, 1)
        // 切集消费清旧 key 后旧回调不复活。
        model.clear(key: "a")
        XCTAssertNil(model.fraction)
        model.update(key: "a", fraction: 0.8)
        XCTAssertNil(model.fraction)
    }

    func testPreloadProgressHiddenUntilDisplayWindow() {
        // 首段 16MB 登记、总目标 150MB；百分比离片尾 10 分钟
        // （剩余≤片尾+600 秒）才显示，窗外内部
        // 跟踪不露，reveal 后露出当前值。
        XCTAssertEqual(
            PreloadProgressMath.headTargetBytes,
            16 * 1024 * 1024)
        XCTAssertEqual(
            PreloadProgressMath.targetBytes,
            150 * 1024 * 1024)
        let model = PreloadProgressModel.shared
        model.clear()
        model.begin(
            key: "next",
            targetBytes: PreloadProgressMath.targetBytes,
            visible: false)
        model.update(key: "next", fraction: 0.9999)
        XCTAssertEqual(model.fraction, 0.9999)
        XCTAssertNil(model.visibleFraction)
        // prepare 内同 key 重 begin 保留隐藏。
        model.begin(
            key: "next",
            targetBytes: PreloadProgressMath.targetBytes)
        XCTAssertNil(model.visibleFraction)
        model.update(key: "next", fraction: 0.9999)
        model.reveal(key: "other")
        XCTAssertNil(model.visibleFraction)
        model.reveal(key: "next")
        XCTAssertEqual(model.visibleFraction, 0.9999)
        model.finish(key: "next")
        XCTAssertEqual(model.visibleFraction, 1)
        model.clear(key: "next")
        XCTAssertNil(model.visibleFraction)
    }

    func testPreloadProgressDiagnosticRealData() {
        let model = PreloadProgressModel.shared
        model.clear()
        model.begin(key: "diag", targetBytes: 200 * 1024 * 1024)
        model.update(
            key: "diag", fraction: 0.11,
            fetchedBytes: 22528 * 1024,
            targetBytes: 200 * 1024 * 1024,
            totalBytes: 2600 * 1024 * 1024)
        XCTAssertEqual(model.fetchedBytes, 22528 * 1024)
        XCTAssertEqual(model.targetBytes, 200 * 1024 * 1024)
        XCTAssertTrue(model.diagnosticLine.contains("22528KB"))
        XCTAssertTrue(model.diagnosticLine.contains("11.00%"))
        model.clear(key: "diag")
        XCTAssertTrue(model.diagnosticLine.contains("无活动预载"))
    }

    func testSkipMarkFractions() {
        // 无设置不画；时长未知不画。
        XCTAssertTrue(SkipMarkMath.fractions(
            introSeconds: 0, outroSeconds: 0, duration: 2518).isEmpty)
        XCTAssertTrue(SkipMarkMath.fractions(
            introSeconds: 98, outroSeconds: 120, duration: 0).isEmpty)
        // 片头结束处 + 片尾开始处。
        let fractions = SkipMarkMath.fractions(
            introSeconds: 98, outroSeconds: 120, duration: 2518)
        XCTAssertEqual(fractions.count, 2)
        XCTAssertEqual(fractions[0], 98.0 / 2518, accuracy: 0.00001)
        XCTAssertEqual(fractions[1], 2398.0 / 2518, accuracy: 0.00001)
        // 只设一端只画一个；标记越过总长不画。
        XCTAssertEqual(SkipMarkMath.fractions(
            introSeconds: 98, outroSeconds: 0, duration: 2518).count, 1)
        XCTAssertTrue(SkipMarkMath.fractions(
            introSeconds: 300, outroSeconds: 300, duration: 200).isEmpty)
    }

    func testSeekBarTwoTiers() {
        // 有缓存区间只两档（已播/缓存），不画缓冲档；
        // 无缓存路径（直播/系统内核）保留缓冲档。
        XCTAssertFalse(SeekBarTierMath.showsBufferedTier(cachedCount: 1))
        XCTAssertTrue(SeekBarTierMath.showsBufferedTier(cachedCount: 0))
    }

    func testRateLabel() {
        XCTAssertEqual(PlayerChromeOverlay<EmptyView>.rateLabel(1), "1x")
        XCTAssertEqual(PlayerChromeOverlay<EmptyView>.rateLabel(1.5), "1.5x")
        XCTAssertEqual(PlayerChromeOverlay<EmptyView>.rateLabel(0.75), "0.75x")
    }
}
