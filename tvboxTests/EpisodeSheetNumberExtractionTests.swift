import XCTest
@testable import TVBox

/// 选集弹窗集号提取（移植 Android EpisodeMatcher 口径）：
/// 图文模式元数据按集号对齐，提取错位会串剧照。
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
}
