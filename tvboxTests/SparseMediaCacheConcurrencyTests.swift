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
                mode: "串行爬坡2MB/s"),
            1)
    }

    func testSerialRampSlowToFullAndRetracts() {
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 0, aheadSeconds: 30,
            struggling: false, playing: true,
            recentFormalMiss: false), 2)
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 4, aheadSeconds: 30,
            struggling: false, playing: true,
            recentFormalMiss: false), 4)
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 8, aheadSeconds: 30,
            struggling: false, playing: true,
            recentFormalMiss: false), 8)
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 12, aheadSeconds: 30,
            struggling: false, playing: true,
            recentFormalMiss: false), 16)
        XCTAssertNil(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 15, aheadSeconds: 30,
            struggling: false, playing: true,
            recentFormalMiss: false))
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 60, aheadSeconds: 3,
            struggling: false, playing: true,
            recentFormalMiss: false), 0.25)
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 60, aheadSeconds: 30,
            struggling: true, playing: true,
            recentFormalMiss: false), 0.25)
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 60, aheadSeconds: 30,
            struggling: false, playing: true,
            recentFormalMiss: true), 0.25)
        // 正式预缓存阶段 miss 不压档：lead 健康满15秒
        // 全速，lead 墙钟<4 收2、<2 收0.25。
        XCTAssertNil(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 60, aheadSeconds: 20,
            struggling: false, playing: true,
            recentFormalMiss: true, stage: .formalPrecache))
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 60, aheadSeconds: 3,
            struggling: false, playing: true,
            recentFormalMiss: true, stage: .formalPrecache), 2)
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 60, aheadSeconds: 1,
            struggling: false, playing: true,
            recentFormalMiss: false, stage: .formalPrecache),
            0.25)
        XCTAssertEqual(SparseMediaCache.serialQuietSeconds, 5)
        // 码率下限（2026-12-23 21:36 夸克 4729MB/
        // 2729s 码率约1.73MB/s，2倍速下限约5.2）：
        // lead 见底/爬坡起步都不低于下限，不自伤。
        let floor = SparseMediaCache.formalPrecacheFloorMBps(
            totalBytes: 4729 * 1024 * 1024,
            durationSeconds: 2729, rate: 2)
        XCTAssertEqual(floor, 5.2, accuracy: 0.05)
        for ahead in [0.5, 1.9, 3.8] {
            XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
                elapsedSeconds: 60, aheadSeconds: ahead,
                struggling: false, playing: true,
                stage: .formalPrecache,
                formalFloorMBps: floor), floor)
        }
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 0, aheadSeconds: 20,
            struggling: false, playing: true,
            stage: .formalPrecache,
            formalFloorMBps: floor), floor)
        // 总长未知回退 4；下限不串下一集阶段。
        XCTAssertEqual(SparseMediaCache.formalPrecacheFloorMBps(
            totalBytes: 0, durationSeconds: 2729, rate: 2), 4)
        XCTAssertEqual(SparseMediaCache.serialRampRateMBps(
            elapsedSeconds: 60, aheadSeconds: 3,
            struggling: false, playing: true,
            stage: .nextPrecache,
            formalFloorMBps: floor), 0.25)
        // 下限档放宽路数（聚合节拍封顶不变）。
        XCTAssertEqual(SparseMediaCache.desiredConcurrency(
            cap: 4, limit: 4, playing: true,
            mode: "串行爬坡5.2MB/s", rateMBps: floor), 3)
        XCTAssertEqual(SparseMediaCache.desiredConcurrency(
            cap: 4, limit: 4, playing: true,
            mode: "串行爬坡2MB/s", rateMBps: 2), 2)
    }

    func testNextEpisodeCheckpointAndTarget() {
        XCTAssertEqual(
            PreloadProgressMath.nextEpisodeTargetBytes,
            PreloadProgressMath.headTargetBytes)
        XCTAssertEqual(
            PreloadProgressMath
                .nextEpisodeStandbyBufferByteLimit,
            200 * 1024 * 1024)
    }

    func testPaceSuspendDelayInBlockTrueThrottling() {
        let mb = 1048576.0
        // 头 256KB 免限速额度内不挂起。
        XCTAssertEqual(
            SparseMediaCache.paceSuspendDelay(
                receivedBytes: 256 * 1024, elapsed: 0,
                rateBytesPerSecond: 4 * mb), 0)
        // 4MB 块 0.22 秒全速拉完、封顶 4MB/s：
        // 应挂起约 (4MB-256KB)/4MBps-0.22 ≈ 0.72 秒，
        // 不再整块突发后睡摊平均。
        XCTAssertEqual(
            SparseMediaCache.paceSuspendDelay(
                receivedBytes: 4 * 1024 * 1024,
                elapsed: 0.22,
                rateBytesPerSecond: 4 * mb),
            0.7175, accuracy: 0.001)
        // 已按速率匀速到达不挂起；速率 0 不挂起。
        XCTAssertEqual(
            SparseMediaCache.paceSuspendDelay(
                receivedBytes: 4 * 1024 * 1024,
                elapsed: 2,
                rateBytesPerSecond: 4 * mb), 0)
        XCTAssertEqual(
            SparseMediaCache.paceSuspendDelay(
                receivedBytes: 4 * 1024 * 1024,
                elapsed: 0,
                rateBytesPerSecond: 0), 0)
        // 最低档 0.75MB/s 收 1MB 应挂起约 1 秒。
        XCTAssertEqual(
            SparseMediaCache.paceSuspendDelay(
                receivedBytes: 1024 * 1024, elapsed: 0,
                rateBytesPerSecond: 0.75 * mb),
            1.0, accuracy: 0.001)
    }

    func testDemandMissExclusiveHoldOnlyInsideFrontier() {
        // 100 块文件，前沿 14%：播放点未知退回旧口径
        // 只看真洞；前沿前方未命中不武装。旧 +2 块
        // 容差已删：正式读点贴前沿时把「没追上」误
        // 判成洞，独占窗连环刷新自锁预缓存
        // （2026-12-21 16:15 诊断前沿 5%→6% 块
        // 50/53/56 连环独占、均速 3.9MB/s）。
        let total: Int64 = 100 * SparseMediaCache.blockSize
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 10, total: total, frontier: 0.14))
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 15, total: total, frontier: 0.14))
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 20, total: total, frontier: 0.14))
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 99, total: total, frontier: 0.14))
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 0, total: 0, frontier: 0.14))
    }

    func testDemandMissExclusiveHoldNeedsDemandAndUnhealthy() {
        // 前沿 94%、播放点 86%、缓冲领先分数 2%：
        // scrub 探索远读落在 67% 的洞里，离需求窗
        // 远，不武装（同诊断块 585/490/418 连环独
        // 占掐停预缓存）。
        let total: Int64 = 100 * SparseMediaCache.blockSize
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 67, total: total, frontier: 0.94,
                playheadFraction: 0.86,
                bufferAheadFraction: 0.02,
                aheadSeconds: 3))
        // 需求窗内真洞但领先健康 25 秒：不武装，预
        // 缓存全速追赶填洞。
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 87, total: total, frontier: 0.94,
                playheadFraction: 0.86,
                bufferAheadFraction: 0.02,
                aheadSeconds: 25))
        // 需求窗内真洞且领先跌破 8 秒：武装。
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 87, total: total, frontier: 0.94,
                playheadFraction: 0.86,
                bufferAheadFraction: 0.02,
                aheadSeconds: 3))
        // 真卡顿：需求窗内真洞领先再高也武装。
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 87, total: total, frontier: 0.94,
                playheadFraction: 0.86,
                bufferAheadFraction: 0.02,
                aheadSeconds: 25, struggling: true))
        // 领先未知：需求窗内真洞武装防饿死。
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 87, total: total, frontier: 0.94,
                playheadFraction: 0.86,
                bufferAheadFraction: nil,
                aheadSeconds: nil))
    }

    func testDemandMissExclusiveHoldWidensLowerBoundWhenUnhealthy() {
        // 2026-12-22 百度长集：前沿 94%、播放点时间
        // 约 80%、未命中字节 72%（变码率时间/字节错
        // 位 8 个百分点），领先掉 0。旧 ±1% 窗挡住
        // 武装；不健康时下界放宽 -15% 后真洞武装。
        let total: Int64 = 100 * SparseMediaCache.blockSize
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 72, total: total, frontier: 0.94,
                playheadFraction: 0.80,
                bufferAheadFraction: 0,
                aheadSeconds: 0))
        // 真卡顿领先虚高也放宽。
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 72, total: total, frontier: 0.94,
                playheadFraction: 0.80,
                bufferAheadFraction: 0.02,
                aheadSeconds: 25, struggling: true))
        // 领先健康不放宽：同位置不武装，不误掐预缓存。
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 72, total: total, frontier: 0.94,
                playheadFraction: 0.80,
                bufferAheadFraction: 0.02,
                aheadSeconds: 25))
        // 放宽下界封顶 -15%：播放点 86% 时 71% 刚
        // 好武装，67% 探索远读（差 19 个百分点）仍
        // 不武装。
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 71, total: total, frontier: 0.94,
                playheadFraction: 0.86,
                bufferAheadFraction: 0.02,
                aheadSeconds: 3))
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 67, total: total, frontier: 0.94,
                playheadFraction: 0.86,
                bufferAheadFraction: 0.02,
                aheadSeconds: 3))
        // 领先未知算不健康，同几何放宽武装。
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 72, total: total, frontier: 0.94,
                playheadFraction: 0.80,
                bufferAheadFraction: nil,
                aheadSeconds: nil))
        // 放宽不越真洞条件：前沿前方未命中仍不武装。
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 95, total: total, frontier: 0.94,
                playheadFraction: 0.80,
                bufferAheadFraction: 0,
                aheadSeconds: 0, struggling: true))
    }

    func testHoleFillExtensionOnlyInsideSegment() {
        // 首排目标 miss+2=615：段内新未命中 614 延
        // 长到 618、622 段内再延长到 626，连续缺段
        // 洞填跑在播放点前方不被逐块取消。
        XCTAssertEqual(
            SparseMediaCache.holeFillExtendedEnd(
                currentEnd: 615, segmentStart: 613, missIndex: 614), 618)
        XCTAssertEqual(
            SparseMediaCache.holeFillExtendedEnd(
                currentEnd: 618, segmentStart: 613, missIndex: 615), 619)
        XCTAssertEqual(
            SparseMediaCache.holeFillExtendedEnd(
                currentEnd: 622, segmentStart: 613, missIndex: 622), 626)
        // 段外未命中不延长，调用方取消重排。
        XCTAssertNil(
            SparseMediaCache.holeFillExtendedEnd(
                currentEnd: 615, segmentStart: 613, missIndex: 616))
        XCTAssertNil(
            SparseMediaCache.holeFillExtendedEnd(
                currentEnd: 615, segmentStart: 613, missIndex: 700))
        // 向后 seek 到段起点之前不延长，取消重排，
        // 不保住旧段与新播放点抢上游。
        XCTAssertNil(
            SparseMediaCache.holeFillExtendedEnd(
                currentEnd: 700, segmentStart: 613, missIndex: 500))
    }

    func testExplorationDeferCapCoversPreloadHead() {
        // 20:35 诊断延后 6 秒后探索照样拉块抢
        // 上游，首段 118 秒 0KB；封顶须盖住首段
        // 落盘窗口（健康复判放行不在此纯函数）。
        XCTAssertEqual(
            SparseMediaCache.explorationDeferCapSeconds, 30)
    }

    func testSerialRampInternalLaneCap() {
        XCTAssertEqual(
            SparseMediaCache.preloadLanes(rateMBps: 2), 1)
        XCTAssertEqual(
            SparseMediaCache.preloadLanes(rateMBps: nil), 4)
    }

    func testPartialBlockResumeOffset() {
        let expected = SparseMediaCache.blockSize
        XCTAssertEqual(
            SparseMediaCache.partialResumeOffset(
                partialBytes: 0, expected: expected), 0)
        XCTAssertEqual(
            SparseMediaCache.partialResumeOffset(
                partialBytes: 1_500_000,
                expected: expected), 1_500_000)
        // 已存满/越界是坏文件，整块重拉不拼数据。
        XCTAssertEqual(
            SparseMediaCache.partialResumeOffset(
                partialBytes: expected,
                expected: expected), 0)
        XCTAssertEqual(
            SparseMediaCache.partialResumeOffset(
                partialBytes: expected + 1,
                expected: expected), 0)
    }

    func testContentRangeStartParsing() {
        XCTAssertEqual(
            SparseMediaCache.contentRangeStart(
                "bytes 1500000-4194303/5727000000"),
            1_500_000)
        XCTAssertEqual(
            SparseMediaCache.contentRangeStart(
                "bytes 0-4194303/5727000000"), 0)
        XCTAssertNil(
            SparseMediaCache.contentRangeStart(nil))
        XCTAssertNil(
            SparseMediaCache.contentRangeStart("bytes */123"))
    }

    func testProbeVerdictOnly200WithoutContentRangeIsPermanent() {
        // 206 + Content-Range 总长可解析才可缓存。
        XCTAssertEqual(
            SparseMediaCache.probeVerdict(
                statusCode: 206,
                contentRange: "bytes 0-1048575/5727000000"),
            .cacheable(total: 5_727_000_000))
        // 仅 200 且无 Content-Range 是真不支持 Range，
        // 记永久不可缓存。
        XCTAssertEqual(
            SparseMediaCache.probeVerdict(
                statusCode: 200, contentRange: nil),
            .permanentlyUncacheable)
        XCTAssertEqual(
            SparseMediaCache.probeVerdict(
                statusCode: 200, contentRange: "  "),
            .permanentlyUncacheable)
        // spider 回环瞬时拒绝的非 206 一律瞬时失败
        // （负缓存重试），不许再永久毒化同地址。
        for status in [301, 400, 401, 403, 404, 416,
                       429, 500, 502, 503] {
            XCTAssertEqual(
                SparseMediaCache.probeVerdict(
                    statusCode: status, contentRange: nil),
                .transientFailure, "status=\(status)")
        }
        // 200 带 Content-Range 不是真不支持 Range
        // 的证据，同样只记负缓存。
        XCTAssertEqual(
            SparseMediaCache.probeVerdict(
                statusCode: 200,
                contentRange: "bytes 0-1048575/5727000000"),
            .transientFailure)
        // 206 无总长（缺失/星号/零）按瞬时失败重试，
        // 不记永久。
        for cr in [nil, "bytes 0-1048575/*",
                   "bytes 0-1048575/0"] as [String?] {
            XCTAssertEqual(
                SparseMediaCache.probeVerdict(
                    statusCode: 206, contentRange: cr),
                .transientFailure, "cr=\(cr ?? "nil")")
        }
        // 负缓存 TTL 已从 30 秒缩到 8~10 秒区间。
        XCTAssertGreaterThanOrEqual(
            SparseMediaCache.probeFailureNegativeTTLSeconds, 8)
        XCTAssertLessThanOrEqual(
            SparseMediaCache.probeFailureNegativeTTLSeconds, 10)
    }

    func testPreloadPartialTrackerCountsPartialBytes() {
        // 百分比计部分字节：涓流未凑满整块也推进，
        // 块完成摘部分计数不重复计。
        let tracker =
            SparseMediaCache.PreloadPartialTracker()
        XCTAssertNil(tracker.notePartial(
            index: 0, bytes: 100_000))
        XCTAssertEqual(
            tracker.notePartial(index: 0, bytes: 300_000),
            300_000)
        XCTAssertEqual(tracker.total, 300_000)
        XCTAssertEqual(
            tracker.noteFinished(
                index: 0,
                bytes: SparseMediaCache.blockSize),
            SparseMediaCache.blockSize)
        XCTAssertEqual(
            tracker.total, SparseMediaCache.blockSize)
        // 断块收尾部分字节仍计入已备（可续拉）。
        _ = tracker.notePartial(index: 1, bytes: 500_000)
        XCTAssertEqual(
            tracker.noteFinished(index: 1, bytes: 500_000),
            SparseMediaCache.blockSize + 500_000)
    }

    func testDemandMissYieldsPreloadOnlyDemandOrUnhealthy() {
        // 播放点 80%、缓冲领先分数 2%、领先健康
        // 20 秒：scrub 探索远读 65% 不让预载让路
        // （2026-12-21 17:54 诊断块 537/525/800
        // 非独占连环真停，50MB 不限速仍拉 36 秒）。
        let total: Int64 = 100 * SparseMediaCache.blockSize
        XCTAssertFalse(
            SparseMediaCache.demandMissYieldsPreload(
                missIndex: 65, total: total,
                playheadFraction: 0.80,
                bufferAheadFraction: 0.02,
                aheadSeconds: 20))
        // 需求窗内未命中（含片尾前沿前方现拉）领先
        // 再高也让路。
        XCTAssertTrue(
            SparseMediaCache.demandMissYieldsPreload(
                missIndex: 81, total: total,
                playheadFraction: 0.80,
                bufferAheadFraction: 0.02,
                aheadSeconds: 20))
        // 正式不健康：远读也让路。
        XCTAssertTrue(
            SparseMediaCache.demandMissYieldsPreload(
                missIndex: 65, total: total,
                playheadFraction: 0.80,
                bufferAheadFraction: 0.02,
                aheadSeconds: 3))
        XCTAssertTrue(
            SparseMediaCache.demandMissYieldsPreload(
                missIndex: 65, total: total,
                playheadFraction: 0.80,
                bufferAheadFraction: 0.02,
                aheadSeconds: 20, struggling: true))
        XCTAssertTrue(
            SparseMediaCache.demandMissYieldsPreload(
                missIndex: 65, total: total,
                playheadFraction: 0.80,
                bufferAheadFraction: nil,
                aheadSeconds: nil))
        // 播放点未知退回旧口径让路。
        XCTAssertTrue(
            SparseMediaCache.demandMissYieldsPreload(
                missIndex: 65, total: total,
                playheadFraction: nil,
                bufferAheadFraction: 0.02,
                aheadSeconds: 20))
    }

    func testPreloadMissHoldSeconds() {
        XCTAssertEqual(
            SparseMediaCache.preloadMissHoldSeconds(
                armsExclusive: true), 10)
        XCTAssertEqual(
            SparseMediaCache.preloadMissHoldSeconds(
                armsExclusive: false), 3)
    }

    func testDemandMissCancelsPreloadFlightOnlyWhenUnhealthy() {
        // lead 健康非独占 miss 不取消在途首段块。
        XCTAssertFalse(
            SparseMediaCache.demandMissCancelsPreloadFlight(
                armsExclusive: false, struggling: false,
                aheadSeconds: 20))
        XCTAssertTrue(
            SparseMediaCache.demandMissCancelsPreloadFlight(
                armsExclusive: false, struggling: false,
                aheadSeconds: 3))
        XCTAssertTrue(
            SparseMediaCache.demandMissCancelsPreloadFlight(
                armsExclusive: true, struggling: false,
                aheadSeconds: 20))
        XCTAssertTrue(
            SparseMediaCache.demandMissCancelsPreloadFlight(
                armsExclusive: false, struggling: true,
                aheadSeconds: 20))
    }

    func testDesiredConcurrencyYieldingDropsToOne() {
        // 让路档 2 路（聚合限速节拍兜底，单路受
        // CDN 单连接限速到不了档位速率）；卡顿/
        // 低电量仍 1 路。
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 4, playing: true,
                mode: "串行爬坡2MB/s"),
            1)
        for mode in ["卡顿让路降速", "低电量限速"] {
            XCTAssertEqual(
                SparseMediaCache.desiredConcurrency(
                    cap: 4, limit: 4, playing: true, mode: mode),
                1, mode)
        }
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 4, playing: true,
                mode: "串行爬坡2MB/s"),
            1)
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
                mode: "串行爬坡8MB/s"),
            1)
    }
}

