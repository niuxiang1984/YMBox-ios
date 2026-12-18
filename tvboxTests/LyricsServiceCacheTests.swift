import XCTest
@testable import TVBox

/// 歌词自动匹配缓存（用户 2026-12-17：已匹配好播放一会
/// 又重新匹配还卡一下）：自动匹配结果进会话缓存、高分
/// 落盘，片名/集名口径变化（画质标签/标点空格）同键
/// 命中，不再七源重搜。
final class LyricsServiceCacheTests: XCTestCase {
    private let choiceKey = "audio_lyric_choice_v1"
    private var savedChoice: Any?

    override func setUp() {
        super.setUp()
        savedChoice = UserDefaults.standard.object(forKey: choiceKey)
        UserDefaults.standard.removeObject(forKey: choiceKey)
        LyricsService.clearAutoMatchCache()
    }

    override func tearDown() {
        if let savedChoice {
            UserDefaults.standard.set(savedChoice, forKey: choiceKey)
        } else {
            UserDefaults.standard.removeObject(forKey: choiceKey)
        }
        LyricsService.clearAutoMatchCache()
        super.tearDown()
    }

    private func candidate(score: Int = 120) -> LyricCandidate {
        LyricCandidate(
            source: "网易云", trackName: "测试歌", artistName: "歌手",
            score: score,
            lines: [LyricLineItem(time: 1, text: "第一行"),
                    LyricLineItem(time: 5, text: "第二行")])
    }

    func testAutoMatchCacheHitAcrossNameVariants() {
        LyricsService.storeAutoMatch(
            candidate(), title: "测试歌单（臻彩）", episode: "测试歌 - 歌手")
        // 口径变化：去画质标签、空格差异仍同键命中。
        let lookup = LyricsService.cachedAutoMatch(
            title: "测试歌单", episode: "测试歌-歌手")
        guard case .hit(let cached) = lookup else {
            return XCTFail("口径变化应命中会话缓存，不重搜")
        }
        XCTAssertEqual(cached?.lines.count, 2)
    }

    func testAutoMatchCacheMissForDifferentSong() {
        LyricsService.storeAutoMatch(
            candidate(), title: "歌单", episode: "第一首 - 歌手")
        let lookup = LyricsService.cachedAutoMatch(
            title: "歌单", episode: "第二首 - 歌手")
        guard case .miss = lookup else {
            return XCTFail("不同歌不应命中缓存")
        }
    }

    func testAutoMatchNegativeResultCached() {
        LyricsService.storeAutoMatch(nil, title: "歌单", episode: "无歌词 - 歌手")
        let lookup = LyricsService.cachedAutoMatch(
            title: "歌单", episode: "无歌词 - 歌手")
        guard case .hit(let cached) = lookup else {
            return XCTFail("未找到结果应进缓存，防反复重搜")
        }
        XCTAssertNil(cached)
    }

    func testRememberedChoiceHitAcrossNameVariants() {
        LyricsService.remember(
            candidate(), title: "测试歌单（臻彩）", episode: "测试歌 - 歌手")
        LyricsService.flushRememberWrites()
        let remembered = LyricsService.rememberedChoice(
            title: "测试歌单", episode: "测试歌-歌手")
        XCTAssertEqual(remembered?.lines.count, 2)
    }

    func testRememberAlsoFillsSessionCache() {
        LyricsService.remember(
            candidate(), title: "歌单", episode: "测试歌 - 歌手")
        let lookup = LyricsService.cachedAutoMatch(
            title: "歌单", episode: "测试歌 - 歌手")
        guard case .hit(let cached) = lookup else {
            return XCTFail("落盘记忆应同步进会话缓存")
        }
        XCTAssertEqual(cached?.trackName, "测试歌")
    }
}
