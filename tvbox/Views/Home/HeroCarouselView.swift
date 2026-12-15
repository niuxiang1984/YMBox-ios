import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Hero 轮播（对齐 Rex，用户 2026-12-12 视频实证）：
/// 全宽、高 = 屏高×0.58 钳制 360–560 + 178 底部信息块，16s 自动无限循环；
/// 切换为层叠滑入——当前页垫底以一半速率视差慢退、进场页压上层跟手滑入覆盖、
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
    /// 底色回传：(颜色, 动画时长)。跟手滑动逐帧传当前/进场页
    /// 按滑动进度插值的颜色、时长 0（Rex 口径，录屏逐帧实测：
    /// 背景随进度连续渐变，非过半切换）；吸附/弹回/自动轮播传
    /// 目标色 + 与滑动同长动画，背景与海报同步到位。
    var onColorChange: (Color?, Double) -> Void = { _, _ in }
    /// 点击当前大海报：由首页打开全屏搜索页并按片名自动搜索。
    var onTap: (Movie.Video) -> Void = { _ in }
    /// 横滑/吸附滑动进行中通知：首页据此暂停背景雾气漂移，
    /// 不与跟手滑动抢帧（雾气 20fps 大半径径向渐变重栅格）。
    var onSlideStateChange: (Bool) -> Void = { _ in }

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
    @State private var colorCache: [String: Color] = [:]
    /// 取色计算在途键（去重）：邻页取色提前预计算，滑动过半
    /// 直接命中缓存回传，不在跟手途中现算/现下图。
    @State private var colorInFlight: Set<String> = []
    /// 是否已回传过任一底色：未命中缓存时只在首帧回传种子色
    /// 垫底，之后保持上一张取色等新色算好，滑动途中不闪种子红。
    @State private var hasReportedColor = false
    /// 跟手底色已回传的量化步（进场页+进度步）：进度量化
    /// 1/90 步回传，背景层三团径向渐变不逐 pan 事件重栅格，
    /// 色阶步进在深色底上不可见。
    @State private var lastBlendedColorStep: String = ""
    /// 吸附滑动动画进行中：期间 TMDB 结果先挂起、预取延后，
    /// 不与滑动动画抢主线程/解码。
    @State private var isSettling = false
    /// 滑动期间到达的 TMDB 匹配，落位后再一次性应用。
    @State private var pendingTmdbCache: [String: TmdbMatch] = [:]
    /// 延后预取/TMDB 代次：再次起滑即作废上一轮延后任务。
    @State private var deferredLoadGeneration: Int = 0
    /// 邻页取色预计算代次：起滑即作废，落位后重新排期。
    @State private var colorPrecomputeGeneration: Int = 0
    /// 点击抑制闸门（引用型）：整页 Equatable 跳过 body 时按钮
    /// 闭包是旧的，靠它读最新滑动状态防松手误触进搜索。
    @State private var dragGate = HeroDragGate()
    /// 每页派生数据（图源/预取/Logo/年份/评分）缓存：只在
    /// 片单/TMDB/宽度/选图设置变化时重算，跟手逐帧只查表，
    /// 不再每帧拼 URL、跑年份正则。
    @State private var pageDataCache: [String: HeroPageData] = [:]
    /// 并排三页缓存：只在下标/片单变化时重算，跟手逐帧
    /// 直接用，不再每帧 map + Set 去重拼身份。
    @State private var renderedPagesCache: [RenderedPage] = []
    /// 选图设置变化时刷新派生数据（设置页改完回首页即生效）。
    @AppStorage(TmdbSettings.homeCoverStyleKey) private var homeCoverStyle = 0
    @AppStorage(TmdbSettings.posterStyleKey) private var posterStyle = 0
    @AppStorage(TmdbSettings.preferTextlessPosterKey) private var preferTextlessPoster = true
    @AppStorage(TmdbSettings.posterLanguageKey) private var posterLanguage = ""
    /// TMDB 匹配缓存（resourceID → 结果），背景/Logo/评分增强，失败回退站点数据。
    @State private var tmdbCache: [String: TmdbMatch] = [:]
    /// 匹配无结果已记录集：loadTmdb 每滑一页全量重排，
    /// 无结果的片反复记诊断刷屏（真机同条记两遍）。
    @State private var noMatchNoted: Set<String> = []

    /// 当前±1 页才下高清大图：TabView 分页会实例化多页，
    /// 20 页全下 w1280 抢连接且解码内存峰值（滑到末页
    /// 前台异常退出嫌疑）；远页只显低清预览，滑近再下。
    static func isNearCurrent(index: Int, current: Int,
                              count: Int) -> Bool {
        guard count > 0 else { return false }
        let raw = abs(index - current)
        return min(raw, count - raw) <= 1
    }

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
    /// 每图一圆点、显示 10 个窗口：滑到第 7 张时第 1 个
    /// 消失第 11 个进场，窗口随选中滚动（循环回绕）。
    private var indicatorWindowStart: Int {
        min(max(displayIndex - 5, 0), max(videos.count - 10, 0))
    }
    private var selectedIndicatorIndex: Int {
        displayIndex - indicatorWindowStart
    }
    private var blurRadius: CGFloat { min(18, max(0, scrollOffset) / 14) }
    // 下拉时 parallax 不得为负：负值把海报上移，盒顶露出整页取色带（用户截图）。
    private var parallax: CGFloat { min(max(scrollOffset, 0), 240) * 0.35 }
    /// 下拉安全余量：scrollOffset 经 KVO 异步上报，比 UIKit
    /// 实际位移滞后约一帧；快速下拉时裁剪顶/暗渐变顶按
    /// 滞后值算会短暂离开屏幕顶露出底色。余量随下拉渐入
    /// （无跳变）、上限 18pt 盖住一帧滞后；海报图本身有
    /// 40pt 顶部余量（frame 高 +80 上移 40），无需再加。
    private var pullSafety: CGFloat { min(max(pullDistance, 0), 14) }