/// 健康门降级（2026-12-20 Rex 对齐）：仅真卡顿暂停，
/// 恢复首帧即全速，不卡领先阈值/保持期；frontier
/// 领先 >30 秒不让路判据纯函数。
extension SparseMediaCacheConcurrencyTests {
    func testHealthGateOnlyHoldsWhileStruggling() {
        let now = Date()
        let past = now.addingTimeInterval(-1)
        XCTAssertTrue(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: true, bufferAheadSeconds: 30,
                rate: 2))
        // 恢复首帧（不卡顿）领先再低也放行全速。
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now,
                holdUntil: now.addingTimeInterval(10),
                gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: 0.1,
                rate: 2))
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: false,
                struggling: false, bufferAheadSeconds: nil,
                rate: 1))
        // seek/暂停不挡。
        XCTAssertFalse(
            SparseMediaCache.shouldHoldPrefetchResume(
                now: now, holdUntil: past, gateArmed: true,
                playing: true, forceRestart: true,
                struggling: true, bufferAheadSeconds: 0.1,
                rate: 2))
        XCTAssertEqual(
            SparseMediaCache.frontierLeadSeconds(
                frontier: 0.5, anchor: 0.4,
                durationSeconds: 2700), 270, accuracy: 0.001)
        XCTAssertEqual(
            SparseMediaCache.frontierLeadSeconds(
                frontier: 0.4, anchor: 0.5,
                durationSeconds: 2700), 0)
        XCTAssertEqual(
            SparseMediaCache.frontierYieldExemptSeconds, 30)
    }

    func testStrugglingAlwaysStopsPreloadFlights() {
        // E11：预缓存拉满后重复 rebuffer，卡顿真停
        // 预载不认 alreadyHeld 去重——领先还高/未知
        // 也真停 200MB 在途块，不只压速占连接。
        XCTAssertTrue(
            SparseMediaCache
                .shouldStopPreloadFlightsOnHealthReport(
                    struggling: true, prefetchPlaying: true,
                    pastSeekGrace: true, aheadSeconds: 30))
        XCTAssertTrue(
            SparseMediaCache
                .shouldStopPreloadFlightsOnHealthReport(
                    struggling: true, prefetchPlaying: true,
                    pastSeekGrace: true, aheadSeconds: nil))
        // 未卡顿但领先见底同样真停；领先健康不真停。
        XCTAssertTrue(
            SparseMediaCache
                .shouldStopPreloadFlightsOnHealthReport(
                    struggling: false, prefetchPlaying: true,
                    pastSeekGrace: true, aheadSeconds: 3.9))
        XCTAssertFalse(
            SparseMediaCache
                .shouldStopPreloadFlightsOnHealthReport(
                    struggling: false, prefetchPlaying: true,
                    pastSeekGrace: true, aheadSeconds: 4))
        XCTAssertFalse(
            SparseMediaCache
                .shouldStopPreloadFlightsOnHealthReport(
                    struggling: false, prefetchPlaying: true,
                    pastSeekGrace: true, aheadSeconds: nil))
        // seek 宽限内假卡顿/暂停口径不真停。
        XCTAssertFalse(
            SparseMediaCache
                .shouldStopPreloadFlightsOnHealthReport(
                    struggling: true, prefetchPlaying: true,
                    pastSeekGrace: false, aheadSeconds: 0))
        XCTAssertFalse(
            SparseMediaCache
                .shouldStopPreloadFlightsOnHealthReport(
                    struggling: true, prefetchPlaying: false,
                    pastSeekGrace: true, aheadSeconds: 0))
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
        // 社区长片头（>300s）范围下界与起播锚点同点，
        // 不被旧 300 封顶错位留洞。
        XCTAssertEqual(
            SparseMediaCache.prefetchRange(
                durationSeconds: 2700, introSeconds: 400,
                outroSeconds: 0).lowerBound,
            400.0 / 2700, accuracy: 0.0001)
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
                mode: "串行爬坡4MB/s"),
            1)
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

