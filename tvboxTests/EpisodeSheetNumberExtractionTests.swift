import XCTest
@testable import TVBox

/// 集号提取（EpisodeNumberParser，详情小卡/选集弹窗/
/// 播放器标题/弹幕/下载排序共用）：图文模式元数据按集号
/// 对齐，提取错位会串剧照、误显集号。
final class EpisodeSheetNumberExtractionTests: XCTestCase {
    func testExtractsCommonEpisodeNameForms() {
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "第12集"), 12)
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "EP03"), 3)
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "S01E07"), 7)
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "12"), 12)
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "第 5 话"), 5)
    }

    func testStripsYearQualityAndBracketNotes() {
        XCTAssertEqual(
            DetailEpisodeSheet.extractEpisodeNumber(from: "2024 第8集 1080p"),
            8
        )
        XCTAssertEqual(
            DetailEpisodeSheet.extractEpisodeNumber(from: "[字幕组] 第9集 (完)"),
            9
        )
    }

    func testReturnsNilWhenNoNumber() {
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: "正片"))
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: ""))
    }

    /// 回归（2026-12-23）：文件名 03.mkv 压过【】规格注里
    /// 的 50fps，详情/选集/播放器不再误显第50集；弹幕
    /// 同口径不再按 1.6GB 的 1 匹配。
    func testFilenameEpisodeBeatsSpecBracketNote() {
        let title = "[1.6GB]03.mkv【X-心诉/4K EDR 50fps】"
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: title), 3)
        XCTAssertEqual(DanmakuService.extractNumber(title), 3)
        XCTAssertEqual(
            DetailEpisodeSheet.extractEpisodeNumber(
                from: "[1.6GB]03.mkv【X-心诉/4K EDR 50帧】"),
            3
        )
        XCTAssertEqual(
            DetailEpisodeSheet.extractEpisodeNumber(from: "【字幕组】03"),
            3
        )
    }

    func testSemanticForms() {
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "S01E06"), 6)
        XCTAssertEqual(
            DetailEpisodeSheet.extractEpisodeNumber(from: "Show.S01E06.1080p.mkv"),
            6
        )
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "EP12"), 12)
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "E03"), 3)
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "第7集"), 7)
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "03集"), 3)
        XCTAssertEqual(
            DetailEpisodeSheet.extractEpisodeNumber(from: "Show.2024.03.mkv"),
            3
        )
    }

    /// 中文数字第X集保留：第七/第十二/第二十三/第一百零五。
    func testChineseNumeralEpisode() {
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "第七集"), 7)
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "第十二集"), 12)
        XCTAssertEqual(DetailEpisodeSheet.extractEpisodeNumber(from: "第二十三话"), 23)
        XCTAssertEqual(
            DetailEpisodeSheet.extractEpisodeNumber(from: "第一百零五集"),
            105
        )
    }

    /// 纯规格无集号回退（nil → 调用方列表序号）：大小/
    /// 帧率/分辨率/编码/年份/总集数/日期都不当集号。
    func testSpecOnlyTitleFallsBack() {
        XCTAssertNil(
            DetailEpisodeSheet.extractEpisodeNumber(
                from: "4K EDR 50fps 1.6GB 1080p H265")
        )
        XCTAssertNil(
            DetailEpisodeSheet.extractEpisodeNumber(from: "[2.3GB]【4K EDR 50fps】")
        )
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: "Movie.2024.mkv"))
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: "全24集"))
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: "2024-01-05"))
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: "1920x1080 50fps"))
    }

    /// 长串数字（>4 位）不截断不拼接，直接回退列表序号。
    func testLongDigitStringFallsBack() {
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: "12345678"))
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: "EP12345"))
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: "第12345集"))
        XCTAssertNil(DetailEpisodeSheet.extractEpisodeNumber(from: "20240105"))
    }
}
