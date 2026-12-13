import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Hero 轮播（对齐 Rex，用户 2026-12-12 视频实证）：
/// 全宽、高 = 屏高×0.58 钳制 360–560 + 178 底部信息块，16s 自动无限循环；
/// 切换为横向分页滑动——前/当前/后三页并排，手动左右滑跟手推入、
/// 松手按位移/速度吸附切张，自动轮播同样滑动过渡（原交叉淡入
/// 太不明显，用户要求改 Rex 同款）；Logo/年份/评分随页滑动，
/// 圆点固定同步选中态，取色底随切张过渡；点击进
/// 搜索页按片名搜索（用户 2026-12-12 纠正：热门推荐条目无详情
/// id，不进详情/跨源兜底，直接取片名聚合搜索）。
/// 海报长羽化淡入取色底，标题/评分/圆点居中落在羽化带上；
/// 上滑模糊+视差+图淡出，海报取色回传首页作单层底色。
struct HeroCarouselView: View {
    let videos: [Movie.Video]
    /// 容器（屏）高度，用于算 Hero 高。
    let containerHeight: CGFloat
    /// 容器（屏）宽度，用于算 Logo 宽上限（Rex：屏宽 70%）。
    let containerWidth: CGFloat
    /// 首页滚动偏移（>0 为上滑），驱动模糊与视差。
    var scrollOffset: CGFloat = 0
    /// 下拉位移（Rex 口径）：只放大海报图层并上移抵消位移盖住
    /// 屏幕顶，不露取色底；Logo/年份/评分/圆点不放大只下移。
    /// 首页始终传滚动视图真实位移：松手后随 UIKit 回弹同步
    /// 还原（不等待刷新），海报顶全程贴屏幕顶不露底。
    var pullDistance: CGFloat = 0
    /// 松手后内容保持下移的补偿偏移（刷新完成才回弹，首页驱动）。
    var contentHoldOffset: CGFloat = 0
    /// 文字/图标色切换滚动量（「继续观看」过屏幕中线，首页按
    /// 实测屏高算后传入，见 homeTextSwitchOffset）。
    var textSwitchOffset: CGFloat = .infinity
    var onColorChange: (Color?) -> Void = { _ in }
    /// 点击当前大海报：由首页打开全屏搜索页并按片名自动搜索。
    var onTap: (Movie.Video) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    /// 当前展示下标（分页滑动无限循环，取模回绕，前后页并排渲染）。
    @State private var currentIndex: Int = 0
    /// 跟手/吸附滑动偏移（pt，负为向左推入下一张）。
    @State private var dragOffset: CGFloat = 0
    /// 页宽（GeometryReader 实测），吸附目标与阈值都按它算。
    @State private var pageWidth: CGFloat = 0
    /// 吸附代次：快速连滑/中途抓回时作废上一轮的落位结算。
    @State private var settleGeneration: Int = 0
    /// 横滑进行中：抑制点击进搜索，并让自动轮播计时在松手后重启。
    @State private var isDragging = false
    @State private var dragEndCount: Int = 0
    /// 滑动中已回传取色的目标下标，避免重复回传。
    @State private var colorReportedIndex: Int?
    @State private var colorCache: [String: Color] = [:]
    /// TMDB 匹配缓存（resourceID → 结果），背景/Logo/评分增强，失败回退站点数据。
    @State private var tmdbCache: [String: TmdbMatch] = [:]

