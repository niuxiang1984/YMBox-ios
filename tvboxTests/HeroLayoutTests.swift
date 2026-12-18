import XCTest
@testable import TVBox

/// 首页对齐 Rex（2026-12-18 iPad 横竖屏截图量测）：
/// 横屏框约屏高 73%/竖屏 77%（容器高 0.76/0.82）、
/// 横屏信息块左对齐 Logo 宽 29%、竖屏居中 36%、
/// 取图尺寸档按像素宽选（iPad original）。
/// iPad 信息块无「片名」行（Rex 该行可点击看简介、
/// 我们没有，用户 2026-12-18 定不保留）：caption 164，
/// 框高在 Rex 比例上同步减行高 26。
/// 用户同日明确只改 iPad：手机保持原高公式（+178）、
/// 居中、Logo 70%、caption 151（无片名行）、固定 w1280。
final class HeroLayoutTests: XCTestCase {
    func testPadLandscapeLayout() {
        // iPad 11" 横屏容器约 1194×789。
        let layout = HeroCarouselView.layout(
            containerWidth: 1194, containerHeight: 789, isPad: true)
        XCTAssertEqual(layout.height, 789 * 0.76 - 26, accuracy: 0.5)
        XCTAssertTrue(layout.isWide)
        XCTAssertTrue(layout.captionLeading)
        XCTAssertEqual(layout.logoMaxWidth, 1194 * 0.29, accuracy: 0.5)
        XCTAssertEqual(layout.captionBottomPadding, 60)
        XCTAssertEqual(layout.dotsBottomPadding, 16)
    }

    func testPadPortraitLayout() {
        // iPad 11" 竖屏容器约 834×1149。
        let layout = HeroCarouselView.layout(
            containerWidth: 834, containerHeight: 1149, isPad: true)
        XCTAssertEqual(layout.height, 1149 * 0.82 - 26, accuracy: 0.5)
        XCTAssertFalse(layout.isWide)
        XCTAssertFalse(layout.captionLeading)
        XCTAssertEqual(layout.logoMaxWidth, 834 * 0.36, accuracy: 0.5)
        // Logo 顶到框底约 224（caption164+底距60），同横屏；
        // 框高同步减 26 后 Logo 顶绝对位置不变。
        XCTAssertEqual(layout.captionHeight, 164)
        XCTAssertEqual(layout.captionHeight
                       + layout.captionBottomPadding, 224)
    }

    func testPhoneLayoutKeepsOriginalMetrics() {
        let layout = HeroCarouselView.layout(
            containerWidth: 402, containerHeight: 800, isPad: false)
        XCTAssertFalse(layout.captionLeading)
        XCTAssertEqual(layout.logoMaxWidth, 402 * 0.70, accuracy: 0.5)
        // 原高公式：0.58×800=464 + 信息块 178。
        XCTAssertEqual(layout.height, 464 + 178, accuracy: 0.5)
        XCTAssertEqual(HeroCarouselView.bottomBlockHeight, 178)
        // 原 caption 151（无片名行）+ 底距 25 = Logo 顶
        // 距框底 176；圆点底距原 10、羽化起点原 Logo 顶上 55。
        XCTAssertEqual(layout.captionHeight, 151)
        XCTAssertEqual(layout.captionHeight
                       + layout.captionBottomPadding, 176)
        XCTAssertEqual(layout.dotsBottomPadding, 10)
        XCTAssertEqual(layout.featherStartOffset, -55)
    }

    func testWidePhoneLayoutStillCentered() {
        // 手机宽窗也不左对齐、Logo 不缩到 29%（只改 iPad）。
        let layout = HeroCarouselView.layout(
            containerWidth: 874, containerHeight: 402, isPad: false)
        XCTAssertTrue(layout.isWide)
        XCTAssertFalse(layout.captionLeading)
        XCTAssertEqual(layout.logoMaxWidth, 874 * 0.70, accuracy: 0.5)
    }

    func testImageSizeTierByPixelWidth() {
        XCTAssertEqual(HeroCarouselView.imageSizeTier(pixelWidth: 402 * 3),
                       "w1280")
        XCTAssertEqual(HeroCarouselView.imageSizeTier(pixelWidth: 834 * 2),
                       "original")
        XCTAssertEqual(HeroCarouselView.imageSizeTier(pixelWidth: 1194 * 2),
                       "original")
        XCTAssertEqual(HeroCarouselView.imageSizeTier(pixelWidth: 700),
                       "w780")
    }
}