/// 预载串行队列（2026-12-20 用户定）：预缓存真
/// 拉到片尾完成才接着预载；不可用/达上限/未拉满/
/// 播放点进片尾的假 frontier 都不放行。
extension SparseMediaCacheConcurrencyTests {
    func testPrefetchFinishedForPreloadStrict() {
        // 真完成（completed 标记）放行。
        XCTAssertTrue(SparseMediaCache.prefetchFinishedForPreload(
            completed: true, frontier: 0.95, upper: 0.95,
            taskRunning: false, unavailable: false,
            capStopped: false, playheadFraction: 0.5,
            noHoles: true))
        // frontier 到终点且任务收尾放行。
        XCTAssertTrue(SparseMediaCache.prefetchFinishedForPreload(
            completed: false, frontier: 0.95, upper: 0.95,
            taskRunning: false, unavailable: false,
            capStopped: false, playheadFraction: 0.5,
            noHoles: true))
        // 还在拉不放行。
        XCTAssertFalse(SparseMediaCache.prefetchFinishedForPreload(
            completed: false, frontier: 0.95, upper: 0.95,
            taskRunning: true, unavailable: false,
            capStopped: false, playheadFraction: 0.5,
            noHoles: true))
        // 未拉满不放行。
        XCTAssertFalse(SparseMediaCache.prefetchFinishedForPreload(
            completed: false, frontier: 0.88, upper: 0.95,
            taskRunning: false, unavailable: false,
            capStopped: false, playheadFraction: 0.5,
            noHoles: true))
        // 不可用退避/达上限停不冒充完成。
        XCTAssertFalse(SparseMediaCache.prefetchFinishedForPreload(
            completed: false, frontier: 0.95, upper: 0.95,
            taskRunning: false, unavailable: true,
            capStopped: false, playheadFraction: 0.5,
            noHoles: true))
        XCTAssertFalse(SparseMediaCache.prefetchFinishedForPreload(
            completed: false, frontier: 0.95, upper: 0.95,
            taskRunning: false, unavailable: false,
            capStopped: true, playheadFraction: 0.5))
        // 播放点已进片尾、frontier 被收至终点是假象。
        XCTAssertFalse(SparseMediaCache.prefetchFinishedForPreload(
            completed: false, frontier: 0.95, upper: 0.95,
            taskRunning: false, unavailable: false,
            capStopped: false, playheadFraction: 0.97,
            noHoles: true))
    }
        // frontier到终点但目标范围有洞：不算真正拉完。
        XCTAssertFalse(SparseMediaCache.prefetchFinishedForPreload(
            completed: true, frontier: 0.95, upper: 0.95,
            taskRunning: false, unavailable: false,
            capStopped: false, playheadFraction: 0.5,
            noHoles: false))
}