    /// 海报盒高（不含底部信息块）。
    private var heroHeight: CGFloat { min(560, max(360, containerHeight * 0.58)) }
    /// 底部信息块高：Logo（110）+ 年份行 + 评分行 + 圆点
    /// （Rex 规格，用户 2026-12-12 选定第 3/4/5 条）。
    static let bottomBlockHeight: CGFloat = 178
    /// 总高 = 海报盒 + 底部块，羽化带贯穿到盒底与下方分区同色衔接。
    private var height: CGFloat { heroHeight + Self.bottomBlockHeight }
    /// 上滑过渡进度（Rex 双主题，用户 2026-12-12 选定第 6/12 条）：
    /// 整页底色、海报淡出、dock tint 共用同一进度连续渐变；文字/
    /// 图标色不随进度插值（用户 2026-12-13：Rex 到一定位置直接
    /// 变色），只在「继续观看」标题过屏幕中线时白↔黑直接切换，
    /// 见 homeTextSwitchOffset。停顶为 0（海报取色深色底 +
    /// 白字），圆点上移到屏高 1/12 处为 1（浅色底渐变到近白；
    /// 深色底渐变到
    /// 深蓝黑、文字一直白色；终点色为 Yimi Music 原色）。终点
    /// 位置口径对齐 YMBox Android backdropEndFraction（vc126：
    /// 0.95×heroPx − 屏高/12，YMBox 当时按 Rex 改的机制）：
    /// 底色/海报淡出共用同一 mix，羽化尾部与终点底无硬边。
    /// smoothstep 缓入缓出。
    static func scrollTransitionProgress(scrollOffset: CGFloat,
                                         containerHeight: CGFloat) -> Double {
        let heroPx = min(560, max(360, containerHeight * 0.58)) + bottomBlockHeight
        guard heroPx > 0, containerHeight > 0 else { return 0 }
        let endScroll = max(heroPx * 0.95 - containerHeight / 12, heroPx * 0.4)
        let t = min(max(Double(scrollOffset / endScroll), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private var transitionProgress: Double {
        Self.scrollTransitionProgress(scrollOffset: scrollOffset,
                                      containerHeight: containerHeight)
    }

    /// 首页文字/图标色切换滚动量（用户 2026-12-13，Rex 口径）：
    /// 「继续观看」四个字过屏幕中线时浅色白→黑直接切换，滚回
    /// 反向切回，不随滚动插值出灰色；深色恒白。标题中心在内容
    /// 坐标中的位置 = Hero 总高 + 继续观看顶距 4 + 标题行半高
    /// 约 11（18pt 字行高约 22），减屏幕中线即切换滚动量。无
    /// 继续观看时首个分区标题落在同一位置，公式即等效兜底，
    /// 无需另判。screenHeight 未实测到时以容器高 + 状态栏/Home
    /// 指示条约 93 近似（首帧滚动量为 0，不影响停顶白字）。
    static func homeTextSwitchOffset(containerHeight: CGFloat,
                                     screenHeight: CGFloat) -> CGFloat {
        let heroPx = min(560, max(360, containerHeight * 0.58)) + bottomBlockHeight
        let titleCenterY = heroPx + 4 + 11
        let midline = (screenHeight > 0 ? screenHeight : containerHeight + 93) / 2
        return max(titleCenterY - midline, 0)
    }

    /// 阈值直接切换色：浅色滚动量过切换点纯黑、未过纯白；
    /// 深色恒白。首页顶栏/分区/Hero caption、详情页共用。
    static func scrollTextColor(scrollOffset: CGFloat,
                                switchOffset: CGFloat,
                                dark: Bool) -> Color {
        guard !dark else { return .white }
        return scrollOffset >= switchOffset ? .black : .white
    }

    /// 上滑变色（Rex 双主题）：浅色「继续观看」过屏幕中线时
    /// 白→黑直接切换（切换量由首页按实测屏高传入），深色一直
    /// 白色不变。与首页分区/顶栏文字同切换点。
    private var captionColor: Color {
        Self.scrollTextColor(scrollOffset: scrollOffset,
                             switchOffset: textSwitchOffset,
                             dark: colorScheme == .dark)
    }
    /// 海报图淡出：与底色同一过渡进度，上滑视差中连续淡出。
    private var imageAlpha: Double {
        1 - transitionProgress * 0.9
    }
    private var currentVideo: Movie.Video? {
        videos.indices.contains(currentIndex) ? videos[currentIndex] : nil
    }
    /// 滑动过半时圆点/取色先切到目标页，与 Rex 跟手同步。
    private var displayIndex: Int {
        guard videos.count > 1, pageWidth > 0 else { return currentIndex }
        if dragOffset < -pageWidth / 2 { return (currentIndex + 1) % videos.count }
        if dragOffset > pageWidth / 2 { return (currentIndex - 1 + videos.count) % videos.count }
        return currentIndex
    }
    /// 圆点最多显示 10 个：20 张轮播时每 2 张映射到同一个圆点。
    private var indicatorCount: Int { min(10, videos.count) }
    private var selectedIndicatorIndex: Int {
        guard indicatorCount > 0, !videos.isEmpty else { return 0 }
        return min(indicatorCount - 1, displayIndex * indicatorCount / videos.count)
    }
    private var blurRadius: CGFloat { min(18, max(0, scrollOffset) / 14) }
    private var parallax: CGFloat { min(max(scrollOffset, -80), 240) * 0.35 }
    /// 下拉安全余量：scrollOffset 经 KVO 异步上报，比 UIKit
    /// 实际位移滞后约一帧；快速下拉时裁剪顶/暗渐变顶按
    /// 滞后值算会短暂离开屏幕顶露出底色。余量随下拉渐入
    /// （无跳变）、上限 18pt 盖住一帧滞后；海报图本身有
    /// 40pt 顶部余量（frame 高 +80 上移 40），无需再加。
    private var pullSafety: CGFloat { min(max(pullDistance, 0), 18) }
    /// 顶部扩展裁剪量：下拉位移 + 安全余量 + 2。
    private var clipExtra: CGFloat { pullDistance + pullSafety + 2 }

    var body: some View {
        GeometryReader { geometry in
            // Rex 横向分页：前/当前/后三页并排，整体按 dragOffset
            // 跟手平移，松手吸附到整页；caption 随页走，圆点固定。
            ZStack {
                ForEach(pageOffsets, id: \.self) { relative in
                    let index = (currentIndex + relative + videos.count) % max(videos.count, 1)
                    if videos.indices.contains(index) {
                        let video = videos[index]
                        let match = tmdbCache[video.resourceID]
                        Button {
                            guard !isDragging else { return }
                            onTap(video)
                        } label: {
                            ZStack(alignment: .bottom) {
                                page(video, width: geometry.size.width)
                                // caption 抽 Equatable：下拉/回弹逐帧
                                // 只有 offset 变，Logo/文字/阴影不重排。
                                HeroCaptionView(
                                    video: video,
                                    logoURL: match?.logoURL,
                                    yearText: Self.yearText(
                                        from: video.year,
                                        tmdbReleaseDate: match?.releaseDate),
                                    tmdbRating: match?.ratingText,
                                    captionColor: captionColor,
                                    containerWidth: containerWidth,
                                    isDark: colorScheme == .dark,
                                    bottomPadding: videos.count > 1 ? 25 : 10
                                )
                                .equatable()
                                .offset(y: contentHoldOffset)
                                .allowsHitTesting(false)
                            }
                            .frame(width: geometry.size.width, height: height)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        // 页身份按片隔离：旧版身份只有相对位置，
                        // 切张落位后中间页换片不换视图，保留旧图
                        // 逻辑把上一张大海报顶在当前片上（用户
                        // 2026-12-12 报告借图混淆片源）。按
                        // 相对位置+片 id 建身份，换片即新视图，
                        // 只同步命中本片缓存/预取图，无图空着；
                        // Logo 同理不串。同一片内站点图→TMDB
                        // 高清图身份不变，保留旧图垫底不闪。
                        .id("\(relative)|\(video.resourceID)")
                        .offset(x: CGFloat(relative) * geometry.size.width + dragOffset)
                    }
                }
            }
            .frame(width: geometry.size.width, height: height)
            .clipShape(TopExtendedClip(extra: clipExtra))
            .contentShape(Rectangle())
            .onAppear { pageWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { _, width in pageWidth = width }
        }
        .frame(height: height)
        .clipShape(TopExtendedClip(extra: clipExtra))
        .overlay(alignment: .bottom) {
            if videos.count > 1 {
                // Rex 圆点：10 个等大圆点直径 5、圆心距约 14，
                // 选中纯白（随上滑变色同 captionColor）、未选
                // 35% 透明，不拉长变形；固定不动，选中态随滑动同步。
                HStack(spacing: 9) {
                    ForEach(0..<indicatorCount, id: \.self) { index in
                        Circle()
                            .fill(captionColor.opacity(index == selectedIndicatorIndex ? 1 : 0.35))
                            .frame(width: 5, height: 5)
                    }
                }
                .padding(.bottom, 10)
                .offset(y: contentHoldOffset)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: selectedIndicatorIndex)
                .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        // 左右滑跟手分页：SwiftUI DragGesture 在纵向 ScrollView 内
        // 会被滚动手势取消（真机两次报告滑不动），改 UIKit pan 直接
        // 挂祖先 UIScrollView 并行识别，横向占优才接管，纵向滚动
        // 不抢；触摸不拦截、点击照常进搜索（滑动中抑制点击）。
        #if os(iOS)
        .overlay {
            HeroSwipeProbe(
                onDragChanged: { dx in dragChanged(dx) },
                onDragEnded: { dx, velocity in dragEnded(dx: dx, velocity: velocity) },
                onDragCancelled: { dragEnded(dx: 0, velocity: 0) }
            )
            .allowsHitTesting(false)
        }
        #else
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard abs(dx) >= abs(dy) else { return }
                    dragChanged(dx)
                }
                .onEnded { value in
                    let dx = value.translation.width
                    let velocity = (value.predictedEndTranslation.width - dx) * 3
                    dragEnded(dx: dx, velocity: velocity)
                }
        )
        #endif
        .onAppear {
            reportColor()
            loadTmdb()
        }
        .onChange(of: videos.map(\.resourceID)) { _, _ in
            settleGeneration += 1
            currentIndex = 0
            dragOffset = 0
            isDragging = false
            colorReportedIndex = nil
            reportColor()
            loadTmdb()
        }
        .task { loadTmdb() }
        // 16s 自动轮播（滑动过渡同手动）；切张/松手都重启计时。
        // Reduce Motion 不自动播。
        .task(id: currentIndex * 100_000 + dragEndCount) {
            guard videos.count > 1, !reduceMotion else { return }
            try? await Task.sleep(nanoseconds: 16_000_000_000)
            guard !Task.isCancelled, !isDragging else { return }
            slide(by: 1, duration: 0.45)
        }
    }

    /// 并排渲染的相对页：单张只渲染当前页，多张前后各一页。
    private var pageOffsets: [Int] { videos.count > 1 ? [-1, 0, 1] : [0] }

    /// 跟手滑动：偏移钳制在一页内，过半先回传目标页取色。
    private func dragChanged(_ dx: CGFloat) {
        guard videos.count > 1, pageWidth > 0 else { return }
        if !isDragging {
            isDragging = true
            settleGeneration += 1
            colorReportedIndex = nil
        }
        dragOffset = min(max(dx, -pageWidth), pageWidth)
        let target = displayIndex
        if target != currentIndex, colorReportedIndex != target {
            colorReportedIndex = target
            reportColor(for: target)
        }
    }

    /// 松手吸附：位移过 1/4 页或甩动速度够快就切张，否则弹回。
    private func dragEnded(dx: CGFloat, velocity: CGFloat) {
        guard videos.count > 1, pageWidth > 0 else {
            isDragging = false
            dragOffset = 0
            return
        }
        let step: Int
        if dx < -pageWidth * 0.25 || velocity < -500 {
            step = 1
        } else if dx > pageWidth * 0.25 || velocity > 500 {
            step = -1
        } else {
            step = 0
        }
        dragEndCount += 1
        slide(by: step, duration: 0.32)
        // 点击抑制多留一拍，防松手同帧按钮误触进搜索。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            isDragging = false
        }
    }

    /// 滑动到目标页后落位结算：下标取模回绕、偏移归零（无动画跳变，
    /// 因目标页已整页推入、与新当前页同位）。
    private func slide(by step: Int, duration: Double) {
        guard videos.count > 1 else { return }
        settleGeneration += 1
        let generation = settleGeneration
        let next = (currentIndex + step + videos.count) % videos.count
        if reduceMotion || pageWidth <= 0 {
            currentIndex = next
            dragOffset = 0
            colorReportedIndex = nil
            reportColor()
            loadTmdb()
            return
        }
        if step != 0 { reportColor(for: next) }
        withAnimation(.easeOut(duration: duration)) {
            dragOffset = -CGFloat(step) * pageWidth
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000) + 30_000_000)
            guard settleGeneration == generation else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                currentIndex = next
                dragOffset = 0
            }
            colorReportedIndex = nil
            reportColor()
            loadTmdb()
        }
    }

