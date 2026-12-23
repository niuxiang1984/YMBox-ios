import XCTest
@testable import TVBox

#if canImport(AetherEngine)
/// 字幕 load 参数策略（2026-12-22 对照 UZN/ReelFlow）：
/// 备机与正式共用，prepare 全关止血（2026-12-23
/// 回归：prepare×自家缓存代理致备机全灭，UZN 直连
/// 无代理不触发；PiP native 字幕暂缺），native
/// 偏好仅开字幕/有外挂时下发防 DEFAULT rendition
/// 自动渲染破默认关，提前量正式active15、inactive/备机0真关第二reader。
/// AE 7.85：sharesSourceBytes VOD 恒开（正式+备机），
/// 尾预取仅字幕 active 给 512KiB，直播两者皆关。
final class SubtitleLoadPolicyTests: XCTestCase {
    func testWantedSubtitles() {
        let policy = AetherPlayerSessionController
            .subtitleLoadPolicy(
                wanted: true, hasExternal: false, isLive: false)
        XCTAssertEqual(policy.advanceSeconds, 15)
        XCTAssertFalse(policy.skipsContainerAttachments)
        XCTAssertEqual(
            policy.preferredLanguages,
            ["zh-Hans", "zh", "chi", "en"])
        XCTAssertEqual(
            policy.nativePreferredLanguages,
            ["zh-Hans", "zh", "chi", "en"])
        XCTAssertFalse(policy.prepareNativeSubtitles)
        XCTAssertFalse(policy.eagerNativeSubtitleReaders)
        XCTAssertTrue(policy.isActive)
        XCTAssertTrue(policy.sharesSourceBytes)
        XCTAssertEqual(policy.sourceTailPrefetchBytes, 512 * 1024)
    }

    func testExternalSubtitlesCountAsActive() {
        let policy = AetherPlayerSessionController
            .subtitleLoadPolicy(
                wanted: false, hasExternal: true, isLive: false)
        XCTAssertEqual(policy.advanceSeconds, 15)
        XCTAssertFalse(policy.skipsContainerAttachments)
        XCTAssertFalse(policy.nativePreferredLanguages.isEmpty)
        XCTAssertFalse(policy.prepareNativeSubtitles)
        XCTAssertTrue(policy.isActive)
        XCTAssertTrue(policy.sharesSourceBytes)
        XCTAssertEqual(policy.sourceTailPrefetchBytes, 512 * 1024)
    }

    func testSubtitlesOffKeepsPreferredForTrackDiscovery() {
        let policy = AetherPlayerSessionController
            .subtitleLoadPolicy(
                wanted: false, hasExternal: false, isLive: false)
        XCTAssertEqual(policy.advanceSeconds, 0)
        XCTAssertTrue(policy.skipsContainerAttachments)
        XCTAssertFalse(policy.preferredLanguages.isEmpty)
        // 未开字幕不下发 native 偏好：无 DEFAULT
        // rendition，AVKit 不自动渲染，默认关守住。
        XCTAssertTrue(policy.nativePreferredLanguages.isEmpty)
        XCTAssertFalse(policy.prepareNativeSubtitles)
        XCTAssertFalse(policy.eagerNativeSubtitleReaders)
        // inactive：附件保持跳（不破默认关且无轨发现
        // 收益），尾预取不给省慢链路；共享字节仍开，
        // I-frame/重开等侧 reader 受益。
        XCTAssertFalse(policy.isActive)
        XCTAssertTrue(policy.sharesSourceBytes)
        XCTAssertNil(policy.sourceTailPrefetchBytes)
    }

    func testStandbyAdvanceAlwaysZero() {
        for wanted in [true, false] {
            let policy = AetherPlayerSessionController
                .subtitleLoadPolicy(
                    wanted: wanted, hasExternal: false,
                    isLive: false, isStandby: true)
            XCTAssertEqual(policy.advanceSeconds, 0)
        }
        let external = AetherPlayerSessionController
            .subtitleLoadPolicy(
                wanted: false, hasExternal: true,
                isLive: false, isStandby: true)
        XCTAssertEqual(external.advanceSeconds, 0)
    }

    func testActiveCueFilterWindowOffsetDedupe() {
        // 窗口含未来句（提前量 lead）与旧句，只显当前。
        let starts = [0.0, 10, 20, 10, 10]
        let ends = [5.0, 14, 24, 14, 14]
        let keys = ["旧", "当前", "未来", "当前", "另一说话人"]
        XCTAssertEqual(
            AetherPlayerSessionController.activeCueIndices(
                starts: starts, ends: ends, bodyKeys: keys,
                sourceTime: 12, offset: 0),
            [1, 4])
        // 偏移 +3 提前显示未来句、当前句已过。
        XCTAssertEqual(
            AetherPlayerSessionController.activeCueIndices(
                starts: starts, ends: ends, bodyKeys: keys,
                sourceTime: 18, offset: 3),
            [2])
        // 边界：start 含、end 不含；seek 回退同口径。
        XCTAssertEqual(
            AetherPlayerSessionController.activeCueIndices(
                starts: starts, ends: ends, bodyKeys: keys,
                sourceTime: 10, offset: 0),
            [1, 4])
        XCTAssertTrue(
            AetherPlayerSessionController.activeCueIndices(
                starts: starts, ends: ends, bodyKeys: keys,
                sourceTime: 14, offset: 0).isEmpty)
    }

    func testLiveDoesNotPrepareNativeSubtitles() {
        let policy = AetherPlayerSessionController
            .subtitleLoadPolicy(
                wanted: true, hasExternal: false, isLive: true)
        XCTAssertFalse(policy.prepareNativeSubtitles)
        XCTAssertEqual(policy.advanceSeconds, 15)
        // 直播：shares 文档忽略、尾预取不拉，不下发。
        XCTAssertFalse(policy.sharesSourceBytes)
        XCTAssertNil(policy.sourceTailPrefetchBytes)
    }
}
#endif
