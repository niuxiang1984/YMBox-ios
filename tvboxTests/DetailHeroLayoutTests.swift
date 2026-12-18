import XCTest
@testable import TVBox

/// 详情页 iPad 几何（2026-12-18 对齐 Rex 后按真机
/// 反馈调整）：框高以首屏完整露出选集卡片图反推
/// （图底距屏底留 24，Rex 占屏比作上限），竖屏海报
/// 居中裁、横屏顶对齐，播放胶囊宽与五键图标行外沿
/// 对齐、横竖屏同高 46，简介宽约屏宽 60%。羽化起点
/// 不变、带尾延展到选集卡片图中间（横竖屏同口径）；
/// 播放胶囊白 10%、进度灰 alpha 0.30 不变。手机不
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
        // 羽化起点不变（框底上 230），带尾延展 187.625
        // 到选集卡片图中间（上沿 114.5 + 图高
        // 146.25/2），带长 417.625。
        XCTAssertEqual(layout.featherStartY,
                       layout.posterHeight - 230, accuracy: 0.5)
        XCTAssertEqual(layout.featherExtension, 187.625, accuracy: 0.5)
        XCTAssertEqual(layout.featherBandLength, 417.625, accuracy: 0.5)
        XCTAssertEqual(layout.featherEndY,
                       layout.posterHeight + 187.625, accuracy: 0.5)
        // 竖屏图框不含延展段（同法会下移居中裁画面，
        // 保持原口径+镜像延展条）。
        XCTAssertEqual(layout.posterImageFrameHeight,
                       layout.posterHeight, accuracy: 0.5)
        XCTAssertEqual(
            DetailHeroLayout.belowPosterToEpisodeCardTop, 114.5,
            accuracy: 0.5)
        XCTAssertEqual(
            DetailHeroLayout.episodeCardImageHeight(pageWidth: 834),
            146.25, accuracy: 0.5)
        XCTAssertEqual(
            DetailHeroLayout.belowPosterToEpisodeCardMiddle(
                pageWidth: 834),
            187.625, accuracy: 0.5)
        // 胶囊白 10%，进度浅灰（灰阶 0.85）30%。
        XCTAssertEqual(
            DetailHeroLayout.playCapsuleBackgroundOpacity, 0.10,
            accuracy: 0.001)
        XCTAssertEqual(
            DetailHeroLayout.playCapsuleProgressOpacity, 0.30,
            accuracy: 0.001)
        XCTAssertEqual(
            DetailHeroLayout.playCapsuleProgressLightGray, 0.85,
            accuracy: 0.001)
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
        // 横屏顶对齐不变；羽化终点同竖屏到卡片图中间。
        XCTAssertTrue(layout.posterTopAligned)
        XCTAssertEqual(layout.featherStartY,
                       layout.posterHeight - 230, accuracy: 0.5)
        XCTAssertEqual(layout.featherExtension, 187.625, accuracy: 0.5)
        XCTAssertEqual(layout.featherBandLength, 417.625, accuracy: 0.5)
        XCTAssertEqual(layout.featherEndY,
                       layout.posterHeight + 187.625, accuracy: 0.5)
        // 横屏图框对齐首页铺法含延展段：fill 铺满整框，
        // 图框底=羽化终点，无硬边。
        XCTAssertEqual(layout.posterImageFrameHeight,
                       layout.posterHeight + 187.625, accuracy: 0.5)
        XCTAssertEqual(layout.posterImageFrameHeight,
                       layout.featherEndY, accuracy: 0.5)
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
            // 12.9" 横竖屏羽化同口径：延展 187.625、
            // 带长 417.625，终点在卡片图中间。
            XCTAssertEqual(layout.featherExtension, 187.625,
                           accuracy: 0.5)
            XCTAssertEqual(layout.featherBandLength, 417.625,
                           accuracy: 0.5)
            // 图框含延展段仅横屏：12.9" 横屏图框
            // 694.25+187.625=881.875，竖屏=框高原样。
            if width > height {
                XCTAssertEqual(layout.posterHeight, 694.25,
                               accuracy: 0.5)
                XCTAssertEqual(layout.posterImageFrameHeight,
                               881.875, accuracy: 0.5)
            } else {
                XCTAssertEqual(layout.posterImageFrameHeight,
                               layout.posterHeight, accuracy: 0.5)
            }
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
        // 手机不延展羽化，播放/简介不走 iPad 几何。
        XCTAssertEqual(layout.featherExtension, 0)
        XCTAssertEqual(layout.featherBandLength, 230, accuracy: 0.5)
        XCTAssertEqual(layout.featherEndY, layout.posterHeight,
                       accuracy: 0.5)
        // 手机图框高恒=海报框高，且手机不读本字段
        // （phoneHero 原路径），零变化。
        XCTAssertEqual(layout.posterImageFrameHeight,
                       layout.posterHeight, accuracy: 0.5)
        XCTAssertEqual(layout.playCapsuleWidth, 0)
        XCTAssertEqual(layout.synopsisWidth, 0)
        XCTAssertFalse(layout.posterTopAligned)
    }

    func testMirroredFeatherExtensionOnlyPadPortraitFallback() {
        // 无大海报回退卡片封面：仅 iPad 竖屏需要镜像
        // 延展条（方形/横图封面 fill 后框下无溢出像素，
        // 羽化硬切）；横屏溢出充足、有大海报两方向、
        // 手机均不镜像，原连续溢出羽化不变。
        XCTAssertTrue(
            DetailHeroLayout.needsMirroredFeatherExtension(
                isPad: true, isWide: false,
                hasVerticalPoster: false))
        XCTAssertFalse(
            DetailHeroLayout.needsMirroredFeatherExtension(
                isPad: true, isWide: true,
                hasVerticalPoster: false))
        XCTAssertFalse(
            DetailHeroLayout.needsMirroredFeatherExtension(
                isPad: true, isWide: false,
                hasVerticalPoster: true))
        XCTAssertFalse(
            DetailHeroLayout.needsMirroredFeatherExtension(
                isPad: true, isWide: true,
                hasVerticalPoster: true))
        XCTAssertFalse(
            DetailHeroLayout.needsMirroredFeatherExtension(
                isPad: false, isWide: false,
                hasVerticalPoster: false))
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