    /// Hero 图源（Rex 封面样式）：iPhone 按首页封面样式（海报/横向
    /// 背景图），iPad 横宽（宽 ≥700）用横向背景图适配宽屏；海报取
    /// 与详情同图口径的选图（selectedPosterPath），无 TMDB 回退站点图。
    private func heroImageURL(_ video: Movie.Video, width: CGFloat) -> URL? {
        let match = tmdbCache[video.resourceID]
        // w1280 足够屏宽像素（约 1206），original 原图数 MB 是
        // 大海报出图慢的主因之一；解码仍 1600 上限不糊。
        let poster = match?.selectedPosterURL(name: video.name, size: "w1280")
        if width >= 700 || TmdbSettings.homeCoverStyle == 1 {
            return match?.backdropURL ?? poster ?? URL.posterURL(from: video.pic)
        }
        return poster ?? match?.backdropURL ?? URL.posterURL(from: video.pic)
    }

    /// 本片预取图候选：站点图（小卡片已缓存的概率高）、
    /// TMDB 低清海报、备选横图。高清大海报未就绪时先出
    /// 已缓存的本片预取图垫底，没有就空着（用户口径：
    /// 绝不借上一张/邻片的图冒充当前片）。
    private func heroPreviewURLs(_ video: Movie.Video) -> [URL] {
        let match = tmdbCache[video.resourceID]
        return [
            URL.posterURL(from: video.pic),
            match?.selectedPosterURL(name: video.name, size: "w500"),
            match?.backdropURL,
            match?.selectedPosterURL(name: video.name, size: "w1280"),
        ].compactMap { $0 }
    }