/// 顶部扩展裁剪量：下拉位移 + 安全余量 + 2。
    private var clipExtra: CGFloat { pullDistance + pullSafety + 2 }

    var body: some View {
        GeometryReader { geometry in
            // Rex 层叠滑入（2026-12-13 录屏逐帧实测，用户纠正）：
            // 不是整页平移推挤——进场页压在上层从一侧滑入覆盖
            // （左滑下一张自右入、右滑上一张自左入），两页交界
            // 是进场页的硬边；垫底旧页不是静止，而是同向以一半
            // 速率视差慢退（用户补充后逐帧实测：四次横滑 62 个
            // 采样点旧页位移/进场页位移 = 0.500，残差均值
            // 0.8px）；caption 随各自页走、旧 caption 被覆盖，
            // 圆点/下方内容不动，整页底色随滑动进度在两页取色
            // 间连续插值。
            // iOS 原生分页滚动（TabView .page = UIScrollView paging）：
            // 跟手/吸附/惯性全系统，不再自绘 pan+offset。
            TabView(selection: $currentIndex) {
                ForEach(Array(videos.enumerated()), id: \.offset) { index, video in
                    HeroPageView(
                        video: video,
                        data: pageData(for: video),
                        width: geometry.size.width,
                        height: height,
                        captionColor: captionColor,
                        containerWidth: containerWidth,
                        isDark: colorScheme == .dark,
                        bottomPadding: videos.count > 1 ? 25 : 10,
                        contentHoldOffset: contentHoldOffset,
                        parallax: parallax,
                        blurRadius: blurRadius,
                        imageAlpha: imageAlpha,
                        pullDistance: pullDistance,
                        pullSafety: pullSafety,
                        clipExtra: clipExtra,
                        reduceMotion: reduceMotion,
                        dragGate: dragGate,
                        loadHD: Self.isNearCurrent(
                            index: index, current: currentIndex,
                            count: videos.count),
                        onTap: onTap
                    )
                    .equatable()
                    .tag(index)
                }
            }
            #if os(iOS)
            .tabViewStyle(.page(indexDisplayMode: .never))
            #endif
            .frame(width: geometry.size.width, height: height)
            #if os(iOS)
            // 原生分页容器默认 clipsToBounds，下拉海报上移
            // 溢出分页盒顶会被裁（详情页无分页容器不裁）；
            // 只放开分页 scrollView 及其子视图裁剪，分页
            // 滚动/吸附仍全原生，海报不裁剪。
            .background(HeroPagingClipProbe())
            #endif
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
                // Equatable 隔离：跟手逐帧选中态不变时不重建。
                HeroDotsView(totalCount: videos.count,
                             windowCount: indicatorCount,
                             windowStart: indicatorWindowStart,
                             selectedIndex: displayIndex,
                             color: captionColor,
                             reduceMotion: reduceMotion)
                .equatable()
                .padding(.bottom, 10)
                .offset(y: contentHoldOffset)
                .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        // 左右滑跟手分页：SwiftUI DragGesture 在纵向 ScrollView 内
        // 会被滚动手势取消（真机两次报告滑不动），改 UIKit pan 直接
        // 挂祖先 UIScrollView 并行识别，横向占优才接管，纵向滚动
        // 不抢；触摸不拦截、点击照常进搜索（滑动中抑制点击）。
        .onAppear {
            seedTmdbFromDisk()
            refreshRenderedPages()
            refreshPageData()
            reportColor()
            loadTmdb()
            scheduleNeighborColorPrecompute(delay: 0.8)
        }
        .onDisappear {
            onSlideStateChange(false)
        }
        .onChange(of: videos.map(\.resourceID)) { _, _ in
            settleGeneration += 1
            deferredLoadGeneration += 1
            colorPrecomputeGeneration += 1
            currentIndex = 0
            dragOffset = 0
            setDragging(false)
            isSettling = false
            pendingTmdbCache = [:]
            onSlideStateChange(false)
            seedTmdbFromDisk()
            refreshRenderedPages()
            refreshPageData()
            reportColor()
            loadTmdb()
            scheduleNeighborColorPrecompute(delay: 0.8)
        }
        .onChange(of: currentIndex) { _, newIndex in
            // 原生分页手动滑动只改 currentIndex，旧版此处不触发
            // loadTmdb：滑到初始 ±2 之外的页永远不匹配 TMDB，
            // 高清海报 10 分钟也不出（2026-12-15 用户报告）。
            // 自动轮播走 slide() 自带 load，手动滑必须在此补。
            guard videos.indices.contains(newIndex) else {
                currentIndex = 0
                return
            }
            refreshRenderedPages()
            reportColor()
            dragEndCount += 1
            CrashLogStore.breadcrumb(
                "Hero滑到 \(newIndex + 1)/\(videos.count) "
                + "高清匹配\(tmdbCache[videos[newIndex].resourceID] == nil ? "无" : "有")")
            seedTmdbFromDisk()
            refreshPageData()
            applyPendingTmdb()
            loadTmdb(deferred: true)
            scheduleNeighborColorPrecompute(delay: 0.7)
            reportHeroDiagnostic()
        }
        .onChange(of: tmdbCache) { _, _ in refreshPageData() }
        .onChange(of: containerWidth) { _, _ in refreshPageData() }
        .onChange(of: [homeCoverStyle, posterStyle]) { _, _ in refreshPageData() }
        .onChange(of: preferTextlessPoster) { _, _ in refreshPageData() }
        .onChange(of: posterLanguage) { _, _ in refreshPageData() }
        .task { loadTmdb() }
        // 16s 自动轮播（滑动过渡同手动）；切张/松手都重启计时。
        // Reduce Motion 不自动播。
        .task(id: currentIndex * 100_000 + dragEndCount) {
            guard videos.count > 1, !reduceMotion else { return }
            try? await Task.sleep(nanoseconds: 16_000_000_000)
            guard !Task.isCancelled, !isDragging else { return }
            slide(by: 1, duration: 0.65)
        }
    }

    /// 并排渲染的相对页：单张只渲染当前页，多张前后各一页。
    /// 页身份只按片 id（不再带相对位置）：落位时前/当前/后
    /// 三页只是相对位置轮换，视图身份不变、图层不重建，
    /// 只有新进入的邻页新建一页（旧实现身份含相对位置，
    /// 落位帧三页全拆全建，海报蒙版/caption/Logo 同帧重栅格，
    /// 是切张落位偶发卡顿的主因）。身份按片隔离仍防借图：
    /// 换片即新视图，只命中本片缓存/预取图；同一片内站点图
    /// →TMDB 高清图身份不变，保留旧图垫底不闪。渲染三页里
    /// 有重复片（如只有 2 张时前后同片）才退回相对位置身份。
    private struct RenderedPage: Identifiable {
        let relative: Int
        let video: Movie.Video
        let id: String
        /// 层叠偏移：当前页 dragOffset×0.5 视差慢退（Rex
        /// 录屏逐帧实测速率比 0.500），进场页按 dragOffset
        /// 自屏外滑入覆盖。
        var offset: CGFloat = 0
    }

    /// 层叠渲染页：当前页 + 进场页（滑动方向决定前/后页）。
    /// 进场页偏移 = dragOffset ∓ 页宽：左滑（dragOffset<0）
    /// 下一张自右入，右滑上一张自左入；垫底当前页同向偏移
    /// dragOffset×0.5 视差慢退（Rex 录屏逐帧实测速率比
    /// 0.500）。吸附落位时 dragOffset=∓页宽、进场页偏移归
    /// 零与新当前页同位，旧页偏移 ±页宽/2 已被整页覆盖，
    /// 下标轮换无跳变；弹回/自动轮播同公式跟随。静止时只
    /// 渲染当前页。
    private func stackedPages(width: CGFloat) -> [RenderedPage] {
        let pages = renderedPagesCache.isEmpty
            ? makeRenderedPages() : renderedPagesCache
        guard videos.count > 1, width > 0, dragOffset != 0 else {
            return pages.filter { $0.relative == 0 }
        }
        let incomingRelative = dragOffset < 0 ? 1 : -1
        return pages.compactMap { page in
            if page.relative == 0 {
                var current = page
                current.offset = dragOffset * 0.5
                return current
            }
            guard page.relative == incomingRelative else { return nil }
            var incoming = page
            // 左滑 drag<0 下一张自右入：offset=width+drag；
            // 右滑上一张自左入：offset=-width+drag。旧版减号
            // 方向反了，进场页从错误一侧压入、半屏空白。
            incoming.offset = dragOffset
                + CGFloat(incomingRelative) * width
            return incoming
        }
    }

    private func refreshRenderedPages() {
        renderedPagesCache = makeRenderedPages()
    }

    private func makeRenderedPages() -> [RenderedPage] {
        guard !videos.isEmpty else { return [] }
        let offsets = videos.count > 1 ? [-1, 0, 1] : [0]
        let pages = offsets.map { relative in
            (relative, videos[(currentIndex + relative + videos.count) % videos.count])
        }
        let unique = Set(pages.map { $0.1.resourceID }).count == pages.count
        return pages.map { relative, video in
            RenderedPage(relative: relative, video: video,
                         id: unique ? video.resourceID
                                    : "\(relative)|\(video.resourceID)")
        }
    }

    /// 同步更新滑动状态与点击抑制闸门（闸门供 Equatable
    /// 页内旧闭包读最新值）。
    private func setDragging(_ dragging: Bool) {
        isDragging = dragging
        dragGate.isDragging = dragging
    }

    /// 跟手滑动：偏移钳制在一页内，过半先回传目标页取色。
    private func dragChanged(_ dx: CGFloat) {
        guard videos.count > 1, pageWidth > 0 else { return }
        if !isDragging {
            setDragging(true)
            settleGeneration += 1
            // 起滑作废延后预取/取色预计算，不与跟手抢解码；
            // 中途抓回吸附动画时 isSettling 一并解除，挂起的
            // TMDB 结果等本次落位再应用。
            deferredLoadGeneration += 1
            colorPrecomputeGeneration += 1
            isSettling = false
            onSlideStateChange(true)
        }
        // 跟手位移量化到 0.5pt：pan 事件频率可高于刷新率，
        // 亚像素抖动逐事件写 @State 只会多触发整页 diff，
        // 画面上看不出 0.5pt 以下差别。
        let clamped = (min(max(dx, -pageWidth), pageWidth) * 2).rounded() / 2
        if clamped != dragOffset { dragOffset = clamped }
        reportBlendedColor()
    }

    /// 松手吸附：位移过 1/4 页或甩动速度够快就切张，否则弹回。
    private func dragEnded(dx: CGFloat, velocity: CGFloat) {
        guard videos.count > 1, pageWidth > 0 else {
            setDragging(false)
            isSettling = false
            dragOffset = 0
            onSlideStateChange(false)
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
        slide(by: step, duration: 0.55)
        // 点击抑制多留一拍，防松手同帧按钮误触进搜索；
        // 80ms 内重新抓回则不解除（代次校验）。
        let endCount = dragEndCount
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            if dragEndCount == endCount { setDragging(false) }
        }
    }

    /// 滑动到目标页后落位结算：下标取模回绕、偏移归零（无动画跳变，
    /// 因目标页已整页推入、与新当前页同位）。
    private func slide(by step: Int, duration: Double) {
        guard videos.count > 1 else { return }
        let next = (currentIndex + step + videos.count) % videos.count
        reportColor(for: next, animationDuration: duration)
        withAnimation(.easeInOut(duration: duration)) {
            currentIndex = next
        }
        applyPendingTmdb()
        loadTmdb(deferred: true)
        scheduleNeighborColorPrecompute(delay: 0.7)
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
            match?.selectedPosterURL(name: video.name, size: "w780"),
            match?.selectedPosterURL(name: video.name, size: "w500"),
            URL.posterURL(from: video.pic),
            match?.backdropURL,
        ].compactMap { $0 }
    }

    /// 单页派生数据：图源/预取候选/Logo/年份/评分一次算好
    /// 进缓存，跟手逐帧与取色/预取都只查表。
    private func makePageData(_ video: Movie.Video) -> HeroPageData {
        let match = tmdbCache[video.resourceID]
        let width = containerWidth > 0 ? containerWidth : 402
        return HeroPageData(
            url: heroImageURL(video, width: width),
            previewURLs: heroPreviewURLs(video),
            logoURL: match?.logoURL,
            yearText: Self.yearText(from: video.year,
                                    tmdbReleaseDate: match?.releaseDate),
            tmdbRating: match?.ratingText)
    }

    private func pageData(for video: Movie.Video) -> HeroPageData {
        // 首帧缓存未建时现场算一份（onAppear 即建缓存，
        // 之后滑动逐帧只查表）。
        pageDataCache[video.resourceID] ?? makePageData(video)
    }

    private func refreshPageData() {
        var cache: [String: HeroPageData] = [:]
        cache.reserveCapacity(videos.count)
        for video in videos {
            cache[video.resourceID] = makePageData(video)
        }
        if cache != pageDataCache { pageDataCache = cache }
    }

    /// 羽化曲线：带长同详情页口径 210（2026-12-14 用户
    /// 要求首页羽化下移跟详情页一样、从 Logo 顶部开始；
    /// 旧 460 带起点在 Logo 框顶上方 284pt、海报在 Logo
    /// 区已淡六成，详情仅上方 66pt）。不用 8 档折线——折线
    /// 每档拐点斜率突变，亮海报上就是一条横线。改共用长羽化
    /// 曲线（见 longFeatherMask）：24 段采样缓动、起止斜率
    /// 归零，尾部整段完全透明，底部露出与下方分区完全相同
    /// 的取色底，不留硬切分割线。
    /// 羽化渐变单-entry 缓存（按 Hero 高）：26 档 stop 含
    /// pow 运算，旧实现三页每帧各算一遍；高度不变直接复用。
    /// 仅主线程视图 body 访问。
    private static var cachedFeatherMask: (height: CGFloat,
                                           gradient: LinearGradient)?
    static func featherMask(height: CGFloat) -> LinearGradient {
        if let cached = cachedFeatherMask, cached.height == height {
            return cached.gradient
        }
        // 同详情页公式（DetailView featherStart）：带长 210、
        // 钳位 0.42–0.66。16PM 首页总高约 678，钳位后带长
        // 约 231、起点在 Logo 框顶上方约 55pt（详情约 66）。
        let start = min(max(1 - 210 / max(height, 1), 0.42), 0.66)
        let gradient = longFeatherMask(start: start)
        cachedFeatherMask = (height, gradient)
        return gradient
    }

    /// 顶部暗渐变（参数恒定）：静态复用，不逐帧重算 26 档。
    static let topShadeGradient = longFeatherMask(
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
    /// 滑到下一张时其后一页若未预取会闪占位。Logo 一并
    /// 预取解码（800 档），邻页滑入时不现解码现上图。
    /// 只在静止/落位后调用（滑动期间不触发，见 loadTmdb
    /// 延后与起滑作废），解码不与跟手抢 CPU。
    private func prefetchNeighborImages() {
        guard !videos.isEmpty else { return }
        var urls: [URL] = []
        var previewURLs: [URL] = []
        var logoURLs: [URL] = []
        // 只预取当前+下一张高清与 Logo，±1/±2 只预取低清预览：
        // 旧版 5 页×(高清+4 预览+Logo) 约 30 路同 host 请求，
        // 当前大海报反而排在预取后面（连接上限 6）。
        for offset in [0, 1, -1, 2, -2] {
            let index = (currentIndex + offset + videos.count) % videos.count
            let data = pageData(for: videos[index])
            if abs(offset) <= 2 {
                if let url = data.url { urls.append(url) }
            }
            if offset == 0 || offset == 1 {
                if let logoURL = data.logoURL { logoURLs.append(logoURL) }
            }
            if let preview = data.previewURLs.first {
                previewURLs.append(preview)
            }
        }
        // 窗口外排队预取取消（已滑走的页不再占连接），
        // 当前/下一页高清与 Logo 优先级高于低清预览。
        var keepKeys = Set<String>()
        for url in urls { keepKeys.insert(url.absoluteString + "|1280") }
        for url in previewURLs { keepKeys.insert(url.absoluteString + "|540") }
        for url in logoURLs { keepKeys.insert(url.absoluteString + "|800") }
        ImageLoader.shared.cancelQueuedPrefetches(group: "hero-neighbor",
                                                  keeping: keepKeys)
        ImageLoader.shared.prefetch(urls: urls, maxPixelSize: 1280,
                                    priority: TmdbPriority.neighbor.rawValue,
                                    group: "hero-neighbor")
        ImageLoader.shared.prefetch(urls: previewURLs, maxPixelSize: 540,
                                    priority: TmdbPriority.card.rawValue,
                                    group: "hero-neighbor")
        ImageLoader.shared.prefetch(urls: logoURLs, maxPixelSize: 800,
                                    priority: TmdbPriority.neighbor.rawValue,
                                    group: "hero-neighbor")
    }

    /// TMDB 增强加载。deferred=true 时延后 450ms 再跑
    /// （落位后调用）：吸附动画与落位重栅格先完成，预取
    /// 解码/匹配请求不抢帧；期间起滑即作废本轮。
    /// 冷启动同步种子：当前±2 页先用落盘匹配（全量/快速
    /// 结果）定图源，首帧即 TMDB 大海报 URL，图片本体从
    /// URLCache 磁盘本地读，零网络；快速结果的 detail
    /// 补全由 loadTmdb 的 matchPoster 后台触发。
    private func seedTmdbFromDisk() {
        guard TmdbSettings.isActive, !videos.isEmpty else { return }
        for offset in [0, 1, -1, 2, -2] {
            let index = (currentIndex + offset + videos.count) % videos.count
            let video = videos[index]
            guard tmdbCache[video.resourceID] == nil,
                  let match = TmdbService.synchronousDiskMatch(
                    name: video.name, year: video.year) else { continue }
            tmdbCache[video.resourceID] = match
        }
    }

    private func loadTmdb(deferred: Bool = false) {
        if deferred {
            deferredLoadGeneration += 1
            let generation = deferredLoadGeneration
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard deferredLoadGeneration == generation,
                      !isDragging, !isSettling else { return }
                loadTmdb()
            }
            return
        }
        prefetchNeighborImages()
        guard TmdbSettings.isActive, !videos.isEmpty else { return }
        // 全 20 张都排匹配，按距当前页距离定优先级：旧版只拉
        // ±2，手动滑远的页（且滑页不触发 load）高清永不出。
        // 限流 4 路按优先级出队，近页先行、远页后台补齐，
        // 停留几分钟整条 Hero 高清齐全。距离按环形最短路。
        let count = videos.count
        let prioritized: [(index: Int, priority: TmdbPriority)] =
            videos.indices.map { index in
                let raw = abs(index - currentIndex)
                let distance = min(raw, count - raw)
                let priority: TmdbPriority = distance == 0 ? .hero
                    : distance == 1 ? .neighbor
                    : distance == 2 ? .card : .background
                return (index, priority)
            }.sorted { $0.priority.rawValue > $1.priority.rawValue }
        var seenIndices = Set<Int>()
        for (index, priority) in prioritized where seenIndices.insert(index).inserted {
            let video = videos[index]
            // 落盘种子是快速结果时仍要走 matchPoster 触发
            // 后台补 detail（其本身同步命中不发 API 请求）。
            guard tmdbCache[video.resourceID] == nil
                    || tmdbCache[video.resourceID]?.isPosterOnly == true,
                  pendingTmdbCache[video.resourceID] == nil else { continue }
            Task { @MainActor in
                guard let match = await TmdbService.shared.matchPoster(
                    name: video.name, year: video.year,
                    priority: priority) else {
                    if noMatchNoted.insert(video.resourceID).inserted {
                        AppDiagnosticStore.shared.appendHeroNote(
                            "匹配无结果 第\(index + 1)张 \(video.name)")
                    }
                    return
                }
                // 滑动/吸附途中到达的结果先挂起：应用会触发
                // 换图/换 Logo/整页重排，落位后再一次性应用，
                // 跟手帧率不被网络回包时机打断。
                if isDragging || isSettling {
                    pendingTmdbCache[video.resourceID] = match
                    return
                }
                tmdbCache[video.resourceID] = match
                // 先同步刷新派生数据，预取/取色才用新图源
                // （onChange 刷新在下一轮，预取会拿旧 URL）。
                refreshPageData()
                prefetchNeighborImages()
                if currentVideo?.resourceID == video.resourceID {
                    reportColor()
                }
                scheduleNeighborColorPrecompute(delay: 0.4)
                reportHeroDiagnostic()
            }
        }
    }

    /// 海报诊断汇总：匹配覆盖/当前页高清缓存命中，滑页与
    /// 匹配到达时更新，诊断 [海报] 段一眼看卡在哪。
    private func reportHeroDiagnostic() {
        let matched = videos.filter { tmdbCache[$0.resourceID] != nil }.count
        var currentNote = "无当前页"
        if let video = currentVideo {
            let data = pageData(for: video)
            let hdCached = CachedAsyncImage<EmptyView, EmptyView>
                .cachedImage(url: data.url, maxPixelSize: 1280) != nil
            currentNote = "当前第\(currentIndex + 1)/\(videos.count)张 "
                + "\(video.name) 匹配\(tmdbCache[video.resourceID] == nil ? "无" : "有") "
                + "高清图\(data.url == nil ? "无URL" : hdCached ? "已缓存" : "未缓存")"
        }
        AppDiagnosticStore.shared.heroSection =
            "\(currentNote) · 已匹配 \(matched)/\(videos.count)"
        // 当前页匹配有但高清未缓存：立即补预取当前页，
        // 不等下轮 loadTmdb（诊断时当前第1张未缓存即此）。
        if let video = currentVideo,
           tmdbCache[video.resourceID] != nil {
            let data = pageData(for: video)
            if let url = data.url,
               CachedAsyncImage<EmptyView, EmptyView>.cachedImage(
                   url: url, maxPixelSize: 1280) == nil {
                ImageLoader.shared.prefetch(
                    urls: [url], maxPixelSize: 1280,
                    priority: TmdbPriority.hero.rawValue,
                    group: "hero-neighbor")
            }
        }
    }

    /// 落位后应用滑动期间挂起的 TMDB 结果（一次性合并，
    /// 只触发一轮派生数据刷新与预取）。
    private func applyPendingTmdb() {
        guard !pendingTmdbCache.isEmpty else { return }
        for (key, match) in pendingTmdbCache {
            tmdbCache[key] = match
        }
        pendingTmdbCache = [:]
        refreshPageData()
        prefetchNeighborImages()
    }

    // MARK: - 海报取色（平均色近似，失败回退种子红）

    private func colorKey(for video: Movie.Video, data: HeroPageData) -> String {
        video.resourceID + "|" + (data.url?.absoluteString ?? "")
    }

    private func reportColor() { reportColor(for: currentIndex) }

    private func cachedColor(for index: Int) -> Color? {
        guard videos.indices.contains(index) else { return nil }
        let video = videos[index]
        return colorCache[colorKey(for: video, data: pageData(for: video))]
    }

    /// 跟手底色：当前页与进场页取色按滑动进度
    /// |dragOffset|/页宽 线性插值逐帧回传（时长 0 不带动画），
    /// Rex 录屏实测背景随进度连续渐变。任一页取色未算好时
    /// 先用另一页颜色并触发补算，算好后按当时进度续报。
    private func reportBlendedColor() {
        guard videos.count > 1, pageWidth > 0, dragOffset != 0 else {
            reportColor()
            return
        }
        let incoming = (currentIndex + (dragOffset < 0 ? 1 : -1)
                        + videos.count) % videos.count
        let rawProgress = Double(min(abs(dragOffset) / pageWidth, 1))
        let progress = (rawProgress * 90).rounded() / 90
        let stepKey = "\(incoming)|\(Int(progress * 90))"
        if stepKey == lastBlendedColorStep { return }
        lastBlendedColorStep = stepKey
        let from = cachedColor(for: currentIndex)
        let to = cachedColor(for: incoming)
        for index in [currentIndex, incoming]
        where cachedColor(for: index) == nil {
            let video = videos[index]
            let data = pageData(for: video)
            if !colorInFlight.contains(colorKey(for: video, data: data)) {
                computeColor(for: video, data: data, reportIndex: index)
            }
        }
        guard let base = from ?? to else { return }
        hasReportedColor = true
        onColorChange(AnimatedMistBackground.blend(
            base, to ?? base, fraction: from == nil ? 0 : progress), 0)
    }

    private func reportColor(for index: Int,
                             animationDuration: Double = 0.42) {
        guard videos.indices.contains(index) else {
            hasReportedColor = false
            onColorChange(nil, animationDuration)
            return
        }
        let video = videos[index]
        let data = pageData(for: video)
        if let cached = colorCache[colorKey(for: video, data: data)] {
            hasReportedColor = true
            onColorChange(cached, animationDuration)
            return
        }
        // 未预计算到：只在从未回传过时垫种子色，之后保持
        // 上一张取色等新色算好再切——旧实现每到一张未缓存
        // 页先闪种子红（整页背景动画+首页整树重绘）、算好
        // 再切一次，滑动过半时两次打断跟手帧。
        if !hasReportedColor {
            hasReportedColor = true
            onColorChange(Self.backdropTint(of: AppTheme.primary),
                          animationDuration)
        }
        computeColor(for: video, data: data, reportIndex: index)
    }

    /// 静止期提前算好当前±2 页取色：滑动过半回传只查缓存。
    /// 起滑作废排期，落位后重新排；逐页串行 utility 优先级，
    /// 不与滑动/落位抢资源。
    private func scheduleNeighborColorPrecompute(delay: Double) {
        colorPrecomputeGeneration += 1
        let generation = colorPrecomputeGeneration
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard colorPrecomputeGeneration == generation,
                  !isDragging, !isSettling, !videos.isEmpty else { return }
            for offset in [-1, 1, -2, 2, 0] {
                guard colorPrecomputeGeneration == generation,
                      !isDragging, !isSettling else { return }
                let index = (currentIndex + offset + videos.count) % videos.count
                let video = videos[index]
                await computeColorAndWait(for: video,
                                          data: pageData(for: video),
                                          reportIndex: index)
            }
        }
    }

    private func computeColor(for video: Movie.Video, data: HeroPageData,
                              reportIndex: Int) {
        Task { @MainActor in
            await computeColorAndWait(for: video, data: data,
                                      reportIndex: reportIndex)
        }
    }

    /// 取色计算：优先用已解码缓存图（任一档位），没有才下
    /// 420 档；24×24 鲜艳色采样在后台线程做（旧实现在
    /// MainActor 上对 1600px 图做 CGContext 缩放绘制，
    /// 正落在滑动过半/落位帧上）。
    @MainActor
    private func computeColorAndWait(for video: Movie.Video, data: HeroPageData,
                                     reportIndex: Int) async {
        let key = colorKey(for: video, data: data)
        guard colorCache[key] == nil, !colorInFlight.contains(key),
              let url = data.url else { return }
        colorInFlight.insert(key)
        defer { colorInFlight.remove(key) }
        let image: PlatformImage?
        if let cached = CachedAsyncImage<EmptyView, EmptyView>.cachedImage(
            url: url, maxPixelSize: 1600) {
            image = cached
        } else {
            image = try? await ImageLoader.shared.load(url: url)
        }
        guard let image, let cgImage = Self.cgImage(of: image) else { return }
        let box = HeroCGImageBox(image: cgImage)
        let rgb = await Task.detached(priority: .utility) {
            Self.vividRGB(cgImage: box.image).map {
                Self.backdropTintRGB(red: $0.0, green: $0.1, blue: $0.2)
            }
        }.value
        guard let rgb else { return }
        let color = Color(.sRGB, red: rgb.0, green: rgb.1, blue: rgb.2, opacity: 1)
        colorCache[key] = color
        if isDragging {
            // 跟手途中补算到达：按当时进度插值续报，不跳变。
            reportBlendedColor()
        } else if displayIndex == reportIndex {
            hasReportedColor = true
            onColorChange(color, 0.42)
        }
    }

    private static func cgImage(of image: PlatformImage) -> CGImage? {
        #if os(macOS)
        var rect = CGRect(x: 0, y: 0, width: image.size.width, height: image.size.height)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #else
        return image.cgImage
        #endif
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
        let rgb = backdropTintRGB(red: r, green: g, blue: b)
        return Color(.sRGB, red: rgb.0, green: rgb.1, blue: rgb.2, opacity: 1)
    }

    /// backdropTint 的 RGB 核心：取色在后台线程算时只回传
    /// 数值，Color 在主线程构造。
    static func backdropTintRGB(red r: Double, green g: Double,
                                blue b: Double) -> (Double, Double, Double) {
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
        return (rr + m, gg + m, bb + m)
    }

    /// 鲜艳主色提取：24×24 采样，按饱和度²×明度权重选
    /// 主导鲜艳色簇（1×1 平均把金棕/深红洗成灰棕）。
    static func vividColor(of image: PlatformImage) -> Color? {
        guard let cgImage = cgImage(of: image),
              let rgb = vividRGB(cgImage: cgImage) else { return nil }
        return Color(.sRGB, red: rgb.0, green: rgb.1, blue: rgb.2, opacity: 1)
    }

    /// 鲜艳主色 RGB 核心（纯计算，可后台线程跑）：24×24
    /// 采样缩放绘制是取色最重的一步，不上主线程。
    static func vividRGB(cgImage: CGImage) -> (Double, Double, Double)? {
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
        return (r, g, b)
    }
}

