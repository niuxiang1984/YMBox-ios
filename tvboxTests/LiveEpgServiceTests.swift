import XCTest
@testable import TVBox

@MainActor
final class LiveEpgServiceTests: XCTestCase {
    func testBuildUrlReplacesTemplatePlaceholders() {
        let url = LiveEpgService.buildUrl(
            template: "https://epg.example.com/api/?ch={name}&date={date}",
            channelName: "CCTV 1"
        )
        XCTAssertNotNil(url)
        XCTAssertTrue(url!.contains("ch=CCTV%201"))
        XCTAssertTrue(url!.range(of: #"date=\d{4}-\d{2}-\d{2}"#, options: .regularExpression) != nil)
    }

    func testBuildUrlAppendsQueryForPlainAddress() {
        let url = LiveEpgService.buildUrl(
            template: "https://epg.example.com/api",
            channelName: "湖南卫视"
        )
        XCTAssertTrue(url?.hasPrefix("https://epg.example.com/api?ch=") == true)
    }

    func testBuildUrlKeepsXmlAddressAndRejectsEmpty() {
        XCTAssertEqual(
            LiveEpgService.buildUrl(template: "https://epg.example.com/guide.xml", channelName: "CCTV1"),
            "https://epg.example.com/guide.xml"
        )
        XCTAssertNil(LiveEpgService.buildUrl(template: "", channelName: "CCTV1"))
    }

    func testParseJsonEpgData() {
        let body = """
        {"channel_name":"CCTV1","epg_data":[
          {"title":"新闻联播","start":"19:00","end":"19:30"},
          {"title":"焦点访谈","start_time":"2026-12-11 19:38:00","end_time":"2026-12-11 20:00:00"},
          {"title":"","start":"20:00","end":"21:00"}
        ]}
        """
        let list = LiveEpgService.parse(body: body, channelName: "CCTV1")
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list.first?.title, "新闻联播")
        XCTAssertEqual(list.last?.startTime, "19:38")
    }

    func testSplitGroupPassword() {
        let split = ApiConfig.splitGroupPassword("央视_1234")
        XCTAssertEqual(split.name, "央视")
        XCTAssertEqual(split.password, "1234")
        let plain = ApiConfig.splitGroupPassword("卫视")
        XCTAssertEqual(plain.name, "卫视")
        XCTAssertEqual(plain.password, "")
    }

    func testM3uAttribute() {
        let line = #"#EXTINF:-1 tvg-id="cctv1" tvg-logo="https://x/logo.png" group-title="央视",CCTV-1"#
        XCTAssertEqual(ApiConfig.m3uAttribute("tvg-id", in: line), "cctv1")
        XCTAssertEqual(ApiConfig.m3uAttribute("group-title", in: line), "央视")
        XCTAssertNil(ApiConfig.m3uAttribute("tvg-name", in: line))
    }
}