    private func page(_ video: Movie.Video, width: CGFloat) -> some View {
        ZStack {
            // Android 口径：竖屏 Hero 用竖版海报 FULL(original)，横屏才用
            // backdrop w1280；旧版竖屏裁 backdrop 横图必然糊。解码 1600。
            // 图层抽 Equatable：下拉/回弹逐帧只有外层变换变，
            // 图片视图 body 不重算（URL/预取列表不变即跳过）。
            HeroPosterImageView(url: heroImageURL(video, width: width),
                                previewURLs: heroPreviewURLs(video),
                                width: width, height: height)
            .equatable()
            .offset(y: parallax - 40)
            .blur(radius: blurRadius)
            .brightness(0.03)
            .saturation(1.08)
            .opacity(imageAlpha)
            // 长羽化蒙版：海报细节自盒高约 40–46% 起缓入缓出淡进取色底，
            // 盒底完全透明，下方分区与羽化尾部同色，不露硬边（Android vc117）。
            .mask(featherMask)
            // 羽化蒙版/模糊先合成一层，之后放大/位移只做图层
            // 变换由 GPU 完成，不逐帧重栅格蒙版海报（回弹卡顿）。
            .compositingGroup()
            // Rex 下拉：仅海报放大（顶锚），同时上移 pullDistance
            // 抵消滚动下移，海报顶始终贴屏幕顶不露取色底/雾层；
            // caption/圆点不在此图层，不放大只随滚动下移。
            // 不挂单独动画：pullDistance 即滚动真实位移，松手
            // 随 UIKit 回弹逐帧同步还原；旧版 0.25s easeOut
            // 与回弹曲线不一致，海报先还原露出顶部底色。
            .scaleEffect(reduceMotion ? 1 : 1 + min(pullDistance, 160) / 640,
                         anchor: .top)
            .offset(y: -pullDistance)

            // 顶栏可读性：仅顶部一层极淡暗渐变，不压海报主体。
            // 同长羽化缓动曲线（原单段线性尾端有拐点横线）。
            // 必须与海报图层同变换（顶锚放大 + 上移抵消下拉）：
            // 旧版遮罩静止随页下移，海报却上移盖顶，遮罩上边缘
            // 在屏幕中上部形成灰带硬线横切海报（用户截图）。
            // 同变换后遮罩顶始终贴屏幕顶，无静止硬边。
            Self.topShadeGradient
                .frame(height: height / 2)
                .frame(maxHeight: .infinity, alignment: .top)
                .scaleEffect(reduceMotion ? 1 : 1 + min(pullDistance, 160) / 640,
                             anchor: .top)
                // 多上移 pullSafety 盖住一帧上报滞后，暗渐变
                // 顶全程贴屏幕顶跟随海报（规格口径）。
                .offset(y: -(pullDistance + pullSafety))
                .allowsHitTesting(false)
        }
        .frame(width: width, height: height)
        .clipShape(TopExtendedClip(extra: clipExtra))
        .contentShape(Rectangle())
    }

