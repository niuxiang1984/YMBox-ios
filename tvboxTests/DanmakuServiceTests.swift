import XCTest
@testable import TVBox

/// 弹幕链路回归：token 路径保留、集号提取、番剧内匹配、
/// 反爬网页判定与失败分型文案（真机「没通」断点对应项）。
final class DanmakuServiceTests: XCTestCase {
    func testExtractNumberForms() {
        XCTAssertEqual(DanmakuService.extractNumber("第12集"), 12)
        XCTAssertEqual(DanmakuService.extractNumber("第1季第5集"), 5)
        XCTAssertEqual(DanmakuService.extractNumber("EP03"), 3)
        XCTAssertEqual(DanmakuService.extractNumber("S01E07"), 7)
        XCTAssertEqual(DanmakuService.extractNumber("第 5 话"), 5)
        XCTAssertEqual(DanmakuService.extractNumber("正片"), -1)
        XCTAssertEqual(DanmakuService.extractNumber(""), -1)
    }

    func testSearchURLAppendsDanmakuOnlyForSingleSegment() {
        XCTAssertEqual(
            DanmakuService.searchURL("https://example.com"),
            "https://example.com/danmaku")
        XCTAssertEqual(
            DanmakuService.searchURL("https://example.com/87654321"),
            "https://example.com/87654321/danmaku")
        XCTAssertEqual(
            DanmakuService.searchURL("https://example.com/danmaku"),
            "https://example.com/danmaku")
        XCTAssertEqual(
            DanmakuService.searchURL("https://example.com/api/danmaku/"),
            "https://example.com/api/danmaku")
        XCTAssertEqual(
            DanmakuService.searchURL("https://example.com/a/b"),
            "https://example.com/a/b")
    }

    func testHTMLBodyDetection() {
        XCTAssertTrue(DanmakuService.isHTMLBody("<!doctype html><html></html>"))
        XCTAssertTrue(DanmakuService.isHTMLBody("  <HTML lang=zh-CN>"))
        XCTAssertFalse(DanmakuService.isHTMLBody("<?xml version=\"1.0\"?><i></i>"))
        XCTAssertFalse(DanmakuService.isHTMLBody("{\"animes\":[]}"))
        XCTAssertFalse(DanmakuService.isHTMLBody(nil))
    }

    func testMatchEpisodePrefersExactAnimeAndEpisodeNumber() {
        let body = """
        {"animes":[
          {"animeTitle":"别的剧","episodes":[
            {"episodeId":9001,"episodeTitle":"第5集"}]},
          {"animeTitle":"狂 飙","episodes":[
            {"episodeId":101,"episodeTitle":"第1集"},
            {"episodeId":105,"episodeTitle":"第5集"},
            {"episodeId":110,"episodeTitle":"第10集"}]}
        ]}
        """
        XCTAssertEqual(
            DanmakuService.matchEpisode(inSearchBody: body, name: "狂飙", episode: "第5集"),
            "105")
        XCTAssertEqual(
            DanmakuService.matchEpisode(inSearchBody: body, name: "狂飙", episode: "第1集"),
            "101")
        XCTAssertNil(
            DanmakuService.matchEpisode(inSearchBody: body, name: "狂飙", episode: "第99集"))
    }

    func testMatchEpisodeMovieFallbackAndNoEpisodeNumber() {
        let body = """
        {"animes":[{"animeTitle":"某电影","type":"电影","episodes":[
          {"episodeId":42,"episodeTitle":"正片"}]}]}
        """
        XCTAssertEqual(
            DanmakuService.matchEpisode(inSearchBody: body, name: "某电影", episode: "正片"),
            "42")
        XCTAssertEqual(
            DanmakuService.matchEpisode(inSearchBody: body, name: "某电影", episode: ""),
            "42")
    }

    func testParseXMLAndJSON() {
        let xml = """
        <?xml version="1.0"?><i><d p="1.5,1,25,16777215,0,0,0,0">你好</d>
        <d p="3,5,25,255,0,0,0,0">顶部</d></i>
        """
        let xmlItems = DanmakuService.parse(xml)
        XCTAssertEqual(xmlItems.count, 2)
        XCTAssertEqual(xmlItems.first?.time, 1.5)
        XCTAssertEqual(xmlItems.last?.mode, 5)

        let json = """
        {"count":1,"comments":[{"p":"2.0,1,25,16711680","m":"红色"}]}
        """
        let jsonItems = DanmakuService.parse(json)
        XCTAssertEqual(jsonItems.count, 1)
        XCTAssertEqual(jsonItems.first?.colorRGB, 16711680)
        XCTAssertTrue(DanmakuService.parse("<!doctype html><html></html>").isEmpty)
    }

