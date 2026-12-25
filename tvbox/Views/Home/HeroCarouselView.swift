import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Hero 轮播（对齐 Rex，用户 2026-12-12 视频、2026-12-18
/// iPad 横竖屏截图量测）：iPad 横屏框约屏高 73%、竖屏约
/// 77%（容器高口径 0.76/0.82），横屏取 backdrop、竖屏取
/// poster，均全宽 fill（竖屏居中裁、横屏顶对齐，用户
/// 2026-12-18 看包后定），羽化延展到继续观看卡片区；
/// 横屏信息块左对齐、竖屏居中。手机沿用原高公式。16s 自动无限循环；
/// 切换为层叠滑入——当前页垫底以一半速率视差慢退、进场页压上层跟手滑入覆盖、
/// 松手原生分页物理吸附切张（Noctra 形态，2026-12-25），自动轮播同样滑动过渡（原交叉淡入
/// 太不明显，用户要求改 Rex 同款）；Logo/年份/评分是独立
/// caption 层、压在海报层之上按 dragOffset 全速跟手（连续
/// 横移条），不随海报 0.5 视差被慢慢覆盖（用户 2026-12-24
/// 纠正 Rex/Noctra 形态：海报视差层叠、信息层跟手全速）；
/// 海报两页按进场硬边互裁、羽化区只露单层融合底色
/// （不垫每页取色背板，否则 caption 下方左右底色硬分界，
/// 看起来仍像信息嵌在页内被裁，2026-12-25 录屏），
/// 圆点固定同步选中态，取色底随切张过渡；点击进
/// 搜索页按片名搜索（用户 2026-12-12 纠正：热门推荐条目无详情
/// id，不进详情/跨源兜底，直接取片名聚合搜索）。
/// 海报长羽化淡入取色底，Logo/年份/评分落在羽化带上
/// （iPad 与手机均为 Logo/年份/评分三层；Rex 的「片名」行
/// 可点击看简介、我们无此功能，用户 2026-12-18 定不保留），
/// 圆点恒居中；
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
    @Environment(\.pageIsActive) private var pageIsActive
    @Environment(\.scenePhase) private var scenePhase
    @State private var appeared = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    /// 当前展示下标（分页滑动无限循环，取模回绕，前后页并排渲染）。
    @State private var currentIndex: Int = 0
    /// 跟手/吸附滑动偏移（pt，负为向左推入下一张）。
    @State private var dragOffset: CGFloat = 0
    /// 起滑时 dragOffset 基准（吸附途中抓回时从当时偏移续跟，
    /// pan translation 从 0 起叠加）。
    @State private var dragBaseOffset: CGFloat = 0
    /// 页宽（GeometryReader 实测），吸附目标与阈值都按它算。
    @State private var pageWidth: CGFloat = 0
    /// 吸附代次：快速连滑/中途抓回时作废上一轮的落位结算。
    @State private var settleGeneration: Int = 0
    /// 原生分页器程序化滑动指令（自动轮播）：代次递增触发
    /// HeroNativePager setContentOffset(animated)，步向 ±1。
    @State private var pagerCommandGeneration: Int = 0
    @State private var pagerCommandStep: Int = 0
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
    /// 1/18 步回传（回传触发整首页重算，步数减半
    /// 少抢跟手帧，色阶在深色底上仍不可见），背景层三团径向渐变不逐 pan 事件重栅格，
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

    /// 底部信息块高（手机原口径，用户 2026-12-18 明确
    /// Rex 对齐只改 iPad、手机不变）：Hero 高公式在
    /// 0.58 钳制值上加 178。iPad 框高按容器比例算，
    /// 不用此值。
    static let bottomBlockHeight: CGFloat = 178
    /// caption 本体高（不含底距）：iPad Logo110+8+年份22
    /// +6+评分18=164（无「片名」行，用户 2026-12-18 定：
    /// Rex 该行可点击看简介、我们没有，不保留）；手机
    /// 原样 Logo110+8+年份22+评分11=151。
    static let padCaptionHeight: CGFloat = 164
    static let phoneCaptionHeight: CGFloat = 151

    /// Rex 首页布局（2026-12-18 iPad 横竖屏截图量测）：
    /// 横屏框高约屏高 73%、竖屏约 77%；容器高已扣安全区，
    /// 换算系数 0.76/0.82。横屏信息块左对齐（左缘约屏宽
    /// 1.4%）、Logo 宽约屏宽 29%；竖屏居中、Logo 宽约 36%；
    /// 两边 Logo 顶到框底约 224pt（caption164+底距60；
    /// 去掉「片名」行 26pt 后框高同步减 26，Logo 顶与
    /// 羽化起点的绝对位置不变，评分/圆点/继续观看整体
    /// 上移 26 补位、不留空档），圆点中心距框底约 20pt。
    /// 羽化自 Logo 顶下 36pt 起，终点延展到框下继续观看
    /// 卡片区（竖屏到卡片图中间、横屏到卡片下方片名行
    /// 下沿，用户 2026-12-18 加长：观感上羽化带太窄），
    /// 海报同图延展、无镜像接缝。
    /// 框高另受首屏公式钳制：继续观看相对时间行完整露出。
    /// 手机不参与
    /// 本轮对齐（用户 2026-12-18）：原高公式、居中、
    /// 无片名行、原评分顺序/尺寸、fit 顶对齐、原圆点。
    struct HeroLayout: Equatable {
        var height: CGFloat
        var isPad: Bool
        var isWide: Bool
        var captionLeading: Bool
        var logoMaxWidth: CGFloat
        var captionBottomPadding: CGFloat
        var featherStartOffset: CGFloat
        var dotsBottomPadding: CGFloat
        var captionHeight: CGFloat
        /// iPad 竖屏海报居中裁（横屏顶对齐）；手机恒 false
        /// （原 fit 顶对齐）。
        var posterCenterAligned: Bool
        /// 继续观看卡宽（iPad 竖屏一排 3、横屏一排 4；
        /// 手机原约半屏公式）。
        var continueCardWidth: CGFloat
        /// 羽化终点超出 Hero 框底的延展量（iPad 到继续
        /// 观看卡片区；手机 0，框内走完）。
        var featherExtension: CGFloat
    }

    /// 继续观看卡宽公式（首页 Hero 首屏几何与卡片行共用，
    /// 防两处漂移）：iPad 按边距 16×2 + 间距 12×(n−1)
    /// 整齐排满，竖屏 n=3、横屏 n=4，右缘与左缘同距
    /// 16、无 peek；手机原约半屏公式不变。
    static func continueCardWidth(containerWidth: CGFloat,
                                  isPad: Bool,
                                  isWide: Bool) -> CGFloat {
        guard isPad else {
            return min(260, max(150, (containerWidth - 16 * 2 - 12) / 2))
        }
        let columns: CGFloat = isWide ? 4 : 3
        return (containerWidth - 16 * 2 - 12 * (columns - 1)) / columns
    }

    /// Hero 框底到继续观看卡片图上沿：顶距 4 + 标题行
    /// 约 22 + 间距 8。
    static let belowHeroToCardTop: CGFloat = 34

    /// Hero 框底到继续观看卡片下方片名行下沿：卡片图
    /// 上沿 + 图高（16:9）+ 间距 6 + 片名行约 17。
    /// 横屏羽化终点与首屏时间行公式共用，防两处漂移。
    static func belowHeroToCardTitleBottom(
        cardWidth: CGFloat) -> CGFloat {
        belowHeroToCardTop + cardWidth * 9 / 16 + 6 + 17
    }

    /// Hero 框底到继续观看相对时间行下沿的高度：片名行
    /// 下沿 + 间距 6 + 时间行 18（菜单框高）。
    static func belowHeroToTimeLineBottom(cardWidth: CGFloat) -> CGFloat {
        belowHeroToCardTitleBottom(cardWidth: cardWidth) + 6 + 18
    }

    static func layout(containerWidth: CGFloat,
                       containerHeight: CGFloat) -> HeroLayout {
        #if os(iOS)
        let isPad = min(containerWidth, containerHeight) >= 600
        #else
        let isPad = false
        #endif
        return layout(containerWidth: containerWidth,
                      containerHeight: containerHeight, isPad: isPad)
    }

    static func layout(containerWidth: CGFloat,
                       containerHeight: CGFloat,
                       isPad: Bool) -> HeroLayout {
        let isWide = containerWidth > containerHeight
        let cardWidth = continueCardWidth(
            containerWidth: containerWidth, isPad: isPad, isWide: isWide)
        // iPad 框高在 Rex 比例上减去掉的「片名」行高
        // 26（行高 22+上距 4），占屏比仅降约 2 个百分点，
        // Logo/羽化锚点绝对位置与 Rex 量测一致；再受首屏
        // 公式钳制（用户 2026-12-18：底部露出继续观看
        // 「几分钟前」一行即可）：容器高为屏高扣状态栏+
        // Home 指示条约 45，内容自屏顶起，故时间行下沿
        // 距屏底 = 容器高+45 − 框高 − 框下高度，须 ≥16。
        // 小屏/横屏触发钳制时整体上移，卡片尺寸不变。
        let rexHeight = containerHeight * (isWide ? 0.76 : 0.82) - 26
        let fitHeight = containerHeight + 45
            - belowHeroToTimeLineBottom(cardWidth: cardWidth) - 16
        let height = isPad
            ? min(rexHeight, fitHeight)
            : min(560, max(360, containerHeight * 0.58)) + bottomBlockHeight
        // 羽化延展（用户 2026-12-18 加长）：起始点不变
        // （Logo 顶下 36），竖屏终点到继续观看卡片图
        // 中间（图高 50%），横屏终点到卡片下方片名行
        // 下沿；按卡宽自适应，手机不延展。框高/首屏
        // 时间行公式不动，延展层在分区内容之下后绘，
        // 卡片/片名/时间行可读；上滑变色仍以框高为
        // 口径（scrollTransitionProgress），海报淡出与
        // 底色同进度，带尾无硬边。
        let featherExtension = isPad
            ? (isWide
                ? belowHeroToCardTitleBottom(cardWidth: cardWidth)
                : belowHeroToCardTop + cardWidth * 9 / 16 * 0.50)
            : 0
        // Logo 宽与信息块对齐只在 iPad 分支对齐 Rex；
        // 手机恒屏宽 70%、恒居中（宽窗也不左对齐）。
        let logoMaxWidth = isPad
            ? containerWidth * (isWide ? 0.29 : 0.36)
            : containerWidth * 0.70
        return HeroLayout(
            height: height,
            isPad: isPad,
            isWide: isWide,
            captionLeading: isPad && isWide,
            logoMaxWidth: logoMaxWidth,
            captionBottomPadding: isPad ? 60 : 25,
            featherStartOffset: isPad ? 36 : -55,
            dotsBottomPadding: isPad ? 16 : 10,
            captionHeight: isPad ? padCaptionHeight
                                 : phoneCaptionHeight,
            posterCenterAligned: isPad && !isWide,
            continueCardWidth: cardWidth,
            featherExtension: featherExtension)
    }

    private var layout: HeroLayout {
        Self.layout(containerWidth: containerWidth,
                    containerHeight: containerHeight)
    }
    private var height: CGFloat { layout.height }
    /// 高清图解码上限（长边）：iPad 按屏宽像素取，钳
    /// 1280–2048；手机 1920——w1280 竖海报是 1280×1920，
    /// 旧 1280 长边档把宽压到约 853px，低于手机屏宽
    /// 像素（402pt×3=1206），有缓存也糊。1920 即原图
    /// 长边，不放大、只不压。
    private var decodePixelSize: CGFloat {
        layout.isPad
            ? min(2048, max(1280, containerWidth * displayScale))
            : 1920
    }
    /// TMDB 尺寸档按目标像素宽选（Rex 口径，仅 iPad 用）：
    /// iPad 横竖屏像素宽均超 1280，取 original；手机
    /// 保持原固定 w1280，不走此分档。
    static func imageSizeTier(pixelWidth: CGFloat) -> String {
        switch pixelWidth {
        case ...500: return "w500"
        case ...780: return "w780"
        case ...1280: return "w1280"
        default: return "original"
        }
    }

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
                                         containerWidth: CGFloat = 0,
                                         containerHeight: CGFloat) -> Double {
        let heroPx = layout(containerWidth: containerWidth,
                            containerHeight: containerHeight).height
        guard heroPx > 0, containerHeight > 0 else { return 0 }
        let endScroll = max(heroPx * 0.95 - containerHeight / 12, heroPx * 0.4)
        let t = min(max(Double(scrollOffset / endScroll), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private var transitionProgress: Double {
        Self.scrollTransitionProgress(scrollOffset: scrollOffset,
                                      containerWidth: containerWidth,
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
    static func homeTextSwitchOffset(containerWidth: CGFloat = 0,
                                     containerHeight: CGFloat,
                                     screenHeight: CGFloat) -> CGFloat {
        let heroPx = layout(containerWidth: containerWidth,
                            containerHeight: containerHeight).height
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
            // 0.8px）；caption 独立层全速跟手（见下），
            // 圆点/下方内容不动，整页底色随滑动进度在两页取色
            // 间连续插值。
            // 原生分页器 + 三页层叠（用户 2026-12-24 拍板
            // 对齐 Rex、2026-12-25 换 Noctra 原生分页物理，
            // 推翻 TabView .page 整页推挤）：只渲染当前
            // ±1 三页，当前页垫底 dragOffset×0.5 视差慢退，
            // 进场页静止落位、裁切随硬边扩张揭露覆盖，另一邻页
            // 停屏外；松手系统分页吸附，底色跟手插值
            // （reportBlendedColor）。页身份按片 id，落位轮换
            // 不重建图层（见 RenderedPage）。
            ZStack {
                // 海报层：当前页 0.5 视差慢退、进场页静止
                // 裁切揭露覆盖（pageOffset 恒 0）。两页按进场硬边
                // 互裁（pageVisibleRect）：当前页只露硬边
                // 一侧、进场页只露另一侧，海报羽化底部
                // alpha 渐隐处只露首页单层融合底色，不再
                // 垫每页不透明取色背板——背板会让 caption
                // 下方左右底色在硬边处分界，信息层虽已
                // 独立全速，观感仍像嵌在页内被裁
                // （2026-12-25 录屏逐帧）。互裁后旧海报
                // 不会从进场页羽化区透出，底色随进度
                // 连续融合（reportBlendedColor）。
                ForEach(renderedPagesCache.isEmpty
                        ? makeRenderedPages() : renderedPagesCache) { page in
                    let pageWidth: CGFloat = geometry.size.width
                    let visible = Self.pageVisibleRect(
                        relative: page.relative,
                        dragOffset: dragOffset,
                        pageWidth: pageWidth)
                    let posterBottomPadding: CGFloat =
                        videos.count > 1
                        ? layout.captionBottomPadding : 10
                    let poster = HeroPageView(
                        video: page.video,
                        data: pageData(for: page.video),
                        width: pageWidth,
                        height: height,
                        bottomPadding: posterBottomPadding,
                        layout: layout,
                        decodePixelSize: decodePixelSize,
                        parallax: parallax,
                        blurRadius: blurRadius,
                        imageAlpha: imageAlpha,
                        pullDistance: pullDistance,
                        pullSafety: pullSafety,
                        clipExtra: clipExtra,
                        reduceMotion: reduceMotion,
                        dragGate: dragGate,
                        loadHD: true,
                        onTap: onTap
                    )
                    let isCurrentOrIdle: Bool =
                        page.relative == 0 || dragOffset == 0
                    let isEnteringSide: Bool =
                        (dragOffset < 0) == (page.relative > 0)
                    let posterOpacity: Double =
                        (isCurrentOrIdle || isEnteringSide) ? 1 : 0
                    let layeredHeight: CGFloat =
                        height + clipExtra + layout.featherExtension
                    let layeredSize = CGSize(
                        width: pageWidth, height: layeredHeight)
                    let pageTranslation = CGPoint(
                        x: Self.pageOffset(
                            relative: page.relative,
                            dragOffset: dragOffset,
                            pageWidth: pageWidth),
                        y: 0)
                    let pageClipRect = CGRect(
                        x: visible.x, y: 0,
                        width: visible.width,
                        height: layeredHeight)
                    let pageZIndex: Double = Self.pageZIndex(
                        relative: page.relative,
                        dragOffset: dragOffset)
                    let pageHitTesting: Bool = page.relative == 0
                    #if os(iOS)
                    // 图层平移下沉：页内容托管在 UIKit 层里，
                    // 跟手逐帧只改 layer transform + mask
                    // frame（进场页 transform 恒 0、只扩 mask
                    // 揭露），不走 SwiftUI clip/offset diff 与
                    // 蒙版重栅格；内容输入不变不重设 rootView。
                    HeroLayeredView(
                        content: poster,
                        size: layeredSize,
                        contentHeight: height,
                        topInset: clipExtra,
                        translation: pageTranslation,
                        clipRect: pageClipRect,
                        alpha: posterOpacity)
                    .frame(width: pageWidth, height: height)
                    #else
                    poster
                    .equatable()
                    .clipShape(HeroPageVisibleClip(
                        x: visible.x, width: visible.width,
                        topExtra: clipExtra,
                        bottomExtra: layout.featherExtension))
                    .offset(x: pageTranslation.x)
                    .opacity(posterOpacity)
                    #endif
                    .zIndex(pageZIndex)
                    // 只有当前页可点（进场页覆盖途中点按由
                    // 分页器的 tap 转发当前片，见下）。
                    .allowsHitTesting(pageHitTesting)
                }
                // caption 独立层（Logo/年份/评分）：压在海报
                // 层之上，按 dragOffset 全速跟手横移（连续
                // 条：当前 caption 移 dragOffset、邻页在
                // ±页宽+dragOffset），不随海报视差、也不被
                // 进场海报硬边裁切覆盖——Rex/Noctra 形态
                // （用户 2026-12-24 纠正）。相邻 caption 中心
                // 距恒一页宽、Logo 宽上限 70% 页宽，两 Logo
                // 永不交叉，旧/新 Logo 边缘恒距进场海报硬边
                // 15% 页宽（2026-12-25 双视频逐帧对照：Rex
                // 靠不透明 caption 底硬边盖旧 caption，我们
                // 几何自清、透明层等效，不加底板改静止观感）。
                // 吸附/自动轮播同走 dragOffset 动画，落位与
                // 海报层同帧提交下标、无跳变。
                ForEach(renderedPagesCache.isEmpty
                        ? makeRenderedPages() : renderedPagesCache,
                        id: \.captionID) { page in
                    let data = pageData(for: page.video)
                    let caption = HeroCaptionView(
                        video: page.video,
                        logoURL: data.logoURL,
                        yearText: data.yearText,
                        tmdbRating: data.tmdbRating,
                        captionColor: captionColor,
                        layout: layout,
                        isDark: colorScheme == .dark,
                        bottomPadding: videos.count > 1
                            ? layout.captionBottomPadding : 10
                    )
                    let captionOpacity: Double =
                        page.relative == 0 || dragOffset == 0
                        || (dragOffset < 0) == (page.relative > 0)
                        ? 1 : 0
                    #if os(iOS)
                    // caption 同样下沉图层平移：全速跟手只改
                    // layer transform，Logo 阴影/文字栅格一次
                    // 后整层平移，不逐帧重排重栅格。
                    HeroLayeredView(
                        content: caption,
                        size: CGSize(
                            width: geometry.size.width,
                            height: height + clipExtra
                                + layout.featherExtension),
                        contentHeight: height,
                        topInset: clipExtra,
                        translation: CGPoint(
                            x: Self.captionOffset(
                                relative: page.relative,
                                dragOffset: dragOffset,
                                pageWidth: geometry.size.width),
                            y: contentHoldOffset),
                        clipRect: CGRect(
                            x: 0, y: 0,
                            width: geometry.size.width,
                            height: height + clipExtra
                                + layout.featherExtension),
                        alpha: captionOpacity,
                        bottomAligned: true)
                    .frame(width: geometry.size.width, height: height)
                    #else
                    caption
                    .equatable()
                    .compositingGroup()
                    .frame(width: geometry.size.width,
                           height: height, alignment: .bottom)
                    .offset(x: Self.captionOffset(
                        relative: page.relative,
                        dragOffset: dragOffset,
                        pageWidth: geometry.size.width),
                        y: contentHoldOffset)
                    .opacity(captionOpacity)
                    #endif
                    .zIndex(10 + Self.pageZIndex(
                        relative: page.relative,
                        dragOffset: dragOffset))
                    .allowsHitTesting(false)
                }
            }
            .frame(width: geometry.size.width, height: height)
            #if os(iOS)
            // 原生分页器覆盖 Hero 盒（Noctra 形态自写等效，
            // 2026-12-25 拆包实证其 HeroNativePager 为
            // UIScrollView pagingEnabled + delegate 逐帧改
            // 图层）：透明三页宽 paging scroll view 只作
            // 手势/物理层——跟手、惯性、吸附全是系统分页
            // 物理，不再自研 pan + 吸附动画；contentOffset
            // 映射 dragOffset 驱动既有揭露几何（海报静止
            // 裁切揭露、旧页 0.5 视差、caption 全速、底色
            // 融合），落位提交下标后无动画回中页。纵滑由
            // 正交嵌套滚动仲裁让给外层纵滚；tap 转发当前
            // 片进搜索（覆盖层挡住页内 Button）。
            .overlay {
                if videos.count > 1 {
                    HeroNativePager(
                        commandGeneration: pagerCommandGeneration,
                        commandStep: pagerCommandStep,
                        onDragBegan: { handlePagerBegan() },
                        onOffsetChanged: { handlePagerOffset($0) },
                        onDragEnded: { handlePagerEnded(
                            willDecelerate: $0) },
                        onSettled: { handlePagerSettled(step: $0) },
                        onTap: {
                            guard !dragGate.isDragging,
                                  let video = currentVideo else { return }
                            onTap(video)
                        })
                }
            }
            #else
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { handleDragChanged($0.translation.width) }
                    .onEnded {
                        handleDragEnded(
                            translationX: $0.translation.width,
                            velocityX: $0.predictedEndTranslation.width
                                - $0.translation.width)
                    })
            #endif
            .clipShape(TopExtendedClip(extra: clipExtra,
                                       bottomExtra: layout.featherExtension))
            .contentShape(Rectangle())
            .onAppear { pageWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { _, width in pageWidth = width }
        }
        .frame(height: height)
        .clipShape(TopExtendedClip(extra: clipExtra,
                                       bottomExtra: layout.featherExtension))
        .overlay(alignment: .bottom) {
            if videos.count > 1 {
                // iPad Rex 圆点：10 个等大圆点直径 5、圆心距
                // 约 14，选中纯色、未选 35% 透明；手机保持
                // 原圆点（选中放大、边缘渐小渐淡）。固定不动，
                // 选中态随滑动同步。Equatable 隔离：跟手逐帧
                // 选中态不变时不重建。
                HeroDotsView(totalCount: videos.count,
                             windowCount: indicatorCount,
                             windowStart: indicatorWindowStart,
                             selectedIndex: displayIndex,
                             color: captionColor,
                             isPad: layout.isPad,
                             reduceMotion: reduceMotion)
                .equatable()
                .padding(.bottom, layout.dotsBottomPadding)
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
            dragBaseOffset = 0
            // 分页器无动画回中页，与 dragOffset 归零同帧。
            pagerCommandStep = 0
            pagerCommandGeneration += 1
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
            // 不写崩溃面包屑：16 秒自动轮播一条，48 条环形
            // 约 13 分钟就把启动/回前台等关键阶段冲掉
            // （2026-12-19 两次 SIGABRT 定位时上次会话阶段
            // 只剩 Hero 滑动）。Hero 状态诊断 [海报] 段已有。
            seedTmdbFromDisk()
            refreshPageData()
            applyPendingTmdb()
            loadTmdb(deferred: true)
            scheduleNeighborColorPrecompute(delay: 0.7)
            reportHeroDiagnostic()
        }
        .onChange(of: tmdbCache) { _, _ in refreshPageData() }
        // 后台补到 logo 回刷对应页（旧版非 posterOnly
        // 不重拉，补到的 logo 要退出重进才显）。
        .onReceive(NotificationCenter.default
            .publisher(for: .tmdbLogoUpdated)
            .receive(on: DispatchQueue.main)) { note in
            guard let key = note.userInfo?["cacheKey"] as? String,
                  let updated = note.userInfo?["match"] as? TmdbMatch
            else { return }
            for video in videos
            where TmdbService.cacheKey(name: video.name,
                                       year: video.year,
                                       altName: video.en) == key {
                if var current = tmdbCache[video.resourceID],
                   current.id == updated.id,
                   current.mediaType == updated.mediaType {
                    // 整组选图回刷：logo 与高清海报/背景一起换，
                    // 不只补 logo（旧海报组刷新后仍显低清）。
                    current.logoPath = updated.logoPath
                    current.logoCheckedAt = updated.logoCheckedAt
                    current.posterPaths = updated.posterPaths
                    current.textlessPosterPaths =
                        updated.textlessPosterPaths
                    current.backdropPath = updated.backdropPath
                    current.backdropPaths = updated.backdropPaths
                    tmdbCache[video.resourceID] = current
                } else if tmdbCache[video.resourceID] == nil {
                    tmdbCache[video.resourceID] = updated
                }
            }
            refreshPageData()
            prefetchNeighborImages()
        }
        .onChange(of: containerWidth) { _, _ in refreshPageData() }
        .onChange(of: containerHeight) { _, _ in refreshPageData() }
        .onChange(of: displayScale) { _, _ in refreshPageData() }
        .onChange(of: [homeCoverStyle, posterStyle]) { _, _ in refreshPageData() }
        .task { loadTmdb() }
        // 16s 自动轮播（滑动过渡同手动）；切张/松手都重启计时。
        // Reduce Motion 不自动播。
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
        // 轮播仅首页显示时运行：进详情/弹窗/切 Tab/后台
        // 计时任务随门控取消，回首页重新计 16 秒。
        .task(id: "\(currentIndex)-\(dragEndCount)-\(pageIsActive)-\(appeared)-\(scenePhase == .active)") {
            guard videos.count > 1, !reduceMotion,
                  pageIsActive, appeared,
                  scenePhase == .active else { return }
            try? await Task.sleep(nanoseconds: 16_000_000_000)
            guard !Task.isCancelled, !isDragging,
                  pageIsActive, appeared,
                  scenePhase == .active else { return }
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
        /// caption 独立层身份（与海报层同 ZStack 不撞 id）。
        var captionID: String { "caption|" + id }
        /// 层叠偏移：当前页 dragOffset×0.5 视差慢退，进场页
        /// 静止落位靠裁切揭露（offset 恒 0）。
        var offset: CGFloat = 0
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



    /// 层叠偏移：当前页 dragOffset×0.5 视差慢退；进场页
    /// 本体静止在落位坐标（offset 恒 0），只靠可见裁切段
    /// 随硬边扩张揭露覆盖——不是整页自屏外移进来
    /// （用户 2026-12-25 纠正：进场海报应覆盖揭露，
    /// 内容不动、硬边走）。另一邻页同样静止垫底，
    /// 靠裁切宽 0 + 透明化隐藏。
    static func pageOffset(relative: Int, dragOffset: CGFloat,
                           pageWidth: CGFloat) -> CGFloat {
        guard pageWidth > 0, relative == 0 else { return 0 }
        let drag = min(max(dragOffset, -pageWidth), pageWidth)
        return drag * 0.5
    }

    /// 海报页在自身坐标系内的可见横段：当前页与进场页
    /// 按进场硬边互裁。左滑硬边在屏 x=页宽+dragOffset，
    /// 当前页（offset=dragOffset/2）只露硬边左侧；进场页
    /// 本体静止在落位坐标，只露硬边右侧那段（x=硬边、
    /// 宽=已揭露量），揭露的是它最终位置的对应部分，
    /// 不是整页移入时先露左缘。右滑镜像。羽化区因此只
    /// 露单层融合底色，不靠每页取色背板遮旧页，也不在
    /// caption 下方留下左右底色硬分界。非进场邻页宽 0。
    static func pageVisibleRect(relative: Int,
                                dragOffset: CGFloat,
                                pageWidth: CGFloat)
        -> (x: CGFloat, width: CGFloat) {
        guard pageWidth > 0 else { return (0, 0) }
        let drag = min(max(dragOffset, -pageWidth), pageWidth)
        if drag < 0 {
            switch relative {
            case 0: return (-drag / 2, pageWidth + drag)
            case 1: return (pageWidth + drag, -drag)
            default: return (0, 0)
            }
        }
        if drag > 0 {
            switch relative {
            case 0: return (drag / 2, pageWidth - drag)
            case -1: return (0, drag)
            default: return (0, 0)
            }
        }
        return relative == 0 ? (0, pageWidth) : (0, 0)
    }

    /// caption 独立层偏移：全速跟手连续横移条，当前
    /// caption 移 dragOffset、邻页停 ±页宽+dragOffset，
    /// 与海报 0.5 视差脱钩（Rex/Noctra 形态，用户
    /// 2026-12-24 纠正）。
    static func captionOffset(relative: Int, dragOffset: CGFloat,
                              pageWidth: CGFloat) -> CGFloat {
        guard pageWidth > 0 else { return 0 }
        let drag = min(max(dragOffset, -pageWidth), pageWidth)
        return CGFloat(relative) * pageWidth + drag
    }

    /// 层叠序：进场页压上层覆盖当前页，另一邻页垫底。
    static func pageZIndex(relative: Int,
                           dragOffset: CGFloat) -> Double {
        if relative == 0 { return 0 }
        let incoming = dragOffset < 0 ? 1 : -1
        return relative == incoming ? 1 : -1
    }

    /// 松手吸附判定（macOS DragGesture 路径）：位移过半
    /// 切张；未过半但甩动速度够快且已拖出一段也切张；
    /// 其余弹回。返回 +1 下一张 / -1 上一张 / 0 弹回。
    /// iOS 走原生分页物理，不用此判定。
    static func settleStep(dragOffset: CGFloat, velocityX: CGFloat,
                           pageWidth: CGFloat) -> Int {
        guard pageWidth > 0 else { return 0 }
        if dragOffset < -pageWidth / 2 { return 1 }
        if dragOffset > pageWidth / 2 { return -1 }
        if velocityX < -500, dragOffset < -40 { return 1 }
        if velocityX > 500, dragOffset > 40 { return -1 }
        return 0
    }

    /// 原生分页器 offset → dragOffset 映射：分页器三页宽、
    /// 静止在中页（offset=页宽），左滑到右页（offset=2页宽）
    /// 为下一张 dragOffset=-页宽，右滑到左页为上一张
    /// +页宽；边缘回弹超出部分钳一页宽，几何不越界。
    static func pagerDragOffset(contentOffsetX: CGFloat,
                                pageWidth: CGFloat) -> CGFloat {
        guard pageWidth > 0 else { return 0 }
        return min(max(pageWidth - contentOffsetX, -pageWidth),
                   pageWidth)
    }

    /// 原生分页落位步向：offset 四舍五入到最近页相对中页
    /// 的步数，钳 ±1（分页物理保证只落相邻页或弹回中页）。
    static func pagerSettleStep(contentOffsetX: CGFloat,
                                pageWidth: CGFloat) -> Int {
        guard pageWidth > 0 else { return 0 }
        let step = ((contentOffsetX - pageWidth) / pageWidth)
            .rounded()
        return min(max(Int(step), -1), 1)
    }

    /// 原生分页起滑（手动拖动或抓回自动轮播途中）：
    /// 作废上一轮落位/延后任务，标记滑动中停雾气漂移，
    /// TMDB/预取/取色排期延后不抢帧（同旧 pan 起滑口径）。
    private func handlePagerBegan() {
        guard videos.count > 1 else { return }
        settleGeneration += 1
        deferredLoadGeneration += 1
        colorPrecomputeGeneration += 1
        isSettling = false
        if !isDragging {
            setDragging(true)
            onSlideStateChange(true)
        }
    }

    /// 原生分页逐帧 offset（跟手/减速/自动轮播动画同路）：
    /// 只写 dragOffset 驱动图层揭露几何 + 底色跟手插值，
    /// 页内容 Equatable 不重设、图层只改 transform/mask。
    private func handlePagerOffset(_ offset: CGFloat) {
        guard videos.count > 1, pageWidth > 0,
              isDragging || isSettling else { return }
        let clamped = min(max(offset, -pageWidth), pageWidth)
        guard clamped != dragOffset else { return }
        dragOffset = clamped
        reportBlendedColor()
    }

    /// 松手：还会减速吸附则标记 settling 等落位回调；
    /// 不减速（已停在页边界）分页器直接回调落位。
    private func handlePagerEnded(willDecelerate: Bool) {
        if willDecelerate { isSettling = true }
    }

    /// 原生分页落位（减速结束/松手即停/自动轮播动画结束）：
    /// 提交下标、偏移归零（进场页已整页揭露、与新当前页
    /// 同位无跳变），分页器随后无动画回中页；弹回则收尾
    /// 延后任务并重启轮播计时（同旧 settle 落位口径）。
    private func handlePagerSettled(step: Int) {
        guard videos.count > 1 else { return }
        isSettling = false
        setDragging(false)
        onSlideStateChange(false)
        lastBlendedColorStep = ""
        if step != 0 {
            currentIndex = (currentIndex + step + videos.count)
                % videos.count
            refreshRenderedPages()
            dragOffset = 0
            dragBaseOffset = 0
            // onChange currentIndex 收尾：loadTmdb 延后、
            // 挂起应用、取色排期、dragEndCount 重启计时。
        } else {
            dragOffset = 0
            dragBaseOffset = 0
            reportColor()
            dragEndCount += 1
            applyPendingTmdb()
            loadTmdb(deferred: true)
            scheduleNeighborColorPrecompute(delay: 0.7)
        }
    }

    /// 跟手横滑（macOS DragGesture 逐帧回调，translation
    /// 已扣判定前位移）：偏移钳一页宽，底色跟手插值，
    /// TMDB/预取/取色排期全部延后不抢帧。
    private func handleDragChanged(_ translationX: CGFloat) {
        guard videos.count > 1, pageWidth > 0 else { return }
        if !isDragging {
            // 吸附/自动轮播途中抓回：作废上一轮落位结算，
            // 从当前偏移续跟（不跳变回当前页）。
            settleGeneration += 1
            deferredLoadGeneration += 1
            colorPrecomputeGeneration += 1
            dragBaseOffset = dragOffset
            isSettling = false
            setDragging(true)
            onSlideStateChange(true)
        }
        dragOffset = min(max(dragBaseOffset + translationX,
                             -pageWidth), pageWidth)
        reportBlendedColor()
    }

    /// 松手吸附：按位移/速度定切张或弹回，动画把
    /// dragOffset 推到目标（∓页宽/0），底色同长过渡到
    /// 目标色；落位后提交下标、偏移归零（进场页已整页
    /// 揭露、与新当前页同位，无跳变）。
    private func handleDragEnded(translationX: CGFloat,
                                 velocityX: CGFloat) {
        guard isDragging, videos.count > 1, pageWidth > 0 else {
            handleDragCancelled()
            return
        }
        let step = Self.settleStep(dragOffset: dragOffset,
                                   velocityX: velocityX,
                                   pageWidth: pageWidth)
        let target: CGFloat = step == 0 ? 0
            : (step > 0 ? -pageWidth : pageWidth)
        let distance = abs(target - dragOffset)
        // 吸附时长按松手速度：快甩不再用固定速率拖尾
        // （原生分页按初速减速），慢拖弹回保持原口径。
        let speed = max(Double(abs(velocityX)), 1400)
        let duration = min(max(Double(distance) / speed, 0.16), 0.45)
        settle(step: step, target: target, duration: duration,
               curve: .easeOut(duration: duration))
    }

    /// 手势取消（纵滑判定/系统打断）：未真正横滑直接收尾，
    /// 已横滑则按弹回处理，不留半截偏移。
    private func handleDragCancelled() {
        guard isDragging else { return }
        if dragOffset == 0 {
            setDragging(false)
            onSlideStateChange(false)
            dragEndCount += 1
            return
        }
        let duration = min(max(Double(abs(dragOffset)) / 1400,
                               0.18), 0.45)
        settle(step: 0, target: 0, duration: duration,
               curve: .easeOut(duration: duration))
    }

    /// 吸附/自动轮播共用落位：动画推 dragOffset，代次
    /// 守卫防中途抓回后旧结算误提交；落位提交下标并
    /// 同步刷新三页（防一帧空白），其余收尾（TMDB 挂起
    /// 应用、延后预取、邻页取色、计时重启）走 onChange
    /// currentIndex 或弹回分支。
    private func settle(step: Int, target: CGFloat,
                        duration: Double, curve: Animation) {
        settleGeneration += 1
        let generation = settleGeneration
        isSettling = true
        if step != 0 {
            let next = (currentIndex + step + videos.count)
                % videos.count
            reportColor(for: next, animationDuration: duration)
        } else {
            reportColor(for: currentIndex,
                        animationDuration: duration)
        }
        lastBlendedColorStep = ""
        withAnimation(curve) {
            dragOffset = target
        }
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(duration * 1_000_000_000))
            guard settleGeneration == generation else { return }
            isSettling = false
            setDragging(false)
            onSlideStateChange(false)
            if step != 0 {
                currentIndex = (currentIndex + step + videos.count)
                    % videos.count
                refreshRenderedPages()
                dragOffset = 0
                dragBaseOffset = 0
                // onChange currentIndex 收尾：loadTmdb 延后、
                // 挂起应用、取色排期、dragEndCount 重启计时。
            } else {
                dragOffset = 0
                dragBaseOffset = 0
                dragEndCount += 1
                applyPendingTmdb()
                loadTmdb(deferred: true)
                scheduleNeighborColorPrecompute(delay: 0.7)
            }
        }
    }

    /// 自动轮播：同手动层叠滑动（进场页揭露覆盖、当前页
    /// 0.5 视差、底色同长过渡），不再整页推挤。
    private func slide(by step: Int, duration: Double) {
        guard videos.count > 1, pageWidth > 0, !isDragging else {
            return
        }
        if reduceMotion {
            currentIndex = (currentIndex + step + videos.count)
                % videos.count
            refreshRenderedPages()
            reportColor()
            return
        }
        setDragging(true)
        onSlideStateChange(true)
        #if os(iOS)
        // 自动轮播同走原生分页物理：指令分页器动画滑到
        // 相邻页，offset 逐帧驱动揭露几何，动画结束回调
        // 落位提交（途中抓回由 willBeginDragging 接管）。
        isSettling = true
        pagerCommandStep = step
        pagerCommandGeneration += 1
        #else
        settle(step: step,
               target: step > 0 ? -pageWidth : pageWidth,
               duration: duration,
               curve: .easeInOut(duration: duration))
        #endif
    }

    /// Hero 图源（Rex 取图口径，2026-12-18 截图实证）：
    /// iPad 横屏取 TMDB backdrop、竖屏取 poster，优先于
    /// 首页封面样式设置；手机按封面样式（海报/横向背景图），
    /// 宽窗（mac/分屏横）取 backdrop。尺寸档 iPad 按屏宽
    /// 像素选（取 original），手机保持原固定 w1280。
    /// 无 TMDB 回退站点图，绝不借邻片图。
    private func heroImageURL(_ video: Movie.Video, width: CGFloat) -> URL? {
        let match = tmdbCache[video.resourceID]
        let size = layout.isPad
            ? Self.imageSizeTier(pixelWidth: width * displayScale)
            : "w1280"
        let poster = match?.selectedPosterURL(name: video.name, size: size)
        let backdrop = match?.backdropURL(size: size)
        let site = URL.posterURL(from: video.pic)
        if layout.isPad {
            return layout.isWide ? backdrop ?? poster ?? site
                                 : poster ?? backdrop ?? site
        }
        if width >= 700 || TmdbSettings.homeCoverStyle == 1 {
            return backdrop ?? poster ?? site
        }
        return poster ?? backdrop ?? site
    }

    /// 本片预取图候选：iPad 与正式图同图种的低清档优先
    /// （横屏 backdrop w780、竖屏 poster w780/w500），
    /// 再站点图、另一图种；手机保持原 poster 优先顺序。
    /// 高清未就绪时先出已缓存的本片预取图垫底，没有就
    /// 空着（绝不借上一张/邻片的图冒充当前片）。
    private func heroPreviewURLs(_ video: Movie.Video) -> [URL] {
        let match = tmdbCache[video.resourceID]
        let poster = match?.selectedPosterURL(name: video.name, size: "w780")
        let backdrop = match?.backdropURL(size: "w780")
        let site = URL.posterURL(from: video.pic)
        if layout.isPad && layout.isWide {
            return [backdrop, poster, site].compactMap { $0 }
        }
        return [poster,
                match?.selectedPosterURL(name: video.name, size: "w500"),
                site, backdrop].compactMap { $0 }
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

    /// 羽化带分段蒙版（详情 iPad 竖屏延展段用）：羽化带自
    /// startY 起、长 bandLength，可跨出本框底边；本框在带内
    /// 的位置由 offsetY（本框顶在整带坐标中的 y）决定，框内
    /// 逐点按同长羽化曲线算不透明度，框底不强制归零——主框
    /// 与延展条拼起来是一条连续羽化带。exponent 为 nil 时
    /// 线性淡出（内层蒙版口径），否则 smoothstep^exponent。
    static func featherSegmentMask(startY: CGFloat,
                                   bandLength: CGFloat,
                                   frameHeight: CGFloat,
                                   offsetY: CGFloat = 0,
                                   exponent: Double? = 1.5) -> LinearGradient {
        let samples = 24
        var stops: [Gradient.Stop] = []
        for index in 0...samples {
            let position = CGFloat(index) / CGFloat(samples)
            let y = offsetY + frameHeight * position
            let t = min(max((y - startY) / max(bandLength, 1), 0), 1)
            let cover: Double
            if let exponent {
                let tt = min(Double(t) / 0.96, 1)
                let smooth = tt * tt * (3 - 2 * tt)
                cover = pow(smooth, exponent)
            } else {
                cover = Double(t)
            }
            stops.append(Gradient.Stop(color: .white.opacity(1 - cover),
                                       location: position))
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
        for url in urls { keepKeys.insert(url.absoluteString + "|\(decodePixelSize)") }
        for url in previewURLs { keepKeys.insert(url.absoluteString + "|540") }
        for url in logoURLs { keepKeys.insert(url.absoluteString + "|800") }
        ImageLoader.shared.cancelQueuedPrefetches(group: "hero-neighbor",
                                                  keeping: keepKeys)
        ImageLoader.shared.prefetch(urls: urls, maxPixelSize: decodePixelSize,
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
                    name: video.name, year: video.year,
                    altName: video.en) else { continue }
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
            // 后台补 detail（其本身同步命中不发 API 请求）；
            // 全量结果 logo 为 nil 且负缓存过期时同样要走，
            // 触发后台补拉 logo（补到经通知回刷本页）。
            let cachedMatch = tmdbCache[video.resourceID]
            // 无匹配/快速结果/无字组缺失（旧选图）/当前邻页
            // logo 为 nil 都要走 matchPoster 触发后台刷新；
            // logo 强刷在 service 内本会话只发一次请求。
            let needsRefresh = cachedMatch == nil
                || cachedMatch?.isPosterOnly == true
                || cachedMatch?.textlessPosterPaths == nil
                || (priority >= .neighbor
                    && cachedMatch?.logoPath == nil)
                || (cachedMatch.map {
                    TmdbService.logoNegativeExpired($0)
                } ?? false)
            guard needsRefresh,
                  pendingTmdbCache[video.resourceID] == nil else { continue }
            Task { @MainActor in
                guard let match = await TmdbService.shared.matchPoster(
                    name: video.name, year: video.year,
                    altName: video.en, priority: priority) else {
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
                .cachedImage(url: data.url, maxPixelSize: decodePixelSize) != nil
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
                   url: url, maxPixelSize: decodePixelSize) == nil {
                ImageLoader.shared.prefetch(
                    urls: [url], maxPixelSize: decodePixelSize,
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

    /// 回传取色：缓存存未提亮派生色，回传时手机/iPad
    /// 统一向白混合 5% 稍提亮（用户 2026-12-18 定，
    /// 与详情同口径，避免缓存与显示口径不一致）。
    private func reportedTint(_ color: Color) -> Color {
        Self.brightenedTint(
            color, fraction: Self.tintBrightenFraction)
    }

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
        let progress = (rawProgress * 18).rounded() / 18
        let stepKey = "\(incoming)|\(Int(progress * 18))"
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
        onColorChange(reportedTint(AnimatedMistBackground.blend(
            base, to ?? base, fraction: from == nil ? 0 : progress)), 0)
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
            onColorChange(reportedTint(cached), animationDuration)
            return
        }
        // 未预计算到：只在从未回传过时垫种子色，之后保持
        // 上一张取色等新色算好再切——旧实现每到一张未缓存
        // 页先闪种子红（整页背景动画+首页整树重绘）、算好
        // 再切一次，滑动过半时两次打断跟手帧。
        if !hasReportedColor {
            hasReportedColor = true
            onColorChange(reportedTint(
                Self.backdropTint(of: AppTheme.primary)),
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
        if isDragging, !isSettling {
            // 跟手途中补算到达：按当时进度插值续报，不跳变。
            // 吸附途中底色已带动画过渡到目标色，不再插值打断。
            reportBlendedColor()
        } else if displayIndex == reportIndex {
            hasReportedColor = true
            onColorChange(reportedTint(color), 0.42)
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
    /// 首页/详情取色底提亮量：手机/iPad 统一派生取色
    /// 向白混合 5%（用户 2026-12-18 定，只提亮一点点）。
    /// 首页缓存存未提亮派生色、回传时套用，详情派生时
    /// 套用，两处共用此常量保证同口径。
    static let tintBrightenFraction: Double = 0.05

    static func backdropTint(of color: Color,
                             brightenFraction: Double = 0) -> Color {
        let (r, g, b) = AnimatedMistBackground.components(of: color)
        return backdropTint(red: r, green: g, blue: b,
                            brightenFraction: brightenFraction)
    }

    static func backdropTint(red r: Double, green g: Double, blue b: Double,
                             brightenFraction: Double = 0) -> Color {
        let rgb = backdropTintRGB(red: r, green: g, blue: b,
                                  brightenFraction: brightenFraction)
        return Color(.sRGB, red: rgb.0, green: rgb.1, blue: rgb.2, opacity: 1)
    }

    /// 已派生取色向白混合提亮（首页缓存存未提亮底色，
    /// 回传时手机/iPad 统一提亮）。
    static func brightenedTint(_ color: Color,
                               fraction: Double) -> Color {
        guard fraction > 0 else { return color }
        let (r, g, b) = AnimatedMistBackground.components(of: color)
        let t = min(max(fraction, 0), 1)
        return Color(.sRGB,
                     red: r + (1 - r) * t,
                     green: g + (1 - g) * t,
                     blue: b + (1 - b) * t,
                     opacity: 1)
    }

    /// backdropTint 的 RGB 核心：取色在后台线程算时只回传
    /// 数值，Color 在主线程构造。brightenFraction 在派生
    /// 取色后向白混合（显示口径手机/iPad 统一 0.05；
    /// 默认 0 为未提亮派生色，供首页缓存存储）。
    static func backdropTintRGB(red r: Double, green g: Double,
                                blue b: Double,
                                brightenFraction: Double = 0)
        -> (Double, Double, Double) {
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
        let t = min(max(brightenFraction, 0), 1)
        return ((rr + m) + (1 - (rr + m)) * t,
                (gg + m) + (1 - (gg + m)) * t,
                (bb + m) + (1 - (bb + m)) * t)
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

/// Hero 海报单页（整页 Equatable 隔离）：只有海报+羽化+
/// 暗渐变，caption 已拆独立层全速跟手（见 body caption
/// 层），外层按进场硬边互裁。横滑跟手逐帧只有外层
/// offset 变，输入不变即整页跳过 body 重算与 diff，滑动
/// 只剩图层平移合成；纵滚时 parallax/blur/alpha/pull
/// 变化才重算（与旧实现同口径）。onTap 闭包与闸门不
/// 参与相等比较。bottomPadding 只供羽化起点定位
/// （Logo 框顶），与 caption 层同口径传入。
private struct HeroPageView: View, Equatable {
    let video: Movie.Video
    let data: HeroPageData
    let width: CGFloat
    let height: CGFloat
    let bottomPadding: CGFloat
    let layout: HeroCarouselView.HeroLayout
    let decodePixelSize: CGFloat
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
            && lhs.bottomPadding == rhs.bottomPadding
            && lhs.layout == rhs.layout
            && lhs.decodePixelSize == rhs.decodePixelSize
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
            // 只有海报层；外层按硬边互裁、caption
            // 独立层压在全部海报之上全速跟手。
            posterLayer
            .frame(width: width, height: height)
            // 不用整页 drawingGroup：它按盒高栅格化，下拉时
            // 海报上移盖屏顶的部分被纹理边界裁掉露出底色
            // （详情页海报无此层、钉高+上移不露底，同口径）。
            // 海报层已有 compositingGroup，横滑仍是图层平移。
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Logo 框顶在 Hero 盒内的 y：caption 底锚，块高
    /// iPad 164（无片名行）/手机原 151，加底距。
    private var logoTopY: CGFloat {
        height - bottomPadding - layout.captionHeight
    }
    /// 羽化起点：iPad 自 Logo 顶下 36 起（Logo 本体压在
    /// 实图上，年份起渐入取色底）；手机自 Logo 顶上 55
    /// 起（原口径）。iPad 带尾延展到框下继续观看卡片区
    /// （竖屏到卡片图中间、横屏到片名行下沿，用户
    /// 2026-12-18 加长），手机带尾在盒底走完。
    private var featherStartY: CGFloat {
        logoTopY + layout.featherStartOffset
    }

    private var posterLayer: some View {
        ZStack {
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
            // 先定框裁剪再挂蒙版：iPad fill 放大，竖屏居中
            // 裁、横屏顶对齐底裁（用户 2026-12-18）；手机
            // 原 fit 顶对齐。iPad 图框向下延展 featherExtension
            // 到继续观看卡片区背后，同一张图连续羽化、无
            // 镜像接缝；带尾完全透明露取色底，不留硬边。
            // 延展部分在 Hero 框外，下方分区后绘压在其上，
            // 标题/卡片可读；命中仍限 Hero 框（TabView 框高）。
            .frame(width: width, height: height + layout.featherExtension)
            .clipped()
            .mask(HeroCarouselView.featherSegmentMask(
                startY: featherStartY,
                bandLength: max(height + layout.featherExtension
                                - featherStartY, 1),
                frameHeight: height + layout.featherExtension))
            // 羽化蒙版/模糊先合成一层，之后放大/位移只做图层
            // 变换由 GPU 完成，不逐帧重栅格蒙版海报（回弹卡顿）。
            .compositingGroup()
            .opacity(imageAlpha)
            // Rex 下拉：仅海报放大（顶锚），同时上移 pullDistance
            // 抵消滚动下移，海报顶始终贴屏幕顶不露取色底/雾层；
            // caption/圆点不在此图层，不放大只随滚动下移。
            // 不挂单独动画：pullDistance 即滚动真实位移，松手
            // 随 UIKit 回弹逐帧同步还原。
            .scaleEffect(reduceMotion ? 1 : 1 + min(pullDistance, 200) / 520,
                         anchor: .top)
            // 多上移 pullSafety 盖上报滞后：海报顶全程在屏幕顶之上，
            // 下拉不露取色带。
            .offset(y: -(pullDistance + pullSafety))
            .frame(width: width, height: height, alignment: .top)

            // 顶栏/dock 可读性：仅顶部一层极淡暗渐变，不压海报主体。
            // 必须与海报图层同变换（顶锚放大 + 上移抵消下拉），
            // 否则遮罩上边缘在屏幕中上部形成灰带硬线横切海报。
            HeroCarouselView.topShadeGradient
                .frame(height: height / 2)
                .frame(maxHeight: .infinity, alignment: .top)
                .scaleEffect(reduceMotion ? 1 : 1 + min(pullDistance, 160) / 640,
                             anchor: .top)
                .offset(y: -(pullDistance + pullSafety))
                .allowsHitTesting(false)
        }
        .frame(width: width, height: height)
        .clipShape(TopExtendedClip(extra: clipExtra,
                                       bottomExtra: layout.featherExtension))
        .contentShape(Rectangle())
    }

    private var posterImage: some View {
        HeroPosterImageView(url: loadHD ? data.url
                                : data.previewURLs.first,
                            previewURLs: data.previewURLs,
                            width: width, height: height,
                            isPad: layout.isPad,
                            centerAligned: layout.posterCenterAligned,
                            featherExtension: layout.featherExtension,
                            decodePixelSize: decodePixelSize)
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
    let isPad: Bool
    let reduceMotion: Bool

    private let slot: CGFloat = 14

    var body: some View {
        // iPad Rex 同款：10 个等大圆点（直径 5、圆心距
        // 14），选中纯色、未选 35% 透明，不放大不变形；
        // 手机原圆点：选中放大到 6.5、窗口边缘渐小渐淡。
        // 窗口滚动时整条平滑平移（绝对索引身份，不跳变）。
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

    private func isEdge(_ index: Int) -> Bool {
        let pos = index - windowStart
        return (pos == 0 && windowStart > 0)
            || (pos == windowCount - 1
                && windowStart + windowCount < totalCount)
    }

    private func diameter(for index: Int) -> CGFloat {
        if isPad { return 5 }
        if index == selectedIndex { return 6.5 }
        return isEdge(index) ? 3.5 : 5
    }

    private func opacity(for index: Int) -> Double {
        if index == selectedIndex { return 1 }
        if isEdge(index) { return 0.22 }
        return 0.35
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
    let isPad: Bool
    /// iPad 竖屏居中裁；横屏/手机顶对齐。
    let centerAligned: Bool
    /// 羽化延展量：图框向下延展到继续观看卡片区。
    let featherExtension: CGFloat
    let decodePixelSize: CGFloat

    var body: some View {
        CachedAsyncImage(url: url, maxPixelSize: decodePixelSize,
                         keepPreviousOnURLChange: true,
                         previewURLs: previewURLs) { image in
            // iPad 全宽 fill 放大：竖屏居中裁（上下裁，
            // 用户 2026-12-18 改回中间裁剪）、横屏顶对齐
            // 底部裁切。预取/占位同走此 content 闭包，
            // 口径一致。手机保持原 fit 顶对齐。
            image.resizable()
                .aspectRatio(contentMode: isPad ? .fill : .fit)
        } placeholder: {
            // 无本片缓存图就空着，只露整页取色底，
            // 不放图标不借图，文字信息照常显示本片。
            Color.clear
        }
        // 图框含羽化延展段：竖屏在延展框内居中裁（上下
        // 裁），延展段露出同图下部连续羽化；横屏/手机
        // 顶对齐不变。
        .frame(width: width, height: height + featherExtension,
               alignment: centerAligned ? .center : .top)
        .clipped()
    }
}

/// Hero 底部信息块（独立层全速跟手，Equatable 隔离）：
/// iPad Logo（110 高占位）→ 年份 → 评分行（无「片名」行），
/// 横屏整块左对齐、竖屏居中（Rex 2026-12-18 截图
/// 口径）；手机原样 Logo → 年份 → 评分行、恒居中。
/// 圆点固定在外层 overlay。
/// 下拉/回弹逐帧只有外层 offset 变，输入不变时
/// Logo/文字/阴影不重排。
private struct HeroCaptionView: View, Equatable {
    let video: Movie.Video
    let logoURL: URL?
    let yearText: String
    let tmdbRating: String?
    let captionColor: Color
    let layout: HeroCarouselView.HeroLayout
    let isDark: Bool
    let bottomPadding: CGFloat

    private var alignment: HorizontalAlignment {
        layout.captionLeading ? .leading : .center
    }
    private var textAlignment: TextAlignment {
        layout.captionLeading ? .leading : .center
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 0) {
            // TMDB Logo 优先，无 Logo 回退文字标题（110 高占位不变）。
            // Logo 宽上限随布局：iPad 横屏屏宽 29%、竖屏 36%、
            // 手机 70%（Rex 量测口径）。
            if let logoURL {
                CachedAsyncImage(url: logoURL, maxPixelSize: 800) { image in
                    image.resizable().aspectRatio(contentMode: .fit)
                } placeholder: {
                    // Logo 加载中/失败先显文字标题，不留空白。
                    titleText(size: 24, weight: .bold)
                }
                .frame(maxWidth: layout.logoMaxWidth, maxHeight: 110,
                       alignment: layout.captionLeading
                           ? .leading : .center)
                // 白 Logo 在浅色羽化底上靠暗投影保可读。
                .shadow(color: .black.opacity(isDark ? 0.35 : 0.28),
                        radius: 6, y: 1)
                .frame(maxWidth: .infinity,
                       alignment: layout.captionLeading
                           ? .leading : .center)
                .frame(height: 110)
            } else {
                titleText(size: 24, weight: .bold)
                    .frame(maxWidth: .infinity,
                           alignment: layout.captionLeading
                               ? .leading : .center)
                    .frame(height: 110)
            }
            // 年份行：vod_year 为空时首页以 TMDB 上映日期
            // 兜底算好传入；两者都无时留空占位不跳动。
            Text(yearText)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(captionColor)
                .lineLimit(1)
                .frame(height: 22)
                .padding(.top, 8)
            ratingRow
                .padding(.top, layout.isPad ? 6 : 0)
        }
        .padding(.horizontal, layout.captionLeading ? 18 : 24)
        .padding(.bottom, bottomPadding)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(video.name)
    }

    private func titleText(size: CGFloat,
                           weight: Font.Weight) -> some View {
        Text(video.name)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(captionColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .multilineTextAlignment(textAlignment)
    }

    /// 评分行：iPad Rex 顺序 TMDB 图标+分 → 豆瓣徽标+分，
    /// 图标高 16、数字 15（截图量测）；Rex 中间粉色评分
    /// 无对应数据源，不做假项。手机保持原样：豆瓣+分 →
    /// TMDB 胶囊+分，徽标高 11、数字 12。
    private var ratingRow: some View {
        HStack(spacing: 10) {
            if layout.isPad {
                tmdbRatingItem
                doubanRatingItem
            } else {
                doubanRatingItem
                tmdbRatingItem
            }
        }
        .frame(height: layout.isPad ? 18 : 11)
    }

    private var badgeHeight: CGFloat { layout.isPad ? 16 : 11 }
    private var ratingFontSize: CGFloat { layout.isPad ? 15 : 12 }

    private var tmdbRatingItem: some View {
        HStack(spacing: 4) {
            Text("TMDB")
                .font(.system(size: layout.isPad ? 9 : 7,
                              weight: .heavy))
                .foregroundStyle(.white)
                .padding(.horizontal, layout.isPad ? 4 : 3)
                .frame(height: badgeHeight)
                .background(RoundedRectangle(cornerRadius: 3.5).fill(Color(.sRGB, red: 0.05, green: 0.72, blue: 0.65, opacity: 1)))
            if let tmdbRating {
                Text(tmdbRating)
                    .font(.system(size: ratingFontSize,
                                  weight: .medium))
                    .foregroundStyle(captionColor)
            }
        }
    }

    private var doubanRatingItem: some View {
        HStack(spacing: 4) {
            Text("豆")
                .font(.system(size: layout.isPad ? 11 : 8,
                              weight: .bold))
                .foregroundStyle(.white)
                .frame(width: badgeHeight, height: badgeHeight)
                .background(RoundedRectangle(cornerRadius: 3.5).fill(Color(.sRGB, red: 0, green: 0.71, blue: 0.11, opacity: 1)))
            if let rating = HeroCarouselView.rating(from: video.note) {
                Text(String(format: "%.1f", rating))
                    .font(.system(size: ratingFontSize,
                                  weight: .medium))
                    .foregroundStyle(captionColor)
            }
        }
    }
}



#if os(iOS)
/// Hero 图层平移容器：海报页/caption 托管在
/// UIHostingController 里，内容输入（Equatable）不变时
/// 不重设 rootView，跟手逐帧只改宿主 layer 的
/// transform（当前页视差/caption 全速；进场页恒 0）
/// 与 mask frame（硬边揭露/互裁），滑动全程是合成器
/// 图层变换，不走 SwiftUI clip/offset diff、蒙版形状
/// 重算与阴影/羽化重栅格（用户 2026-12-25：进场整页
/// 移入且卡，改覆盖揭露+图层平移）。吸附动画经
/// Animatable 插值逐帧回调 updateUIView 同口径。
/// shouldRasterize 把整页（羽化蒙版/滤镜/Logo 阴影）
/// 栅格一次缓存为纹理，平移/裁切只合成纹理。
private struct HeroLayeredView<Content: View & Equatable>:
    UIViewRepresentable, Animatable {
    var content: Content
    /// 宿主层总尺寸（含顶部扩展+羽化延展，栅格纹理
    /// 覆盖全域不裁延展段）；内容本体高 contentHeight，
    /// 在总域内下移 topInset 对齐 Hero 盒。
    var size: CGSize
    var contentHeight: CGFloat
    var topInset: CGFloat
    var translation: CGPoint
    var clipRect: CGRect
    var alpha: Double
    var bottomAligned: Bool = false

    var animatableData: AnimatablePair<
        AnimatablePair<CGFloat, CGFloat>,
        AnimatablePair<CGFloat, CGFloat>> {
        get {
            AnimatablePair(
                AnimatablePair(translation.x, translation.y),
                AnimatablePair(clipRect.minX, clipRect.width))
        }
        set {
            translation = CGPoint(x: newValue.first.first,
                                  y: newValue.first.second)
            clipRect.origin.x = newValue.second.first
            clipRect.size.width = newValue.second.second
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .clear
        view.clipsToBounds = false
        context.coordinator.attach(
            to: view, content: content, size: size,
            contentHeight: contentHeight, topInset: topInset,
            bottomAligned: bottomAligned)
        apply(to: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: LayerView, context: Context) {
        context.coordinator.update(
            content: content, size: size,
            contentHeight: contentHeight, topInset: topInset,
            bottomAligned: bottomAligned)
        apply(to: uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: LayerView,
                                coordinator: Coordinator) {
        coordinator.detach()
    }

    private func apply(to view: LayerView,
                       coordinator: Coordinator) {
        view.alpha = alpha
        coordinator.apply(translation: translation,
                          clipRect: clipRect, size: size,
                          topInset: topInset)
    }

    final class LayerView: UIView {
        var onLayout: (() -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            onLayout?()
        }
    }

    final class Coordinator {
        private var host: UIHostingController<AnyView>?
        private var lastContent: Content?
        private var lastSize: CGSize = .zero
        private var lastContentHeight: CGFloat = 0
        private var lastTopInset: CGFloat = 0
        private var lastBottomAligned = false
        private var topInset: CGFloat = 0
        private weak var container: LayerView?
        private var translation: CGPoint = .zero
        private var clipRect: CGRect = .zero
        private var size: CGSize = .zero
        private let maskLayer = CALayer()

        func attach(to view: LayerView, content: Content,
                    size: CGSize, contentHeight: CGFloat,
                    topInset: CGFloat, bottomAligned: Bool) {
            container = view
            self.topInset = topInset
            let host = UIHostingController(
                rootView: root(content, size: size,
                               contentHeight: contentHeight,
                               topInset: topInset,
                               bottomAligned: bottomAligned))
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.clipsToBounds = false
            host.view.layer.shouldRasterize = true
            host.view.layer.rasterizationScale =
                view.traitCollection.displayScale
            maskLayer.backgroundColor = UIColor.black.cgColor
            host.view.layer.mask = maskLayer
            view.addSubview(host.view)
            self.host = host
            lastContent = content
            lastSize = size
            lastContentHeight = contentHeight
            lastTopInset = topInset
            lastBottomAligned = bottomAligned
            view.onLayout = { [weak self, weak view] in
                guard let self, let view else { return }
                self.layout(in: view)
            }
            layout(in: view)
        }

        func update(content: Content, size: CGSize,
                    contentHeight: CGFloat, topInset: CGFloat,
                    bottomAligned: Bool) {
            // 跟手逐帧 content 不变：不重设 rootView，
            // SwiftUI 子树零 diff，只走 apply 图层变换。
            guard lastContent != content || lastSize != size
                    || lastContentHeight != contentHeight
                    || lastTopInset != topInset
                    || lastBottomAligned != bottomAligned
            else { return }
            lastContent = content
            lastSize = size
            lastContentHeight = contentHeight
            lastTopInset = topInset
            lastBottomAligned = bottomAligned
            host?.rootView = root(content, size: size,
                                  contentHeight: contentHeight,
                                  topInset: topInset,
                                  bottomAligned: bottomAligned)
        }

        func apply(translation: CGPoint, clipRect: CGRect,
                   size: CGSize, topInset: CGFloat) {
            let domainChanged = self.size != size
                || self.topInset != topInset
            self.translation = translation
            self.clipRect = clipRect
            self.size = size
            self.topInset = topInset
            if domainChanged, let container,
               container.bounds.width > 0 {
                layout(in: container)
                return
            }
            guard let hostView = host?.view else { return }
            // 禁隐式动画：跟手帧 transform/mask 立即到位，
            // 吸附插值由 SwiftUI Animatable 逐帧驱动，
            // 不再叠一层 CA 动画拖尾。
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostView.transform = CGAffineTransform(
                translationX: translation.x, y: translation.y)
            maskLayer.frame = clipRect
            CATransaction.commit()
        }

        func detach() {
            host?.view.removeFromSuperview()
            host = nil
            lastContent = nil
        }

        private func root(_ content: Content, size: CGSize,
                          contentHeight: CGFloat,
                          topInset: CGFloat,
                          bottomAligned: Bool) -> AnyView {
            AnyView(content
                .frame(width: size.width, height: contentHeight,
                       alignment: bottomAligned ? .bottom : .top)
                .frame(width: size.width, height: size.height,
                       alignment: .top)
                .offset(y: topInset))
        }

        private func layout(in view: LayerView) {
            guard let hostView = host?.view else { return }
            let bounds = view.bounds
            guard bounds.width > 0, bounds.height > 0 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostView.transform = .identity
            // 宿主域向上扩展 topInset、向下含羽化延展，
            // 与 Hero 盒对齐后溢出部分照常绘制。
            hostView.frame = CGRect(
                x: 0, y: -topInset,
                width: bounds.width,
                height: max(size.height, bounds.height))
            hostView.transform = CGAffineTransform(
                translationX: translation.x, y: translation.y)
            maskLayer.frame = clipRect
            CATransaction.commit()
        }
    }
}
#endif

#if os(iOS)
/// Hero 原生分页器（Noctra HeroNativePager 形态自写等效，
/// 2026-12-25 拆包实证：UIScrollView pagingEnabled +
/// UIScrollViewDelegate 逐帧改图层，顺滑来自系统分页
/// 物理而非自研手势）：透明三页宽 paging scroll view
/// 覆盖 Hero 盒，只作手势/物理层，不承载任何可见内容；
/// 静止在中页，contentOffset 映射 dragOffset 驱动既有
/// 揭露几何（进场海报静止裁切揭露、旧页 0.5 视差、
/// caption 独立层全速、底色单层融合），跟手/惯性/吸附
/// 全是系统物理。落位（减速结束/松手即停/程序动画结束）
/// 回调步向提交下标，随后无动画回中页待下一次滑动，
/// 无限循环回绕靠下标取模、分页器恒三页。纵滑靠正交
/// 嵌套滚动仲裁让给外层纵滚（directionalLock 锁横轴）；
/// tap 转发当前片（覆盖层挡住页内 Button），拖动后
/// tap 自行失效不误触。
private struct HeroNativePager: UIViewRepresentable {
    /// 程序化滑动指令：代次变化时执行，步向 ±1 动画滑到
    /// 相邻页（自动轮播），0 无动画回中页（片单变化）。
    var commandGeneration: Int
    var commandStep: Int
    var onDragBegan: () -> Void
    var onOffsetChanged: (CGFloat) -> Void
    var onDragEnded: (Bool) -> Void
    var onSettled: (Int) -> Void
    var onTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PagerScrollView {
        let scrollView = PagerScrollView()
        scrollView.backgroundColor = .clear
        scrollView.isPagingEnabled = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.delaysContentTouches = false
        scrollView.contentInsetAdjustmentBehavior = .never
        // 透明内容垫：撑出三页宽可滚域，本身不绘制。
        let pad = UIView()
        pad.backgroundColor = .clear
        pad.isUserInteractionEnabled = false
        scrollView.addSubview(pad)
        context.coordinator.attach(to: scrollView, pad: pad)
        context.coordinator.updateCallbacks(from: self)
        // 同步当前指令代次不执行：切 Tab/重进首页重挂载时
        // 不重演上一次自动轮播指令。
        context.coordinator.syncCommandGeneration(commandGeneration)
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        scrollView.addGestureRecognizer(tap)
        return scrollView
    }

    func updateUIView(_ uiView: PagerScrollView,
                      context: Context) {
        context.coordinator.updateCallbacks(from: self)
        context.coordinator.applyCommand(
            generation: commandGeneration, step: commandStep,
            in: uiView)
    }

    static func dismantleUIView(_ uiView: PagerScrollView,
                                coordinator: Coordinator) {
        coordinator.detach(from: uiView)
    }

    final class PagerScrollView: UIScrollView {
        var onLayout: (() -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            onLayout?()
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate,
        UIGestureRecognizerDelegate {
        private var onDragBegan: () -> Void = {}
        private var onOffsetChanged: (CGFloat) -> Void = { _ in }
        private var onDragEnded: (Bool) -> Void = { _ in }
        private var onSettled: (Int) -> Void = { _ in }
        private var onTap: () -> Void = {}

        private weak var pad: UIView?
        /// 回中页/布局重置时抑制 didScroll 回调，防 dragOffset
        /// 被重置动作反写成滑动。
        private var suppressOffsetCallback = false
        private var lastWidth: CGFloat = 0
        private var lastCommandGeneration = 0
        /// 手动拖动或程序动画进行中：落位回调只认这两条路，
        /// 布局重置触发的 didEndScrollingAnimation 不误报。
        private var isActive = false

        func updateCallbacks(from pager: HeroNativePager) {
            onDragBegan = pager.onDragBegan
            onOffsetChanged = pager.onOffsetChanged
            onDragEnded = pager.onDragEnded
            onSettled = pager.onSettled
            onTap = pager.onTap
        }

        func attach(to scrollView: PagerScrollView, pad: UIView) {
            self.pad = pad
            scrollView.delegate = self
            scrollView.onLayout = { [weak self, weak scrollView] in
                guard let self, let scrollView else { return }
                self.layout(scrollView)
            }
        }

        func detach(from scrollView: PagerScrollView) {
            scrollView.onLayout = nil
            scrollView.delegate = nil
        }

        /// 页宽定版/变化（首帧、旋转、分屏）：内容域三页宽，
        /// 无动画回中页；滑动途中宽度变化同样回中页收尾，
        /// 不留半截 offset 与 dragOffset 脱节。
        private func layout(_ scrollView: PagerScrollView) {
            let width = scrollView.bounds.width
            let height = scrollView.bounds.height
            guard width > 0, height > 0 else { return }
            pad?.frame = CGRect(x: 0, y: 0,
                                width: width * 3, height: height)
            scrollView.contentSize = CGSize(width: width * 3,
                                            height: height)
            guard width != lastWidth else { return }
            let wasActive = isActive
            lastWidth = width
            resetToMiddle(scrollView)
            if wasActive {
                isActive = false
                DispatchQueue.main.async { [weak self] in
                    self?.onSettled(0)
                }
            }
        }

        private func resetToMiddle(_ scrollView: UIScrollView) {
            suppressOffsetCallback = true
            scrollView.setContentOffset(
                CGPoint(x: scrollView.bounds.width, y: 0),
                animated: false)
            suppressOffsetCallback = false
        }

        func syncCommandGeneration(_ generation: Int) {
            lastCommandGeneration = generation
        }

        /// 程序化指令（自动轮播/片单变化回中）：代次去重，
        /// updateUIView 跟手逐帧调用不重复执行；页宽未定版
        /// 不消费代次，等布局后下一次 update 再执行。
        func applyCommand(generation: Int, step: Int,
                          in scrollView: PagerScrollView) {
            guard generation != lastCommandGeneration else { return }
            let width = scrollView.bounds.width
            guard width > 0 else { return }
            lastCommandGeneration = generation
            if step == 0 {
                isActive = false
                resetToMiddle(scrollView)
                return
            }
            isActive = true
            scrollView.setContentOffset(
                CGPoint(x: width * CGFloat(1 + step), y: 0),
                animated: true)
        }

        @objc func handleTap() {
            guard !isActive else { return }
            onTap()
        }

        // MARK: UIScrollViewDelegate

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isActive = true
            onDragBegan()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !suppressOffsetCallback else { return }
            onOffsetChanged(HeroCarouselView.pagerDragOffset(
                contentOffsetX: scrollView.contentOffset.x,
                pageWidth: scrollView.bounds.width))
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView,
                                      willDecelerate decelerate: Bool) {
            onDragEnded(decelerate)
            if !decelerate { finish(scrollView) }
        }

        func scrollViewDidEndDecelerating(
            _ scrollView: UIScrollView) {
            finish(scrollView)
        }

        func scrollViewDidEndScrollingAnimation(
            _ scrollView: UIScrollView) {
            finish(scrollView)
        }

        /// 落位：步向回调提交下标后无动画回中页，两动作同
        /// 一 runloop 内完成，渲染帧只见新当前页+中页 offset。
        private func finish(_ scrollView: UIScrollView) {
            // 程序动画被抓回打断时 didEndScrollingAnimation
            // 若仍回调，手指还在拖动中不落位，等松手路径。
            guard !scrollView.isDragging else { return }
            let wasActive = isActive
            isActive = false
            if wasActive {
                let step = HeroCarouselView.pagerSettleStep(
                    contentOffsetX: scrollView.contentOffset.x,
                    pageWidth: scrollView.bounds.width)
                onSettled(step)
            }
            // 无论是否回调落位都回中页：宽度变化等异常路径
            // 后 offset 不停侧页，下一次滑动映射不脱节。
            resetToMiddle(scrollView)
        }

        // MARK: UIGestureRecognizerDelegate

        /// tap 与分页 pan 并行识别：点按转发进搜索，拖动
        /// 位移超 tap 容差后 tap 自行失效，不误触。
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}
#endif

/// 海报页可见横段裁剪（页自身坐标）：x/width 随
/// dragOffset 动画插值，吸附途中硬边与海报 offset
/// 同步移动；纵向含下拉顶部扩展与羽化底部延展，
/// 不裁掉盖屏顶/延展到卡片区的部分。
private struct HeroPageVisibleClip: Shape {
    var x: CGFloat
    var width: CGFloat
    var topExtra: CGFloat
    var bottomExtra: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(x, width) }
        set { x = newValue.first; width = newValue.second }
    }
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX + x, y: rect.minY - topExtra,
                    width: max(width, 0),
                    height: rect.height + topExtra + bottomExtra))
    }
}

/// 顶部扩展裁剪：下拉时海报上移盖屏顶，裁剪区向上扩展
/// extra pt，避免海报被 Hero 盒顶切掉露出取色底；其余三边不变。
struct TopExtendedClip: Shape {
    var extra: CGFloat
    /// 底部延展（详情 iPad 竖屏羽化带向下延展用），默认不延。
    var bottomExtra: CGFloat = 0
    var animatableData: CGFloat {
        get { extra }
        set { extra = newValue }
    }
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - extra,
                    width: rect.width,
                    height: rect.height + extra + bottomExtra))
    }
}