    /// 羽化曲线：羽化带长 320（用户 2026-12-12 要求恢复
    /// 上一版本数值；曾拉长到 400），且不用 8 档折线档位——折线
    /// 每档拐点斜率突变，亮海报上就是一条横线。改共用长羽化
    /// 曲线（见 longFeatherMask）：24 段采样缓动、起止斜率
    /// 归零，尾部整段完全透明，底部露出与下方分区完全相同
    /// 的取色底，不留硬切分割线。
    /// 羽化渐变单-entry 缓存（按 Hero 高）：26 档 stop 含
    /// pow 运算，旧实现三页每帧各算一遍；高度不变直接复用。
    /// 仅主线程视图 body 访问。羽化带 380 口径不变。
    private static var cachedFeatherMask: (height: CGFloat,
                                           gradient: LinearGradient)?
    private var featherMask: LinearGradient {
        if let cached = Self.cachedFeatherMask, cached.height == height {
            return cached.gradient
        }
        // 羽化带 220→380（用户真机见硬边）：终点仍在海报
        // 底，起点上移拉长过渡，亮海报无硬边。
        let start = min(max(1 - 380 / max(height, 1), 0.20), 0.62)
        let gradient = Self.longFeatherMask(start: start)
        Self.cachedFeatherMask = (height, gradient)
        return gradient
    }

    /// 顶部暗渐变（参数恒定）：静态复用，不逐帧重算 26 档。
    private static let topShadeGradient = longFeatherMask(
        start: 0, color: .black, peakOpacity: 0.10, exponent: 1)

    /// 首页/详情共用长羽化蒙版（用户 2026-12-12：两处同口径
    /// 拉长消硬边）。底色覆盖度 = smoothstep(t)^1.5：t 为羽化
    /// 带内进度，指数 1.5 让前段淡得更慢（海报主体/Logo 区
    /// 不过早发灰）、后段加速收尾；smoothstep 起止斜率为 0，
    /// 与上方纯海报、与下方纯底色衔接处都没有斜率拐点，
    /// 看不出直线。24 段采样逼近连续曲线（段间斜率差可忽略），
    /// 覆盖度在带内 96% 处先到 1，尾部整段完全透明防底边硬切。
    /// color/peakOpacity/exponent 供顶部暗渐变遮罩复用同一曲线
    /// （黑、峰值 alpha、指数 1 不延迟），其线性版尾端同样有拐点。
    static func longFeatherMask(start: CGFloat,
                                color: Color = .white,
                                peakOpacity: Double = 1,
                                exponent: Double = 1.5) -> LinearGradient {
        let clampedStart = min(max(start, 0), 0.9)
        let samples = 24
        var stops: [Gradient.Stop] = [
            Gradient.Stop(color: color.opacity(peakOpacity), location: 0),
            Gradient.Stop(color: color.opacity(peakOpacity), location: clampedStart),
        ]
        for index in 1...samples {
            let position = CGFloat(index) / CGFloat(samples)
            let t = min(position / 0.96, 1)
            let smooth = t * t * (3 - 2 * t)
            let cover = pow(Double(smooth), exponent)
            let location = clampedStart + (1 - clampedStart) * position
            stops.append(Gradient.Stop(color: color.opacity(peakOpacity * (1 - cover)),
                                       location: location))
        }
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }

