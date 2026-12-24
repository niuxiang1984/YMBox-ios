import XCTest
@testable import TVBox

final class M3u8PurifierTests: XCTestCase {
    private let playlistURL = URL(string: "https://cdn.example.com/vod/index.m3u8")!

    func testCueOutAdBreakRemovedAndRelativeSegmentsResolved() {
        let content = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:10
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        #EXTINF:10.000,
        seg1.ts
        #EXT-X-CUE-OUT:30
        #EXTINF:10.000,
        https://ads.example.com/ad1.ts
        #EXTINF:10.000,
        https://ads.example.com/ad2.ts
        #EXT-X-CUE-IN
        #EXTINF:10.000,
        seg2.ts
        #EXT-X-ENDLIST
        """
        let result = M3u8Purifier.purifiedContent(url: playlistURL, content: content)
        XCTAssertEqual(result.removed, 2)
        XCTAssertFalse(result.content.contains("ads.example.com"))
        XCTAssertTrue(result.content.contains("https://cdn.example.com/vod/seg1.ts"))
        XCTAssertTrue(result.content.contains("https://cdn.example.com/vod/seg2.ts"))
        XCTAssertTrue(result.content.contains("URI=\"https://cdn.example.com/vod/key.bin\""))
        XCTAssertTrue(result.content.contains("#EXT-X-ENDLIST"))
    }

    func testNoAdPlaylistUnchangedCountZero() {
        let content = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.000,
        seg1.ts
        #EXTINF:10.000,
        seg2.ts
        #EXT-X-ENDLIST
        """
        let result = M3u8Purifier.purifiedContent(url: playlistURL, content: content)
        XCTAssertEqual(result.removed, 0)
    }

    func testAdSegmentURIKeywordRemoved() {
        var lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:10"]
        for index in 1...10 {
            lines.append("#EXTINF:10.000,")
            lines.append("seg\(index).ts")
        }
        lines.append("#EXTINF:10.000,")
        lines.append("https://cdn.example.com/preroll/ad.ts")
        lines.append("#EXT-X-ENDLIST")
        let result = M3u8Purifier.purifiedContent(
            url: playlistURL, content: lines.joined(separator: "\n"))
        XCTAssertGreaterThanOrEqual(result.removed, 1)
        XCTAssertFalse(result.content.contains("preroll"))
    }

    func testIsAdRegexClassification() {
        XCTAssertTrue(M3u8Purifier.isAdRegex("#EXT-X-DISCONTINUITY[\\s\\S]*?#EXTINF"))
        XCTAssertTrue(M3u8Purifier.isAdRegex("30.5"))
        XCTAssertFalse(M3u8Purifier.isAdRegex(".*\\.ts"))
        XCTAssertFalse(M3u8Purifier.isAdRegex("0"))
    }

    func testShouldPurifyGates() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: HawkConfig.M3U8_PURIFY)
        defer {
            if let previous {
                defaults.set(previous, forKey: HawkConfig.M3U8_PURIFY)
            } else {
                defaults.removeObject(forKey: HawkConfig.M3U8_PURIFY)
            }
        }
        defaults.removeObject(forKey: HawkConfig.M3U8_PURIFY)
        // 默认开（用户口径）。
        XCTAssertTrue(AppSettings.m3u8Purify)
        XCTAssertTrue(M3u8Purifier.shouldPurify("https://cdn.example.com/a.m3u8"))
        // 官方线路免净化（对齐 Android noAd）。
        XCTAssertFalse(M3u8Purifier.shouldPurify(
            "https://cdn.example.com/a.m3u8", flag: "腾讯视频"))
        XCTAssertTrue(M3u8Purifier.shouldPurify(
            "https://cdn.example.com/a.m3u8", flag: "采集线路"))
        XCTAssertFalse(M3u8Purifier.shouldPurify("https://cdn.example.com/a.mp4"))
        XCTAssertFalse(M3u8Purifier.shouldPurify("http://127.0.0.1:8080/a.m3u8"))
        XCTAssertFalse(M3u8Purifier.shouldPurify("https://cdn.example.com/a.m3u8?url=x"))
        // 引擎代理不净化；localhost 打头的远端 host 正常净化；
        // 路径含 url= 不是解析转发；坏端口不净化直连。
        XCTAssertFalse(M3u8Purifier.shouldPurify(
            "http://localhost:9988/proxy/player/wexYueYue/3/proxy/yueyue/m3u8?domain=a"))
        XCTAssertTrue(M3u8Purifier.shouldPurify(
            "https://localhoster.example.com/a.m3u8"))
        XCTAssertTrue(M3u8Purifier.shouldPurify(
            "https://cdn.example.com/url=abc/a.m3u8"))
        XCTAssertFalse(M3u8Purifier.shouldPurify(
            "https://cdn.example.com:99999/a.m3u8"))
        // getM3u8 time 签名中转免净化（先拉消费签名，
        // 预载静默后代理再拉恒回 HTML）。
        XCTAssertFalse(M3u8Purifier.shouldPurify(
            "http://cdn.example.com/nby/m3u8/getM3u8?name=x&time=1"))
        defaults.set(false, forKey: HawkConfig.M3U8_PURIFY)
        XCTAssertFalse(M3u8Purifier.shouldPurify("https://cdn.example.com/a.m3u8"))
    }
}
