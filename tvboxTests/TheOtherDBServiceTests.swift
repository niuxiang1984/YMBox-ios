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
