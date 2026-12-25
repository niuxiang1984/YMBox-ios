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
/// 同日看包后调整：iPad 竖屏海报居中裁、继续观看卡
/// 竖 3/横 4 整齐排满、首屏相对时间行完整露出（框高
/// 公式钳制）、羽化起始点不变（Logo 顶下 36）终点
/// 加长到卡片区（竖到卡图中间/横到片名行下沿）。
/// 首页/详情取色手机/iPad 统一向白混合 5% 稍提亮。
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
        // 横屏顶对齐裁；卡宽一排 4 整齐排满；羽化起点
        // 不变（Logo 顶下 36），终点延展到卡片下方片名
        // 行下沿（框下 34 + 图高 + 间距 6 + 片名行 17）。
        XCTAssertFalse(layout.posterCenterAligned)
        XCTAssertEqual(layout.featherStartOffset, 36)
        XCTAssertEqual(layout.continueCardWidth,
                       (1194 - 32 - 36) / 4, accuracy: 0.5)
        XCTAssertEqual(layout.featherExtension,
                       HeroCarouselView.belowHeroToCardTitleBottom(
                           cardWidth: layout.continueCardWidth),
                       accuracy: 0.5)
        XCTAssertEqual(layout.featherExtension,
                       34 + layout.continueCardWidth * 9 / 16 + 6 + 17,
                       accuracy: 0.5)
        // 首屏相对时间行完整露出：下沿距屏底 ≥16
        // （容器高 + 安全区约 45 − 框高 − 框下高度）。
        let margin = 789 + 45 - layout.height
            - HeroCarouselView.belowHeroToTimeLineBottom(
                cardWidth: layout.continueCardWidth)
        XCTAssertGreaterThanOrEqual(margin, 16)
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
        // 竖屏居中裁；卡宽一排 3 整齐排满；羽化起点
        // 不变（Logo 顶下 36），终点延展到卡片图中间
        // （框下 34 + 图高×0.5）。
        XCTAssertTrue(layout.posterCenterAligned)
        XCTAssertEqual(layout.featherStartOffset, 36)
        XCTAssertEqual(layout.continueCardWidth,
                       (834 - 32 - 24) / 3, accuracy: 0.5)
        XCTAssertEqual(layout.featherExtension,
                       34 + layout.continueCardWidth * 9 / 16 * 0.5,
                       accuracy: 0.5)
        let margin = 1149 + 45 - layout.height
            - HeroCarouselView.belowHeroToTimeLineBottom(
                cardWidth: layout.continueCardWidth)
        XCTAssertGreaterThanOrEqual(margin, 16)
    }

    func testPad129CardWidthsAndFeather() {
        let portrait = HeroCarouselView.layout(
            containerWidth: 1024, containerHeight: 1321, isPad: true)
        XCTAssertEqual(portrait.continueCardWidth,
                       (1024 - 32 - 24) / 3, accuracy: 0.5)
        XCTAssertTrue(portrait.posterCenterAligned)
        XCTAssertEqual(portrait.featherStartOffset, 36)
        XCTAssertEqual(portrait.featherExtension,
                       34 + portrait.continueCardWidth * 9 / 16 * 0.5,
                       accuracy: 0.5)
        let landscape = HeroCarouselView.layout(
            containerWidth: 1366, containerHeight: 979, isPad: true)
        XCTAssertEqual(landscape.continueCardWidth,
                       (1366 - 32 - 36) / 4, accuracy: 0.5)
        XCTAssertFalse(landscape.posterCenterAligned)
        XCTAssertEqual(landscape.featherStartOffset, 36)
        XCTAssertEqual(landscape.featherExtension,
                       34 + landscape.continueCardWidth * 9 / 16 + 6 + 17,
                       accuracy: 0.5)
    }

    func testPadSmallLandscapeHeightClampedByFitFormula() {
        // iPad mini 横屏容器约 1133×699：Rex 比例框高会
        // 把相对时间行推出屏底，首屏公式钳制整体上移，
        // 时间行下沿距屏底恰 16。
        let layout = HeroCarouselView.layout(
            containerWidth: 1133, containerHeight: 699, isPad: true)
        XCTAssertLessThan(layout.height, 699 * 0.76 - 26)
        let margin = 699 + 45 - layout.height
            - HeroCarouselView.belowHeroToTimeLineBottom(
                cardWidth: layout.continueCardWidth)
        XCTAssertEqual(margin, 16, accuracy: 0.5)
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
        // 手机不居中裁、不延展羽化，卡宽原约半屏公式。
        XCTAssertFalse(layout.posterCenterAligned)
        XCTAssertEqual(layout.featherExtension, 0)
        XCTAssertEqual(layout.continueCardWidth,
                       min(260, max(150, (402 - 32 - 12) / 2)),
                       accuracy: 0.5)
    }

    func testWidePhoneLayoutStillCentered() {
        // 手机宽窗也不左对齐、Logo 不缩到 29%（只改 iPad）。
        let layout = HeroCarouselView.layout(
            containerWidth: 874, containerHeight: 402, isPad: false)
        XCTAssertTrue(layout.isWide)
        XCTAssertFalse(layout.captionLeading)
        XCTAssertEqual(layout.logoMaxWidth, 874 * 0.70, accuracy: 0.5)
    }

    func testTintBrightenedFivePercentBothDevices() {
        let base = HeroCarouselView.backdropTintRGB(
            red: 0.8, green: 0.5, blue: 0.2)
        let brightened = HeroCarouselView.backdropTintRGB(
            red: 0.8, green: 0.5, blue: 0.2,
            brightenFraction:
                HeroCarouselView.tintBrightenFraction)
        XCTAssertEqual(HeroCarouselView.tintBrightenFraction,
                       0.05, accuracy: 0.001)
        // 向白混合 5%：每通道 base + (1-base)×0.05，
        // 手机/iPad 首页与详情共用此常量同口径。
        XCTAssertEqual(brightened.0,
                       base.0 + (1 - base.0) * 0.05, accuracy: 0.001)
        XCTAssertEqual(brightened.1,
                       base.1 + (1 - base.1) * 0.05, accuracy: 0.001)
        XCTAssertEqual(brightened.2,
                       base.2 + (1 - base.2) * 0.05, accuracy: 0.001)
        // 默认 0 为未提亮派生色（首页缓存存储口径），
        // 显示回传时统一套 5%，不重复提亮。
        let cached = HeroCarouselView.backdropTintRGB(
            red: 0.8, green: 0.5, blue: 0.2, brightenFraction: 0)
        XCTAssertEqual(cached.0, base.0, accuracy: 0.001)
        XCTAssertEqual(cached.1, base.1, accuracy: 0.001)
        XCTAssertEqual(cached.2, base.2, accuracy: 0.001)
    }

    func testShelfCardSizePadOnly() {
        // iPad 竖版小卡 144×216，手机保持 110×165。
        XCTAssertEqual(HomeGrid.shelfCardWidth(isPad: true), 144)
        XCTAssertEqual(HomeGrid.shelfCardHeight(isPad: true), 216)
        XCTAssertEqual(HomeGrid.shelfCardWidth(isPad: false), 110)
        XCTAssertEqual(HomeGrid.shelfCardHeight(isPad: false), 165)
    }

    func testNormalModeGridPhonePortraitFourColumns() {
        // 首页普通模式：手机竖屏固定四列均分（440pt 屏卡宽 93），
        // 手机横屏保持 110 固定宽自适应列，iPad 144 不变。
        let padColumns = HomeGrid.normalModeColumns(isPad: true,
                                                    availableWidth: 834)
        XCTAssertEqual(padColumns.count, 1)
        guard case .adaptive(minimum: 144, maximum: 144) = padColumns[0].size else {
            XCTFail("iPad 普通模式应为 144 固定宽自适应列")
            return
        }
        XCTAssertEqual(HomeGrid.normalModeCardWidth(isPad: true,
                                                    availableWidth: 834), 144)
        #if os(iOS)
        let phoneColumns = HomeGrid.normalModeColumns(isPad: false,
                                                      availableWidth: 440)
        XCTAssertEqual(phoneColumns.count, 4)
        for column in phoneColumns {
            guard case .flexible(_, _) = column.size else {
                XCTFail("手机竖屏普通模式应为四列均分")
                return
            }
        }
        XCTAssertEqual(HomeGrid.normalModeCardWidth(isPad: false,
                                                    availableWidth: 440), 93)
        XCTAssertEqual(HomeGrid.normalModeCardWidth(isPad: false,
                                                    availableWidth: 390), 80.5)
        let landscapeColumns = HomeGrid.normalModeColumns(isPad: false,
                                                          availableWidth: 956)
        XCTAssertEqual(landscapeColumns.count, 1)
        guard case .adaptive(minimum: 110, maximum: 110) = landscapeColumns[0].size else {
            XCTFail("手机横屏普通模式应为 110 固定宽自适应列")
            return
        }
        #endif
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

    // 层叠滑动（2026-12-25 纠正）：当前页 0.5 视差慢退，
    // 进场页本体静止在落位坐标（offset 恒 0），靠裁切段
    // 扩张揭露覆盖，不是整页自屏外移进来。
    func testLayeredSlideOffsets() {
        let width: CGFloat = 400
        // 左滑 100：当前页慢退 50，进场/另一邻页均静止。
        XCTAssertEqual(HeroCarouselView.pageOffset(
            relative: 0, dragOffset: -100, pageWidth: width), -50)
        XCTAssertEqual(HeroCarouselView.pageOffset(
            relative: 1, dragOffset: -100, pageWidth: width), 0)
        XCTAssertEqual(HeroCarouselView.pageOffset(
            relative: -1, dragOffset: -100, pageWidth: width), 0)
        // 右滑 100：上一张静止揭露。
        XCTAssertEqual(HeroCarouselView.pageOffset(
            relative: 0, dragOffset: 100, pageWidth: width), 50)
        XCTAssertEqual(HeroCarouselView.pageOffset(
            relative: -1, dragOffset: 100, pageWidth: width), 0)
        XCTAssertEqual(HeroCarouselView.pageOffset(
            relative: 1, dragOffset: 100, pageWidth: width), 0)
        // 静止与钳位。
        XCTAssertEqual(HeroCarouselView.pageOffset(
            relative: 0, dragOffset: 0, pageWidth: width), 0)
        XCTAssertEqual(HeroCarouselView.pageOffset(
            relative: 0, dragOffset: -999, pageWidth: width), -200)
        // 进场页压上层。
        XCTAssertEqual(HeroCarouselView.pageZIndex(
            relative: 1, dragOffset: -10), 1)
        XCTAssertEqual(HeroCarouselView.pageZIndex(
            relative: -1, dragOffset: -10), -1)
        XCTAssertEqual(HeroCarouselView.pageZIndex(
            relative: -1, dragOffset: 10), 1)
    }

    // caption 独立层全速跟手（2026-12-24 纠正）：当前
    // caption 移满 dragOffset（海报只移一半），邻页在
    // ±页宽+dragOffset 连续横移，不被海报硬边覆盖。
    func testCaptionLayerFullSpeedOffsets() {
        let width: CGFloat = 400
        XCTAssertEqual(HeroCarouselView.captionOffset(
            relative: 0, dragOffset: -100, pageWidth: width), -100)
        XCTAssertEqual(HeroCarouselView.captionOffset(
            relative: 1, dragOffset: -100, pageWidth: width), 300)
        XCTAssertEqual(HeroCarouselView.captionOffset(
            relative: -1, dragOffset: -100, pageWidth: width), -500)
        XCTAssertEqual(HeroCarouselView.captionOffset(
            relative: 0, dragOffset: 100, pageWidth: width), 100)
        XCTAssertEqual(HeroCarouselView.captionOffset(
            relative: -1, dragOffset: 100, pageWidth: width), -300)
        // 落位点与新当前页同位（提交下标无跳变）、钳位。
        XCTAssertEqual(HeroCarouselView.captionOffset(
            relative: 1, dragOffset: -400, pageWidth: width), 0)
        XCTAssertEqual(HeroCarouselView.captionOffset(
            relative: 0, dragOffset: -999, pageWidth: width), -400)
        XCTAssertEqual(HeroCarouselView.captionOffset(
            relative: 0, dragOffset: 0, pageWidth: width), 0)
    }

    // caption 条几何（2026-12-25 双视频逐帧对照 Rex）：
    // 相邻 caption 中心距恒一页宽，Logo 宽上限 70% 页宽，
    // 故两 Logo 永不交叉重叠；旧 Logo 右缘恒在进场海报
    // 硬边左侧 15% 页宽、新 Logo 左缘恒在硬边右侧 15%，
    // 透明 caption 不会被硬边裁、也不透到进场海报上，
    // 与 Rex 不透明 caption 底硬边盖旧 caption 等效。
    func testCaptionStripNeverOverlapsOrCrossesPosterEdge() {
        let width: CGFloat = 400
        let logoHalf = width * 0.70 / 2
        for drag in [CGFloat(-320), -200, -80, 80, 200, 320] {
            let incoming = drag < 0 ? 1 : -1
            let currentCenter = width / 2 + HeroCarouselView
                .captionOffset(relative: 0, dragOffset: drag,
                               pageWidth: width)
            let incomingCenter = width / 2 + HeroCarouselView
                .captionOffset(relative: incoming, dragOffset: drag,
                               pageWidth: width)
            XCTAssertEqual(abs(incomingCenter - currentCenter), width)
            // 进场海报硬边：进场页静止揭露，左滑硬边在
            // 页宽+drag、右滑在 drag。
            let posterEdge = drag < 0 ? width + drag : drag
            if drag < 0 {
                XCTAssertEqual(posterEdge - (currentCenter + logoHalf),
                               width * 0.15, accuracy: 0.001)
                XCTAssertEqual((incomingCenter - logoHalf) - posterEdge,
                               width * 0.15, accuracy: 0.001)
            } else {
                XCTAssertEqual((currentCenter - logoHalf) - posterEdge,
                               width * 0.15, accuracy: 0.001)
                XCTAssertEqual(posterEdge - (incomingCenter + logoHalf),
                               width * 0.15, accuracy: 0.001)
            }
        }
    }

    // 海报互裁+揭露（2026-12-25）：左滑硬边屏 x=300
    // （页宽 400、drag -100），当前页 offset -50 可见
    // 本地段 x=50 宽 300；进场页静止落位，可见段是其
    // 最终坐标的 x=300 宽 100（右段先揭露，内容不动），
    // 两段拼满屏宽不重叠；右滑镜像，进场段 x=0 宽 100。
    func testPosterPagesClipAtIncomingEdge() {
        let width: CGFloat = 400
        var rect = HeroCarouselView.pageVisibleRect(
            relative: 0, dragOffset: -100, pageWidth: width)
        XCTAssertEqual(rect.x, 50)
        XCTAssertEqual(rect.width, 300)
        rect = HeroCarouselView.pageVisibleRect(
            relative: 1, dragOffset: -100, pageWidth: width)
        XCTAssertEqual(rect.x, 300)
        XCTAssertEqual(rect.width, 100)
        rect = HeroCarouselView.pageVisibleRect(
            relative: -1, dragOffset: -100, pageWidth: width)
        XCTAssertEqual(rect.width, 0)

        rect = HeroCarouselView.pageVisibleRect(
            relative: 0, dragOffset: 100, pageWidth: width)
        XCTAssertEqual(rect.x, 50)
        XCTAssertEqual(rect.width, 300)
        rect = HeroCarouselView.pageVisibleRect(
            relative: -1, dragOffset: 100, pageWidth: width)
        XCTAssertEqual(rect.x, 0)
        XCTAssertEqual(rect.width, 100)

        // 静止当前页整页、落位点进场页整页当前页归零。
        rect = HeroCarouselView.pageVisibleRect(
            relative: 0, dragOffset: 0, pageWidth: width)
        XCTAssertEqual(rect.x, 0)
        XCTAssertEqual(rect.width, 400)
        rect = HeroCarouselView.pageVisibleRect(
            relative: 1, dragOffset: -400, pageWidth: width)
        XCTAssertEqual(rect.x, 0)
        XCTAssertEqual(rect.width, 400)
        rect = HeroCarouselView.pageVisibleRect(
            relative: -1, dragOffset: 400, pageWidth: width)
        XCTAssertEqual(rect.x, 0)
        XCTAssertEqual(rect.width, 400)
        rect = HeroCarouselView.pageVisibleRect(
            relative: 0, dragOffset: -400, pageWidth: width)
        XCTAssertEqual(rect.width, 0)
    }

    // 原生分页器映射（2026-12-25 Noctra 形态）：三页宽
    // 静止中页 offset=页宽，左滑到右页 offset=2页宽为
    // 下一张 dragOffset=-页宽，右滑到左页为上一张 +页宽；
    // 边缘回弹超界钳一页宽；落位步向按最近页钳 ±1。
    func testNativePagerOffsetMapping() {
        let width: CGFloat = 400
        XCTAssertEqual(HeroCarouselView.pagerDragOffset(
            contentOffsetX: 400, pageWidth: width), 0)
        XCTAssertEqual(HeroCarouselView.pagerDragOffset(
            contentOffsetX: 500, pageWidth: width), -100)
        XCTAssertEqual(HeroCarouselView.pagerDragOffset(
            contentOffsetX: 800, pageWidth: width), -400)
        XCTAssertEqual(HeroCarouselView.pagerDragOffset(
            contentOffsetX: 300, pageWidth: width), 100)
        XCTAssertEqual(HeroCarouselView.pagerDragOffset(
            contentOffsetX: 0, pageWidth: width), 400)
        // 回弹超界钳位、页宽未定版归零。
        XCTAssertEqual(HeroCarouselView.pagerDragOffset(
            contentOffsetX: 860, pageWidth: width), -400)
        XCTAssertEqual(HeroCarouselView.pagerDragOffset(
            contentOffsetX: -60, pageWidth: width), 400)
        XCTAssertEqual(HeroCarouselView.pagerDragOffset(
            contentOffsetX: 500, pageWidth: 0), 0)

        XCTAssertEqual(HeroCarouselView.pagerSettleStep(
            contentOffsetX: 800, pageWidth: width), 1)
        XCTAssertEqual(HeroCarouselView.pagerSettleStep(
            contentOffsetX: 0, pageWidth: width), -1)
        XCTAssertEqual(HeroCarouselView.pagerSettleStep(
            contentOffsetX: 400, pageWidth: width), 0)
        XCTAssertEqual(HeroCarouselView.pagerSettleStep(
            contentOffsetX: 860, pageWidth: width), 1)
        XCTAssertEqual(HeroCarouselView.pagerSettleStep(
            contentOffsetX: -60, pageWidth: width), -1)
        XCTAssertEqual(HeroCarouselView.pagerSettleStep(
            contentOffsetX: 800, pageWidth: 0), 0)
    }

    func testSettleStepDecision() {
        let width: CGFloat = 400
        XCTAssertEqual(HeroCarouselView.settleStep(
            dragOffset: -201, velocityX: 0, pageWidth: width), 1)
        XCTAssertEqual(HeroCarouselView.settleStep(
            dragOffset: 201, velocityX: 0, pageWidth: width), -1)
        XCTAssertEqual(HeroCarouselView.settleStep(
            dragOffset: -100, velocityX: -600, pageWidth: width), 1)
        XCTAssertEqual(HeroCarouselView.settleStep(
            dragOffset: 100, velocityX: 600, pageWidth: width), -1)
        XCTAssertEqual(HeroCarouselView.settleStep(
            dragOffset: -100, velocityX: 0, pageWidth: width), 0)
        // 快甩但几乎没拖出：不切，防误触。
        XCTAssertEqual(HeroCarouselView.settleStep(
            dragOffset: -10, velocityX: -900, pageWidth: width), 0)
    }
}