/// 代理喂数优化（2026-12-21）：命中块 256KB 分片
/// pread 直发、块索引文件名解析。
extension SparseMediaCacheConcurrencyTests {
    func testFeedChunkLengthCapsAt256KB() {
        XCTAssertEqual(SparseMediaCache.feedChunkBytes, 256 * 1024)
        XCTAssertEqual(
            SparseMediaCache.feedChunkLength(
                remaining: SparseMediaCache.blockSize),
            256 * 1024)
        XCTAssertEqual(
            SparseMediaCache.feedChunkLength(remaining: 100), 100)
        XCTAssertEqual(
            SparseMediaCache.feedChunkLength(remaining: 0), 0)
        XCTAssertEqual(
            SparseMediaCache.feedChunkLength(remaining: -5), 0)
    }

    func testBlockIndexFromFileName() {
        XCTAssertEqual(
            SparseMediaCache.blockIndex(fromFileName: "block-0.bin"), 0)
        XCTAssertEqual(
            SparseMediaCache.blockIndex(
                fromFileName: "block-1234.bin"), 1234)
        XCTAssertNil(
            SparseMediaCache.blockIndex(fromFileName: "block-1.tmp"))
        XCTAssertNil(
            SparseMediaCache.blockIndex(fromFileName: "meta.json"))
        XCTAssertNil(
            SparseMediaCache.blockIndex(fromFileName: "block-x.bin"))
    }
}

