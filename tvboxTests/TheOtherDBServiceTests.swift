import XCTest
@testable import TVBox

final class TheOtherDBServiceTests: XCTestCase {
    func testStoryboardParsingResolvesRelativeSheetAndCrop() {
        let vtt = """
        WEBVTT

        00:00:00.000 --> 00:00:01.000
        sheet1.jpg#xywh=0,0,352,198

        00:01:02.500 --> 00:01:03.500
        https://cdn.example.com/sheet2.jpg#xywh=352,198,352,198
        """
        let cues = TheOtherDBService.parseStoryboard(
            vtt,
            baseURL: URL(string: "https://example.com/a/storyboard.vtt")!)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].imageURL.absoluteString,
                       "https://example.com/a/sheet1.jpg")
        XCTAssertEqual(cues[0].crop.width, 352)
        XCTAssertEqual(cues[1].start, 62.5, accuracy: 0.001)
        XCTAssertEqual(cues[1].crop.origin.x, 352)
    }

    func testStoryboardParsingThreeSecondAbsoluteWebpCues() {
        // 爱奇艺形态（2026-12-24 心诉 S1E4 实测）：3 秒
        // 一帧、绝对 webp 雪碧图地址带 xywh。
        let vtt = """
        WEBVTT

        00:00:00.000 --> 00:00:03.000
        https://preimage1.iqiyipic.com/preimage/a_1.webp#xywh=0,0,400,225

        00:45:36.000 --> 00:45:39.000
        https://preimage1.iqiyipic.com/preimage/a_31.webp#xywh=4800,0,400,225
        """
        let cues = TheOtherDBService.parseStoryboard(
            vtt,
            baseURL: URL(
                string: "https://playback.theotherdb.org/asset/sprite/x.vtt?v=1")!)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].end, 3)
        XCTAssertEqual(cues[1].start, 2736)
        XCTAssertEqual(cues[1].crop.origin.x, 4800)
        XCTAssertTrue(cues[0].imageURL.absoluteString
            .hasSuffix("a_1.webp"))
    }

    func testStoryboardEndTimeLeadingSpaceAndCueSettings() {
        // 回归（2026-12-25）：时间行 " --> " 结束时间前
        // 的空格曾使按空格拆分的首段为空串，整表 0 cue。
        let vtt = """
        WEBVTT

        00:00:00.000 --> 00:00:03.000
        https://cdn.example.com/sheet_1.jpg#xywh=0,0,400,225

        00:00:03.000 --> 00:00:06.000 align:start
        https://cdn.example.com/sheet_1.jpg#xywh=400,0,400,225
        """
        let cues = TheOtherDBService.parseStoryboard(
            vtt,
            baseURL: URL(
                string: "https://example.com/sprite.vtt")!)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].start, 0)
        XCTAssertEqual(cues[0].end, 3)
        XCTAssertEqual(cues[1].start, 3)
        XCTAssertEqual(cues[1].end, 6)
        XCTAssertEqual(cues[1].crop.origin.x, 400)
    }

    func testResolveCropTransposesVerticalStripSheet() {
        // 回归（2026-12-25 云初令 S1E2）：整图竖条
        // 400×6750，VTT 按横条声明 xywh。旧交集钳制
        // 只有 x=0 首帧裁得出（180s 分片边界命中），
        // 其余桶回 nil 全走本地抽帧。
        let first = TheOtherDBService.resolveCrop(
            CGRect(x: 0, y: 0, width: 400, height: 225),
            sheetWidth: 400, sheetHeight: 6750)
        XCTAssertEqual(first, CGRect(
            x: 0, y: 0, width: 400, height: 225))
        let frame24 = TheOtherDBService.resolveCrop(
            CGRect(x: 9600, y: 0, width: 400, height: 225),
            sheetWidth: 400, sheetHeight: 6750)
        XCTAssertEqual(frame24, CGRect(
            x: 0, y: 5400, width: 400, height: 225))
        // 声明竖条、整图横条镜像转置。
        let mirrored = TheOtherDBService.resolveCrop(
            CGRect(x: 0, y: 450, width: 400, height: 225),
            sheetWidth: 12000, sheetHeight: 225)
        XCTAssertEqual(mirrored, CGRect(
            x: 800, y: 0, width: 400, height: 225))
        // 越界不足过半交集回 nil，不拿边缘一列当图。
        XCTAssertNil(TheOtherDBService.resolveCrop(
            CGRect(x: 390, y: 0, width: 400, height: 225),
            sheetWidth: 400, sheetHeight: 6750))
    }

    func testVersionMarkersPickIntroEndAndCreditsStart() {
        let version = TheOtherDBVersion(
            runtime: 2700,
            markers: [
                TheOtherDBMarker(type: "intro", start: 10, end: 95),
                TheOtherDBMarker(type: "chapter", start: 100, end: 200),
                TheOtherDBMarker(type: "credits", start: 2580, end: nil),
            ],
            spriteVTTURL: nil)
        XCTAssertEqual(version.introEnd, 95)
        XCTAssertEqual(version.creditsStart, 2580)
    }

    func testSheetDiskCacheFileNameStablePerURL() {
        let a = TheOtherDBSheetDiskCache.fileName(
            for: URL(string: "https://cdn.example.com/s1.webp")!)
        let b = TheOtherDBSheetDiskCache.fileName(
            for: URL(string: "https://cdn.example.com/s1.webp")!)
        let c = TheOtherDBSheetDiskCache.fileName(
            for: URL(string: "https://cdn.example.com/s2.webp")!)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
        XCTAssertTrue(a.hasSuffix(".img"))
        XCTAssertEqual(a.count, 64 + 4)
    }

    func testIdentityValidation() {
        XCTAssertTrue(TheOtherDBIdentity(
            tmdbId: 1, mediaType: "movie", season: 0,
            episode: 0).isValid)
        XCTAssertFalse(TheOtherDBIdentity(
            tmdbId: 1, mediaType: "tv", season: 0,
            episode: 1).isValid)
        XCTAssertFalse(TheOtherDBIdentity(
            tmdbId: 0, mediaType: "movie", season: 0,
            episode: 0).isValid)
    }
}