/// 单页派生数据（图源/预取候选/Logo/年份/评分）：片单、
/// TMDB 匹配、宽度或选图设置变化时整表重算，滑动逐帧只查表。
private struct HeroPageData: Equatable {
    let url: URL?
    let previewURLs: [URL]
    let logoURL: URL?
    let yearText: String
    let tmdbRating: String?
}

/// 点击抑制闸门：整页 Equatable 跳过 body 后按钮闭包仍是
/// 旧的，滑动状态放引用型盒子读最新值，松手误触照常抑制。
private final class HeroDragGate {
    var isDragging = false
}

/// CGImage 跨线程取色计算的 Sendable 盒子。
private struct HeroCGImageBox: @unchecked Sendable {
    let image: CGImage
}

/// Hero 单页（整页 Equatable 隔离）：海报+羽化+暗渐变+
/// caption 一页一棵子树。横滑跟手逐帧只有外层 offset 变，
/// 输入不变即整页跳过 body 重算与 diff，滑动只剩图层
/// 平移合成；纵滚时 parallax/blur/alpha/pull 变化才重算
/// （与旧实现同口径）。onTap 闭包与闸门不参与相等比较。
private struct HeroPageView: View, Equatable {
    let video: Movie.Video
    let data: HeroPageData
    let width: CGFloat
    let height: CGFloat
    let captionColor: Color
    let containerWidth: CGFloat
    let isDark: Bool
    let bottomPadding: CGFloat
    let contentHoldOffset: CGFloat
    let parallax: CGFloat
    let blurRadius: CGFloat
    let imageAlpha: Double
    let pullDistance: CGFloat
    let pullSafety: CGFloat
    let clipExtra: CGFloat
    let reduceMotion: Bool
    let dragGate: HeroDragGate
    /// 当前±1 才下高清，远页只用低清预览垫底。
    let loadHD: Bool
    let onTap: (Movie.Video) -> Void