    func testStatusTextTyping() {
        XCTAssertEqual(DanmakuLoadStatus.noMatch.text, "未匹配到本集弹幕")
        XCTAssertTrue(DanmakuLoadStatus.noMatch.isProblem)
        XCTAssertTrue(DanmakuLoadStatus.parseZero.isProblem)
        XCTAssertFalse(DanmakuLoadStatus.loaded(3).isProblem)
        XCTAssertEqual(
            DanmakuFailure.html(status: 567, host: "example.com").text,
            "弹幕接口被拦截 HTTP 567（example.com）")
        XCTAssertEqual(
            DanmakuFailure.http(status: 404, host: "example.com").text,
            "弹幕请求失败 HTTP 404（example.com）")
    }

    func testQueriesPreferTMDBCorrectedTitleAndEpisodeMapping() {
        let queries = DanmakuService.queries(
            title: "某剧 第二季", episode: "第01集",
            correctedTitle: "某剧", season: 2, episodeNumber: 5)
        XCTAssertEqual(queries.map(\.name),
                       ["某剧 第二季", "某剧", "某剧", "某剧 第二季"])
        XCTAssertEqual(queries.map(\.episode),
                       ["第5集", "第5集", "第01集", "第01集"])
        XCTAssertEqual(queries.first?.label, "TMDB校正·季集映射")
    }

    func testQueriesWithoutTMDBFallBackToSiteTitle() {
        let queries = DanmakuService.queries(
            title: "狂飙 (2023)", episode: "第5集",
            correctedTitle: "", season: 0, episodeNumber: 0)
        XCTAssertEqual(queries.map(\.name), ["狂飙", "狂飙 (2023)"])
        XCTAssertTrue(queries.allSatisfy { $0.episode == "第5集" })
    }

    func testCleanTitleAndSeasonSuffix() {
        XCTAssertEqual(DanmakuService.cleanTitle("某剧 第2季【更新至5集】"),
                       "某剧")
        XCTAssertEqual(DanmakuService.cleanTitle("Show Season 3"), "Show")
        XCTAssertEqual(DanmakuService.cleanTitle("电影 2024"), "电影")
        XCTAssertEqual(DanmakuService.seasonSuffix(2), "第二季")
        XCTAssertEqual(DanmakuService.seasonSuffix(12), "第十二季")
        XCTAssertEqual(DanmakuService.seasonSuffix(21), "第二十一季")
    }

    func testMatchEpisodeContainsTitleGroup() {
        // 查询带季后缀、源内番名只到片名：包含档应排在无关番前。
        let body = """
        {"animes":[
          {"animeTitle":"无关剧","episodes":[
            {"episodeId":1,"episodeTitle":"第5集"}]},
          {"animeTitle":"某剧","episodes":[
            {"episodeId":205,"episodeTitle":"第5集"}]}
        ]}
        """
        XCTAssertEqual(
            DanmakuService.matchEpisode(
                inSearchBody: body, name: "某剧 第二季", episode: "第5集"),
            "205")
    }

    func testDescribeOutcomeForTrace() {
        XCTAssertEqual(DanmakuService.describe(.noMatch), "无匹配")
        XCTAssertTrue(DanmakuService.describe(
            .failed(.http(status: 404, host: "h"))).contains("404"))
    }

    func testValidAPIURL() {
        XCTAssertTrue(DanmakuService.isValidAPIURL("https://example.com/87654321"))
        XCTAssertTrue(DanmakuService.isValidAPIURL("http://43.143.108.212/87654321"))
        XCTAssertFalse(DanmakuService.isValidAPIURL(""))
        XCTAssertFalse(DanmakuService.isValidAPIURL("example.com/danmaku"))
        XCTAssertFalse(DanmakuService.isValidAPIURL("ftp://example.com"))
        XCTAssertTrue(DanmakuService.isValidAPIURL(
            "http://127.0.0.1:9988/danmu/auto?name={name}&episode={episode}"))
    }

    func testExtractURLPrefersMatchingNameAndEpisode() {
        let body = """
        {"data":[
          {"name":"别的剧 第1集","url":"https://example.com/wrong.xml"},
          {"name":"狂飙 第5集","url":"https://example.com/right.xml"},
          {"name":"狂飙 第6集","url":"https://example.com/next.xml"}
        ]}
        """
        XCTAssertEqual(
            DanmakuService.extractURL(from: body, name: "狂飙",
                                      episode: "第5集"),
            "https://example.com/right.xml")
    }

    func testMatchEpisodeAlternatives() {
        let body = """
        {"animes":[{"animeTitle":"某剧","episodes":[
          {"episodeId":105,"episodeTitle":"第5集"}]}]}
        """
        // TMDB 映射集号对不上时，站内集名候选兜底命中。
        XCTAssertEqual(
            DanmakuService.matchEpisode(
                inSearchBody: body, name: "某剧",
                episodes: ["第99集", "第5集"]),
            "105")
    }
}
