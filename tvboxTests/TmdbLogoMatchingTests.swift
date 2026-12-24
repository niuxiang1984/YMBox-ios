import XCTest
@testable import TVBox

/// Logo 四项修回归：vod_en 别名候选 / alternative_titles /
/// SVG logo 不过滤 / nil logo 负缓存 TTL / 旧签名条目 fallback。
/// 本机无 Swift 编译器，未运行（见交付说明）。
final class TmdbLogoMatchingTests: XCTestCase {

    // MARK: vod_en 解码

    func testVideoDecodesVodEnAndToleratesMissing() throws {
        let withEn = #"{"vod_id":"1","vod_name":"某片","vod_en":"Some Film"}"#
        let video = try JSONDecoder().decode(
            Movie.Video.self, from: Data(withEn.utf8))
        XCTAssertEqual(video.en, "Some Film")

        let withoutEn = #"{"vod_id":"2","vod_name":"某片"}"#
        let legacy = try JSONDecoder().decode(
            Movie.Video.self, from: Data(withoutEn.utf8))
        XCTAssertEqual(legacy.en, "")
    }

    // MARK: 查询准备（别名 / 季号 tvOnly / 缓存键）

    func testPrepareQueryCarriesAltNameAndSeasonTvOnly() {
        let prepared = TmdbService.prepareQuery(
            name: "某剧 第二季", year: "2024", altName: "Some Show")
        XCTAssertEqual(prepared?.query, "某剧")
        XCTAssertEqual(prepared?.altQuery, "Some Show")
        XCTAssertEqual(prepared?.tvOnly, true)
        XCTAssertTrue(prepared?.cacheKey.contains("|tv") ?? false)
        XCTAssertTrue(prepared?.cacheKey.contains("|alt:") ?? false)
        // 签名含逻辑版本位，旧毒化条目自动失效。
        XCTAssertTrue(
            prepared?.cacheKey.hasSuffix(TmdbSettings.selectionSignature)
                ?? false)
        XCTAssertTrue(TmdbSettings.selectionSignature.hasSuffix("v2"))
    }

    func testCacheKeyDiffersByAltNamePresence() {
        let plain = TmdbService.cacheKey(name: "某片", year: "2024")
        let withAlt = TmdbService.cacheKey(
            name: "某片", year: "2024", altName: "Some Film")
        XCTAssertNotNil(plain)
        XCTAssertNotNil(withAlt)
        XCTAssertNotEqual(plain, withAlt)
    }

    func testSeasonMarkerDetection() {
        XCTAssertTrue(TmdbService.hasSeasonMarker("某剧 第2季"))
        XCTAssertTrue(TmdbService.hasSeasonMarker("Show Season 3"))
        XCTAssertTrue(TmdbService.hasSeasonMarker("Show S01E02"))
        XCTAssertFalse(TmdbService.hasSeasonMarker("某电影"))
    }

    // MARK: cleanTitle

    func testCleanTitleStripsCommentarySuffix() {
        XCTAssertEqual(TmdbService.cleanTitle("某片 深度解读"), "某片")
        XCTAssertEqual(TmdbService.cleanTitle("某片剧情解析"), "某片")
        XCTAssertEqual(TmdbService.cleanTitle("某片（解说版）"), "某片")
    }

    func testCleanTitleConvertsFullWidth() {
        XCTAssertEqual(TmdbService.cleanTitle("Ｆａｔｅ　２０２４"), "Fate 2024")
        XCTAssertEqual(TmdbService.halfWidth("ＡＢＣ１２３"), "ABC123")
    }

    func testCleanTitleKeepsSubtitleParenAndPartMarker() {
        // 副标题括号组不再被无差别剥离。
        XCTAssertEqual(
            TmdbService.cleanTitle("某片（命运之战）"), "某片（命运之战）")
        // 单字（上）（下）保留口径不变。
        XCTAssertEqual(TmdbService.cleanTitle("某片（上）"), "某片（上）")
        XCTAssertEqual(TmdbService.cleanTitle("某片（下）"), "某片（下）")
        // 版本类标签仍剥，剧场版保留。
        XCTAssertEqual(TmdbService.cleanTitle("某片（完整版）"), "某片")
        XCTAssertEqual(
            TmdbService.cleanTitle("某片（剧场版）"), "某片（剧场版）")
    }

