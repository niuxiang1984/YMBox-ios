import XCTest
@testable import TVBox

/// 片头片尾/倍速/字幕开关按剧存档：与画面适配同口径，
/// 归一化剧名作键，剧名口径变化（臻彩后缀/季号）不得
/// 查不到存档回落默认（2026-12-17）。
final class PerShowSettingsTests: XCTestCase {
    private let keys = [
        "play_skip_marks_by_show",
        "play_rate_by_show",
        "play_subtitle_by_show",
    ]
    private var saved: [String: Any] = [:]
    private var savedSpeed: Any?

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        for key in keys {
            if let value = defaults.object(forKey: key) {
                saved[key] = value
            }
            defaults.removeObject(forKey: key)
        }
        savedSpeed = defaults.object(forKey: HawkConfig.PLAY_SPEED)
        defaults.removeObject(forKey: HawkConfig.PLAY_SPEED)
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        for key in keys {
            if let value = saved[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        if let savedSpeed {
            defaults.set(savedSpeed, forKey: HawkConfig.PLAY_SPEED)
        } else {
            defaults.removeObject(forKey: HawkConfig.PLAY_SPEED)
        }
        super.tearDown()
    }

    func testSkipMarksSurviveNameVariants() {
        AppSettings.setSkipMarks(show: "新聊斋（臻彩）", intro: 90, outro: 45)
        let marks = AppSettings.skipMarks(show: "新聊斋 第1季")
        XCTAssertEqual(marks.intro, 90)
        XCTAssertEqual(marks.outro, 45)
    }

    func testSkipMarksAnyOfTakesMaxAcrossCandidates() {
        // 标记存在 TMDB 名下，资源名/清洗名查不到时
        // 多候选仍生效（片尾自动切集与预载同口径）。
        AppSettings.setSkipMarks(show: "某剧TMDB名", intro: 80, outro: 60)
        let marks = AppSettings.skipMarks(anyOf: [
            "某剧资源名（臻彩）", "某剧资源名", "某剧TMDB名"])
        XCTAssertEqual(marks.intro, 80)
        XCTAssertEqual(marks.outro, 60)
        XCTAssertEqual(
            AppSettings.skipMarks(anyOf: ["", "没设过的剧"]).outro, 0)
    }

    func testPlaybackRateSurvivesNameVariants() {
        AppSettings.setPlaybackRate(show: "新聊斋（臻彩）", rate: 1.5)
        XCTAssertEqual(AppSettings.playbackRate(show: "新聊斋"), 1.5)
        // 没设过的剧仍走全局默认。
        XCTAssertEqual(AppSettings.playbackRate(show: "没设过的剧"), 1)
    }

    func testSubtitleEnabledSurvivesNameVariants() {
        AppSettings.setSubtitleEnabled(show: "新聊斋", enabled: true)
        XCTAssertEqual(
            AppSettings.subtitleEnabled(show: "新聊斋（臻彩）"), true)
        XCTAssertNil(AppSettings.subtitleEnabled(show: "没设过的剧"))
    }

    func testLegacyRawKeysMigrateOnReadAndWrite() {
        // 旧版以原始剧名为键的存档。
        UserDefaults.standard.set(
            ["新聊斋（臻彩）": [60, 30]], forKey: keys[0])
        UserDefaults.standard.set(
            ["新聊斋（臻彩）": 2.0], forKey: keys[1])
        UserDefaults.standard.set(
            ["新聊斋（臻彩）": true], forKey: keys[2])
        XCTAssertEqual(AppSettings.skipMarks(show: "新聊斋").intro, 60)
        XCTAssertEqual(AppSettings.playbackRate(show: "新聊斋"), 2)
        XCTAssertEqual(AppSettings.subtitleEnabled(show: "新聊斋"), true)

        AppSettings.setSkipMarks(show: "新聊斋", intro: 10, outro: 5)
        let dict = UserDefaults.standard.dictionary(forKey: keys[0]) ?? [:]
        XCTAssertEqual(Set(dict.keys), ["新聊斋"])
    }

    func testNextPreloadTriggerCountsFromOutroStart() {
        // 没设片尾：距集尾 10 分钟。
        XCTAssertEqual(
            DetailViewModel.nextPreloadTriggerRemaining(outroSeconds: 0),
            600)
        // 片尾 120 秒：距片尾开始 10 分钟，即距集尾 720 秒。
        XCTAssertEqual(
            DetailViewModel.nextPreloadTriggerRemaining(outroSeconds: 120),
            720)
        // 异常负值按没设处理。
        XCTAssertEqual(
            DetailViewModel.nextPreloadTriggerRemaining(outroSeconds: -5),
            600)
    }

    func testShortEpisodePreloadQueueReady() {
        // 短集（≤180 秒）预缓存未完成也一并放行，
        // 执行走同档串行闸门不并行抢上游。
        XCTAssertTrue(DetailViewModel.isShortEpisodeForPreload(
            duration: 60))
        XCTAssertTrue(DetailViewModel.isShortEpisodeForPreload(
            duration: 180))
        XCTAssertFalse(DetailViewModel.isShortEpisodeForPreload(
            duration: 181))
        XCTAssertFalse(DetailViewModel.isShortEpisodeForPreload(
            duration: 0))
        XCTAssertTrue(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: false, prebufferEnabled: true,
            duration: 60, remaining: 30, outroSeconds: 0))
        // 普通集预缓存未完成不放行。
        XCTAssertFalse(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: false, prebufferEnabled: true,
            duration: 2700, remaining: 2000, outroSeconds: 120))
        // Arcane式提前预热：预缓存真完成即放行，
        // 不等片尾窗，有整集时间解析+引擎缓冲。
        XCTAssertTrue(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: true, prebufferEnabled: true,
            duration: 2700, remaining: 2000, outroSeconds: 120))
        // 剩余到片尾+600 秒窗内且预缓存真完成放行
        // （片尾 143 秒阈值 743，边界含等号）。
        XCTAssertTrue(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: true, prebufferEnabled: true,
            duration: 2700, remaining: 743, outroSeconds: 143))
        XCTAssertTrue(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: true, prebufferEnabled: true,
            duration: 2700, remaining: 744, outroSeconds: 143))
        // 窗内但进度未到80%预缓存没完成不放行。
        XCTAssertFalse(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: false, prebufferEnabled: true,
            duration: 2700, remaining: 743, outroSeconds: 143))
        // 慢线兜底提前：进度80%且剩余进片尾+600窗。
        XCTAssertTrue(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: false, prebufferEnabled: true,
            duration: 2700, remaining: 540, outroSeconds: 143))
        // 慢线临近片尾兜底：剩余=片尾+180放行。
        XCTAssertTrue(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: false, prebufferEnabled: true,
            duration: 2700, remaining: 323, outroSeconds: 143))
        // 不可用/达上限：剩余=片尾+600放行。
        XCTAssertTrue(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: false, prebufferEnabled: true,
            duration: 2700, remaining: 743, outroSeconds: 143,
            precacheUnavailableOrCapped: true))
        // 预缓冲关：短集也按剩余阈值，不提前抢起播。
        XCTAssertFalse(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: false, prebufferEnabled: false,
            duration: 60, remaining: 700, outroSeconds: 0))
        XCTAssertTrue(DetailViewModel.nextPreloadQueueReady(
            precacheFinished: false, prebufferEnabled: false,
            duration: 60, remaining: 55, outroSeconds: 0))
    }

    func testPreparedConsumableWhileWaitingInflight() {
        // 等待在途预载轮询判定（无备机）：首段
        // 落盘即消费正式 load 命中缓存，不等任务
        // 整份结束（2026-12-21 16:15 诊断等满
        // 8 秒超时转正式解析）。
        XCTAssertTrue(DetailViewModel.preparedIsConsumable(
            fetchedBytes: 11 * 1024 * 1024, ageSeconds: 7))
        XCTAssertTrue(DetailViewModel.preparedIsConsumable(
            fetchedBytes: 4 * 1024 * 1024, ageSeconds: 2))
        // 0KB 不消费不清登记，继续等/重备。
        XCTAssertFalse(DetailViewModel.preparedIsConsumable(
            fetchedBytes: 0, ageSeconds: 2))
        // 备好超 30 分钟过期不消费。
        XCTAssertFalse(DetailViewModel.preparedIsConsumable(
            fetchedBytes: 16 * 1024 * 1024, ageSeconds: 1800))
    }
}