    static func == (lhs: HeroPageView, rhs: HeroPageView) -> Bool {
        lhs.video == rhs.video
            && lhs.data == rhs.data
            && lhs.width == rhs.width
            && lhs.height == rhs.height
            && lhs.captionColor == rhs.captionColor
            && lhs.containerWidth == rhs.containerWidth
            && lhs.isDark == rhs.isDark
            && lhs.bottomPadding == rhs.bottomPadding
            && lhs.contentHoldOffset == rhs.contentHoldOffset
            && lhs.parallax == rhs.parallax
            && lhs.blurRadius == rhs.blurRadius
            && lhs.imageAlpha == rhs.imageAlpha
            && lhs.pullDistance == rhs.pullDistance
            && lhs.pullSafety == rhs.pullSafety
            && lhs.clipExtra == rhs.clipExtra
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.loadHD == rhs.loadHD
    }

    var body: some View {
        Button {
            guard !dragGate.isDragging else { return }
            onTap(video)
        } label: {
            ZStack(alignment: .bottom) {
                posterLayer
                // caption 抽 Equatable：下拉/回弹逐帧
                // 只有 offset 变，Logo/文字/阴影不重排。
                HeroCaptionView(
                    video: video,
                    logoURL: data.logoURL,
                    yearText: data.yearText,
                    tmdbRating: data.tmdbRating,
                    captionColor: captionColor,
                    containerWidth: containerWidth,
                    isDark: isDark,
                    bottomPadding: bottomPadding
                )
                .equatable()
                .offset(y: contentHoldOffset)
                .allowsHitTesting(false)
            }
            .frame(width: width, height: height)
            // 不用整页 drawingGroup：它按盒高栅格化，下拉时
            // 海报上移盖屏顶的部分被纹理边界裁掉露出底色
            // （详情页海报无此层、钉高+上移不露底，同口径）。
            // 海报层已有 compositingGroup，横滑仍是图层平移。
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var posterLayer: some View {
        ZStack {
            // Android 口径：竖屏 Hero 用竖版海报 FULL(original)，横屏才用
            // backdrop w1280；旧版竖屏裁 backdrop 横图必然糊。解码 1600。
            // 图层抽 Equatable：下拉/回弹逐帧只有外层变换变，
            // 图片视图 body 不重算（URL/预取列表不变即跳过）。
            // blur 为 0（停顶横滑常态）时不挂滤镜，避免无谓
            // 离屏滤镜通道；opacity 放在合成组之后走图层
            // alpha，上滑淡出不重栅格蒙版海报。
            Group {
                if blurRadius > 0.05 {
                    posterImage.blur(radius: blurRadius)
                } else {
                    posterImage
                }
            }
            .brightness(0.03)
            .saturation(1.08)
            // 先定框裁剪再挂蒙版（同详情 heroPoster 口径）：
            // 海报图比盒高 80 且上移 40，旧写法蒙版按图高
            // 铺，盒底处海报仍约 15% 不透明被盒底裁切，
            // 就是首页羽化硬边；详情图高等于盒高故无此边。
            // 定框后羽化带 380 在盒内走完，盒底完全透明。
            .frame(width: width, height: height)
            .clipped()
            // 长羽化蒙版：海报细节自盒高约 40–46% 起缓入缓出淡进取色底，
            // 盒底完全透明，下方分区与羽化尾部同色，不露硬边（Android vc117）。
            .mask(HeroCarouselView.featherMask(height: height))
            // 羽化蒙版/模糊先合成一层，之后放大/位移只做图层
            // 变换由 GPU 完成，不逐帧重栅格蒙版海报（回弹卡顿）。
            .compositingGroup()
            .opacity(imageAlpha)
            // Rex 下拉：仅海报放大（顶锚），同时上移 pullDistance
            // 抵消滚动下移，海报顶始终贴屏幕顶不露取色底/雾层；
            // caption/圆点不在此图层，不放大只随滚动下移。
            // 不挂单独动画：pullDistance 即滚动真实位移，松手
            // 随 UIKit 回弹逐帧同步还原；旧版 0.25s easeOut
            // 与回弹曲线不一致，海报先还原露出顶部底色。
            .scaleEffect(reduceMotion ? 1 : 1 + min(pullDistance, 200) / 520,
                         anchor: .top)
            // 多上移 pullSafety 盖上报滞后：海报顶全程在屏幕顶之上，
            // 下拉不露取色带（fit 顶对齐无顶部余量，旧注释口径已失效）。
            .offset(y: -(pullDistance + pullSafety))

            // 顶栏可读性：仅顶部一层极淡暗渐变，不压海报主体。
            // 同长羽化缓动曲线（原单段线性尾端有拐点横线）。
            // 必须与海报图层同变换（顶锚放大 + 上移抵消下拉）：
            // 旧版遮罩静止随页下移，海报却上移盖顶，遮罩上边缘
            // 在屏幕中上部形成灰带硬线横切海报（用户截图）。
            // 同变换后遮罩顶始终贴屏幕顶，无静止硬边。
            HeroCarouselView.topShadeGradient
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

    private var posterImage: some View {
        HeroPosterImageView(url: loadHD ? data.url
                                : data.previewURLs.first,
                            previewURLs: data.previewURLs,
                            width: width, height: height)
        .equatable()
        .offset(y: parallax)
    }
}

/// Hero 圆点（Equatable 隔离）：跟手逐帧选中态不变时
/// 不重建，选中切换动画在内部挂。
private struct HeroDotsView: View, Equatable {
    let totalCount: Int
    let windowCount: Int
    let windowStart: Int
    let selectedIndex: Int
    let color: Color
    let reduceMotion: Bool

    private let slot: CGFloat = 14

    var body: some View {
        // Rex 同款：小圆点、当前白亮略大、靠窗口边缘渐小渐淡，
        // 窗口滚动时整条圆点平滑平移（绝对索引身份，不跳变）。
        HStack(spacing: 0) {
            ForEach(0..<totalCount, id: \.self) { index in
                Circle()
                    .fill(color.opacity(opacity(for: index)))
                    .frame(width: diameter(for: index),
                           height: diameter(for: index))
                    .frame(width: slot, height: 8)
            }
        }
        .offset(x: -CGFloat(windowStart) * slot)
        .frame(width: CGFloat(windowCount) * slot, height: 8,
               alignment: .leading)
        .clipped()
        .animation(reduceMotion ? nil
                   : .spring(response: 0.38, dampingFraction: 0.86),
                   value: windowStart)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25),
                   value: selectedIndex)
        .allowsHitTesting(false)
    }

    private func diameter(for index: Int) -> CGFloat {
        if index == selectedIndex { return 6.5 }
        let pos = index - windowStart
        if (pos == 0 && windowStart > 0)
            || (pos == windowCount - 1
                && windowStart + windowCount < totalCount) {
            return 3
        }
        if pos == 1 || pos == windowCount - 2 { return 4 }
        return abs(index - selectedIndex) == 1 ? 5 : 4.5
    }

    private func opacity(for index: Int) -> Double {
        if index == selectedIndex { return 1 }
        let pos = index - windowStart
        if (pos == 0 && windowStart > 0)
            || (pos == windowCount - 1
                && windowStart + windowCount < totalCount) {
            return 0.22
        }
        return abs(index - selectedIndex) == 1 ? 0.55 : 0.35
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
        CachedAsyncImage(url: url, maxPixelSize: 1280,
                         keepPreviousOnURLChange: true,
                         previewURLs: previewURLs) { image in
            // Rex 口径：海报完整适配（fit 顶对齐），不 fill
            // 撑满高盒过度裁剪（人物头被切）；盒内剩余区域
            // 露整页取色底 + 羽化衔接。
            image.resizable().aspectRatio(contentMode: .fit)
                // 预取/占位图与正式图同羽化：按图片自身高度
                // 底部渐隐，fit 图底不再硬边（外层羽化按盒高，
                // 图底在羽化带上方时盖不住）。
                .mask(LinearGradient(
                    stops: [.init(color: .black, location: 0.55),
                            .init(color: .clear, location: 1)],
                    startPoint: .top, endPoint: .bottom))
        } placeholder: {
            // 无本片缓存图就空着，只露整页取色底，
            // 不放图标不借图，文字信息照常显示本片。
            Color.clear
        }
        .frame(width: width, height: height, alignment: .top)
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


#if os(iOS)
/// 放开原生分页容器裁剪：TabView .page 内部 UIScrollView
/// 及其 cell 默认 clipsToBounds，下拉时海报上移溢出盒顶
/// 被裁露出底色。只关裁剪，不动分页滚动本身。
private struct HeroPagingClipProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }
    func updateUIView(_ view: ProbeView, context: Context) {
        view.unclip()
        DispatchQueue.main.async { [weak view] in view?.unclip() }
    }

    /// 布局时反复放开裁剪：分页 cell 复用/新建后 clipsToBounds
    /// 会被系统重置，只在 make/update 时处理一次不够（真机
    /// 下拉海报整块下移、顶部露底色即此因）。
    final class ProbeView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            unclip()
            DispatchQueue.main.async { [weak self] in self?.unclip() }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            unclip()
        }
        func unclip() {
            // 探针与 TabView 同挂 Hero 盒内：向上找到外层纵滚
            // 为根，再向下找原生分页 scrollView。
            var root: UIView? = self
            var outerScroll: UIScrollView?
            while let parent = root?.superview {
                root = parent
                if let scroll = parent as? UIScrollView {
                    outerScroll = scroll
                    break
                }
            }
            guard let root else { return }
            func findPaging(_ v: UIView) -> UIScrollView? {
                if let sv = v as? UIScrollView, sv.isPagingEnabled { return sv }
                for sub in v.subviews {
                    if let found = findPaging(sub) { return found }
                }
                return nil
            }
            guard let paging = findPaging(root) else { return }
            func walk(_ v: UIView) {
                if v.clipsToBounds { v.clipsToBounds = false }
                if v.layer.masksToBounds { v.layer.masksToBounds = false }
                v.subviews.forEach(walk)
            }
            // 分页子树全放开（cell/hosting 层裁海报上移溢出）。
            walk(paging)
            // 关键差异（对照详情页）：详情海报直挂纵滚，offset
            // 上移只受纵滚 bounds（屏顶）约束；首页海报与纵滚
            // 之间还隔着 TabView 容器等中间层，任一层裁剪都会
            // 把上移盖屏顶的海报切回盒顶、整块看似下移露底。
            // 故分页到外层纵滚（不含）之间的全部祖先一并放开；
            // 纵滚本身 bounds 即屏幕，保留裁剪不露屏外内容。
            var node = paging.superview
            while let current = node, current !== outerScroll {
                if current.clipsToBounds { current.clipsToBounds = false }
                if current.layer.masksToBounds {
                    current.layer.masksToBounds = false
                }
                node = current.superview
            }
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