    func testQualityTagVariantStripsResidualQualityWords() {
        XCTAssertEqual(
            TmdbService.qualityTagVariant("某片4K修复版"), "某片")
        XCTAssertNil(TmdbService.qualityTagVariant("某片"))
    }

    // MARK: pickBest / 别名

    private func searchData(_ results: [[String: Any]]) -> Data {
        try! JSONSerialization.data(
            withJSONObject: ["results": results])
    }

    func testPickBestMatchesAltName() {
        let data = searchData([[
            "media_type": "movie", "id": 11,
            "title": "某片", "original_title": "Some Film",
            "poster_path": "/p.jpg", "release_date": "2024-01-01",
            "original_language": "en",
        ]])
        // 主名对不上、vod_en 对上原名也认。
        let hit = TmdbService.pickBest(
            data, names: ["站源别名", "Some Film"],
            year: 2024, tvOnly: false)
        XCTAssertEqual(hit?.id, 11)
    }

    func testPickBestTvOnlyRejectsMovie() {
        let data = searchData([
            ["media_type": "movie", "id": 21, "title": "某剧",
             "poster_path": "/m.jpg", "release_date": "2024-01-01"],
            ["media_type": "tv", "id": 22, "name": "某剧",
             "poster_path": "/t.jpg", "first_air_date": "2024-01-01"],
        ])
        let hit = TmdbService.pickBest(
            data, names: ["某剧"], year: 2024, tvOnly: true)
        XCTAssertEqual(hit?.id, 22)
        XCTAssertEqual(hit?.mediaType, "tv")
    }

    func testAlternativeTitlesMatchBothShapes() {
        let movie = try! JSONSerialization.data(withJSONObject: [
            "titles": [["title": "站源别名", "iso_3166_1": "CN"]],
        ])
        XCTAssertTrue(TmdbService.alternativeTitlesMatch(
            movie, names: ["站源别名"]))
        let tv = try! JSONSerialization.data(withJSONObject: [
            "results": [["name": "Some Show", "iso_3166_1": "US"]],
        ])
        XCTAssertTrue(TmdbService.alternativeTitlesMatch(
            tv, names: ["某剧", "Some Show"]))
        XCTAssertFalse(TmdbService.alternativeTitlesMatch(
            tv, names: ["别的片"]))
    }

    func testTopCandidatesLimitsAndFiltersTvOnly() {
        let data = searchData([
            ["media_type": "movie", "id": 31, "title": "甲",
             "poster_path": "/a.jpg"],
            ["media_type": "tv", "id": 32, "name": "乙",
             "poster_path": "/b.jpg"],
            ["media_type": "tv", "id": 33, "name": "丙",
             "poster_path": "/c.jpg"],
            ["media_type": "tv", "id": 34, "name": "丁",
             "poster_path": "/d.jpg"],
        ])
        let candidates = TmdbService.topCandidates(
            data, tvOnly: true, limit: 2)
        XCTAssertEqual(candidates.map(\.id), [32, 33])
    }

    // MARK: SVG logo 选图

    func testPickLogoPathKeepsSvgAndPrefersChinese() {
        let logos: [[String: Any]] = [
            ["file_path": "/en.png", "iso_639_1": "en",
             "vote_average": 9.0],
            ["file_path": "/zh.svg", "iso_639_1": "zh",
             "vote_average": 1.0],
        ]
        XCTAssertEqual(TmdbService.pickLogoPath(logos), "/zh.svg")
        // 只有 SVG 时也选得出（旧版过滤后为 nil）。
        XCTAssertEqual(
            TmdbService.pickLogoPath([logos[1]]), "/zh.svg")
    }

