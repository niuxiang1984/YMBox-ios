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
        for mode in ["缓冲不足让路降速", "卡顿让路降速",
                     "低电量限速"] {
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
                cap: 2, limit: 4, playing: true,
                mode: "预载恢复爬坡限速"),
            1)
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
        // 2x 领先达 16 秒放行爬坡恢复。
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 16,
                rate: 2))
        // 1x 阈值 12 秒。
        XCTAssertTrue(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 11.9,
                rate: 1))
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 12,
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
                rate: 2), 16)
        XCTAssertEqual(
            SparseMediaCache.resumeHealthThresholdSeconds(
                rate: 1), 12)
    }
}