/// 预载连头连续（2026-12-21 用户定 150MB）：
/// 不再估算片头落点窗口，从文件头连续拉满，
/// 落点在 150MB 内必然命中。
extension SparseMediaCacheConcurrencyTests {
    func testPreloadBlockIndicesContinuousFromHead() {
        // 5.6GB、实际落点块 34/35（19:49 诊断）：
        // 150MB 计划块 0-37 连续，盖住落点。
        let total: Int64 = 5727 * 1024 * 1024
        let plan = SparseMediaCache.preloadBlockIndices(
            total: total, byteLimit: 150 * 1024 * 1024)
        XCTAssertEqual(plan, Array(0..<38))
        XCTAssertTrue(plan.contains(34))
        XCTAssertTrue(plan.contains(35))
        // 首段 16MB 同样从头连续，续拉补齐。
        XCTAssertEqual(
            SparseMediaCache.preloadBlockIndices(
                total: total, byteLimit: 16 * 1024 * 1024),
            [0, 1, 2, 3])
        // 短文件整集拉完不越尾。
        XCTAssertEqual(
            SparseMediaCache.preloadBlockIndices(
                total: 10 * 1024 * 1024,
                byteLimit: 150 * 1024 * 1024),
            [0, 1, 2])
        // 无效输入空计划。
        XCTAssertTrue(SparseMediaCache.preloadBlockIndices(
            total: 0, byteLimit: 150 * 1024 * 1024).isEmpty)
        XCTAssertTrue(SparseMediaCache.preloadBlockIndices(
            total: total, byteLimit: 0).isEmpty)
    }
}