    func testSvgLogoURLUsesOriginalSize() {
        var match = makeMatch(logoPath: "/logo.svg")
        XCTAssertTrue(
            match.logoURL?.absoluteString.contains("/original/") ?? false)
        match.logoPath = "/logo.png"
        XCTAssertTrue(
            match.logoURL?.absoluteString.contains("/w780/") ?? false)
    }

    func testApplyImageSelectionKeepsExistingLogoWhenNonePicked() {
        let base = makeMatch(logoPath: "/keep.png")
        let images: [String: Any] = ["logos": [[String: Any]]()]
        let applied = TmdbService.applyImageSelection(base, images)
        XCTAssertEqual(applied.logoPath, "/keep.png")

        let svgImages: [String: Any] = ["logos": [[
            "file_path": "/new.svg", "iso_639_1": "zh",
        ]]]
        let replaced = TmdbService.applyImageSelection(base, svgImages)
        XCTAssertEqual(replaced.logoPath, "/new.svg")
    }

    // MARK: nil logo 负缓存 TTL

    func testLogoNegativeTTL() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var match = makeMatch(logoPath: nil)
        // 旧缓存无时间戳：可立即补拉。
        XCTAssertTrue(TmdbService.logoNegativeExpired(match, now: now))
        // TTL 内不补拉。
        match.logoCheckedAt = now.addingTimeInterval(-3600)
        XCTAssertFalse(TmdbService.logoNegativeExpired(match, now: now))
        // 过 7 天重试。
        match.logoCheckedAt = now.addingTimeInterval(
            -TmdbService.logoNegativeTTL - 1)
        XCTAssertTrue(TmdbService.logoNegativeExpired(match, now: now))
        // 已有 logo 不算负缓存。
        match.logoPath = "/logo.png"
        XCTAssertFalse(TmdbService.logoNegativeExpired(match, now: now))
    }

    // MARK: 旧签名条目 fallback（不 prune 丢高清图/logo）

    func testLegacyMatchPicksLogoEntryAndIgnoresExactKey() {
        var withLogo = makeMatch(logoPath: "/logo.png")
        withLogo.id = 41
        var noLogo = makeMatch(logoPath: nil)
        noLogo.id = 42
        let table = [
            "某片|2024|sel|1|0|": noLogo,
            "某片|2024|alt:somefilm|sel|1|0|": withLogo,
            "某片|2025|sel|1|0|": withLogo,
            "别片|2024|sel|1|0|": withLogo,
        ]
        let legacy = TmdbService.legacyMatch(
            in: table, baseKey: "某片|2024", tvOnly: false,
            excluding: "某片|2024|sel|1|0|v2")
        XCTAssertEqual(legacy?.id, 41)
        XCTAssertEqual(legacy?.logoPath, "/logo.png")
        // 当前键本身不算 legacy。
        XCTAssertNil(TmdbService.legacyMatch(
            in: ["某片|2024|sel|1|0|v2": withLogo],
            baseKey: "某片|2024", tvOnly: false,
            excluding: "某片|2024|sel|1|0|v2"))
    }

    func testLegacyMatchTvOnlyRequiresTvKey() {
        var movie = makeMatch(logoPath: "/m.png")
        movie.id = 51
        var show = makeMatch(logoPath: nil)
        show.id = 52
        show.mediaType = "tv"
        let table = [
            "某剧|2024|sel|1|0|": movie,
            "某剧|2024|tv|sel|1|0|": show,
        ]
        XCTAssertEqual(TmdbService.legacyMatch(
            in: table, baseKey: "某剧|2024", tvOnly: true,
            excluding: "某剧|2024|tv|sel|1|0|v2")?.id, 52)
        // 非季号优先非 tv 旧条目。
        XCTAssertEqual(TmdbService.legacyMatch(
            in: table, baseKey: "某剧|2024", tvOnly: false,
            excluding: "某剧|2024|sel|1|0|v2")?.id, 51)
    }

    private func makeMatch(logoPath: String?) -> TmdbMatch {
        TmdbMatch(
            id: 1, mediaType: "movie", title: "某片", rating: 0,
            posterPaths: ["/p.jpg"], backdropPath: nil,
            logoPath: logoPath, cast: [], overview: "")
    }
}
