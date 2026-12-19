import XCTest
@testable import TVBox

/// 连续预缓存并发：全速档满档不让路、让路档收 1 路、
/// 403/429 降级减半最低 1 路。
final class SparseMediaCacheConcurrencyTests: XCTestCase {
    func testDegradedConcurrencyHalvesToMinimumOne() {
        XCTAssertEqual(
            SparseMediaCache.degradedConcurrency(current: 4, cap: 4),
            2)
        XCTAssertEqual(
            SparseMediaCache.degradedConcurrency(current: 2, cap: 4),
            1)
        XCTAssertEqual(
            SparseMediaCache.degradedConcurrency(current: 1, cap: 4),
            1)
        // 回环硬顶 2 路时按有效并发减半。
        XCTAssertEqual(
            SparseMediaCache.degradedConcurrency(current: 4, cap: 2),
            1)
    }

    func testDesiredConcurrencyFullSpeedAndPausedUseCap() {
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 4, playing: true, mode: "全速"),
            4)
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 2, limit: 4, playing: true, mode: "全速"),
            2)
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 2, playing: false,
                mode: "缓冲不足让路降速"),
            2)
    }

    func testDesiredConcurrencyYieldingDropsToOne() {
        // 让路档 2 路（聚合限速节拍兜底，单路受
        // CDN 单连接限速到不了档位速率）；卡顿/
        // 低电量仍 1 路。
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 4, playing: true,
                mode: "缓冲不足让路降速"),
            2)
        for mode in ["卡顿让路降速", "低电量限速"] {
            XCTAssertEqual(
                SparseMediaCache.desiredConcurrency(
                    cap: 4, limit: 4, playing: true, mode: mode),
                1, mode)
        }
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 4, playing: true,
                mode: "seek宽限限速"),
            2)
    }
}

/// 淘汰批量腾位（2026-12-18 提示同刻卡 5 秒）：
/// 缓存满时单轮多腾一批，后续块写入不再每 4MB
/// 触发一轮全盘扫描淘汰。
extension SparseMediaCacheConcurrencyTests {
    func testEvictionBatchFreesHeadroomBeyondTarget() {
        let mb: Int64 = 1024 * 1024
        // 2GB 上限：批量按目标一半约 1GB。
        XCTAssertEqual(
            SparseMediaCache.evictionBatchBytes(
                targetBytes: 2048 * mb),
            1024 * mb)
        XCTAssertEqual(
            SparseMediaCache.effectiveEvictTarget(
                limitBytes: 2048 * mb,
                targetBytes: 2044 * mb),
            2044 * mb - 1022 * mb)
        // 更大上限 1GB 封顶。
        XCTAssertEqual(
            SparseMediaCache.evictionBatchBytes(
                targetBytes: 4096 * mb),
            1024 * mb)
        // 小上限按目标一半，不一次删空。
        XCTAssertEqual(
            SparseMediaCache.evictionBatchBytes(
                targetBytes: 512 * mb),
            256 * mb)
        XCTAssertEqual(
            SparseMediaCache.evictionBatchBytes(
                targetBytes: 64 * mb),
            32 * mb)
        // 目标为 0 不产生负批量。
        XCTAssertEqual(
            SparseMediaCache.effectiveEvictTarget(
                limitBytes: 2048 * mb, targetBytes: 0),
            0)
        // 未指定目标时以限额为目标再减批量。
        XCTAssertEqual(
            SparseMediaCache.effectiveEvictTarget(
                limitBytes: 2048 * mb, targetBytes: nil),
            2048 * mb - 1024 * mb)
    }
}

/// 预载恢复错峰（2026-12-18 fbb536d 真机仍卡）：
/// 闸门归零后冷却期内播放中轮询不得绕过延迟提前
/// 重启预缓存；seek 换锚点/暂停不被冷却挡；爬坡
/// 档收 1 路。
extension SparseMediaCacheConcurrencyTests {
    func testPrefetchResumeCooldownDefersPollingRestart() {
        let now = Date()
        let until = now.addingTimeInterval(6)
        XCTAssertTrue(
            SparseMediaCache.shouldDeferPrefetchResume(
                now: now, cooldownUntil: until,
                forceRestart: false, playing: true))
        // 冷却已过放行。
        XCTAssertFalse(
            SparseMediaCache.shouldDeferPrefetchResume(
                now: until, cooldownUntil: until,
                forceRestart: false, playing: true))
        // seek 强制重启不被冷却挡。
        XCTAssertFalse(
            SparseMediaCache.shouldDeferPrefetchResume(
                now: now, cooldownUntil: until,
                forceRestart: true, playing: true))
        // 暂停全速口径不变，不延后。
        XCTAssertFalse(
            SparseMediaCache.shouldDeferPrefetchResume(
                now: now, cooldownUntil: until,
                forceRestart: false, playing: false))
        XCTAssertEqual(
            SparseMediaCache.preloadResumeCooldownSeconds, 6)
        XCTAssertEqual(
            SparseMediaCache.preloadResumeRampSeconds, 10)
    }