/// 缓存条连续段（2026-12-21）：预缓存完整后拖动
/// anchor 跟到新点，anchor 前已落盘整段不得消失。
extension SparseMediaCacheConcurrencyTests {
    private func barUnits(
        present: Set<Int>, count: Int = 100
    ) -> [(start: Double, end: Double, present: Bool)] {
        (0..<count).map { index in
            (start: Double(index) / Double(count),
             end: Double(index + 1) / Double(count),
             present: present.contains(index))
        }
    }

    func testCachedBarRunsKeepsSegmentBeforeAnchor() {
        // 范围 3%...94% 已完整落盘，拖到 75% 后
        // 整段仍画，不只画 75%...94%。
        let runs = SparseMediaCache.cachedBarRuns(
            units: barUnits(present: Set(3..<94)),
            anchor: 0.75, range: 0.03...0.94)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.lowerBound ?? -1,
                       0.03, accuracy: 0.0001)
        XCTAssertEqual(runs.first?.upperBound ?? -1,
                       0.94, accuracy: 0.0001)
    }

    func testCachedBarRunsShowsRealHoleAndDropsScatter() {
        // 真洞把连续段分开如实画；远离 anchor 的
        // 单块散段不画，anchor 附近小段保留。
        var present = Set(3..<50)
        present.formUnion(60..<94)
        present.insert(55)
        let runs = SparseMediaCache.cachedBarRuns(
            units: barUnits(present: present),
            anchor: 0.75, range: 0.03...0.94)
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs.first?.upperBound ?? -1,
                       0.50, accuracy: 0.0001)
        XCTAssertEqual(runs.last?.lowerBound ?? -1,
                       0.60, accuracy: 0.0001)

        let early = SparseMediaCache.cachedBarRuns(
            units: barUnits(present: [3, 4]),
            anchor: 0.035, range: 0.03...0.94)
        XCTAssertEqual(early.count, 1)
        XCTAssertEqual(early.first?.upperBound ?? -1,
                       0.05, accuracy: 0.0001)
    }
}