    /// 年份文案：优先 vod_year 首个四位年份，空时取 TMDB
    /// 上映日期（yyyy-MM-dd）年份兜底，都无则留空占位。
    private static let yearRegex = try? NSRegularExpression(
        pattern: #"[12][0-9]{3}"#)
    private static let ratingRegex = try? NSRegularExpression(
        pattern: #"(?<![0-9.])(10(?:\.0)?|[0-9]\.[0-9])(?![0-9])"#)

    static func yearText(from year: String, tmdbReleaseDate: String? = nil) -> String {
        for candidate in [year, tmdbReleaseDate ?? ""] {
            let trimmed = candidate.trimmingCharacters(in: .whitespaces)
            if let match = yearRegex?.firstMatch(
                in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               let range = Range(match.range, in: trimmed) {
                return String(trimmed[range])
            }
        }
        return " "
    }

    /// 从 note 解析评分数字（如 "8.5分"、"豆瓣 8.5"）；无合理数字返回 nil。
    static func rating(from note: String) -> Double? {
        guard let regex = ratingRegex,
              let match = regex.firstMatch(in: note, range: NSRange(note.startIndex..., in: note)),
              let range = Range(match.range(at: 1), in: note),
              let value = Double(note[range]), value > 0, value <= 10 else { return nil }
        return value
    }

    // MARK: - TMDB 增强（当前页 + 下一页预取，失败静默回退）

    /// 预取当前±2 页大海报到缓存：三页并排只渲染±1，
    /// 滑到下一张时其后一页若未预取会闪占位。
    private func prefetchNeighborImages() {
        guard !videos.isEmpty else { return }
        let width = containerWidth > 0 ? containerWidth : 402
        var urls: [URL] = []
        var previewURLs: [URL] = []
        for offset in [-2, -1, 0, 1, 2] {
            let index = (currentIndex + offset + videos.count) % videos.count
            if let url = heroImageURL(videos[index], width: width) { urls.append(url) }
            // 本片预取图（站点图）一并预取低档，高清未到时垫底。
            if let site = URL.posterURL(from: videos[index].pic) { previewURLs.append(site) }
        }
        ImageLoader.shared.prefetch(urls: urls, maxPixelSize: 1600)
        ImageLoader.shared.prefetch(urls: previewURLs, maxPixelSize: 540)
    }

    private func loadTmdb() {
        prefetchNeighborImages()
        guard TmdbSettings.isActive, !videos.isEmpty else { return }
        let indices = [currentIndex, (currentIndex + 1) % videos.count,
                       (currentIndex - 1 + videos.count) % videos.count,
                       (currentIndex + 2) % videos.count,
                       (currentIndex - 2 + videos.count) % videos.count]
        for index in Set(indices) {
            let video = videos[index]
            guard tmdbCache[video.resourceID] == nil else { continue }
            Task { @MainActor in
                if let match = await TmdbService.shared.match(name: video.name, year: video.year) {
                    tmdbCache[video.resourceID] = match
                    prefetchNeighborImages()
                    if currentVideo?.resourceID == video.resourceID {
                        reportColor()
                    }
                }
            }
        }
    }

    // MARK: - 海报取色（平均色近似，失败回退种子红）

    private func reportColor() { reportColor(for: currentIndex) }

    private func reportColor(for index: Int) {
        guard videos.indices.contains(index) else { onColorChange(nil); return }
        let video = videos[index]
        let colorKey = video.resourceID + "|" + (heroImageURL(video, width: containerWidth)?.absoluteString ?? "")
        if let cached = colorCache[colorKey] {
            onColorChange(cached)
            return
        }
        onColorChange(Self.backdropTint(of: AppTheme.primary))
        // 取色源 = 当前展示的封面图本身（Rex 口径），不再取 backdrop 色。
        guard let url = heroImageURL(video, width: containerWidth) else { return }
        Task { @MainActor in
            let image: PlatformImage?
            if let cached = ImageCache.shared.get(forKey: url.absoluteString + "|420") {
                image = cached
            } else {
                image = try? await ImageLoader.shared.load(url: url)
            }
            guard let image, let color = Self.averageColor(of: image) else { return }
            colorCache[colorKey] = color
            if displayIndex == index {
                onColorChange(color)
            }
        }
    }

    /// 海报主色 → 整页底色（Rex 口径）：海报取色的深色版——保色相、
    /// 明度钳制 0.30–0.52、饱和上限 0.38。停顶时整页泡在这个深色
    /// 调里（浅色主题亦然，Rex 视频实证），上滑再渐变到近白/深蓝黑；
    /// 旧 Android 口径明度可达 0.80，亮海报整页成米色淡雾，与 Rex
    /// 差距大（用户 2026-12-12 选定第 6 条）。
    static func backdropTint(of color: Color) -> Color {
        let (r, g, b) = AnimatedMistBackground.components(of: color)
        return backdropTint(red: r, green: g, blue: b)
    }

    static func backdropTint(red r: Double, green g: Double, blue b: Double) -> Color {
        let maxC = max(r, g, b), minC = min(r, g, b), delta = maxC - minC
        var hue = 0.0
        if delta > 0 {
            if maxC == r { hue = 60 * ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
            else if maxC == g { hue = 60 * ((b - r) / delta + 2) }
            else { hue = 60 * ((r - g) / delta + 4) }
            if hue < 0 { hue += 360 }
        }
        let saturation = maxC == 0 ? 0 : delta / maxC
        // Rex 深红棕/金棕口径（用户两轮对比）：旧 sat 上限
        // 0.38 灰棕发闷，sat 下限 0.55/上限 0.88 又大红
        // 太艳。取中间：饱和 ×1.25、下限 0.42、上限 0.62，
        // 明度 ×1.05 钳 0.34-0.52；深色底白字可读不变。
        let value = min(max(maxC * 1.05, 0.34), 0.52)
        let sat = min(max(saturation * 1.25, 0.42), 0.62)
        let c = value * sat
        let x = c * (1 - abs((hue / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = value - c
        let (rr, gg, bb): (Double, Double, Double)
        switch hue {
        case ..<60: (rr, gg, bb) = (c, x, 0)
        case ..<120: (rr, gg, bb) = (x, c, 0)
        case ..<180: (rr, gg, bb) = (0, c, x)
        case ..<240: (rr, gg, bb) = (0, x, c)
        case ..<300: (rr, gg, bb) = (x, 0, c)
        default: (rr, gg, bb) = (c, 0, x)
        }
        return Color(.sRGB, red: rr + m, green: gg + m, blue: bb + m, opacity: 1)
    }

    /// 鲜艳主色提取：24×24 采样，按饱和度²×明度权重选
    /// 主导鲜艳色簇（1×1 平均把金棕/深红洗成灰棕）。
    static func vividColor(of image: PlatformImage) -> Color? {
        #if os(macOS)
        var rect = CGRect(x: 0, y: 0, width: image.size.width, height: image.size.height)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        #else
        guard let cgImage = image.cgImage else { return nil }
        #endif
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        var best: (score: Double, r: Double, g: Double, b: Double)?
        var sumR = 0.0, sumG = 0.0, sumB = 0.0, sumW = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[index]) / 255
            let g = Double(pixels[index + 1]) / 255
            let b = Double(pixels[index + 2]) / 255
            let maxC = max(r, g, b), minC = min(r, g, b)
            let saturation = maxC == 0 ? 0 : (maxC - minC) / maxC
            let score = saturation * saturation * (0.35 + maxC)
            sumR += r * score; sumG += g * score; sumB += b * score; sumW += score
            if best == nil || score > best!.score {
                best = (score, r, g, b)
            }
        }
        guard let best, best.score > 0.01, sumW > 0 else { return nil }
        // 鲜艳簇加权平均与最鲜像素混合，保主导色相不漂移。
        let r = (sumR / sumW) * 0.55 + best.r * 0.45
        let g = (sumG / sumW) * 0.55 + best.g * 0.45
        let b = (sumB / sumW) * 0.55 + best.b * 0.45
        return Color(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }

    private static func averageColor(of image: PlatformImage) -> Color? {
        guard let vivid = vividColor(of: image) else { return nil }
        return backdropTint(of: vivid)
    }
}

/// Hero 海报图层（Equatable 隔离）：下拉/回弹逐帧只有外层
/// offset/blur/蒙版/放大在变，URL 与预取列表不变时跳过
/// CachedAsyncImage body 重算；图片自身加载状态独立刷新。
private struct HeroPosterImageView: View, Equatable {
    let url: URL?
    let previewURLs: [URL]
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        CachedAsyncImage(url: url, maxPixelSize: 1600,
                         keepPreviousOnURLChange: true,
                         previewURLs: previewURLs) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            // 无本片缓存图就空着，只露整页取色底，
            // 不放图标不借图，文字信息照常显示本片。
            Color.clear
        }
        .frame(width: width, height: height + 80)
        .clipped()
    }
}

/// Hero 底部信息块（随页滑动，Equatable 隔离）：Logo/标题
/// （110 高占位居中）→ 年份 → 评分行；圆点固定在外层
/// overlay，底距给圆点留位。下拉/回弹逐帧只有外层 offset
/// 变，输入不变时 Logo/文字/阴影不重排。
private struct HeroCaptionView: View, Equatable {
    let video: Movie.Video
    let logoURL: URL?
    let yearText: String
    let tmdbRating: String?
    let captionColor: Color
    let containerWidth: CGFloat
    let isDark: Bool
    let bottomPadding: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            // TMDB Logo 优先，无 Logo 回退文字标题（110 高占位不变）。
            // Rex 规格：Logo 宽上限屏宽 70%、高约 110，是画面主角。
            if let logoURL {
                CachedAsyncImage(url: logoURL, maxPixelSize: 800) { image in
                    image.resizable().aspectRatio(contentMode: .fit)
                } placeholder: {
                    // Logo 加载中/失败先显文字标题，不留空白（真机反馈时有时无）。
                    Text(video.name)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(captionColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: containerWidth * 0.70, maxHeight: 110)
                // 白 Logo 在浅色羽化底上靠暗投影保可读（内容仍 YMBox 规格）。
                .shadow(color: .black.opacity(isDark ? 0.35 : 0.28),
                        radius: 6, y: 1)
                .frame(maxWidth: .infinity)
                .frame(height: 110)
                .padding(.horizontal, 24)
            } else {
                Text(video.name)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(captionColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity)
                    .frame(height: 110)
            }
            // 年份行（Rex 元信息：Logo 下年份→评分→圆点）：
            // 热门推荐（豆瓣目录源）条目 vod_year 常为空，
            // 首页以 TMDB 上映日期兜底算好传入；两者都无时
            // 留空占位，轮播时圆点不跳。
            Text(yearText)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(captionColor)
                .lineLimit(1)
                .frame(height: 22)
                .padding(.top, 2)
            ratingRow
                .padding(.top, 4)
        }
        .padding(.bottom, bottomPadding)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(video.name)
    }

    /// 评分行（Android ScoreBadges）：豆瓣 + TMDB 双徽标，图标高 11、字 12 medium；
    /// TMDB 分取匹配结果，豆瓣分取备注解析。
    private var ratingRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                Text("豆")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 11, height: 11)
                    .background(RoundedRectangle(cornerRadius: 2.5).fill(Color(.sRGB, red: 0, green: 0.71, blue: 0.11, opacity: 1)))
                if let rating = HeroCarouselView.rating(from: video.note) {
                    Text(String(format: "%.1f", rating))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(captionColor)
                }
            }
            HStack(spacing: 3) {
                Text("TMDB")
                    .font(.system(size: 7, weight: .heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 3)
                    .frame(height: 11)
                    .background(RoundedRectangle(cornerRadius: 2.5).fill(Color(.sRGB, red: 0.05, green: 0.72, blue: 0.65, opacity: 1)))
                if let tmdbRating {
                    Text(tmdbRating)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(captionColor)
                }
            }
        }
        .frame(height: 13)
    }
}

