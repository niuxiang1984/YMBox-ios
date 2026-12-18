import XCTest
@testable import TVBox

/// 详情页对齐 Rex（2026-12-18 iPad 横竖屏截图量测，
/// 用户逐项决定）：iPad 竖屏羽化结束约屏高 78%、横屏
/// 约 73%（容器高 0.82/0.76），信息块左对齐边距 22，
/// 播放胶囊右侧列竖屏宽约屏宽 36%/横屏 28%，简介宽
/// 约屏宽 60%。手机不参与对齐：海报头高 0.71 钳
/// 460~700、边距 16 原样。
final class DetailHeroLayoutTests: XCTestCase {
    func testPadPortraitLayout() {
        // iPad 11" 竖屏容器约 834×1149。
        let layout = DetailHeroLayout.layout(
            containerWidth: 834, containerHeight: 1149, isPad: true)
        XCTAssertTrue(layout.isPad)
        XCTAssertFalse(layout.isWide)
        XCTAssertEqual(layout.posterHeight, 1149 * 0.82, accuracy: 0.5)
        // 羽化自框底上 230 起（Logo 顶上方），框内走完。
        XCTAssertEqual(layout.featherStartY,
                       layout.posterHeight - 230, accuracy: 0.5)
        XCTAssertEqual(layout.sideMargin, 22)
        XCTAssertEqual(layout.playCapsuleWidth, 834 * 0.36, accuracy: 0.5)
        XCTAssertEqual(layout.playCapsuleHeight, 54)
        XCTAssertEqual(layout.synopsisWidth, 834 * 0.60, accuracy: 0.5)
        XCTAssertEqual(layout.actionIconSize, 25)
        XCTAssertEqual(layout.actionSpacing, 18)
        XCTAssertEqual(layout.infoBottomPadding, 14)
    }

    func testPadLandscapeLayout() {
        // iPad 11" 横屏容器约 1194×789。
        let layout = DetailHeroLayout.layout(
            containerWidth: 1194, containerHeight: 789, isPad: true)
        XCTAssertTrue(layout.isWide)
        XCTAssertEqual(layout.posterHeight, 789 * 0.76, accuracy: 0.5)
        XCTAssertEqual(layout.playCapsuleWidth, 1194 * 0.28, accuracy: 0.5)
        XCTAssertEqual(layout.synopsisWidth, 1194 * 0.60, accuracy: 0.5)
        XCTAssertEqual(layout.actionSpacing, 44)
        XCTAssertEqual(layout.sideMargin, 22)
    }

    func testPadDetectionByShortSide() {
        // 短边≥600 判 iPad；分屏窄窗/iPhone 横屏走手机形态。
        XCTAssertTrue(DetailHeroLayout.layout(
            containerWidth: 834, containerHeight: 1149).isPad)
        XCTAssertFalse(DetailHeroLayout.layout(
            containerWidth: 874, containerHeight: 402).isPad)
        XCTAssertFalse(DetailHeroLayout.layout(
            containerWidth: 402, containerHeight: 800).isPad)
    }

    func testPhoneLayoutKeepsOriginalMetrics() {
        let layout = DetailHeroLayout.layout(
            containerWidth: 402, containerHeight: 863, isPad: false)
        XCTAssertFalse(layout.isPad)
        // 原海报头高 0.71×863≈613，边距原 16。
        XCTAssertEqual(layout.posterHeight, 863 * 0.71, accuracy: 0.5)
        XCTAssertEqual(layout.sideMargin, 16)
        // 手机播放/简介不走 iPad 几何。
        XCTAssertEqual(layout.playCapsuleWidth, 0)
        XCTAssertEqual(layout.synopsisWidth, 0)
    }

    func testPhonePosterHeightClamps() {
        XCTAssertEqual(DetailHeroLayout.layout(
            containerWidth: 402, containerHeight: 500,
            isPad: false).posterHeight, 460, accuracy: 0.5)
        XCTAssertEqual(DetailHeroLayout.layout(
            containerWidth: 402, containerHeight: 1200,
            isPad: false).posterHeight, 700, accuracy: 0.5)
    }
}