    func testResumeRampConcurrencyDropsToOne() {
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 4, playing: true,
                mode: "预载恢复爬坡限速"),
            2)
    }
}

/// 前台优先健康门（2026-12-18 真机：提示不卡、
/// 冷却恢复时卡死）：恢复须缓冲领先达阈值，卡顿/
/// 保持期不恢复；seek/暂停口径不变。
extension SparseMediaCacheConcurrencyTests {
    func testForegroundHealthGateHoldsResumeUntilBufferHealthy() {
        let now = Date()
        let past = now.addingTimeInterval(-1)
        // 2x 领先 0.1 秒（真机卡死值）不恢复。
        XCTAssertTrue(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 0.1,
                rate: 2))
        // 2x 领先达 10 秒放行爬坡恢复（AE 2x 缓冲
        // 上限约 20 墙钟秒，旧 16 贴上限长期挡恢复）。
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 10,
                rate: 2))
        // 1x 阈值 8 秒。
        XCTAssertTrue(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 7.9,
                rate: 1))
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 8,
                rate: 1))
        // 卡顿中/保持期内领先再高也不恢复。
        XCTAssertTrue(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: true, bufferAheadSeconds: 30,
                rate: 2))
        XCTAssertTrue(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now,
                holdUntil: now.addingTimeInterval(10),
                gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 30,
                rate: 2))
        // 领先未知不恢复。
        XCTAssertTrue(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: nil,
                rate: 2))
        // 门未武装（首启）不拦，保起播缓存速度。
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: false,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 0.1,
                rate: 2))
        // seek 强制重启/暂停不被健康门挡。
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: true,
                struggling: true, bufferAheadSeconds: 0.1,
                rate: 2))
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: false, forceRestart: false,
                struggling: false, bufferAheadSeconds: 0.1,
                rate: 2))
        XCTAssertEqual(
            SparseMediaCache.foregroundHoldSeconds, 10)
        XCTAssertEqual(
            SparseMediaCache.resumeHealthThresholdSeconds(
                rate: 2), 10)
        XCTAssertEqual(
            SparseMediaCache.resumeHealthThresholdSeconds(
                rate: 1), 8)
        // 让路滞回阈值须在 AE 缓冲可达区间内：
        // 2x 上限约 20 墙钟秒，退出线 12 可达，
        // 旧退出线 24 永不可达锁死让路档。
        XCTAssertEqual(
            SparseMediaCache.yieldThresholds(rate: 2).enter, 8)
        XCTAssertEqual(
            SparseMediaCache.yieldThresholds(rate: 2).exit, 12)
        XCTAssertEqual(
            SparseMediaCache.yieldThresholds(rate: 1).exit, 14)
    }
}

/// seek 落地换锚点（2026-12-18 用户疑拖动后仍从
/// 后面缓存）：松手新点优先连续缓存，旧段保留；
/// 小幅 seek 不重启，回拖/越前沿重启。
extension SparseMediaCacheConcurrencyTests {
    func testSeekRestartAnchorsAtNewPosition() {
        // 向前拖远：重启到新点。
        XCTAssertTrue(
            SparseMediaCache.shouldRestartPrefetchForPosition(
                fraction: 0.85, anchor: 0.10, frontier: 0.40,
                forceRestart: true))
        // 向后拖远：重启到新点，不继续旧前沿。
        XCTAssertTrue(
            SparseMediaCache.shouldRestartPrefetchForPosition(
                fraction: 0.10, anchor: 0.85, frontier: 0.95,
                forceRestart: true))
        // 小幅 seek（0.2% 内）继续原流。
        XCTAssertFalse(
            SparseMediaCache.shouldRestartPrefetchForPosition(
                fraction: 0.501, anchor: 0.500, frontier: 0.80,
                forceRestart: true))
        // 非强制轮询发现回拖到锚点后方：重启。
        XCTAssertTrue(
            SparseMediaCache.shouldRestartPrefetchForPosition(
                fraction: 0.10, anchor: 0.85, frontier: 0.95,
                forceRestart: false))
        // 非强制轮询播放点越过前沿 1% 以上：重启。
        XCTAssertTrue(
            SparseMediaCache.shouldRestartPrefetchForPosition(
                fraction: 0.90, anchor: 0.85, frontier: 0.88,
                forceRestart: false))
        // 正常播放锚点与前沿之间：不重启。
        XCTAssertFalse(
            SparseMediaCache.shouldRestartPrefetchForPosition(
                fraction: 0.60, anchor: 0.58, frontier: 0.80,
                forceRestart: false))
    }
}

