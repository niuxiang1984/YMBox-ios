import XCTest
@testable import TVBox

/// 拖动预览 AVAsset 兜底适用范围：spider 回环 HLS 放行，
/// 回环无扩展名/MKV 仍不放行（系统解不了，靠 AE 缓存帧）。
@MainActor
final class SeekPreviewThumbnailTests: XCTestCase {
    func testSpiderLoopbackHLSIsEligible() {
        XCTAssertTrue(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://localhost:9988/spider/site/index.m3u8"))
        XCTAssertTrue(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://127.0.0.1:9988/spider/site/index.m3u8?token=1"))
        XCTAssertTrue(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://localhost:9988/proxy/player/site/3/proxy/index.m3u"))
    }

    func testLoopbackNonDecodableStaysIneligible() {
        XCTAssertFalse(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://localhost:9988/spider/site/movie.mkv"))
        XCTAssertFalse(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://127.0.0.1:9988/spider/site/play"))
    }

    func testOwnProxyPlaylistsStayEligible() {
        XCTAssertTrue(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://127.0.0.1:12345/playlist.m3u8"))
        XCTAssertTrue(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://127.0.0.1:12345/localplaylist.m3u8"))
        XCTAssertTrue(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://127.0.0.1:12345/direct.mp4"))
    }
}