/// 项3 首段落点窗口 + 项5b 让路取消退避/日志去重
/// + 代理 Range 重定向保头（纯函数）。
extension SparseMediaCacheConcurrencyTests {
    func testPreloadInitialWorkIncludesLandingWindow() {
        // 1GB/45 分钟、片头 300 秒：落点约 113MB
        // 块 28，锚点退 8 从块 20 向后连续；
        // 工作序头块→尾块→锚点连续段。
        let total: Int64 = 1024 * 1024 * 1024
        XCTAssertEqual(
            SparseMediaCache.preloadLandingBlockIndices(
                total: total, introSeconds: 300,
                estimatedDurationSeconds: 2700),
            [27, 28, 29])
        XCTAssertEqual(
            SparseMediaCache.preloadInitialWorkIndices(
                total: total, byteLimit: 16 * 1024 * 1024,
                introSeconds: 300,
                estimatedDurationSeconds: 2700),
            [26, 27, 28, 29, 0, 255])
        // 片头为 0/时长未知/时长不大于片头：锚点
        // 段退回连头，工作序头→尾→其余连头。
        for (intro, duration) in [(0, 2700.0), (300, 0.0),
                                  (300, 300.0)] {
            XCTAssertEqual(
                SparseMediaCache.preloadInitialWorkIndices(
                    total: total, byteLimit: 16 * 1024 * 1024,
                    introSeconds: intro,
                    estimatedDurationSeconds: duration),
                [0, 1, 2, 3, 255])
        }
        // 落点已在首段内（低码率）：不重复拉锚点块。
        XCTAssertEqual(
            SparseMediaCache.preloadInitialWorkIndices(
                total: 64 * 1024 * 1024,
                byteLimit: 16 * 1024 * 1024,
                introSeconds: 60,
                estimatedDurationSeconds: 3600),
            [0, 1, 2, 3, 15])
        // 短文件整集在首段内：不越尾不重复。
        XCTAssertEqual(
            SparseMediaCache.preloadInitialWorkIndices(
                total: 10 * 1024 * 1024,
                byteLimit: 16 * 1024 * 1024,
                introSeconds: 300,
                estimatedDurationSeconds: 2700),
            [0, 1, 2])
    }

    func testPreloadYieldCancelBackoffEscalates() {
        XCTAssertEqual(
            SparseMediaCache.preloadYieldCancelBackoff(
                consecutiveZeroByteCancels: 0), 0)
        XCTAssertEqual(
            [1, 2, 3, 4, 5, 9].map {
                SparseMediaCache.preloadYieldCancelBackoff(
                    consecutiveZeroByteCancels: $0)
            },
            [2, 5, 10, 20, 30, 30])
    }

    func testYieldLogDueThrottlesSameSignature() {
        let now = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(SparseMediaCache.yieldLogDue(
            lastLogAt: nil, now: now))
        XCTAssertFalse(SparseMediaCache.yieldLogDue(
            lastLogAt: now.addingTimeInterval(-5), now: now))
        XCTAssertTrue(SparseMediaCache.yieldLogDue(
            lastLogAt: now.addingTimeInterval(-10), now: now))
    }

    func testRangeRedirectPreservesHeadersAndBlocksOwnProxy() {
        // spider 302 到百度落点：Range/UA 显式重带。
        var request = URLRequest(
            url: URL(string: "https://cdn.example.com/a.mkv")!)
        let redirected = RangeBlockFetcher.redirectRequest(
            request,
            headers: ["Range": "bytes=4194304-8388607",
                      "User-Agent": "test-agent"])
        XCTAssertEqual(
            redirected?.value(forHTTPHeaderField: "Range"),
            "bytes=4194304-8388607")
        XCTAssertEqual(
            redirected?.value(forHTTPHeaderField: "User-Agent"),
            "test-agent")
        // 落自家代理不跟随（防环）。
        request = URLRequest(
            url: URL(string: "http://127.0.0.1:1234/direct?u=x")!)
        XCTAssertNil(RangeBlockFetcher.redirectRequest(
            request, headers: ["Range": "bytes=0-1"]))
    }
}

