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
        // 2GB 上限：批量 64MB 封顶。
        XCTAssertEqual(
            SparseMediaCache.evictionBatchBytes(
                targetBytes: 2048 * mb),
            64 * mb)
        XCTAssertEqual(
            SparseMediaCache.effectiveEvictTarget(
                limitBytes: 2048 * mb,
                targetBytes: 2044 * mb),
            2044 * mb - 64 * mb)
        // 小上限按目标 1/8，不一次删空。
        XCTAssertEqual(
            SparseMediaCache.evictionBatchBytes(
                targetBytes: 64 * mb),
            8 * mb)
        // 目标为 0 不产生负批量。
        XCTAssertEqual(
            SparseMediaCache.effectiveEvictTarget(
                limitBytes: 2048 * mb, targetBytes: 0),
            0)
        // 未指定目标时以限额为目标再减批量。
        XCTAssertEqual(
            SparseMediaCache.effectiveEvictTarget(
                limitBytes: 2048 * mb, targetBytes: nil),
            2048 * mb - 64 * mb)
    }
}
