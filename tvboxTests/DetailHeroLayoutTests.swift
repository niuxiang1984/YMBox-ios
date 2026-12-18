import XCTest
@testable import TVBox

/// 详情页 iPad 几何（2026-12-18 对齐 Rex 后按真机
/// 反馈调整）：框高以首屏完整露出选集卡片图反推
/// （图底距屏底留 24，Rex 占屏比作上限），竖屏海报
/// 居中裁、横屏顶对齐，播放胶囊宽与五键图标行外沿
/// 对齐、横竖屏同高 46，简介宽约屏宽 60%。手机不
/// 参与：海报头高 0.71 钳 460~700、边距 16 原样。
final class DetailHeroLayoutTests: XCTestCase {
    func testPadPortraitLayout() {
        // iPad 11" 竖屏容器约 834×1149。
        let layout = DetailHeroLayout.layout(
            containerWidth: 834, containerHeight: 1149, isPad: true)
        XCTAssertTrue(layout.isPad)
        XCTAssertFalse(layout.isWide)
        // 框高由卡片完整露出反推：1149-260.75-24。
        XCTAssertEqual(layout.posterHeight, 864.25, accuracy: 0.5)
        XCTAssertEqual(
            1149 - layout.posterHeight
                - DetailHeroLayout.belowPosterToEpisodeCardBottom,
            DetailHeroLayout.episodeCardBottomMargin, accuracy: 0.5)
        // 竖屏居中裁。
        XCTAssertFalse(layout.posterTopAligned)
        // 羽化自框底上 230 起（Logo 顶上方），框内走完。
        XCTAssertEqual(layout.featherStartY,
                       layout.posterHeight - 230, accuracy: 0.5)
        XCTAssertEqual(layout.sideMargin, 22)
        // 胶囊宽=五键行宽 38×5+18×4，高 46。
        XCTAssertEqual(layout.playCapsuleWidth, 262, accuracy: 0.5)
        XCTAssertEqual(layout.playCapsuleHeight, 46)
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
        // 框高反推：789-260.75-24，卡片图完整露出。
        XCTAssertEqual(layout.posterHeight, 504.25, accuracy: 0.5)
        XCTAssertEqual(
            789 - layout.posterHeight
                - DetailHeroLayout.belowPosterToEpisodeCardBottom,
            DetailHeroLayout.episodeCardBottomMargin, accuracy: 0.5)
        // 横屏顶对齐不变。
        XCTAssertTrue(layout.posterTopAligned)
        // 胶囊宽=五键行宽 38×5+44×4，高与竖屏一致 46。
        XCTAssertEqual(layout.playCapsuleWidth, 366, accuracy: 0.5)
        XCTAssertEqual(layout.playCapsuleHeight, 46)
        XCTAssertEqual(layout.synopsisWidth, 1194 * 0.60, accuracy: 0.5)
        XCTAssertEqual(layout.actionSpacing, 44)
        XCTAssertEqual(layout.sideMargin, 22)
    }

    func testPad129CardFullyVisibleBothOrientations() {
        // iPad 12.9" 竖屏容器约 1024×1321、横屏 1366×979。
        for (width, height) in [(1024.0, 1321.0), (1366.0, 979.0)] {
            let layout = DetailHeroLayout.layout(
                containerWidth: width, containerHeight: height,
                isPad: true)
            XCTAssertEqual(
                height - layout.posterHeight
                    - DetailHeroLayout.belowPosterToEpisodeCardBottom,
                DetailHeroLayout.episodeCardBottomMargin,
                accuracy: 0.5)
        }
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
        XCTAssertFalse(layout.posterTopAligned)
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