/// 接管爬坡/近洞独占/备机挂载延后（2026-12-23）：
/// 备机领先 34 媒体秒 2x 约 17 墙钟秒，接管重启
/// 不再 seek 宽限全速 4 路；需求窗真洞媒体领先
/// <60 独占；挂载前正式未健康且剩余充足才延后。
extension SparseMediaCacheConcurrencyTests {
    func testTakeoverRampActiveAndRate() {
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(SparseMediaCache.takeoverRampActive(
            startedAt: nil, now: start,
            mediaLeadSeconds: 34))
        // 头 10 秒领先再高也爬坡。
        XCTAssertTrue(SparseMediaCache.takeoverRampActive(
            startedAt: start,
            now: start.addingTimeInterval(5),
            mediaLeadSeconds: 90))
        // 满 10 秒领先 <60 继续 2 路限速。
        XCTAssertTrue(SparseMediaCache.takeoverRampActive(
            startedAt: start,
            now: start.addingTimeInterval(20),
            mediaLeadSeconds: 34))
        // 满 10 秒领先达 60 结束；领先未知继续。
        XCTAssertFalse(SparseMediaCache.takeoverRampActive(
            startedAt: start,
            now: start.addingTimeInterval(20),
            mediaLeadSeconds: 60))
        XCTAssertTrue(SparseMediaCache.takeoverRampActive(
            startedAt: start,
            now: start.addingTimeInterval(20),
            mediaLeadSeconds: nil))
        // 硬封顶 45 秒防长期压速。
        XCTAssertFalse(SparseMediaCache.takeoverRampActive(
            startedAt: start,
            now: start.addingTimeInterval(45),
            mediaLeadSeconds: 10))
        XCTAssertEqual(
            SparseMediaCache.takeoverRampRateMBps(
                elapsedSeconds: 0), 4)
        XCTAssertEqual(
            SparseMediaCache.takeoverRampRateMBps(
                elapsedSeconds: 4), 8)
        XCTAssertEqual(
            SparseMediaCache.takeoverRampRateMBps(
                elapsedSeconds: 30), 16)
        XCTAssertEqual(
            SparseMediaCache.mediaLeadSeconds(
                aheadWallSeconds: 17, rate: 2), 34)
        XCTAssertNil(SparseMediaCache.mediaLeadSeconds(
            aheadWallSeconds: nil, rate: 2))
        XCTAssertEqual(
            SparseMediaCache.desiredConcurrency(
                cap: 4, limit: 4, playing: true,
                mode: "串行爬坡16MB/s"), 1)
    }

    func testDemandMissExclusiveNearHoleMediaLead() {
        let total: Int64 = 100 * SparseMediaCache.blockSize
        // 需求窗真洞、墙钟领先健康但媒体领先 34<60：
        // 独占真停，不等领先跌破 8 墙钟秒。
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 87, total: total, frontier: 0.94,
                playheadFraction: 0.86,
                bufferAheadFraction: 0.02,
                aheadSeconds: 17, mediaLeadSeconds: 34))
        // 媒体领先达 60 不独占，预缓存全速填洞。
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 87, total: total, frontier: 0.94,
                playheadFraction: 0.86,
                bufferAheadFraction: 0.02,
                aheadSeconds: 30, mediaLeadSeconds: 60))
        // 接管爬坡期文件头洞（块 1）也独占。
        XCTAssertTrue(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 1, total: total, frontier: 0.14,
                playheadFraction: 0.10,
                bufferAheadFraction: 0.02,
                aheadSeconds: 17, mediaLeadSeconds: 34,
                takeoverRampActive: true))
        // 非爬坡期文件头远读不独占（探索远读口径）。
        XCTAssertFalse(
            SparseMediaCache.demandMissArmsExclusiveHold(
                missIndex: 1, total: total, frontier: 0.14,
                playheadFraction: 0.10,
                bufferAheadFraction: 0.02,
                aheadSeconds: 17, mediaLeadSeconds: 34))
    }

    func testSerialNextHeadFallbacks() {
        XCTAssertTrue(SparseMediaCache.shouldStartNextHead(
            precacheFinished: true, prebufferEnabled: true,
            precacheUnavailableOrCapped: false,
            duration: 2700, remaining: 2000, outroSeconds: 120))
        XCTAssertFalse(SparseMediaCache.shouldStartNextHead(
            precacheFinished: false, prebufferEnabled: true,
            precacheUnavailableOrCapped: false,
            duration: 2700, remaining: 1000, outroSeconds: 120))
        XCTAssertTrue(SparseMediaCache.shouldStartNextHead(
            precacheFinished: false, prebufferEnabled: true,
            precacheUnavailableOrCapped: false,
            duration: 2700, remaining: 300, outroSeconds: 120))
        // 慢线兜底提前：进度80%且剩余进片尾+600窗。
        XCTAssertTrue(SparseMediaCache.shouldStartNextHead(
            precacheFinished: false, prebufferEnabled: true,
            precacheUnavailableOrCapped: false,
            duration: 2700, remaining: 540, outroSeconds: 120))
        XCTAssertTrue(SparseMediaCache.shouldStartNextHead(
            precacheFinished: false, prebufferEnabled: true,
            precacheUnavailableOrCapped: true,
            duration: 2700, remaining: 720, outroSeconds: 120))
        XCTAssertTrue(SparseMediaCache.shouldStartNextHead(
            precacheFinished: false, prebufferEnabled: true,
            precacheUnavailableOrCapped: false,
            duration: 60, remaining: 30, outroSeconds: 0))
        XCTAssertFalse(SparseMediaCache.shouldStartNextHead(
            precacheFinished: true, prebufferEnabled: true,
            precacheUnavailableOrCapped: false,
            duration: 2700, remaining: 120, outroSeconds: 120))
    }
}
