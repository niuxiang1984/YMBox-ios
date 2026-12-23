import XCTest
@testable import TVBox

#if canImport(AetherEngine)
/// AE 起播分档：m3u8 摄取优先（nativeRemoteHLS 关，回归
/// AE 刚换时快起播；native 直交真机失败+起播变慢），
/// 直链/音频探针收紧档与直播默认档不变。
final class PlayerStartupProfileTests: XCTestCase {
    func testRemoteHLSUsesIngestFirst() {
        let profile = AetherPlayerSessionController.startupProfile(
            url: URL(string: "https://cdn.example.test/live/index.m3u8?token=x")!,
            isLive: false)
        XCTAssertFalse(profile.nativeRemoteHLS)
        XCTAssertEqual(profile.probesize, 2 * 1024 * 1024)
        XCTAssertEqual(profile.maxAnalyzeDurationMicroseconds, 2_000_000)
    }

    func testLocalProxyHLSAlsoIngest() {
        let profile = AetherPlayerSessionController.startupProfile(
            url: URL(string: "http://127.0.0.1:8899/playlist.m3u8?t=x")!,
            isLive: false)
        XCTAssertFalse(profile.nativeRemoteHLS)
    }

    func testDirectFileProbeBudget() {
        let profile = AetherPlayerSessionController.startupProfile(
            url: URL(string: "https://d.pcs.example.test/file/movie.mkv")!,
            isLive: false)
        XCTAssertFalse(profile.nativeRemoteHLS)
        XCTAssertEqual(profile.probesize, 8 * 1024 * 1024)
        XCTAssertEqual(profile.maxAnalyzeDurationMicroseconds, 5_000_000)
    }

    func testPreloadHitDirectLowersProbe() {
        let url = URL(string: "http://127.0.0.1:57814/direct?t=x")!
        let hit = AetherPlayerSessionController.startupProfile(
            url: url, isLive: false, preloadHit: true)
        XCTAssertEqual(hit.probesize, 2 * 1024 * 1024)
        XCTAssertEqual(hit.maxAnalyzeDurationMicroseconds, 2_000_000)
        let cold = AetherPlayerSessionController.startupProfile(
            url: url, isLive: false)
        XCTAssertEqual(cold.probesize, 8 * 1024 * 1024)
        XCTAssertEqual(cold.maxAnalyzeDurationMicroseconds, 5_000_000)
        // 开字幕/有外挂探针放宽 30MiB/15s：保晚解析
        // 字幕轨发现，预载命中也不降探测（AE 7.85 批）。
        let subtitled = AetherPlayerSessionController.startupProfile(
            url: url, isLive: false, preloadHit: true,
            subtitlesWanted: true)
        XCTAssertEqual(subtitled.probesize, 30 * 1024 * 1024)
        XCTAssertEqual(
            subtitled.maxAnalyzeDurationMicroseconds, 15_000_000)
        XCTAssertTrue(subtitled.note.contains("字幕探针放宽"))
        // 冷起播字幕档同放宽，未开字幕冷档不变。
        let coldSubtitled = AetherPlayerSessionController
            .startupProfile(
                url: URL(string: "https://d.pcs.example.test/file/movie.mkv")!,
                isLive: false, subtitlesWanted: true)
        XCTAssertEqual(coldSubtitled.probesize, 30 * 1024 * 1024)
        XCTAssertEqual(
            coldSubtitled.maxAnalyzeDurationMicroseconds,
            15_000_000)
    }

    func testAudioOnlyAndLiveDefaults() {
        let audio = AetherPlayerSessionController.startupProfile(
            url: URL(string: "https://cdn.example.test/song.flac")!,
            isLive: false)
        XCTAssertTrue(audio.audioOnly)
        // 自家代理 direct.mp3 是网盘伪装后缀，不判纯音频。
        let disguised = AetherPlayerSessionController.startupProfile(
            url: URL(string: "http://127.0.0.1:8899/direct.mp3?t=x")!,
            isLive: false)
        XCTAssertFalse(disguised.audioOnly)
        let live = AetherPlayerSessionController.startupProfile(
            url: URL(string: "https://cdn.example.test/live.m3u8")!,
            isLive: true)
        XCTAssertNil(live.probesize)
        XCTAssertNil(live.maxAnalyzeDurationMicroseconds)
        XCTAssertFalse(live.nativeRemoteHLS)
    }
}
#endif
