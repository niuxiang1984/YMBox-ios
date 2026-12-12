import XCTest
@testable import TVBox

final class PrebufferCacheTests: XCTestCase {
    func testRewritePlaylistSegmentsKeyAndVariant() {
        let base = URL(string: "https://cdn.example.com/vod/index.m3u8")!
        let content = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        #EXTINF:10.000,
        seg1.ts
        #EXTINF:10.000,
        https://cdn2.example.com/seg2.ts
        #EXT-X-ENDLIST
        """
        let rewritten = PrebufferProxyServer.rewritePlaylist(
            content, base: base, port: 18080, token: "tok")
        XCTAssertTrue(rewritten.contains("http://127.0.0.1:18080/seg?u="))
        XCTAssertFalse(rewritten.contains("\nseg1.ts"))
        // key URI 属性同样改写
        XCTAssertTrue(rewritten.contains("URI=\"http://127.0.0.1:18080/seg?u="))
        // 编码可逆：seg1 绝对地址能解回来
        let encoded = PrebufferProxyServer.base64URL(
            Data("https://cdn.example.com/vod/seg1.ts".utf8))
        XCTAssertTrue(rewritten.contains(encoded))
        XCTAssertEqual(
            PrebufferProxyServer.base64URLDecode(encoded)
                .flatMap { String(data: $0, encoding: .utf8) },
            "https://cdn.example.com/vod/seg1.ts")
    }

    func testRewriteMasterPlaylistVariantUsesPlaylistRoute() {
        let base = URL(string: "https://cdn.example.com/master.m3u8")!
        let content = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=2000000
        1080p/index.m3u8
        """
        let rewritten = PrebufferProxyServer.rewritePlaylist(
            content, base: base, port: 18080, token: "tok")
        XCTAssertTrue(rewritten.contains("/playlist?u="))
    }

    func testIsHLSDetection() {
        XCTAssertTrue(PrebufferCacheService.isHLS(
            "https://cdn.example.com/vod/index.m3u8?token=1"))
        XCTAssertFalse(PrebufferCacheService.isHLS(
            "https://cdn.example.com/movie.mp4"))
        XCTAssertFalse(PrebufferCacheService.isHLS(
            "http://127.0.0.1:18080/playlist?u=abc"))
        XCTAssertFalse(PrebufferCacheService.isHLS("file:///tmp/a.m3u8"))
    }

    func testLimitTitles() {
        XCTAssertEqual(AppSettings.prebufferLimitTitle(256), "256 MB")
        XCTAssertEqual(AppSettings.prebufferLimitTitle(2048), "2 GB")
    }
}
