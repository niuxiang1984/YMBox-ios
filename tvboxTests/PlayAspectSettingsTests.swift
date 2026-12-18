import XCTest
@testable import TVBox

/// 画面适配按剧存档：同一部剧在列表/详情/不同站点下剧名
/// 口径不一（臻彩后缀/季号/别名），存档键归一化 + 别名
/// 候选后，再进/换线/换站点不得回落默认（2026-12-17）。
final class PlayAspectSettingsTests: XCTestCase {
    private let aspectKey = "play_aspect_by_show"
    private var savedAspect: Any?
    private var savedScale: Any?
    private var savedRatio: Any?

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        savedAspect = defaults.object(forKey: aspectKey)
        savedScale = defaults.object(forKey: HawkConfig.PLAY_SCALE)
        savedRatio = defaults.object(forKey: HawkConfig.PLAY_ASPECT_RATIO)
        defaults.removeObject(forKey: aspectKey)
        defaults.removeObject(forKey: HawkConfig.PLAY_SCALE)
        defaults.removeObject(forKey: HawkConfig.PLAY_ASPECT_RATIO)
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        restore(savedAspect, forKey: aspectKey)
        restore(savedScale, forKey: HawkConfig.PLAY_SCALE)
        restore(savedRatio, forKey: HawkConfig.PLAY_ASPECT_RATIO)
        super.tearDown()
    }

    private func restore(_ value: Any?, forKey key: String) {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func testNameVariantsShareOneKey() {
        let key = AppSettings.aspectShowKey("新聊斋")
        XCTAssertEqual(AppSettings.aspectShowKey("新聊斋（臻彩）"), key)
        XCTAssertEqual(AppSettings.aspectShowKey("新聊斋 第1季"), key)
        XCTAssertEqual(AppSettings.aspectShowKey(" 新聊斋 "), key)
    }

    func testSavedUnderVariantNameIsFoundByCleanName() {
        AppSettings.setPlayAspect(show: "新聊斋（臻彩）", scale: 1, ratio: 2)
        let saved = AppSettings.savedPlayAspect(show: "新聊斋")
        XCTAssertEqual(saved?.scale, 1)
        XCTAssertEqual(saved?.ratio, 2)
    }

    func testLegacyRawKeyMigratesOnReadAndWrite() {
        // 旧版以原始剧名为键的存档。
        UserDefaults.standard.set(
            ["新聊斋（臻彩）": [1, 3]], forKey: aspectKey)
        let saved = AppSettings.savedPlayAspect(show: "新聊斋")
        XCTAssertEqual(saved?.scale, 1)
        XCTAssertEqual(saved?.ratio, 3)

        AppSettings.setPlayAspect(show: "新聊斋", scale: 2, ratio: 1)
        let dict = UserDefaults.standard.dictionary(forKey: aspectKey) ?? [:]
        XCTAssertEqual(Set(dict.keys), ["新聊斋"])
        XCTAssertEqual(AppSettings.savedPlayAspect(
            show: "新聊斋（臻彩）")?.scale, 2)
    }

    func testAliasCandidatesHitAcrossSites() {
        // A 站剧名 + TMDB 名落键；B 站别名不同、TMDB 名相同。
        AppSettings.setPlayAspect(
            shows: ["某剧（臻彩）", "Some Show"], scale: 1, ratio: 1)
        let saved = AppSettings.savedPlayAspect(
            anyOf: ["另一站的异名", "Some Show"])
        XCTAssertEqual(saved?.scale, 1)
        XCTAssertEqual(saved?.ratio, 1)
    }

    func testUnsavedShowFallsBackToGlobalDefault() {
        XCTAssertNil(AppSettings.savedPlayAspect(show: "没设过的剧"))
        UserDefaults.standard.set(2, forKey: HawkConfig.PLAY_SCALE)
        UserDefaults.standard.set(3, forKey: HawkConfig.PLAY_ASPECT_RATIO)
        let fallback = AppSettings.playAspect(show: "没设过的剧")
        XCTAssertEqual(fallback.scale, 2)
        XCTAssertEqual(fallback.ratio, 3)
    }
}
