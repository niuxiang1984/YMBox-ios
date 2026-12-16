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

    func testM3uHeaderEpgUrlsThreeSpellings() {
        XCTAssertEqual(
            ApiConfig.m3uHeaderEpgUrls(in: #"#EXTM3U tvg-url="https://a/epg.xml.gz""#),
            ["https://a/epg.xml.gz"]
        )
        XCTAssertEqual(
            ApiConfig.m3uHeaderEpgUrls(in: #"#EXTM3U x-tvg-url="https://b/epg.xml,https://c/epg.xml""#),
            ["https://b/epg.xml", "https://c/epg.xml"]
        )
        XCTAssertEqual(
            ApiConfig.m3uHeaderEpgUrls(in: #"#EXTM3U url-tvg="https://d/epg.xml""#),
            ["https://d/epg.xml"]
        )
        // tvg-url 不得误吃 x-tvg-url 后半截。
        XCTAssertNil(ApiConfig.m3uAttribute("tvg-url", in: #"#EXTM3U x-tvg-url="https://b/epg.xml""#))
    }

    func testBuildUrlKeepsXmlGzGuideAddress() {
        XCTAssertEqual(
            LiveEpgService.buildUrl(template: "https://epg.example.com/guide.xml.gz", channelName: "CCTV1"),
            "https://epg.example.com/guide.xml.gz"
        )
        XCTAssertTrue(LiveEpgService.isGuideAddress("https://x/epg.xml?token=1"))
        XCTAssertFalse(LiveEpgService.isGuideAddress("https://x/api?ch={name}"))
    }

    func testQueryNamesFallbackOrder() {
        var channel = LiveChannelItem(channelName: "CCTV-1 综合")
        channel.tvgId = "cctv1"
        channel.tvgName = "CCTV1"
        XCTAssertEqual(LiveEpgService.queryNames(for: channel), ["cctv1", "CCTV1", "CCTV-1", "CCTV-1 综合"])
    }

    func testXmlMultiKeyMatchViaDisplayName() {
        let day = DateFormatter()
        day.dateFormat = "yyyyMMdd"
        let today = day.string(from: Date())
        let body = """
        <?xml version="1.0"?><tv>
        <channel id="id-001"><display-name>CCTV-1高清</display-name></channel>
        <channel id="id-002"><display-name>湖南卫视</display-name></channel>
        <programme start="\(today)190000 +0800" stop="\(today)193000 +0800" channel="id-001"><title>新闻联播</title></programme>
        <programme start="\(today)200000 +0800" stop="\(today)210000 +0800" channel="id-002"><title>晚会</title></programme>
        </tv>
        """
        var channel = LiveChannelItem(channelName: "CCTV1")
        channel.tvgName = "CCTV-1"
        let list = LiveEpgService.parseXml(body: body, channel: channel)
        XCTAssertEqual(list.map(\.title), ["新闻联播"])
    }

    func testGunzipGuide() {
        let base64 = "H4sIAICTImsC/7Oxr8jNUShLLSrOzM+zVTLUM1BSSM1Lzk/JzEu3VQoNcdO1ULK3sykps7NJzkjMy0vNUchMsVVKTi4pM1Sys0nJLC7ISazUzUvMTbVzdg4J0zW00UcRtNGH6gOygKYAAK8F1gRwAAAA"
        let data = Data(base64Encoded: base64)!
        let text = LiveEpgService.decodeGuideData(data)
        XCTAssertTrue(text?.contains("CCTV-1") == true)
    }
}
