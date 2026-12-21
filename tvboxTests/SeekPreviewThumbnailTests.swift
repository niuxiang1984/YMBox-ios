import XCTest
@testable import TVBox

/// 拖动预览 AVAsset 兜底适用范围：HLS 一律不放行
/// （AVAssetImageGenerator 对非 I-frame HLS 恒失败，
/// 采集走单分片 AVPlayer 取帧），只剩 MP4/MOV/M4V。
@MainActor
final class SeekPreviewThumbnailTests: XCTestCase {
    func testHLSNeverEligible() {
        XCTAssertFalse(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://localhost:9988/spider/site/index.m3u8"))
        XCTAssertFalse(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://127.0.0.1:12345/playlist.m3u8"))
        XCTAssertFalse(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://127.0.0.1:12345/localplaylist.m3u8"))
        XCTAssertFalse(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "https://cdn.example.com/vod/index.m3u8?token=1"))
        XCTAssertFalse(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "file:///tmp/offline.m3u8"))
    }

    func testMP4FamilyEligible() {
        XCTAssertTrue(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://127.0.0.1:12345/direct.mp4"))
        XCTAssertTrue(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "https://cdn.example.com/movie.mp4"))
        XCTAssertTrue(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "file:///tmp/movie.mov"))
    }

    func testNonDecodableStaysIneligible() {
        XCTAssertFalse(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://localhost:9988/spider/site/movie.mkv"))
        XCTAssertFalse(SeekPreviewThumbnailProvider.fallbackEligible(
            urlString: "http://127.0.0.1:9988/spider/site/play"))
    }
}