/// 连续预缓存按片头片尾范围（2026-12-18 对齐 Rex）：
/// 起点片头结束、终点片尾开始，范围外不预缓存；
/// 无标记/短集整集。
extension SparseMediaCacheConcurrencyTests {
    func testPrefetchRangeFromSkipMarks() {
        // 2700 秒集，片头 98、片尾 120。
        let range = SparseMediaCache.prefetchRange(
            durationSeconds: 2700, introSeconds: 98,
            outroSeconds: 120)
        XCTAssertEqual(range.lowerBound, 98.0 / 2700, accuracy: 0.0001)
        XCTAssertEqual(range.upperBound, 1 - 120.0 / 2700,
                       accuracy: 0.0001)
        // 只设片头/只设片尾。
        XCTAssertEqual(
            SparseMediaCache.prefetchRange(
                durationSeconds: 2700, introSeconds: 98,
                outroSeconds: 0).upperBound, 1)
        XCTAssertEqual(
            SparseMediaCache.prefetchRange(
                durationSeconds: 2700, introSeconds: 0,
                outroSeconds: 120).lowerBound, 0)
        // 无标记/时长未知整集。
        XCTAssertEqual(
            SparseMediaCache.prefetchRange(
                durationSeconds: 2700, introSeconds: 0,
                outroSeconds: 0), 0...1)
        XCTAssertEqual(
            SparseMediaCache.prefetchRange(
                durationSeconds: 0, introSeconds: 98,
                outroSeconds: 120), 0...1)
        // 短集范围不足 10 秒整集，不空转。
        XCTAssertEqual(
            SparseMediaCache.prefetchRange(
                durationSeconds: 205, introSeconds: 100,
                outroSeconds: 100), 0...1)
    }

    func testClampedPrefetchFraction() {
        let range = 0.04...0.95
        // 片头前钳到片头结束处起拉。
        XCTAssertEqual(
            SparseMediaCache.clampedPrefetchFraction(
                0.01, range: range), 0.04)
        // 范围内不变。
        XCTAssertEqual(
            SparseMediaCache.clampedPrefetchFraction(
                0.5, range: range), 0.5)
        // 片尾后钳到终点（调用方判定不启动）。
        XCTAssertEqual(
            SparseMediaCache.clampedPrefetchFraction(
                0.99, range: range), 0.95)
    }

    func testPrefetchEndBlock() {
        let total: Int64 = 100 * 4 * 1024 * 1024
        // 整集到尾块。
        XCTAssertEqual(
            SparseMediaCache.prefetchEndBlock(
                total: total, upperFraction: 1), 100)
        // 片尾开始处在第 95 块内：含该块、其后不拉。
        XCTAssertEqual(
            SparseMediaCache.prefetchEndBlock(
                total: total, upperFraction: 0.951), 96)
        XCTAssertEqual(
            SparseMediaCache.prefetchEndBlock(
                total: total, upperFraction: 0.95), 95)
    }
}

/// Rex 预缓存策略：暂停 15 分钟后渐降 4MB/s、
/// 恢复播放渐提速、切后台暂停停播放不停。
extension SparseMediaCacheConcurrencyTests {
    func testPausedPrefetchRateTapersToFloor() {
        XCTAssertNil(SparseMediaCache
            .pausedPrefetchRateMBps(leadSeconds: 899))
        XCTAssertEqual(SparseMediaCache
            .pausedPrefetchRateMBps(leadSeconds: 900), 32)
        XCTAssertEqual(SparseMediaCache
            .pausedPrefetchRateMBps(leadSeconds: 1200), 16)
        XCTAssertEqual(SparseMediaCache
            .pausedPrefetchRateMBps(leadSeconds: 1800), 4)
        XCTAssertEqual(SparseMediaCache
            .pausedPrefetchRateMBps(leadSeconds: 3600), 4)
    }

    func testResumeRampRateStepsUp() {
        XCTAssertEqual(SparseMediaCache
            .resumeRampRateMBps(elapsedSeconds: 0), 4)
        XCTAssertEqual(SparseMediaCache
            .resumeRampRateMBps(elapsedSeconds: 4), 8)
        XCTAssertEqual(SparseMediaCache
            .resumeRampRateMBps(elapsedSeconds: 8), 16)
        XCTAssertNil(SparseMediaCache
            .resumeRampRateMBps(elapsedSeconds: 10))
    }

    func testBackgroundStopOnlyWhenPaused() {
        XCTAssertTrue(SparseMediaCache
            .shouldStopPrefetchInBackground(playing: false))
        XCTAssertFalse(SparseMediaCache
            .shouldStopPrefetchInBackground(playing: true))
    }

    func testPausedTaperConcurrency() {
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 4, playing: false,
                mode: "暂停减速"),
            2)
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 4, playing: true,
                mode: "恢复播放提速"),
            2)
    }

    func testUnavailableBackoff() {
        XCTAssertEqual(
            SparseMediaCache.unavailableBackoffSeconds(attempt: 1), 30)
        XCTAssertEqual(
            SparseMediaCache.unavailableBackoffSeconds(attempt: 2), 60)
        XCTAssertEqual(
            SparseMediaCache.unavailableBackoffSeconds(attempt: 3), 120)
        XCTAssertEqual(
            SparseMediaCache.unavailableBackoffSeconds(attempt: 9), 240)
    }
}