#if os(iOS)
/// Hero 横滑探针：零命中 overlay，只借其 UIView 沿父链找到祖先
/// UIScrollView，把 pan 手势挂到滚动视图上与滚动并行识别。
/// SwiftUI DragGesture 在 ScrollView 内会被滚动手势取消导致
/// onEnded 收不到（真机两次报告滑不动），UIKit pan 不受此限；
/// cancelsTouchesInView=false 保证点击按钮不受影响，
/// 起手位置须落在 Hero 区域内才切张，下方货架横滑不误触。
private struct HeroSwipeProbe: UIViewRepresentable {
    var onDragChanged: (CGFloat) -> Void
    var onDragEnded: (CGFloat, CGFloat) -> Void
    var onDragCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDragChanged: onDragChanged,
                    onDragEnded: onDragEnded,
                    onDragCancelled: onDragCancelled)
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.onDragChanged = onDragChanged
        context.coordinator.onDragEnded = onDragEnded
        context.coordinator.onDragCancelled = onDragCancelled
        uiView.coordinator = context.coordinator
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }
        func attachIfNeeded() {
            guard window != nil else { return }
            coordinator?.attach(from: self)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onDragChanged: (CGFloat) -> Void
        var onDragEnded: (CGFloat, CGFloat) -> Void
        var onDragCancelled: () -> Void
        private weak var scrollView: UIScrollView?
        private weak var probeView: UIView?
        private var pan: UIPanGestureRecognizer?
        private var startInHero = false
        /// 方向锁（对齐 Rex 手感，用户 2026-12-12 真机感受）：
        /// 起手位移达判定距离即按角度定方向，横向分量 >= 纵向
        /// 分量（倾斜 <= 约 45°）锁横滑并停掉页面纵滚，纵向
        /// 分量更大（倾斜 > 约 45°）锁纵滑不翻页；一次手势内
        /// 不翻转，松手解除。旧实现等横移 >10pt 且横>纵×1.2
        /// 才接管、且接管后不停纵滚，稍微倾斜页面就上下漂。
        private enum DirectionLock { case undecided, horizontal, vertical }
        private var directionLock: DirectionLock = .undecided
        /// 判定距离/角度与详情页横向行同源（DirectionLockTuning）。
        /// 手势开始时的滚动位置，锁横滑时还原判定前漂移的几 pt。
        private var startContentOffset: CGPoint = .zero
        /// 是否已停掉滚动视图自身 pan（锁横滑期间），结束必恢复。
        private var scrollPanDisabled = false
        /// 横向锁定后接管跟手。
        private var engaged = false

        init(onDragChanged: @escaping (CGFloat) -> Void,
             onDragEnded: @escaping (CGFloat, CGFloat) -> Void,
             onDragCancelled: @escaping () -> Void) {
            self.onDragChanged = onDragChanged
            self.onDragEnded = onDragEnded
            self.onDragCancelled = onDragCancelled
        }

        func attach(from probe: UIView) {
            probeView = probe
            guard pan == nil else { return }
            var node: UIView? = probe.superview
            while let current = node, !(current is UIScrollView) {
                node = current.superview
            }
            guard let scroll = node as? UIScrollView else { return }
            scrollView = scroll
            // 横滑时锁定方向，避免页面跟着上下漂。
            scroll.isDirectionalLockEnabled = true
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            recognizer.delegate = self
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            scroll.addGestureRecognizer(recognizer)
            pan = recognizer
        }

        func detach() {
            restoreScrollPan()
            if let pan { scrollView?.removeGestureRecognizer(pan) }
            pan = nil
        }

        /// 恢复滚动视图自身 pan。锁横滑的每条结束路径
        /// （松手/取消/失败/视图拆除/切 tab）都走这里，
        /// 不留页面滑不动的死状态。
        private func restoreScrollPan() {
            guard scrollPanDisabled else { return }
            scrollPanDisabled = false
            scrollView?.panGestureRecognizer.isEnabled = true
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let probeView else { return }
            guard let scrollView else { return }
            let translation = recognizer.translation(in: scrollView)
            switch recognizer.state {
            case .began:
                let location = recognizer.location(in: probeView)
                startInHero = probeView.bounds.contains(location)
                directionLock = .undecided
                engaged = false
                startContentOffset = scrollView.contentOffset
            case .changed:
                guard startInHero else { return }
                if directionLock == .undecided {
                    // 起手 8pt 内定方向：横向分量 >= 纵向分量
                    // （倾斜 <= 约 45°）锁横滑，否则锁纵滑。
                    guard hypot(translation.x, translation.y) >= DirectionLockTuning.decisionDistance else { return }
                    if DirectionLockTuning.isHorizontal(dx: translation.x, dy: translation.y) {
                        directionLock = .horizontal
                        engaged = true
                        // 停掉页面纵滚并还原判定前漂移的几 pt，
                        // 之后整段手势页面纹丝不动，只跟手横移。
                        scrollView.panGestureRecognizer.isEnabled = false
                        scrollPanDisabled = true
                        scrollView.setContentOffset(startContentOffset, animated: false)
                    } else {
                        directionLock = .vertical
                        return
                    }
                }
                guard directionLock == .horizontal else { return }
                onDragChanged(translation.x)
            case .ended:
                restoreScrollPan()
                directionLock = .undecided
                guard engaged else { return }
                engaged = false
                onDragEnded(translation.x, recognizer.velocity(in: scrollView).x)
            case .cancelled, .failed:
                restoreScrollPan()
                directionLock = .undecided
                guard engaged else { return }
                engaged = false
                onDragCancelled()
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
#endif


/// 顶部扩展裁剪：下拉时海报上移盖屏顶，裁剪区向上扩展
/// extra pt，避免海报被 Hero 盒顶切掉露出取色底；其余三边不变。
struct TopExtendedClip: Shape {
    var extra: CGFloat
    var animatableData: CGFloat {
        get { extra }
        set { extra = newValue }
    }
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - extra,
                    width: rect.width, height: rect.height + extra))
    }
}
