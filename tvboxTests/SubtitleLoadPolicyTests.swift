import XCTest
@testable import TVBox

#if canImport(AetherEngine)
/// 字幕 load 参数策略（2026-12-22 对照 UZN/ReelFlow）：
/// 备机与正式共用，prepare 恒开作轨枚举刺激，native
/// 偏好仅开字幕/有外挂时下发防 DEFAULT rendition
/// 自动渲染破默认关，提前量 30/10 不取默认 60。
final class SubtitleLoadPolicyTests: XCTestCase {
    func testWantedSubtitles() {
        let policy = AetherPlayerSessionController
            .subtitleLoadPolicy(
                wanted: true, hasExternal: false, isLive: false)
        XCTAssertEqual(policy.advanceSeconds, 30)
        XCTAssertFalse(policy.skipsContainerAttachments)
        XCTAssertEqual(
            policy.preferredLanguages,
            ["zh-Hans", "zh", "chi", "en"])
        XCTAssertEqual(
            policy.nativePreferredLanguages,
            ["zh-Hans", "zh", "chi", "en"])
        XCTAssertTrue(policy.prepareNativeSubtitles)
        XCTAssertFalse(policy.eagerNativeSubtitleReaders)
    }

    func testExternalSubtitlesCountAsActive() {
        let policy = AetherPlayerSessionController
            .subtitleLoadPolicy(
                wanted: false, hasExternal: true, isLive: false)
        XCTAssertEqual(policy.advanceSeconds, 30)
        XCTAssertFalse(policy.skipsContainerAttachments)
        XCTAssertFalse(policy.nativePreferredLanguages.isEmpty)
        XCTAssertTrue(policy.prepareNativeSubtitles)
    }

    func testSubtitlesOffStillPreparesForTrackDiscovery() {
        let policy = AetherPlayerSessionController
            .subtitleLoadPolicy(
                wanted: false, hasExternal: false, isLive: false)
        XCTAssertEqual(policy.advanceSeconds, 10)
        XCTAssertTrue(policy.skipsContainerAttachments)
        XCTAssertFalse(policy.preferredLanguages.isEmpty)
        // 未开字幕不下发 native 偏好：无 DEFAULT
        // rendition，AVKit 不自动渲染，默认关守住。
        XCTAssertTrue(policy.nativePreferredLanguages.isEmpty)
        XCTAssertTrue(policy.prepareNativeSubtitles)
        XCTAssertFalse(policy.eagerNativeSubtitleReaders)
    }

    func testLiveDoesNotPrepareNativeSubtitles() {
        let policy = AetherPlayerSessionController
            .subtitleLoadPolicy(
                wanted: true, hasExternal: false, isLive: true)
        XCTAssertFalse(policy.prepareNativeSubtitles)
        XCTAssertEqual(policy.advanceSeconds, 30)
    }
}
#endif
