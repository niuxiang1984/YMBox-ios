import SwiftUI
import SwiftData
import WebKit
#if os(macOS)
import AppKit
#endif

/// 详情页滚动偏移（内容顶边相对滚动容器顶边的距离，取负为上滑量）。
private struct DetailScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 详情 Hero 几何（2026-12-18 iPad 对齐 Rex 后按真机
/// 反馈调整）：容器高为屏高减状态栏与 Home 指示条
/// （legacyContainerSize）。框高不再只按 Rex 占屏比，
/// 而以首屏完整露出选集卡片图为准反推（见下方
/// belowPosterToEpisodeCardBottom），Rex 比例只作上限。
/// 信息块左对齐、边距 22，播放胶囊右侧列宽与下方五键
/// 图标行外沿对齐，简介宽约屏宽 60%。
/// 手机不参与本轮对齐（用户 2026-12-18）：海报头高
/// 0.71 钳 460~700、居中信息块、边距 16 全原样，
/// 本结构手机字段仅供断言原指标。
struct DetailHeroLayout: Equatable {
    var isPad: Bool
    var isWide: Bool
    var posterHeight: CGFloat
    /// iPad 羽化起点（框内 y）：Logo 顶上方约 44 起，
    /// 起点不变（用户 2026-12-18 14:47）；带尾延展到
    /// 选集卡片图中间（图高 50% 处，用户 2026-12-18
    /// 17:41 改定），无镜像延展。
    var featherStartY: CGFloat
    /// 羽化终点超出海报框底的延展量：iPad 横竖屏均为
    /// 框底到选集卡片图中间的距离，手机 0。
    var featherExtension: CGFloat
    /// 羽化带总长（起点到选集卡片图中间）。
    var featherBandLength: CGFloat
    /// 羽化终点在内容坐标中的 y（= 选集卡片图中间）。
    var featherEndY: CGFloat
    /// 海报图 fill 定框高：iPad 横屏对齐首页铺法，
    /// 图框含羽化延展段（posterHeight +
    /// featherExtension），fill 铺满整框、羽化蒙版
    /// 终点与图框底重合（用户 2026-12-18 选定）；
    /// 此前图框只有 posterHeight，16:9 backdrop 按宽
    /// 缩放只溢出框底约 74（12.9" 横屏），离羽化终点
    /// 还差约 114，图底边 alpha 约 21% 戛然而止成
    /// 硬边。iPad 竖屏保持 posterHeight 不变：竖海报
    /// 溢出充足、无大海报回退封面已有镜像延展条，
    /// 同法改延展框会把居中裁画面下移约
    /// featherExtension/2（12.9" 约 94）改变现有
    /// 观感，故竖屏不跟。手机恒等于 posterHeight，
    /// 且本字段只在 iPad 分支（padHeroPoster）使用，
    /// 手机路径不读。
    var posterImageFrameHeight: CGFloat
    var sideMargin: CGFloat
    var playCapsuleWidth: CGFloat
    /// 播放胶囊高：横竖屏同高 46（用户 2026-12-18
    /// 要求再窄一点、横屏与竖屏一致）；无元信息时
    /// 不缩高，两行文案不挤压。
    var playCapsuleHeight: CGFloat
    var synopsisWidth: CGFloat
    var actionIconSize: CGFloat
    var actionSpacing: CGFloat
    var infoBottomPadding: CGFloat
    /// iPad 海报裁剪锚点：竖屏居中裁（用户 2026-12-18
    /// 看包后改回中间裁剪），横屏顶对齐不变。
    var posterTopAligned: Bool
    /// 海报框底到选集卡片图底的固定距离：分隔线 0.5 +
    /// 简介行顶距 14 + 行高 44 + 选集区顶距 14 + 标题行
    /// 34 + 间距 8 + 卡片图高 260×9/16=146.25。
    /// 内容顶边与屏顶之间另有安全区偏移（容器高已扣除），
    /// 故 posterHeight + 本值 ≤ 容器高时卡片图完整露出。
    static let belowPosterToEpisodeCardBottom: CGFloat = 260.75
    /// 海报框底到选集卡片图上沿：分隔线 0.5 + 简介行
    /// 顶距 14 + 行高 44 + 选集区顶距 14 + 标题行 34 +
    /// 间距 8。
    static let belowPosterToEpisodeCardTop: CGFloat = 114.5
    /// 选集卡片图高：卡宽同 episodeSection 公式
    /// min(260, max(150, (页宽-44)/2))，图 16:9。
    /// iPad 横竖屏页宽均使卡宽达上限 260，图高
    /// 146.25；公式保留按实际页宽自适应。
    static func episodeCardImageHeight(pageWidth: CGFloat) -> CGFloat {
        min(260, max(150, (pageWidth - 16 * 2 - 12) / 2)) * 9 / 16
    }
    /// 海报框底到选集卡片图中间（图高 50% 处）：
    /// iPad 羽化终点与此对齐，横竖屏同口径
    /// （用户 2026-12-18 17:41）。iPad 为
    /// 114.5 + 146.25/2 = 187.625。
    static func belowPosterToEpisodeCardMiddle(
        pageWidth: CGFloat) -> CGFloat {
        belowPosterToEpisodeCardTop
            + episodeCardImageHeight(pageWidth: pageWidth) / 2
    }
    /// 卡片图底距屏底的留白目标。
    static let episodeCardBottomMargin: CGFloat = 24
    /// iPad 播放胶囊白底不透明度：白 10%
    /// （用户 2026-12-18 17:39 改定，此前白 30%）。
    static let playCapsuleBackgroundOpacity: Double = 0.10
    /// 播放进度浅灰填充不透明度 30%（用户
    /// 2026-12-18 18:51 改定浅灰、数值仍 30%；
    /// 此前 Color.gray 系统灰 alpha 0.30 单层，
    /// 叠在胶囊白 10% 与取色底上观感偏深）。
    static let playCapsuleProgressOpacity: Double = 0.30
    /// 进度浅灰灰阶值（0 黑 1 白）：0.85 浅灰，
    /// 取代系统灰约 0.56 的中灰。
    static let playCapsuleProgressLightGray: Double = 0.85
    /// iPad 竖屏无 TMDB 大海报（回退卡片封面）时是否
    /// 需要镜像羽化延展条：延展段原本靠同图 fill 溢出
    /// 框底连续露出，TMDB 竖海报（2:3）溢出量足够；
    /// 卡片封面常为方形/横图（仅 backdrop 无竖海报同
    /// 理），竖屏定框（近方形）fill 后图高恰等于框高、
    /// 框下无像素，羽化在分隔线处硬切（真机
    /// 2026-12-18 截图）。横屏定框宽扁、
    /// 方形封面溢出充足不需镜像；有大海报两方向与
    /// 手机均不变。
    static func needsMirroredFeatherExtension(
        isPad: Bool, isWide: Bool,
        hasVerticalPoster: Bool) -> Bool {
        isPad && !isWide && !hasVerticalPoster
    }

    static func layout(containerWidth: CGFloat,
                       containerHeight: CGFloat) -> DetailHeroLayout {
        #if os(iOS)
        // 与首页/取图同口径：容器短边≥600 判 iPad，
        // 排除 iPhone 横屏与 iPad 分屏窄窗（窄窗走手机形态）。
        let isPad = min(containerWidth, containerHeight) >= 600
        #else
        let isPad = false
        #endif
        return layout(containerWidth: containerWidth,
                      containerHeight: containerHeight, isPad: isPad)
    }

    static func layout(containerWidth: CGFloat,
                       containerHeight: CGFloat,
                       isPad: Bool) -> DetailHeroLayout {
        let isWide = containerWidth > containerHeight
        // iPad 框高：Rex 占屏比（竖 0.82/横 0.76 容器高）
        // 作上限，同时保证首屏选集卡片图完整露出且图底
        // 距屏底留 24（用户 2026-12-18）；11"/12.9" 横竖
        // 屏均由后者决定，整体上移、以下关系不变。
        let posterHeight = isPad
            ? min(containerHeight * (isWide ? 0.76 : 0.82),
                  containerHeight
                      - Self.belowPosterToEpisodeCardBottom
                      - Self.episodeCardBottomMargin)
            : min(700, max(460, containerHeight * 0.71))
        let actionSpacing: CGFloat = isWide ? 44 : 18
        // 五键图标行宽：每键命中框 38 + 键距（见
        // padActionButton/padActionRow）。播放胶囊宽与
        // 其左右外沿对齐；无日历数据只有四键时仍保留
        // 五键宽，胶囊不随日历数据到达跳宽、右外沿恒
        // 与图标行右外沿齐平（用户 2026-12-18）。
        let actionRowWidth = 38 * 5 + actionSpacing * 4
        // 羽化起点不变（框底上 230），带尾延展到选集
        // 卡片图中间：iPad 延展 187.625、带长
        // 230 + 187.625 = 417.625，横竖屏同口径
        // （用户 2026-12-18 17:41）。
        let featherExtension = isPad
            ? Self.belowPosterToEpisodeCardMiddle(
                pageWidth: containerWidth) : 0
        return DetailHeroLayout(
            isPad: isPad,
            isWide: isWide,
            posterHeight: posterHeight,
            featherStartY: posterHeight - 230,
            featherExtension: featherExtension,
            featherBandLength: 230 + featherExtension,
            featherEndY: posterHeight + featherExtension,
            // 仅 iPad 横屏图框含延展段（对齐首页铺法）；
            // 竖屏/手机图框高=海报框高，零变化。
            posterImageFrameHeight: isPad && isWide
                ? posterHeight + featherExtension : posterHeight,
            sideMargin: isPad ? 22 : 16,
            playCapsuleWidth: isPad ? actionRowWidth : 0,
            // 横竖屏同高 46（原 54 再窄一点，用户
            // 2026-12-18）；两行文案约 32 高，上下各留 7。
            playCapsuleHeight: 46,
            synopsisWidth: isPad ? containerWidth * 0.60 : 0,
            actionIconSize: 25,
            actionSpacing: actionSpacing,
            infoBottomPadding: 14,
            posterTopAligned: isPad && isWide)
    }
}

/// 详情页 - 对齐 Android 壳子详情页（手机竖屏规格，dp→pt 1:1）。
///
/// 骨架：单列滚动，依次 Hero（海报+标题+简介+评分行+播放/四键）、选集、
/// 演职员、分类；无相关推荐、无分享、无线路区块（线路只在选集/下载弹窗），
/// 顶栏在 Hero 内随滚走，系统导航栏隐藏。背景为固定全屏海报模糊层，
/// 整页背景海报取色；强调色（选框/文字/图标/按钮/选中态）统一种子色，
/// 收藏/追剧票根动画例外，取当前海报主色（无海报/取色失败回退种子色）。
/// 播放只有全屏（横/竖屏）：点播进全屏，返回直接退出播放，
/// 详情页不挂内联小窗（用户 2026-12-12）。
struct DetailView: View {
    let video: Movie.Video
    var initialInfo: VodInfo? = nil
    var initialInfoCheckedAt: Date? = nil
    var preferredPlaybackFlag: String? = nil

    @StateObject private var viewModel = DetailViewModel()
    @StateObject private var sharedSystemController = SystemPlayerSessionController()
    @StateObject private var sharedAetherController = AetherPlayerSessionController()
    @ObservedObject private var followStore = FollowStore.shared
    /// 失败层互斥门：播放器错误层出现时解析花瓣让路，
    /// 不与播放失败重试/关闭叠成两层（2026-12-19 录屏）。
    @ObservedObject private var petalGate = PlaybackPetalGate.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // 绑定种子色键，设置变化即时重绘（AppTheme.primary 本身非响应式）。
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex

    @State private var showFullScreen = false
    #if os(iOS)
    /// 解析占位挂载登记：占位期同样禁导航 pop/保方向。
    @State private var placeholderMountID = UUID()
    /// 解析花瓣/文案宽限后才显（切集保留尾帧叠加，
    /// 首次点播占位同样宽限，禁止黑屏占位闪现）。
    @State private var resolveOverlayVisible = false
    @State private var resolveOverlayShownAt: Date?
    #endif
    /// 音频模式（唱片页）开关：详情音乐键置 true 打开，
    /// 播放器功能行「音频」置 true 切入；返回语义见
    /// audioReturnToDetail。
    @State private var audioMode = false
    /// 音频页返回是否回详情停播（详情音乐键进入）；
    /// 播放器内切入则返回视频继续播。
    @State private var audioReturnToDetail = false
    /// 已自动打开音频模式的地址（同一地址只自动进一次，
    /// 用户手动返回后不再强拉；切集/换线新地址重新判定）。
    @State private var autoAudioOpenedURL: String?
    /// 全屏退出动画期间为 true（光碟出场交棒用）。
    @State private var isFullScreenDismissing = false
    #if os(macOS)
    @State private var pendingMacWindowFullScreen = false
    #endif
    @State private var lastPersistedProgress: Double = 0
    /// 已确认播放成功（出首帧/进度真推进）的集身份
    /// （影片|线路|集序号）：只有它匹配当前集时才写
    /// 继续观看，解析失败/load 失败不写（用户 2026-12-17）。
    @State private var confirmedHistoryEpisodeKey: String?
    /// 进度真推进确认的上一采样（地址+秒数），音频/系统核兜底。
    @State private var confirmationSampleURL: String?
    @State private var confirmationSampleSeconds: Double = 0
    /// 解析期收到的片尾/播完自动切集请求（地址身份）：
    /// 解析结束立即执行，不被 isResolvingPlayback 吞掉。
    @State private var pendingAutoNextURL: String?
    @State private var isCollected = false
    @State private var showDownloadSelection = false
    @State private var showEpisodeSheet = false
    @State private var showSourceSwitch = false
    /// 换源后的当前影片；nil 表示仍是入参影片。
    @State private var switchedVideo: Movie.Video?
    /// 海报取色（整页背景底 + 票根动画）；其余强调色一律种子色，不随海报。
    @State private var posterColor: Color?
    @State private var synopsisExpanded = false
    /// 原生顶栏收藏长按简介弹窗（iOS 26 路径）。
    @State private var showSynopsisSheet = false
    /// 收藏长按触发时刻：松手时 Button 动作随之触发，靠它吞掉误触收藏。
    @State private var favoriteLongPressAt: Date?
    @State private var scrollOffset: CGFloat = 0
    /// GeometryReader 实测容器高/屏高：页文字/图标切换量（播放/
    /// 四键行过屏幕中线）靠它们算，原生 toolbar 亦共用。
    @State private var detailContainerHeight: CGFloat = 0
    @State private var detailScreenHeight: CGFloat = 0
    /// GeometryReader 实测容器宽：光碟封面按详情 Hero 同容器
    /// 选图（iPad 竖屏竖海报/横屏 backdrop，光碟跟随同一张）。
    @State private var detailContainerWidth: CGFloat = 0
    /// 下拉位移（停顶 0，下拉为正），驱动海报放大盖顶。
    private var detailPullDistance: CGFloat { max(0, -scrollOffset) }
    /// 历史续播状态（恢复线路/集/进度与「继续播放」填充百分比用）。
    @State private var restoredState: VodPlaybackState?
    @State private var toastMessage: String?
    @State private var toastGeneration = 0
    /// 收藏/追剧加入时的票根动画（Android FollowTicket 同口径）。
    @State private var ticketData: FollowTicketData?
    @State private var ticketToken = 0
    /// 移除提示（绿色真玻璃胶囊）。
    @State private var removedToastText: String?
    @State private var removedToken = 0
    /// 光碟进出场转场：进场覆盖层 / 出场覆盖层 / 出场后详情页放大长开。
    @State private var discEntering = false
    @State private var discExiting = false
    /// 入/出场黑屏等方向落定：反向旋转补偿真机失效
    /// （presentation transform 取不到系统转角，录屏
    /// 2026-12-15 碟机消失+整层旋转），改黑底藏旋转、
    /// 方向落定后才播/挂载，碟机全程竖屏几何。
    @State private var discEnterBlackWait = false
    @State private var discExitBlackWait = false
    /// 出场黑屏段起点与起始方向：横屏出场必须等系统
    /// 转屏动画真正落定（且黑屏至少盖满动画时长）才
    /// 显碟机，只看 interfaceOrientation 会在动画中段
    /// 提前露出，碟机 45 度角转竖屏（用户 2026-12-15
    /// 慢放录屏）；竖屏出场无旋转，不加黑屏等待。
    @State private var discExitBlackWaitStart = Date()
    @State private var discExitWasLandscape = false
    /// 进出场时序（用户 2026-12-15 纠正）：进场竖屏播完
    /// （光碟进碟机、碟机消失）后黑屏 0.7 秒，黑屏内
    /// 竖转横看不到旋转，然后挂播放器出缓冲花瓣；出场
    /// 先黑屏横转竖，落定后碟机从竖屏顶（灵动岛一侧）
    /// 出现。进出场是独立 overlay 层，不与播放同层。
    /// 黑屏结束挂播放器时花瓣立即出，不走解析宽限。
    @State private var discEnterPetalImmediate = false
    /// 出场方向（对齐 Rex，用户 2026-12-14）：点返回瞬间
    /// 覆盖层立即插入并恢复竖屏，覆盖层逐帧反向旋转补偿
    /// 系统横转竖动画（见 DetailDiscTransitionOverlay），
    /// 碟机视觉上静止竖屏顶部出现，无横转竖动作、也无
    /// 黑屏等待（旧版等竖屏落定 0.45s 纯黑停顿已去掉）。
    @State private var discRevealing = false
    /// 出场交棒后真详情页放大进度（对齐 YMBox
    /// exitReveal：真页等比缩放+窗口裁切长开，不是
    /// 快照图片，用户 2026-12-15 纠正）。
    @State private var discRevealProgress: CGFloat = 0
    /// 出场收尾黑底保持：快照窗淡出完成前真页下黑底
    /// 不撤、主窗底色不恢复，防浅色主题露白一帧
    /// （用户 2026-12-19 多次报告出场白底）。
    @State private var discExitBlackHold = false
    /// 出场动画保持：与黑垫分开。黑垫淡出前清（真页
    /// 主题底恢复、不透黑显暗），但雾效/轮播须冻到
    /// 快照盖层淡出完成+0.25 秒：旧版两者同清，finish
    /// 起雾效在不透明快照下恢复漂移约 0.7 秒，相位与
    /// 快照错开，盖层一淡详情整页闪一下（用户
    /// 2026-12-21 手机音频返回报告；音频竖屏无转屏
    /// 黑等待盖住这段，最明显）。
    @State private var discExitAnimationHold = false
    /// 状态栏保持与雾效保持分开：雾效在盖层淡出前恢复
    /// （不透明盖层下相位跳变被盖住、淡出交叉），状态栏
    /// 在盖层淡出起步同帧恢复，系统约 0.2 秒淡入与盖层
    /// 淡出重叠。旧版两者同在淡出完成+0.25 秒恢复，
    /// 动画结束后状态栏单独淡入+雾效跳相位，整页闪
    /// 约 0.2 秒（用户 2026-12-21 报告，此前约 0.5 秒）。
    @State private var discExitStatusBarHold = false
    /// 出场快照淡出完成前推迟重型退出清理（落历史/
    /// 停引擎/删影视缓存）：showFullScreen 翻 false 的
    /// onChange 同步删数 GB 缓存堵主线程，真详情帧
    /// 迟迟不提交，快照 CA 淡出却照常跑，淡到黑垫
    /// 再跳真页（用户 2026-12-20 录屏逐帧：8.50–
    /// 8.67 快照全幅静止、8.70–8.80 整页淡黑、
    /// 8.83 真页带状态栏回来；上一批推迟的 0.25 秒
    /// 工作在淡出之后，盖不住这段）。淡出完成回调
    /// 再执行清理，真页先落定。
    @State private var discExitDeferTeardown = false
    @State private var discExitTeardownPending = false
    /// 出场共享时钟起点：cover 内覆盖层与详情页 reveal
    /// 覆盖层同传此值，关 cover 交棒逐帧同几何（见
    /// DetailDiscTransitionOverlay）。
    @State private var discExitStartDate = Date()
    /// 进场旋转并行（2026-12-17 原生化）：黑底全满
    /// （约 0.55s）即请求横屏，旋转与光碟后段在钉死
    /// 容器下并行，碟机段播完多半已落定，黑屏等待
    /// 只补未落定的尾巴，不再串行等满。
    @State private var discEnterRotationRequestedAt: Date?
    #if os(iOS)
    /// reveal 兜底 CADisplayLink 驱动（vsync 对齐）。
    @State private var discRevealLink = DiscRevealDisplayLink()
    #endif
    /// 光碟转场海报头高：与详情海报头同口径（iPad 按
    /// 首屏卡片完整露出反推、手机 0.71 钳 460~700），容器未量到
    /// 时传 nil 走估算。光碟封面图口径不变。
    private var discPosterHeight: CGFloat? {
        detailContainerHeight > 0
            ? DetailHeroLayout.layout(
                containerWidth: detailContainerWidth,
                containerHeight: detailContainerHeight).posterHeight
            : nil
    }
    /// 光碟进出场封面：与详情页 Hero 显示同一张图（同选图口径，
    /// 含轮播当前张；iPad 竖屏竖海报/横屏 backdrop），
    /// 不再单独优先 TMDB backdrop（用户 2026-12-17）。
    private var discPosterURL: URL? {
        detailHeroPosterURL(size: detailContainerSize)
    }
    /// GeometryReader 实测容器尺寸（头图按横竖屏选图用）。
    private var detailContainerSize: CGSize {
        CGSize(width: detailContainerWidth, height: detailContainerHeight)
    }
    /// TMDB 匹配（背景/Logo/评分/演职员头像增强，失败回退站点数据）。
    @State private var tmdbMatch: TmdbMatch?
    /// 详情头图轮播下标（海报样式=轮播时 10 秒滑动轮换 TMDB 海报组，
    /// 仅详情页生效；小卡片固定单张、首页 Hero 推荐轮播不受影响）。
    @State private var detailPosterRollIndex = 0
    /// 轮播自动滑动指令代次：10 秒任务递增，头图轮播
    /// 容器据此指令原生分页器滑到下一张（同首页滑动，
    /// 不再交叉淡入，用户 2026-12-25）。
    @State private var detailPosterAutoGeneration = 0
    /// 轮播落位计数：手动/自动落位都递增，重启 10 秒
    /// 自动轮播计时（手动滑完不紧接着又自动切）。
    @State private var detailPosterDragEndCount = 0
    /// dock 隐藏登记 token（preference 穿不过 NavigationStack，走共享状态）。
    @State private var dockToken = UUID()
    /// 站点集索引 → TMDB 单集（剧照卡/日历映射，映射失败为空回退集名卡）。
    @State private var tmdbEpisodeByIndex: [Int: TmdbEpisodeInfo] = [:]
    /// 站点集索引 → (季,集) 映射引用。
    @State private var episodeRefs: [(season: Int, episode: Int)] = []
    /// 播出日历全部单集（按播出日期排序）。
    @State private var calendarEpisodes: [TmdbEpisodeInfo] = []
    @State private var showCalendar = false
    @State private var detailAppeared = false
    @Environment(\.pageIsActive) private var pageIsActive
    @Environment(\.scenePhase) private var scenePhase

    /// 任一详情弹窗/抽屉盖住详情时，详情雾效/轮播/
    /// 骨架/花瓣全停，只显示的弹窗页运行。
    private var detailSheetPresented: Bool {
        showDownloadSelection || showEpisodeSheet
            || showSourceSwitch || showCalendar
            || selectedCast != nil || showSynopsisSheet
            || showTrailer || similarKeyword != nil
            || stillViewerIndex != nil
    }
    private var detailAnimationsActive: Bool {
        pageIsActive && detailAppeared
            && scenePhase == .active
            && !showFullScreen && !discEntering
            && !discExiting && !discRevealing
            && !discExitBlackHold && !discExitAnimationHold
            && !detailSheetPresented
    }
    @State private var selectedCast: CastMember?
    @State private var trailerKey: String?
    @State private var showTrailer = false
    @State private var similarItems: [TmdbSimilarItem] = []
    @State private var similarKeyword: String?
    @State private var stillViewerIndex: Int?
    @State private var episodeRangeStart = 0
    /// 选集行已停靠的集：看哪集停哪集，退出回来不
    /// 重新找一遍（用户 2026-12-15）。
    @State private var episodeRowParkedIndex: Int?
    /// 选集行滚动位置绑定：LazyHStack scrollTo
    /// 未物化目标不落位，退出后要手动划过去
    /// （用户 2026-12-16）。scrollPosition(id:)
    /// 直接钉到当前集。
    @State private var episodeScrollID: Int?
    /// 跨源兜底搜索进行中（豆瓣推荐等无详情 id 的条目点开时）。
    @State private var isResolvingFallback = false
    /// 已尝试过跨源兜底的入参影片，避免失败后反复搜索；手动重试时清除。
    @State private var fallbackAttemptedIDs: Set<String> = []

    /// 当前影片（换源后为新源影片，收藏/追剧/历史均以它为键）。
    private var effectiveVideo: Movie.Video { switchedVideo ?? video }
    /// 强调色：统一种子色（收藏/追剧图标、弹窗选中态、错误按钮等
    /// 选框/文字/图标/按钮/徽标全走种子色，不随海报取色；
    /// 海报取色保留整页背景底 backdropTintColor 与票根动画）。
    private var primary: Color { seedColor }
    /// 种子色（正在播放线框/选集标题/日历笔刷，不随海报取色）。
    private var seedColor: Color {
        _ = seedColorHex
        return AppTheme.primary
    }
    private var info: VodInfo? { viewModel.vodInfo }
    private var displayName: String {
        let name = info?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? effectiveVideo.name : name
    }
    private var displayPic: String {
        // TMDB 背景图优先（Hero/模糊底），无则站点海报。
        if let backdrop = tmdbMatch?.backdropURL?.absoluteString { return backdrop }
        let pic = info?.pic.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return pic.isEmpty ? effectiveVideo.pic : pic
    }

    /// 来源站点名（选集标题行右侧展示，点开换源弹窗）。
    private var sourceName: String {
        ApiConfig.shared.getSource(key: effectiveVideo.sourceKey)?.name ?? ""
    }

    /// 站点配置 danmaku=0 时关该站弹幕。
    private var danmakuSiteEnabled: Bool {
        ApiConfig.shared.getSource(key: effectiveVideo.sourceKey)?.isDanmakuEnabled ?? true
    }

    /// 详情身份（TMDB 匹配 + 指定集季集映射）：
    /// 播放器身份、详情预热、下一集预热/备机共用
    /// 同一构造，防各处季集口径分叉标记错集。
    private func theOtherDBIdentity(
        for index: Int
    ) -> TheOtherDBIdentity? {
        tmdbMatch.map { match in
            TheOtherDBIdentity(
                tmdbId: match.id,
                mediaType: match.mediaType,
                season: match.mediaType == "movie" ? 0
                    : (tmdbEpisodeByIndex[index]?
                        .seasonNumber
                       ?? parsedEpisodeRef(index: index)?
                        .season ?? 1),
                episode: match.mediaType == "movie" ? 0
                    : (tmdbEpisodeByIndex[index]?
                        .episodeNumber
                       ?? parsedEpisodeRef(index: index)?
                        .episode
                       ?? index + 1))
        }
    }

    private var theOtherDBDetailIdentity: TheOtherDBIdentity? {
        theOtherDBIdentity(
            for: viewModel.selectedEpisodeIndex)
    }

    /// 下一集身份：播放中预热其社区标记，自动切集
    /// 时片头尾已已知、直接作起播点，不先播文件头
    /// 再 seek；备机/预载同认此身份取标记。
    private var theOtherDBNextIdentity: TheOtherDBIdentity? {
        let next = viewModel.selectedEpisodeIndex + 1
        guard viewModel.currentEpisodes.indices
            .contains(next) else { return nil }
        return theOtherDBIdentity(for: next)
    }

    private var danmakuPreloadKey: String {
        let context = fullScreenHostContext
        return [displayName, context.episodeName,
                context.danmakuCorrectedTitle,
                "\(context.danmakuSeason)",
                "\(context.danmakuEpisodeNumber)",
                "\(viewModel.selectedEpisodeIndex)",
                "\(viewModel.currentEpisodes.count)"]
            .joined(separator: "|")
    }

    private func preloadDanmaku() async {
        let danmakuOn = UserDefaults.standard.object(
            forKey: HawkConfig.DANMAKU_ON) as? Bool ?? true
        guard danmakuOn, danmakuSiteEnabled,
              !viewModel.currentEpisodes.isEmpty else { return }
        // 让详情首屏/海报先占带宽，稍延后预载。
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard !Task.isCancelled else { return }
        let context = fullScreenHostContext
        await DanmakuService.preload(
            title: displayName, episode: context.episodeName,
            correctedTitle: context.danmakuCorrectedTitle,
            season: context.danmakuSeason,
            episodeNumber: context.danmakuEpisodeNumber)
        // 下一集顺带预载，切集免等。
        let nextIndex = viewModel.selectedEpisodeIndex + 1
        guard viewModel.currentEpisodes.indices.contains(nextIndex),
              !Task.isCancelled else { return }
        let nextName = viewModel.currentEpisodes[nextIndex].name
            .trimmingCharacters(in: .whitespacesAndNewlines)
        await DanmakuService.preload(
            title: displayName,
            episode: nextName.isEmpty
                ? "第\(nextIndex + 1)集" : nextName,
            correctedTitle: context.danmakuCorrectedTitle,
            season: context.danmakuSeason,
            episodeNumber: context.danmakuEpisodeNumber > 0
                ? context.danmakuEpisodeNumber + 1 : 0)
    }

    /// 头图取竖海报还是横 backdrop：iPad（容器短边≥600，排除
    /// iPhone 横屏与分屏窄窗）按方向取图——竖屏竖海报、横屏
    /// 横 backdrop（用户 2026-12-17），不再因 iPad 竖屏宽≥700
    /// 一律 backdrop，此规则在 iPad 上优先于详情封面样式设置；
    /// 其余尺寸维持旧口径（宽≥700 或横向背景图档用 backdrop）。
    private func detailHeroUsesVerticalPoster(size: CGSize) -> Bool {
        #if os(iOS)
        if min(size.width, size.height) >= 600 {
            return size.height >= size.width
        }
        #endif
        return size.width < 700 && TmdbSettings.detailCoverStyle != 1
    }

    /// 头图当前海报 URL：按海报展示样式取 TMDB 海报组——固定取首张、
    /// 随机按片名稳定取一张、轮播按滑动下标取（仅详情页）；
    /// 无 TMDB 海报组回退背景图/站点海报。
    private func detailHeroPosterURL(size: CGSize) -> URL? {
        guard let match = tmdbMatch, !match.posterPaths.isEmpty else {
            return tmdbMatch?.backdropURL ?? URL.posterURL(from: displayPic)
        }
        // 横 backdrop 档；iPad 竖屏走下方竖海报（同首页选图
        // selectedPosterPath 口径），轮播档从同图起轮换。
        if !detailHeroUsesVerticalPoster(size: size) {
            return match.backdropURL
                ?? match.selectedPosterURL(name: displayName, size: "w1280")
                ?? URL.posterURL(from: displayPic)
        }
        let rollURLs = detailPosterRollURLs(size: size)
        if !rollURLs.isEmpty {
            let index = detailPosterRollIndex % rollURLs.count
            return rollURLs[index]
        }
        return match.selectedPosterURL(name: displayName, size: "w1280")
            ?? match.backdropURL ?? URL.posterURL(from: displayPic)
    }

    /// 轮播池 URL（已按选中图旋转，rollIndex 直接索引）：
    /// 仅海报样式=轮播且头图显示竖海报、池内多于一张时
    /// 非空；轮播只在选图池内转（有无字海报时池=无字组，
    /// 对齐安卓详情轮播只用无字海报），不会轮到带字海报。
    private func detailPosterRollURLs(size: CGSize) -> [URL] {
        guard TmdbSettings.posterStyle == 2,
              detailHeroUsesVerticalPoster(size: size),
              let match = tmdbMatch else { return [] }
        let pool = match.preferredPosterPaths
        guard pool.count > 1 else { return [] }
        let base = pool.firstIndex(
            of: match.selectedPosterPath(name: displayName) ?? "") ?? 0
        let rotated = Array(pool[base...]) + Array(pool[..<base])
        let urls = rotated.compactMap {
            TmdbSettings.imageURL(path: $0, size: "w1280")
        }
        return urls.count == pool.count ? urls : []
    }

    /// 头图海报：TMDB 竖版原图优先，无则背景图/站点海报；
    /// 底部长羽化渐隐融入整页取色底。轮播档同首页滑动
    /// （原生分页物理+进场静止裁切揭露+旧页 0.5 视差，
    /// 用户 2026-12-25），手动可滑、自动同路滑动。
    /// 旧版 72%→100% 单段线性羽化：起点斜率从 0 突变到线性，
    /// 亮海报上就是一条横直线（真机 2026-12-12 截图红框）。
    /// 改与首页同口径共用长羽化曲线：羽化带拉长到约 300
    /// （原约 150），24 段采样缓动、起止斜率归零消拐点。
    @ViewBuilder
    private func heroPoster(width: CGFloat, height: CGFloat,
                            containerSize: CGSize,
                            featherExtension: CGFloat = 0) -> some View {
        let rollURLs = detailPosterRollURLs(size: containerSize)
        Group {
            if rollURLs.isEmpty {
                heroPosterPage(
                    posterURL: detailHeroPosterURL(size: containerSize),
                    width: width, height: height,
                    featherExtension: featherExtension)
            } else {
                DetailPosterCarousel(
                    urls: rollURLs,
                    index: $detailPosterRollIndex,
                    width: width, height: height,
                    featherExtension: featherExtension,
                    autoGeneration: detailPosterAutoGeneration,
                    onSettled: { detailPosterDragEndCount += 1 }
                ) { url in
                    heroPosterPage(
                        posterURL: url, width: width, height: height,
                        featherExtension: featherExtension)
                }
            }
        }
        // Rex 下拉（同首页，用户 2026-12-12）：只放大海报并
        // 上移抵消下拉位移盖住屏幕顶，不露取色底；Logo/信息/
        // 按钮/以下内容不放大只随滚动下移，松手随回弹还原。
        // 详情无刷新机制，不加震动触发。延展条同变换跟随。
        .scaleEffect(reduceMotion ? 1 : 1 + min(detailPullDistance, 160) / 640,
                     anchor: .top)
        .offset(y: -detailPullDistance)
        .clipShape(TopExtendedClip(extra: detailPullDistance + 2,
                                   bottomExtra: featherExtension))
    }

    /// 头图单页（轮播三页共用同一铺法/羽化，滑动只改
    /// 图层 transform/mask，页内容不重设）。
    private func heroPosterPage(posterURL: URL?,
                                width: CGFloat, height: CGFloat,
                                featherExtension: CGFloat) -> some View {
        // iPad 竖屏（featherExtension>0，用户 2026-12-17 更正为
        // 竖屏）：羽化拉大并从 Logo 上沿开始。Logo 上沿约在
        // 海报底上方 144（Logo110+间距10+元信息约16+底距8），
        // 羽化带自此向下延展到海报底以下 featherExtension，
        // 带长约 144+160=304（旧约 238、起点在 Logo 上方约
        // 94）；延展条镜像续接同一张图底部（构图/裁剪不变），
        // 垫在评分/简介/播放行之后淡入取色底，内容行后绘制、
        // 压在延展条之上。其它尺寸走旧公式、无延展条。
        let logoTopY = height - 144
        let bandLength = 144 + featherExtension
        let featherStart = min(max(1 - 210 / max(height, 1), 0.42), 0.66)
        // 内层蒙版与外层羽化同起点：旧 0.55 起点在 iPad 竖屏
        // Logo 上方约 170 就开始淡图，Logo 区海报已淡大半。
        let innerMask: LinearGradient = featherExtension > 0
            ? HeroCarouselView.featherSegmentMask(
                startY: logoTopY, bandLength: bandLength,
                frameHeight: height, exponent: nil)
            : LinearGradient(
                stops: [.init(color: .black, location: 0.55),
                        .init(color: .clear, location: 1)],
                startPoint: .top, endPoint: .bottom)
        let outerMask: LinearGradient = featherExtension > 0
            ? HeroCarouselView.featherSegmentMask(
                startY: logoTopY, bandLength: bandLength,
                frameHeight: height)
            : HeroCarouselView.longFeatherMask(start: featherStart)
        return heroPosterContent(posterURL: posterURL, innerMask: innerMask)
        .brightness(0.03)
        .saturation(1.08)
        .frame(width: width, height: height)
        .clipped()
        .mask(outerMask)
        // 羽化延展条：同图底部一段镜像续接（海报图在框底以下
        // 无内容，镜像保证接缝连续、构图/裁剪不变），内/外
        // 蒙版在镜像后按整带坐标续算，与主框拼成一条连续
        // 羽化带；不拦截点按。
        .overlay(alignment: .bottom) {
            if featherExtension > 0 {
                heroPosterContent(
                    posterURL: posterURL,
                    innerMask: LinearGradient(
                        colors: [.white, .white],
                        startPoint: .top, endPoint: .bottom))
                .brightness(0.03)
                .saturation(1.08)
                .frame(width: width, height: height)
                .offset(y: -(height - featherExtension))
                .frame(width: width, height: featherExtension,
                       alignment: .top)
                .clipped()
                .scaleEffect(x: 1, y: -1)
                .mask(HeroCarouselView.featherSegmentMask(
                    startY: logoTopY, bandLength: bandLength,
                    frameHeight: featherExtension,
                    offsetY: height, exponent: nil))
                .mask(HeroCarouselView.featherSegmentMask(
                    startY: logoTopY, bandLength: bandLength,
                    frameHeight: featherExtension, offsetY: height))
                .offset(y: featherExtension)
                .allowsHitTesting(false)
            }
        }
    }

    /// 头图内容（主框与羽化延展条共用同一张图/占位，内层
    /// 蒙版由调用方按整带坐标传入）。轮播淡入淡出：按 URL
    /// 给身份，旧图淡出新图淡入交叉（旧版同身份换图
    /// loadedImage 直接替换是硬切，.transition 不触发）；
    /// 轮播池已预取，新图首帧命中缓存不闪占位。
    private func heroPosterContent(posterURL: URL?,
                                   innerMask: LinearGradient,
                                   topAlignedSize: CGSize? = nil,
                                   frameAlignment: Alignment = .top,
                                   clipToFrame: Bool = true)
        -> some View {
        CachedAsyncImage(
            url: posterURL,
            // 长边 1920=w1280 竖海报原图长边；旧 1600 把宽
            // 压到约 1067px，低于手机屏宽像素，有缓存也糊。
            maxPixelSize: 1920,
            keepPreviousOnURLChange: true,
            previewURLs: [URL.posterURL(from: effectiveVideo.pic)]
                .compactMap { $0 }
        ) { image in
            if let topAlignedSize {
                // iPad 定框 fill 放大：横屏顶对齐底裁，
                // 竖屏居中裁上下裁（用户 2026-12-18 改回
                // 中间裁剪）；羽化蒙版由调用方在定框后
                // 统一挂，锚点按框算。
                image.resizable().aspectRatio(contentMode: .fill)
                    .frame(width: topAlignedSize.width,
                           height: topAlignedSize.height,
                           alignment: frameAlignment)
                    // iPad 羽化延展时不裁框底：同图在框下
                    // 连续露出到选集卡片上沿，裁剪锚点不变。
                    .clipShape(TopExtendedClip(
                        extra: 0,
                        bottomExtra: clipToFrame ? 0 : 10000))
            } else {
                image.resizable().aspectRatio(contentMode: .fill)
                    .mask(innerMask)
            }
        } placeholder: {
            // 首帧先顶卡片小图缓存（540 档同步命中），大图就绪替换。
            if let seed = CachedAsyncImage<AnyView, AnyView>.cachedImage(
                url: URL.posterURL(from: effectiveVideo.pic), maxPixelSize: 540) {
                #if os(macOS)
                Image(nsImage: seed).resizable().aspectRatio(contentMode: .fill)
                .mask(innerMask)
                #else
                if let topAlignedSize {
                    Image(uiImage: seed).resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: topAlignedSize.width,
                               height: topAlignedSize.height,
                               alignment: frameAlignment)
                        .clipShape(TopExtendedClip(
                            extra: 0,
                            bottomExtra: clipToFrame ? 0 : 10000))
                } else {
                    Image(uiImage: seed).resizable()
                        .aspectRatio(contentMode: .fill)
                        .mask(innerMask)
                }
                #endif
            } else if let topAlignedSize {
                Rectangle().fill(backdropTintColor)
                    .frame(width: topAlignedSize.width,
                           height: topAlignedSize.height)
            } else {
                Rectangle().fill(backdropTintColor)
            }
        }
    }

    /// iPad 海报头：横屏对齐首页铺法（用户 2026-12-18
    /// 选定）——图框含羽化延展段，fill 铺满整框后
    /// 顶对齐、左右裁，羽化蒙版终点与图框底重合，
    /// 消除 12.9" 横屏图底 alpha 约 21% 戛然而止的
    /// 硬边；竖屏保持原口径居中 fill 上下裁（同法改
    /// 延展框会下移画面，见 posterImageFrameHeight），
    /// 无大海报回退封面靠镜像延展条。羽化起点不变
    /// （Logo 顶上方约 44），带尾延展到选集卡片图
    /// 中间（横竖屏同口径，用户 2026-12-18 17:41）：
    /// 同图垫在分隔线/简介/五键/选集标题与卡片上半
    /// 之后（后绘内容压其上，卡片可读）；布局高仍为
    /// 海报框高，延展不占位、不拦截点按，信息块与
    /// 首屏卡片露出量不变。下拉放大同手机。取图口径
    /// 不变（无字优先/尺寸档/轮播照旧），种子占位图
    /// 同定框同裁剪锚点。仅 iPad 分支调用，手机走
    /// phoneHero/heroPoster 原路径零变化。
    @ViewBuilder
    private func padHeroPoster(width: CGFloat, height: CGFloat,
                               containerSize: CGSize,
                               layout: DetailHeroLayout) -> some View {
        let rollURLs = detailPosterRollURLs(size: containerSize)
        Group {
            if rollURLs.isEmpty {
                padHeroPosterPage(
                    posterURL: detailHeroPosterURL(size: containerSize),
                    width: width, height: height, layout: layout)
                .allowsHitTesting(false)
            } else {
                // iPad 竖屏轮播同首页滑动（横屏 backdrop
                // 不轮播、rollURLs 为空走单页原路径）。
                DetailPosterCarousel(
                    urls: rollURLs,
                    index: $detailPosterRollIndex,
                    width: width, height: height,
                    featherExtension: layout.featherExtension,
                    autoGeneration: detailPosterAutoGeneration,
                    onSettled: { detailPosterDragEndCount += 1 }
                ) { url in
                    padHeroPosterPage(
                        posterURL: url, width: width,
                        height: height, layout: layout)
                }
            }
        }
        .scaleEffect(reduceMotion ? 1 : 1 + min(detailPullDistance, 160) / 640,
                     anchor: .top)
        .offset(y: -detailPullDistance)
        // 布局高收回海报框高，延展段溢出到下方内容
        // 背后；裁剪只放开顶部下拉量与底部延展量。
        .frame(width: width, height: height, alignment: .top)
        .clipShape(TopExtendedClip(
            extra: detailPullDistance + 2,
            bottomExtra: layout.featherExtension))
    }

    /// iPad 头图单页（轮播三页共用）。
    private func padHeroPosterPage(posterURL: URL?,
                                   width: CGFloat, height: CGFloat,
                                   layout: DetailHeroLayout) -> some View {
        let extendedHeight = height + layout.featherExtension
        // 无 TMDB 大海报回退卡片封面：竖屏方形/横图封面
        // fill 后框下无溢出像素（见
        // needsMirroredFeatherExtension），主图裁回框内，
        // 框下改镜像延展条续接羽化；其余情形同图溢出
        // 连续露出不变。
        let mirroredExtension =
            DetailHeroLayout.needsMirroredFeatherExtension(
                isPad: layout.isPad, isWide: layout.isWide,
                hasVerticalPoster: tmdbMatch.map {
                    !$0.posterPaths.isEmpty
                } ?? false)
        return heroPosterContent(
                posterURL: posterURL,
                innerMask: LinearGradient(
                    colors: [.white, .white],
                    startPoint: .top, endPoint: .bottom),
                // 横屏定框含延展段（posterImageFrameHeight
                // =框高+延展），fill 铺满到羽化终点；
                // 竖屏定框=框高原样。种子占位图同走此
                // 定框（heroPosterContent placeholder）。
                topAlignedSize: CGSize(
                    width: width,
                    height: layout.posterImageFrameHeight),
                frameAlignment: layout.posterTopAligned
                    ? .top : .center,
                // 横屏图框底=羽化终点，裁回框内不溢出；
                // 竖屏镜像时裁回框内，其余放开框底让同图
                // 溢出连续露出（原口径不变）。
                clipToFrame: mirroredExtension || layout.isWide)
        .brightness(0.03)
        .saturation(1.08)
        // 定框含延展段再挂整带蒙版：起点/带长按布局
        // 坐标，带尾在选集卡片图中间走完到纯取色底。
        .frame(width: width, height: extendedHeight,
               alignment: .top)
        .mask(HeroCarouselView.featherSegmentMask(
            startY: layout.featherStartY,
            bandLength: layout.featherBandLength,
            frameHeight: extendedHeight))
        // 镜像延展条（仅竖屏回退封面）：同图底部一段
        // 镜像续接框下延展段，蒙版按整带坐标续算，与
        // 主框拼成一条连续羽化带到选集卡片图中间；
        // 接缝在分隔线处像素连续，不拦截点按。种子
        // 占位图同裁剪镜像，大图就绪后同位置替换。
        .overlay(alignment: .bottom) {
            if mirroredExtension {
                heroPosterContent(
                    posterURL: posterURL,
                    innerMask: LinearGradient(
                        colors: [.white, .white],
                        startPoint: .top, endPoint: .bottom),
                    topAlignedSize: CGSize(
                        width: width, height: height),
                    frameAlignment: .center,
                    clipToFrame: true)
                .brightness(0.03)
                .saturation(1.08)
                .frame(width: width, height: height)
                .offset(y: -(height - layout.featherExtension))
                .frame(width: width,
                       height: layout.featherExtension,
                       alignment: .top)
                .clipped()
                .scaleEffect(x: 1, y: -1)
                .mask(HeroCarouselView.featherSegmentMask(
                    startY: layout.featherStartY,
                    bandLength: layout.featherBandLength,
                    frameHeight: layout.featherExtension,
                    offsetY: height))
                .allowsHitTesting(false)
            }
        }
    }

    private var displayYear: String {
        let year = (info?.year ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return year.isEmpty ? effectiveVideo.year : year
    }
    /// vod_en 别名（TMDB 匹配第二候选名）：详情数据优先，
    /// 无则列表条目带入的 en。
    private var displayAltName: String {
        let en = (info?.en ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return en.isEmpty ? effectiveVideo.en : en
    }
    private var isFollowing: Bool { followStore.isFollowing(effectiveVideo) }

    var body: some View {
        detailLifecycle(detailSheets(detailRoot))
        #if os(iOS)
        // 出场收尾保持期（快照盖层淡出+0.25 秒）状态栏
        // 继续隐藏：快照不含状态栏，旧版 finish 翻
        // discExiting=false 后转场窗一撤状态栏就压在
        // 淡出中的快照上先跳出来，iPad 状态栏区大、
        // 与盖层淡出同帧成闪一下（用户 2026-12-21）。
        // 保持期满真页静止露出后系统再淡入。
        .statusBarHidden(discEntering || discExiting
                         || discExitStatusBarHold)
        #endif
    }

    private var detailRoot: some View {
        GeometryReader { geometry in
            // 海报头几何按原生化前口径（同首页 legacyContainerSize）：
            // 原生 toolbar 占掉的安全区不算进容器高折减，否则
            // 海报头按比例算矮、羽化与 Logo 起整页内容上移，
            // 选集卡片离屏底太远（用户 2026-12-12 纠正）。
            let containerSize = geometry.legacyContainerSize
            // 屏高：GeometryReader 全局底边 + 底部安全区，播放/
            // 四键行过屏幕中线切换量用（同首页口径）。
            let screenHeight = geometry.frame(in: .global).maxY
                + geometry.safeAreaInsets.bottom
            ZStack(alignment: .top) {
                // 整页海报取色底 + 上滑双主题底色渐变（同首页 Rex
                // 机制，第 13 条）：浅色渐近白、深色渐深蓝黑
                // （Yimi Music 原色）；文字/图标在播放/四键行过
                // 屏幕中线时直接切换，不随底色插值（见
                // pageTextColor）。
                // 出场交棒后放大的是真详情页本体（对齐
                // YMBox exitReveal，用户 2026-12-15 纠正：
                // 光碟封面用海报图，交棒点封面变真详情页
                // 放大铺满，一直是真页不是快照）：黑底垫
                // 在真页下，窗口还没长满时外面纯黑。
                AnimatedMistBackground(heroColor: backdropTintColor,
                                       heroProgress: (scrollProgress(size: containerSize) * 48).rounded() / 48,
                                       // 上滑后终点背景上加 YMMusic 两团雾随进度淡入（同首页，用户 2026-12-12）。
                                       scrollMists: true,
                                       // 出场收尾淡出完成后的保持期
                                       // 内雾效不恢复：finish 时
                                       // showFullScreen/discRevealing
                                       // 已翻 false，雾团在快照交叉
                                       // 淡出中途恢复漂移、相位跳变
                                       // 透过半透快照成详情闪一下
                                       // （用户 2026-12-19 回归报告；
                                       // 手势层/状态栏退回均未动此
                                       // 路径，收尾同帧叠加才是源）。
                                       mistPaused: !detailAnimationsActive)
                    .ignoresSafeArea()
                    .opacity((discExiting || showFullScreen)
                             && !discRevealing ? 0 : 1)

                // 入场不再整页放大（旧 1.25 倍与光碟收碟曲线
                // 不一致、整页重绘掉帧）：内容静止，光碟覆盖层
                // 从海报头几何收碟、黑底同步压下。播放层挂载
                // 期间真页隐藏：进场结束撤窗与播放器首帧之间
                // 露一帧横屏海报图（用户 2026-12-15），隐藏后
                // 只剩黑底+缓冲花瓣。
                content(size: containerSize, topInset: geometry.safeAreaInsets.top)
                    .environment(\.pageIsActive, detailAnimationsActive)
                    .opacity((discExiting || showFullScreen)
                             && !discRevealing ? 0 : 1)

                // 顶部返回/收藏：首页同款真玻璃，固定不随上滑滑出（Rex 口径）。
                // 位置与首页站点行对齐：GeometryReader 已在安全区内，
                // 旧版顶距再加 safeAreaInsets.top，整行比首页低一个
                // 状态栏高度（用户 2026-12-12 报告位置未调整）。现行
                // 高 52 容纳命中区，顶距 4、横距 12，视觉圆（44）的
                // 上/左边缘与首页站点行（顶 8、横 16）完全对齐。
                // iOS 26 原生 toolbar 承接返回/收藏（见
                // nativeTopBarContent），overlay 只在低版本/macOS
                // 显示自绘圆钮。
                // 出场全程提前挂载（黑窗+播放 cover 双层
                // 盖住，看不见）：只 reveal 段挂载只有
                // 0.26 秒物化窗，偶发赶不上淡出、返回/
                // 收藏闪一下（用户 2026-12-19 二十几次
                // 出现两次）；出场起挂载多黑屏等待+出碟
                // 约 0.8 秒，玻璃与几何早落定。
                if !usesNativeTopBar
                    && (!showFullScreen || discExiting) {
                    topBar
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                        .zIndex(2)
                }

                // 顶部固定黑渐变遮罩：高 = 状态栏 + 24，alpha .32 随滚动
                // 300 内淡出。同长羽化缓动曲线，尾端无拐点横线。
                HeroCarouselView.longFeatherMask(start: 0, color: .black,
                                                 peakOpacity: topScrimAlpha,
                                                 exponent: 1)
                .frame(height: geometry.safeAreaInsets.top + 24)
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)

                if let toastMessage {
                    toastView(toastMessage)
                }
                if let ticketData {
                    FollowTicketOverlay(data: ticketData, playToken: ticketToken) {
                        self.ticketData = nil
                    }
                    .zIndex(4)
                }
                if let removedToastText {
                    FollowRemovedToast(text: removedToastText, playToken: removedToken) {
                        self.removedToastText = nil
                    }
                    .zIndex(4)
                }
            }
            // 交棒后真页等比缩放+圆角窗口裁切长开
            // （DiscRevealModifier，YMBox 同式）。
            .modifier(DiscRevealModifier(
                progress: discRevealing ? discRevealProgress : 1,
                active: discRevealing,
                size: containerSize))
            .background {
                if discRevealing || showFullScreen || discEntering
                    || discExiting || discExitBlackHold {
                    Color.black.ignoresSafeArea()
                }
            }
            .onChange(of: [containerSize.width, containerSize.height,
                           screenHeight],
                      initial: true) { _, sizes in
                if detailContainerWidth != sizes[0] {
                    detailContainerWidth = sizes[0]
                }
                if detailContainerHeight != sizes[1] {
                    detailContainerHeight = sizes[1]
                }
                if detailScreenHeight != sizes[2] {
                    detailScreenHeight = sizes[2]
                }
            }
        }
    }

    /// 弹窗修饰链抽出独立函数，避免 body 表达式过长 type-check 超时。
    private func detailSheets<V: View>(_ content: V) -> some View {
        content
        #if os(iOS)
        // iOS 26：原生 toolbar 液态玻璃返回/收藏（同首页顶栏口径，
        // 透明度跟随系统清透/着色/降低透明度），导航栏背景隐藏、
        // 海报仍延伸到栏下；低版本隐藏系统导航栏走自绘圆钮。
        // dock 两条路径都隐藏。
        // 出场全程原生顶栏提前挂载（黑窗+播放 cover
        // 双层盖住看不见）：旧版 showFullScreen 期间
        // 摘掉、finish 才挂载，安全区几何在收尾才变、
        // 液态玻璃物化与快照烘焙的返回/收藏图标在
        // 淡出中交叉闪一下（用户 2026-12-19）。只
        // reveal 段挂载物化窗仅 0.26 秒，二十几次仍
        // 闪两次；改出场一开始就挂载，黑屏等待转屏
        // +出碟约 0.8 秒全藏在不透明黑窗下，淡出时
        // 真图标已与快照同位落定。播放中（未出场）
        // 仍摘掉，顶栏
        // 不透到播放层。
        .detailTopBar(native: usesNativeTopBar
                      && (!showFullScreen || discExiting)) { nativeTopBarContent }
        .toolbar(.hidden, for: .tabBar)
        // 详情全屏：通知根视图隐藏悬浮 dock（旧版 dock 浮层一直盖在
        // 详情底部，看起来不是全屏）。
        .preference(key: DockHiddenPreferenceKey.self, value: true)
        #endif
        .sheet(isPresented: $showDownloadSelection) {
            if let info {
                DownloadSelectionView(info: info, flag: viewModel.selectedFlag,
                                      selectedIndex: viewModel.selectedEpisodeIndex, manager: .shared,
                                      primary: primary)
            }
        }
        // 选集弹窗（对齐 YMBox 横屏右侧抽屉；竖屏系统 sheet
        // 半屏玻璃→上滑全屏流光壁纸，用户 2026-12-12）。
        .episodeSheetPresenter(isPresented: $showEpisodeSheet) {
            DetailEpisodeSheet(
                    title: displayName,
                    flags: viewModel.flags,
                    selectedFlag: viewModel.selectedFlag,
                    episodes: viewModel.currentEpisodes,
                    selectedIndex: viewModel.selectedEpisodeIndex,
                    isPlaying: viewModel.isPlaying,
                    qualityOptions: viewModel.qualityOptions,
                    selectedQualityId: viewModel.selectedQualityId,
                    primary: primary,
                    episodeMetaByIndex: tmdbEpisodeByIndex,
                    episodeMetaByNumber: episodeMetaByNumber,
                    overPlayer: false,
                    onSelectFlag: { flag in
                        viewModel.selectFlag(flag)
                        if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
                    },
                    onSelectQuality: { option in
                        viewModel.selectQuality(option)
                        if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
                    },
                    onSelectEpisode: { index in
                        playEpisode(index: index, afterSheetDismiss: true)
                    },
                    onClose: { showEpisodeSheet = false },
                    inSystemSheet: true
                )
        } drawerContent: {
            DetailEpisodeSheet(
                title: displayName,
                flags: viewModel.flags,
                selectedFlag: viewModel.selectedFlag,
                episodes: viewModel.currentEpisodes,
                selectedIndex: viewModel.selectedEpisodeIndex,
                isPlaying: viewModel.isPlaying,
                qualityOptions: viewModel.qualityOptions,
                selectedQualityId: viewModel.selectedQualityId,
                primary: primary,
                episodeMetaByIndex: tmdbEpisodeByIndex,
                episodeMetaByNumber: episodeMetaByNumber,
                overPlayer: false,
                onSelectFlag: { flag in
                    viewModel.selectFlag(flag)
                    if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
                },
                onSelectQuality: { option in
                    viewModel.selectQuality(option)
                    if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
                },
                onSelectEpisode: { index in
                    playEpisode(index: index, afterSheetDismiss: true)
                },
                onClose: { showEpisodeSheet = false }
            )
        }
        .sheet(isPresented: $showSourceSwitch) {
            DetailSourceSwitchSheet(
                keyword: displayName,
                currentVideo: effectiveVideo,
                primary: primary,
                onSelect: { newVideo in
                    showSourceSwitch = false
                    switchSource(to: newVideo)
                }
            )
        }
        .sheet(isPresented: $showCalendar) {
            DetailCalendarSheet(
                title: displayName,
                posterURL: tmdbMatch?.selectedPosterURL(name: displayName, size: "w500")
                    ?? URL.posterURL(from: displayPic),
                seasonNumber: currentSeasonNumber,
                totalEpisodes: tmdbMatch?.episodeCountTotal ?? calendarEpisodes.count,
                synopsis: synopsis,
                doubanRating: Self.doubanRating(in: noteText),
                tmdbRating: tmdbMatch?.ratingText,
                networkName: tmdbMatch?.networks?.first?.name,
                networkLogoURL: tmdbMatch?.networks?.first?.logoURL,
                brushColor: seedColor,
                episodes: calendarEpisodes,
                primary: primary,
                playableIndex: { siteIndex(season: $0.seasonNumber, episode: $0.episodeNumber) },
                onPlay: { index in
                    showCalendar = false
                    playEpisode(index: index, afterSheetDismiss: true)
                }
            )
        }
        .sheet(item: $selectedCast) { member in
            DetailCastSheet(member: member, primary: primary)
        }
        .sheet(isPresented: $showSynopsisSheet) {
            synopsisSheet
        }
        .sheet(isPresented: $showTrailer) {
            if let trailerKey {
                DetailTrailerSheet(title: displayName, youtubeKey: trailerKey)
            }
        }
        .sheet(item: Binding(
            get: { similarKeyword.map { SimilarKeywordBox(keyword: $0) } },
            set: { similarKeyword = $0?.keyword }
        )) { box in
            DetailSourceSwitchSheet(
                keyword: box.keyword,
                currentVideo: effectiveVideo,
                primary: primary,
                onSelect: { newVideo in
                    similarKeyword = nil
                    switchSource(to: newVideo)
                }
            )
        }
        .sheet(item: Binding(
            get: { stillViewerIndex.map { StillIndexBox(index: $0) } },
            set: { stillViewerIndex = $0?.index }
        )) { box in
            DetailStillViewer(paths: tmdbMatch?.backdropPaths ?? [],
                              initialIndex: box.index)
        }
        #if os(macOS)
        .toolbar((showFullScreen || pendingMacWindowFullScreen) ? .hidden : .visible, for: .windowToolbar)
        #endif
    }

    /// 生命周期修饰链抽出独立函数（同上）。再拆两段：
    /// 基础生命周期 + 播放 overlay，单链过长会触发编译器
    /// type-check 超时（2026-12-15 攒批三连失败）。
    private func detailLifecycle<V: View>(_ content: V) -> some View {
        detailPlayerOverlay(detailLifecycleBase(content))
    }

    private func detailLifecycleBase<V: View>(_ content: V) -> some View {
        content
        .task(id: effectiveVideo.resourceID) {
            CrashLogStore.breadcrumb("详情加载开始")
            await loadCurrentVideo()
            CrashLogStore.breadcrumb(
                "详情加载完成 集数\(viewModel.currentEpisodes.count)")
        }
        .task(id: detailHeroPosterURL(size: detailContainerSize)?.absoluteString ?? displayPic) {
            await extractPosterColor()
        }
        // 光碟转场预备（2026-12-17 原生化）：详情页空闲时
        // 预解码封面 + 提前拍详情快照，进场首帧不做同步
        // 整屏捕获/图片解码。海报换张（轮播/TMDB 到达）
        // 时 key 变化自动重备；播放/转场中不拍（会拍到
        // 播放层）。出场回详情后由 showFullScreen 变化再备。
        .task(id: "discPrep|\(discPosterURL?.absoluteString ?? "")") {
            #if os(iOS)
            DiscNativeTransitionView.prewarm(posterURL: discPosterURL)
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, !showFullScreen,
                  !discEntering, !discExiting else { return }
            DiscTransitionWindowController.shared
                .captureDetailSnapshot()
            #endif
        }
        .task(id: displayName + "|" + displayYear + "|" + displayAltName) {
            guard TmdbSettings.isActive else { tmdbMatch = nil; return }
            tmdbMatch = await TmdbService.shared.match(
                name: displayName, year: displayYear, altName: displayAltName)
            // 备机按片头点预 load 需试 TMDB 名口径的片头标记。
            viewModel.tmdbTitleForSkipMarks = tmdbMatch?.title ?? ""
        }
        // 后台补到 logo 回刷：已上屏的详情不必退出重进
        // 才出 logo（旧版 .task 只 await 一次，补到只写
        // 缓存不通知界面）。
        .onReceive(NotificationCenter.default
            .publisher(for: .tmdbLogoUpdated)
            .receive(on: DispatchQueue.main)) { note in
            guard let key = note.userInfo?["cacheKey"] as? String,
                  let updated = note.userInfo?["match"] as? TmdbMatch,
                  key == TmdbService.cacheKey(name: displayName,
                                              year: displayYear,
                                              altName: displayAltName)
            else { return }
            if var current = tmdbMatch, current.id == updated.id,
               current.mediaType == updated.mediaType {
                current.logoPath = updated.logoPath
                current.logoCheckedAt = updated.logoCheckedAt
                current.posterPaths = updated.posterPaths
                current.textlessPosterPaths =
                    updated.textlessPosterPaths
                current.backdropPath = updated.backdropPath
                current.backdropPaths = updated.backdropPaths
                tmdbMatch = current
            } else if tmdbMatch == nil {
                tmdbMatch = updated
            }
        }
        // 海报样式=轮播：仅详情头图 10 秒滑动轮换 TMDB 海报组
        // （同首页原生分页揭露滑动，用户 2026-12-25）；
        // 固定/随机档不启动。Reduce Motion 不自动轮换。
        // 落位计数进 id：手动/自动落位后重启 10 秒计时。
        .task(id: "posterRoll|\(tmdbMatch?.id ?? 0)|\(TmdbSettings.posterStyle)|\(detailHeroUsesVerticalPoster(size: detailContainerSize))|\(detailAnimationsActive)|\(detailPosterDragEndCount)") {
            // 门控开关重启任务不重置下标：回详情保留当前张。
            // 只在头图实际显示竖海报时轮播（iPad 横屏 backdrop
            // 不轮、旋转切回竖屏时 task 重启从首张起）。
            guard detailAnimationsActive,
                  TmdbSettings.posterStyle == 2, !reduceMotion,
                  detailHeroUsesVerticalPoster(size: detailContainerSize),
                  let match = tmdbMatch,
                  match.preferredPosterPaths.count > 1 else { return }
            // 预取整个轮播池（w1280/1920 档同头图口径），切图
            // 淡入首帧命中缓存，不闪站点图占位。
            ImageLoader.shared.prefetch(
                urls: match.preferredPosterPaths.compactMap {
                    TmdbSettings.imageURL(path: $0, size: "w1280")
                }, maxPixelSize: 1920)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { return }
                // 播放/光碟进出场期不轮播：详情在播放层下
                // 每 10 秒指令滑动重绘头图，
                // 与播放解码/转场抢主线程与合成器
                // （审计 2026-12-20）。
                guard detailAnimationsActive else { continue }
                // 指令轮播容器原生分页滑到下一张，落位
                // 回调提交下标并重启本计时。
                detailPosterAutoGeneration += 1
            }
        }
        .task(id: "\(tmdbMatch?.id ?? 0)|\(viewModel.currentEpisodes.count)") {
            await loadTmdbMetadata()
        }
        // 弹幕预载：进详情后台抓当前集+下一集进缓存，点播放
        // 直接上屏；TMDB 校正/集映射补齐后 key 变化自动补抓
        // （在途合并+缓存去重，不重复打源站）。
        .task(id: danmakuPreloadKey) {
            await preloadDanmaku()
        }
        // 标记/雪碧图预热：当前集+下一集身份已知即
        // 后台查版本/VTT 并并行预拉首选分片落盘，
        // 起播/自动切集时片头尾已已知直接作起播点；
        // 身份同步登记进 VM 供备机/预载取标记（登记
        // 不等防抖，预备可能先于预热任务启动）。
        // 选集快速滑动 300ms 防抖，预热仓内去重。
        .task(id: "\(theOtherDBDetailIdentity?.cacheKey ?? "")|\(theOtherDBNextIdentity?.cacheKey ?? "")") {
            let selected = viewModel.selectedEpisodeIndex
            if let identity = theOtherDBDetailIdentity {
                viewModel.theOtherDBIdentitiesByIndex[
                    selected] = identity
            }
            if let nextIdentity = theOtherDBNextIdentity {
                viewModel.theOtherDBIdentitiesByIndex[
                    selected + 1] = nextIdentity
            }
            guard theOtherDBDetailIdentity != nil
                || theOtherDBNextIdentity != nil
            else { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            if let identity = theOtherDBDetailIdentity {
                TheOtherDBPrewarm.shared
                    .prewarm(identity: identity)
            }
            if let nextIdentity = theOtherDBNextIdentity {
                TheOtherDBPrewarm.shared
                    .prewarm(identity: nextIdentity)
            }
        }
        .onAppear {
            detailAppeared = true
            CrashLogStore.breadcrumb("进详情页")
            DockVisibilityStore.shared.hide(dockToken)
        }
        .onDisappear { detailAppeared = false }
        .onChange(of: viewModel.errorMessage) { _, message in
            // 有详情时的播放类错误走 Toast；无详情时由空状态文案承载。
            if let message, !message.isEmpty, viewModel.vodInfo != nil {
                showToast(message)
            }
        }
        .onChange(of: viewModel.playbackNotice?.message) { _, message in
            if let message, !message.isEmpty {
                showToast(message)
            }
        }
        .onChange(of: viewModel.purifyNotice) { _, message in
            if let message, !message.isEmpty {
                showToast(message)
            }
        }
        .onChange(of: viewModel.playbackResolveFailedCount) { _, _ in
            // 解析失败自动换线（常开）：全屏播放中才换，
            // 换不了保留原错误态（重试/关闭）。
            guard showFullScreen else { return }
            // 解析失败时 playUrl 可能是上一集尾帧，禁止
            // 同地址缓存重试误重载旧集，直接重解析/换线。
            let beforeFlag = viewModel.selectedFlag
            if viewModel.autoSwitchLine(allowSameAddressRetry: false) {
                showToast(viewModel.selectedFlag == beforeFlag
                    ? "重试中"
                    : "线路切换至\(viewModel.selectedFlag)")
            }
        }
        .onChange(of: viewModel.playUrl) { _, url in
            maybeAutoOpenAudioMode(url: url)
        }
        // 进入详情后预加载（对齐 Rex）：详情加载完成/切线/
        // 选集变化且未在播放时预备当前集，点播放直接消费。
        .onChange(of: viewModel.currentEpisodes.count) { _, _ in
            if !showFullScreen { viewModel.scheduleDetailPreload() }
        }
        .onChange(of: viewModel.selectedFlag) { _, _ in
            if !showFullScreen { viewModel.scheduleDetailPreload() }
        }
        .onChange(of: viewModel.selectedEpisodeIndex) { _, _ in
            if !showFullScreen { viewModel.scheduleDetailPreload() }
        }
        .onChange(of: viewModel.isResolvingPlayback) { _, resolving in
            guard !resolving, let pending = pendingAutoNextURL
            else { return }
            pendingAutoNextURL = nil
            if pending == viewModel.playUrl {
                if audioMode {
                    // 排队期间在音频模式：按循环档执行，
                    // 不受自动连播开关管（同 handleMusicPlaybackEnded）。
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "音乐播完排队执行 解析已结束")
                    handleMusicPlaybackEnded()
                } else if AppSettings.autoPlayNext {
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "片尾自动切集排队执行 解析已结束")
                    playNextEpisodeIfNeeded()
                }
            }
        }
        .onChange(of: sharedAetherController.isAudioOnly) { _, audioOnly in
            if audioOnly {
                maybeAutoOpenAudioMode(url: viewModel.playUrl)
            }
        }
        .onChange(of: sharedAetherController.firstFrameURLString) { _, url in
            // 出首帧即播放成功：确认当前集并立即写继续观看，
            // 不等进度节流落盘。
            guard let url, url == viewModel.playUrl,
                  viewModel.isPlaying, !viewModel.isResolvingPlayback
            else { return }
            confirmHistoryEpisode()
        }
        .onDisappear { handleDetailDisappear() }
        .onChange(of: showFullScreen) { _, presented in
            // 返回退出全屏即停播：共享会话不留后台续播，详情页
            // 无小窗。进度先落历史再停（persist 依赖 isPlaying）。
            if !presented {
                // 光碟出场快照路径：重型清理推迟到快照
                // 淡出完成（见 discExitDeferTeardown），
                // 先让真详情帧提交，淡出不露黑垫。
                if discExitDeferTeardown {
                    discExitTeardownPending = true
                } else {
                    performExitTeardown()
                }
            }
        }
    }

    /// 播放层 overlay 段（与基础生命周期分开 type-check）。
    private func detailPlayerOverlay<V: View>(_ content: V) -> some View {
        content
        #if os(macOS)
        .overlay {
            if showFullScreen, let url = viewModel.playUrl {
                FullScreenPlayerView(
                    urlString: url,
                    headers: viewModel.playbackHeaders,
                    sourceSubtitles: viewModel.sourceSubtitles,
                    reloadToken: viewModel.playReloadToken,
                    startPosition: viewModel.resumeSeconds,
                    onProgressChanged: { seconds, duration in
                        handlePlaybackProgress(url: url, seconds, duration)
                    },
                    onPlaybackEnded: { handlePlaybackEnded(url: url) },
                    canPlayNext: canPlayNextEpisode,
                    onPlayNext: { _ = playNextEpisodeIfNeeded() },
                    systemController: sharedSystemController,
                    aetherController: sharedAetherController,
                    onCloseRequested: closeMacFullScreenOverlay,
                    hostContext: fullScreenHostContext,
                    danmakuSiteEnabled: danmakuSiteEnabled,
                    audioMode: $audioMode,
                    audioReturnToDetail: $audioReturnToDetail
                )
                .ignoresSafeArea()
                .transition(.opacity)
                .zIndex(2)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            guard pendingMacWindowFullScreen else { return }
            pendingMacWindowFullScreen = false
            showFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            pendingMacWindowFullScreen = false
            if showFullScreen {
                showFullScreen = false
            }
            appState.exitPlayerFullScreen()
        }
        #endif
        #if os(iOS)
        // 播放层同窗口 overlay，不走 fullScreenCover：cover 的
        // UIKit dismiss 转场压不住（disablesAnimations 无效），
        // 光碟放大满屏后整页仍下移飞出露下层真详情。overlay
        // 撤除即瞬时接管，窗口本身即详情，无转场无飞出。
        .overlay {
            if showFullScreen {
                fullScreenCoverContent
                    .ignoresSafeArea()
                    .transition(.identity)
            }
        }
        // 光碟进出场独立 UIWindow 层（见
        // DiscTransitionWindow）：同窗口 overlay 跟主界面
        // 一起旋转且压不住原生 toolbar/状态栏，黑屏时
        // 返回/收藏按钮与状态栏露出竖转横（用户录屏
        // 2026-12-15）。独立窗口固定竖屏几何钉灵动岛
        // 屏顶、隐藏状态栏，状态变化同步呈现/更新/撤除。
        .onChange(of: discTransitionSyncKey) { _, _ in syncDiscTransitionWindow() }
        .onChange(of: showFullScreen) { _, presented in
            handleFullScreenPresentedChange(presented)
        }
        #endif
    }

    #if os(iOS)
    /// 修饰链 onChange 闭包抽出独立方法，避免 DetailView
    /// body 表达式 type-check 超时（同 708559c 口径）。
    private func handleFullScreenPresentedChange(_ presented: Bool) {
        if !presented {
            isFullScreenDismissing = false
            discExiting = false
            // 回详情空闲后刷新转场快照/封面（进度文字
            // 已变），下次进场首帧零同步重活。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard !showFullScreen, !discEntering,
                      !discExiting else { return }
                DiscNativeTransitionView.prewarm(
                    posterURL: discPosterURL)
                DiscTransitionWindowController.shared
                    .captureDetailSnapshot()
            }
        }
    }

    #endif

    private var topScrimAlpha: Double {
        // 详情顶遮罩只有状态栏+24 高、羽化峰值 .32 贴屏顶，
        // 无硬边（用户真机确认详情页没有灰色遮罩），下拉不
        // 做淡出，保持原口径只随上滑淡出。
        0.14 * (1 - min(max(scrollOffset, 0), 300) / 300)
    }

    #if os(iOS)
    /// 全屏 cover 内容抽出独立计算属性，避免 body 修饰链过长
    /// 触发编译器 type-check 超时。
    /// 光碟进出场独立层：进场碟机段/黑屏段、出场黑屏段/
    /// 碟机段都在这一层，播放层只管播放画面。
    @ViewBuilder
    private var discTransitionLayer: some View {
        if discEntering {
            if discEnterBlackWait {
                // 碟机消失后黑屏 0.7 秒：竖转横藏在黑屏里。
                Color.black.ignoresSafeArea()
            } else {
                DetailDiscTransitionOverlay(
                    posterURL: discPosterURL,
                    mode: .enter,
                    posterHeight: discPosterHeight
                ) {
                    finishDiscEnter()
                }
            }
        } else if discExiting {
            if discExitBlackWait {
                // 点返回先黑屏：横转竖藏在黑屏里，落定后
                // 碟机从竖屏顶（灵动岛一侧）出现。黑屏段
                // 原生场景已暂停预组装（纹理/封面并行备好），
                // 落定换 phase 即起播，首帧不卡。
                DetailDiscTransitionOverlay(
                    posterURL: discPosterURL,
                    mode: .exit,
                    posterHeight: discPosterHeight,
                    startDate: discExitStartDate,
                    suspended: true,
                    finishAfter: DetailDiscTransitionOverlay.exitDuration
                ) {}
            } else if discRevealing {
                // 交棒后窗口只剩黑底并快速淡出，真详情页
                // 在主层放大长开（YMBox 同式）。
                Color.black.ignoresSafeArea()
            } else {
                DetailDiscTransitionOverlay(
                    posterURL: discPosterURL,
                    mode: .exit,
                    posterHeight: discPosterHeight,
                    startDate: discExitStartDate,
                    finishAfter: DetailDiscTransitionOverlay.exitDuration
                ) {
                    beginDiscReveal()
                }
            }
        }
    }

    /// 进出场阶段键：独立窗口据此决定是否换内容，
    /// 同阶段重复同步不重建（进场时钟不重置）。
    private var discWindowPhase: String? {
        if discEntering {
            return discEnterBlackWait ? "enter-black" : "enter-disc"
        }
        if discExiting {
            if discRevealing { return "exit-reveal" }
            return discExitBlackWait
                ? "exit-black"
                : "exit-disc-\(discExitStartDate.timeIntervalSince1970)"
        }
        return nil
    }

    /// onDisappear 抽出独立函数，避免 body 修饰链过长
    /// 触发编译器 type-check 超时。
    private func handleDetailDisappear() {
        DockVisibilityStore.shared.show(dockToken)
        viewModel.commitPlaybackProgressSnapshot()
        persistHistoryIfNeeded(force: true)
        // 全屏播放/弹窗呈现时底层视图也会收到 onDisappear：
        // 仅在真正离开详情页（无任何呈现）时才清理。
        guard !showFullScreen, !showEpisodeSheet,
              !showDownloadSelection, !showSourceSwitch else { return }
        #if os(iOS)
        discEntering = false
        discExiting = false
        discEnterBlackWait = false
        discExitBlackWait = false
        discExitAnimationHold = false
        discExitStatusBarHold = false
        DiscTransitionWindowController.shared.dismiss()
        #endif
        sharedSystemController.stop()
        sharedAetherController.stop()
        #if os(macOS)
        pendingMacWindowFullScreen = false
        appState.exitPlayerFullScreen()
        #endif
    }

    /// 合并键：单个 onChange 监听全部进出场状态，避免
    /// body 修饰链过长触发编译器 type-check 超时。
    private var discTransitionSyncKey: String {
        "\(discEntering)-\(discExiting)-\(discEnterBlackWait)-\(discExitBlackWait)-\(discRevealing)-\(discExitStartDate.timeIntervalSince1970)"
    }

    /// 同步独立窗口层：进出场开始与黑屏段在请求转屏前
    /// 同步调用先盖窗，状态 onChange 兜底更新/撤窗。
    private func syncDiscTransitionWindow() {
        if let phase = discWindowPhase {
            DiscTransitionWindowController.shared.show(phase: phase) {
                discTransitionLayer
            }
        } else {
            DiscTransitionWindowController.shared.dismiss()
        }
    }

    @ViewBuilder
    private var fullScreenCoverContent: some View {
          ZStack {
            // 出场段播放层整层垫黑：播放器 opacity 0 后
            // 本层若透明，露出主窗根视图浅色白底，
            // 转场窗转屏露角时成白底矩形（用户
            // 2026-12-19 录屏出场首帧下半幅白）。
            if discExiting {
                Color.black.ignoresSafeArea()
            }
            if let url = viewModel.playUrl {
                FullScreenPlayerView(
                    urlString: url,
                    headers: viewModel.playbackHeaders,
                    sourceSubtitles: viewModel.sourceSubtitles,
                    reloadToken: viewModel.playReloadToken,
                    startPosition: viewModel.resumeSeconds,
                    onProgressChanged: { seconds, duration in
                        handlePlaybackProgress(url: url, seconds, duration)
                    },
                    onPlaybackEnded: { handlePlaybackEnded(url: url) },
                    canPlayNext: canPlayNextEpisode,
                    onPlayNext: { _ = playNextEpisodeIfNeeded() },
                    systemController: sharedSystemController,
                    aetherController: sharedAetherController,
                    onCloseRequested: { startDiscExit() },
                    hostContext: fullScreenHostContext,
                    danmakuSiteEnabled: danmakuSiteEnabled,
                    audioMode: $audioMode,
                    audioReturnToDetail: $audioReturnToDetail
                )
                // 光碟出场期间播放器已被不透明覆盖层盖住：
                // 关触摸，防盲点旋转钮把刚恢复的竖屏又切回
                // 横屏（覆盖层本身不吃触摸，会穿透到播放器）。
                .allowsHitTesting(!discExiting)
                // 出场全程播放器整层透明：旧版视频/弹幕/
                // 控制栏在黑底下继续逐帧合成与出场动画抢
                // GPU/主线程（进场底下是静止详情页，故流畅；
                // 出场卡帧主因之一）。状态不卸载，音频与
                // 收尾时序不变，终帧照常撤层。
                .opacity(discExiting ? 0 : 1)
                // 切集解析中：上一集尾帧保留，花瓣/解析文案
                // 宽限 1.2 秒后才叠加（预载命中/备机接管
                // 宽限内出画，全程不黑屏不挂占位）。
                if viewModel.isResolvingPlayback, resolveOverlayVisible,
                   !petalGate.errorLayerVisible {
                    VStack(spacing: 16) {
                        YimiPetalLoadingView(size: 44)
                        Text("正在解析播放地址…")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .shadow(color: .black.opacity(0.6), radius: 6)
                    }
                    .allowsHitTesting(false)
                }
                // 解析失败：全屏黑底盖住播放器控制栏，
                // 只显一层简化失败界面（叹号/播放失败/
                // 重试/关闭，用户 2026-12-19），不再与
                // 播放器错误层叠加重复显示。
                if let message = viewModel.errorMessage, !message.isEmpty,
                   !viewModel.isPlaying, !viewModel.isResolvingPlayback,
                   !petalGate.errorLayerVisible {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        PlaybackFailureView(
                            detail: message,
                            onRetry: {
                                viewModel.errorMessage = nil
                                if viewModel.playCurrent() {
                                    saveHistoryForCurrentEpisode()
                                }
                            },
                            onClose: {
                                closeFullScreenCoverAfterPortraitRestore()
                            })
                    }
                }
            } else {
                // Spider 解析中先全屏占位，地址到达后自动切到播放器；
                // 解析失败必须在全屏内可见（底层 Toast 被盖住等于静默失败），
                // 给重试/关闭，不再无限转圈。
                ZStack {
                    Color.black.ignoresSafeArea()
                        .onAppear {
                            PlayerOrientation.registerPlaybackOverlay(placeholderMountID)
                            // 切集解析占位保持横屏：播放器卸载的
                            // 延迟恢复在此取消，不先竖后横。
                            if !audioMode {
                                PlayerOrientation.keepCurrentForEpisodeSwitch()
                            }
                        }
                        .onDisappear {
                            PlayerOrientation.unregisterPlaybackOverlay(placeholderMountID)
                        }
                    if let message = viewModel.errorMessage, !message.isEmpty,
                       !viewModel.isPlaying, !petalGate.errorLayerVisible {
                        PlaybackFailureView(
                            detail: message,
                            onRetry: {
                                viewModel.errorMessage = nil
                                if viewModel.playCurrent() {
                                    saveHistoryForCurrentEpisode()
                                }
                            },
                            onClose: {
                                closeFullScreenCoverAfterPortraitRestore()
                            })
                    } else if resolveOverlayVisible,
                              !petalGate.errorLayerVisible {
                        // 首次点播无尾帧可保留：黑底与光碟入场衔接，
                        // 花瓣/文案宽限后才显，不闪占位。
                        VStack(spacing: 16) {
                            YimiPetalLoadingView(size: 44)
                            Text("正在解析播放地址…")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    // 关闭与播放页返回同位置（横屏 edge 48
                    // + 安全区、top 12，48 触控框），不再
                    // 贴角落（用户 2026-12-15）。
                    if viewModel.errorMessage?.isEmpty != false
                        || viewModel.isPlaying {
                    GeometryReader { proxy in
                        VStack {
                            HStack {
                                Button {
                                    closeFullScreenCoverAfterPortraitRestore()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.title2)
                                        .foregroundStyle(.white.opacity(0.8))
                                        .frame(width: 48, height: 48)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Spacer()
                            }
                            .padding(.leading, (proxy.size.width >= 600 ? 48 : 16)
                                     + proxy.safeAreaInsets.leading)
                            .padding(.top, 12 + proxy.safeAreaInsets.top)
                            Spacer()
                        }
                    }
                    .ignoresSafeArea()
                    }
                }
            }
            // 解析宽限计时：1.2 秒内出画不显花瓣/文案；
            // 越宽限才叠加并记诊断，结束记显示时长。
            Color.clear
                .frame(width: 0, height: 0)
                .task(id: viewModel.isResolvingPlayback) {
                    guard viewModel.isResolvingPlayback else {
                        if let shownAt = resolveOverlayShownAt {
                            AppDiagnosticStore.shared.appendPreloadNote(
                                "解析占位已显示 时长\(Int(Date().timeIntervalSince(shownAt) * 1000))ms 尾帧保留叠加")
                        }
                        resolveOverlayVisible = false
                        resolveOverlayShownAt = nil
                        return
                    }
                    if discEnterPetalImmediate {
                        // 进场黑屏后直接出花瓣（用户时序），
                        // 不走切集解析 1.2 秒宽限。
                        discEnterPetalImmediate = false
                        resolveOverlayVisible = true
                        resolveOverlayShownAt = Date()
                        return
                    }
                    resolveOverlayVisible = false
                    resolveOverlayShownAt = nil
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled,
                          viewModel.isResolvingPlayback else { return }
                    resolveOverlayVisible = true
                    resolveOverlayShownAt = Date()
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "解析占位显示 宽限1.2s已过 \(viewModel.playUrl == nil ? "首次点播占位" : "尾帧保留叠加")")
                }
          }
    }
    #endif

    // MARK: - 内容骨架

    @ViewBuilder
    private func content(size: CGSize, topInset: CGFloat) -> some View {
        // 首帧先行（对齐 Rex 快）：加载中也立即渲染已知种子
        // （卡片海报/标题/年份/简介/评分，display* 已回退入参），
        // 详情接口与 TMDB 并行异步补齐选集等区块；旧版整页
        // 转圈等接口返回才出首帧。仅完全无种子才走转圈。
        if (viewModel.isLoading || isResolvingFallback) && info == nil
            && effectiveVideo.name.isEmpty && effectiveVideo.pic.isEmpty {
            loadingState(topInset: topInset)
        } else if info == nil && !viewModel.isLoading && !isResolvingFallback {
            emptyState(topInset: topInset)
        } else {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    hero(size: size, topInset: topInset)

                    if info == nil {
                        HStack(spacing: 10) {
                            YimiPetalLoadingView(size: 22)
                            Text("正在加载…")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(pageSecondaryColor)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 28)
                    } else if !viewModel.currentEpisodes.isEmpty {
                        episodeSection(
                            pageWidth: size.width,
                            isPad: DetailHeroLayout.layout(
                                containerWidth: size.width,
                                containerHeight: size.height).isPad)
                            // 来源行删除后播放行与选集标题行距 14。
                            .padding(.top, 14)
                    } else if !viewModel.isLoading {
                        Text("暂无片源,可尝试换源或搜索")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    }

                    platformSection
                    castSection
                    stillsSection
                    categorySection
                    similarSection
                }
                .padding(.bottom, bottomPadding)
                // 上滑偏移 UIKit KVO 直读（同首页，PreferenceKey 真机
                // 读数停在 0 导致变色不生效）；macOS 保留下方偏好读数。
                .trackScrollOffset { offset in
                    updateScrollOffset(offset)
                }
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: DetailScrollOffsetKey.self,
                            value: proxy.frame(in: .named("detailScroll")).minY
                        )
                    }
                )
            }
            .coordinateSpace(name: "detailScroll")
            .ignoresSafeArea(.container, edges: .top)
            .onPreferenceChange(DetailScrollOffsetKey.self) { minY in
                updateScrollOffset(-minY)
            }
        }
    }

    /// 底 padding 32（详情页 dock 已隐藏，不再留底栏避让）。
    private var bottomPadding: CGFloat { 32 }

    /// 滚动量更新节流（上滑卡帧优化）：scrollOffset 一变整页
    /// body 重算（非 Lazy 的全部分区 + 背景雾 + 海报模糊）。
    /// 依赖滚动量的只有顶遮罩(300)/底色进度(终点≤585)/
    /// 文字切换量，故封顶 640 深滚不再触发重绘；步进 4pt，
    /// 文字切换点跨越单独放行保切换时机。
    private func updateScrollOffset(_ offset: CGFloat) {
        // iPad 上滑过渡终点随羽化终点（羽化底到选集
        // 卡片中间后 12.9" 竖屏约 1053），封顶放宽到
        // 1125 防底色渐变走不完；手机封顶 640 不变。
        let isPad = DetailHeroLayout.layout(
            containerWidth: detailContainerWidth,
            containerHeight: detailContainerHeight).isPad
        let capped = min(offset, isPad ? 1125 : 640)
        let switchOffset = pageTextSwitchOffset
        let crossedSwitch = (capped - switchOffset) * (scrollOffset - switchOffset) <= 0
            && capped != scrollOffset
        if abs(capped - scrollOffset) > 4 || crossedSwitch
            || (capped <= 0 && scrollOffset != 0) {
            scrollOffset = capped
        }
    }

    // MARK: - Hero

    /// 海报头高：0.71×还原容器高（用户 2026-12-12：详情页
    /// 也下移、Logo 起内容一起下移，选集小卡片图片底部贴
    /// 屏幕底部，日期/集数/简介标题落到首屏外）。几何估算
    /// （iPhone 16 Pro Max 屏高 956）：原生 toolbar 压短的
    /// 容器约 809、旧头高 0.68×809≈550，截图选集卡图底
    /// 约 893、距屏底约 63；还原容器约 863 后 0.71×863
    /// ≈613，整页净下移约 63，卡图底约贴屏底 956。
    /// 上下限防小屏溢出/大屏空太多；iPad 去掉 700 上限，
    /// 框高以首屏选集卡片图完整露出反推（Rex 占屏比
    /// 作上限，见 DetailHeroLayout），横竖屏整体上移。
    private func detailPosterHeight(size: CGSize) -> CGFloat {
        DetailHeroLayout.layout(containerWidth: size.width,
                                containerHeight: size.height).posterHeight
    }

    /// 上滑过渡进度（同首页 Rex 双主题）：底色/海报淡出共用
    /// 连续渐变；文字/图标不随进度插值，见 pageTextColor。
    private func scrollProgress(size: CGSize) -> Double {
        // 终点对齐 YMBox vc126：头图底部（0.95×头图高）上移到
        // 屏高 1/12 处底色完全变白/变深灰，与首页同一 mix 口径。
        // iPad 羽化延展到选集卡片中间，终点按羽化终点算，
        // 底色/海报淡出与羽化带尾同步；手机公式不变。
        let layout = DetailHeroLayout.layout(
            containerWidth: size.width, containerHeight: size.height)
        let effectiveHeight = layout.isPad
            ? layout.featherEndY : layout.posterHeight
        let endScroll = max(effectiveHeight * 0.95 - size.height / 12, 240)
        let t = min(max(Double(scrollOffset / endScroll), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// 整页取色底（海报取色深色版，同首页 backdropTint）。
    /// 手机/iPad 统一向白混合 5% 稍提亮（用户
    /// 2026-12-18 定，与首页共用同一常量同口径）。
    private var backdropTintColor: Color {
        HeroCarouselView.backdropTint(
            of: posterColor ?? AppTheme.primary,
            brightenFraction: HeroCarouselView.tintBrightenFraction)
    }

    /// 页文字/图标色切换滚动量（用户 2026-12-13，Rex 口径，
    /// 同首页「继续观看」过中线）：对应内容取播放/四键行，其
    /// 中心过屏幕中线时切换。行中心在内容坐标中的位置 = 海报
    /// 头高 + 双评分行（无元信息时顶距 8，行高约 16）+ 简介
    /// 两行（顶距 8 + 约 37，无简介为 0）+ 播放行顶距 10 +
    /// 行高半 24，减屏幕中线即切换滚动量。屏高未实测到时以
    /// 容器高 + 约 93 近似（首帧滚动量为 0，不影响停顶白字）。
    private var pageTextSwitchOffset: CGFloat {
        let layout = DetailHeroLayout.layout(
            containerWidth: detailContainerWidth,
            containerHeight: detailContainerHeight)
        let posterHeight = layout.posterHeight
        // iPad 播放胶囊在海报框内右列，与元信息/评分同排，
        // 中心在框底上方底距+半胶囊高；手机原公式不变。
        let playRowCenterY = layout.isPad
            ? posterHeight - layout.infoBottomPadding
                - layout.playCapsuleHeight / 2
            : posterHeight
                + (metaParts.isEmpty ? 8 : 0) + 16
                + (synopsis.isEmpty ? 0 : 45)
                + 10 + 24
        let midline = (detailScreenHeight > 0
            ? detailScreenHeight : detailContainerHeight + 93) / 2
        return max(playRowCenterY - midline, 0)
    }

    /// 页文字/图标色（顶栏、四键、选集、简介等共用）：浅色
    /// 播放/四键行过屏幕中线时白→黑直接切换、滚回切回，不随
    /// 滚动插值出灰色；深色一直白。背景底色渐变
    /// （scrollProgress）不动。
    private var pageTextColor: Color {
        HeroCarouselView.scrollTextColor(
            scrollOffset: scrollOffset,
            switchOffset: pageTextSwitchOffset,
            dark: colorScheme == .dark)
    }

    private var pageSecondaryColor: Color { pageTextColor.opacity(0.72) }

    @ViewBuilder
    private func hero(size: CGSize, topInset: CGFloat) -> some View {
        // iPad 走 Rex 对齐布局（2026-12-18 用户逐项决定），
        // 手机/macOS 走原布局零变化。
        let layout = DetailHeroLayout.layout(
            containerWidth: size.width, containerHeight: size.height)
        if layout.isPad {
            padHero(size: size, layout: layout)
        } else {
            phoneHero(size: size)
        }
    }

    private func phoneHero(size: CGSize) -> some View {
        // 头图对齐 Rex（同首页）：全幅竖版海报约 71% 还原容器高，
        // 底部羽化渐变到取色底，Logo/元信息叠在羽化区，播放行
        // 与简介紧随其下，信息与海报一体无分段。Logo 起整页
        // 随海报头加高下移（来源行已删，见选集标题行）。
        let posterHeight = detailPosterHeight(size: size)
        return VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                heroPoster(width: size.width, height: posterHeight,
                           containerSize: size,
                           // iPad 竖屏：高>宽且宽≥600（排除 iPhone
                           // 竖屏宽≤430），羽化延展 160 拉大。
                           featherExtension: size.height > size.width
                               && size.width >= 600 ? 160 : 0)
                    .opacity(1 - scrollProgress(size: size) * 0.85)
                    .blur(radius: (scrollProgress(size: size) * 5).rounded() * 2)

                VStack(spacing: 10) {
                    if let logoURL = tmdbMatch?.logoURL {
                        CachedAsyncImage(url: logoURL, maxPixelSize: 800) { image in
                            image.resizable().aspectRatio(contentMode: .fit)
                        } placeholder: {
                            Text(displayName)
                                .font(.system(size: 28, weight: .heavy))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: size.width * 0.70, maxHeight: 110)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                    } else {
                        Text(displayName)
                            .font(.system(size: 28, weight: .heavy))
                            .foregroundStyle(.white)
                            .lineSpacing(3)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                    }
                    metaLine
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                // Logo/元信息无按钮，不拦截头图轮播横滑。
                .allowsHitTesting(false)
            }
            .frame(height: posterHeight)

            VStack(spacing: 0) {
                // 顺序（用户 2026-12-12）：双评分行 → 简介两行 →
                // 播放/四键行。来源行已删，来源/全部移到选集
                // 标题行右侧（来源、预告片、倒序、全部）。
                // 元信息行底距 8 + 此处 0 = 与评分行距 8，
                // 同评分与简介行距（用户 2026-12-12）；无元信息时
                // 保留 8，避免 Logo 贴评分行。
                dualRatingRow()
                    .padding(.top, metaParts.isEmpty ? 8 : 0)
                if !synopsis.isEmpty {
                    Text(synopsis)
                        .font(.system(size: 14, weight: .medium))
                        .lineSpacing(3)
                        .foregroundStyle(pageTextColor.opacity(0.88))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(synopsisExpanded ? nil : 2)
                        .padding(.top, 8)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                                synopsisExpanded.toggle()
                            }
                        }
                }
                playRow
                    .padding(.top, 10)
            }
            .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - iPad Hero（对齐 Rex，2026-12-18）

    /// iPad 详情头：大海报框（首屏卡片完整露出反推）+
    /// 左下信息块（Logo/元信息/评分左对齐）+ 右侧播放
    /// 胶囊与元信息/评分同排 + 边距分隔线 + 简介（宽约
    /// 60%）与五裸图标行。顶栏、选集标题/卡片、折叠线
    /// 以下、雾效、上滑变色均保留现有（用户逐项决定）。
    private func padHero(size: CGSize,
                         layout: DetailHeroLayout) -> some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                padHeroPoster(width: size.width,
                              height: layout.posterHeight,
                              containerSize: size, layout: layout)
                    .opacity(1 - scrollProgress(size: size) * 0.85)
                    .blur(radius: (scrollProgress(size: size) * 5).rounded() * 2)

                VStack(alignment: .leading, spacing: 10) {
                    padLogo(size: size)
                        .allowsHitTesting(false)
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 12) {
                            if !metaParts.isEmpty {
                                metaLine
                            }
                            dualRatingRow(alignment: .leading)
                        }
                        .allowsHitTesting(false)
                        Spacer(minLength: 0)
                        padPlayCapsule(layout: layout)
                    }
                }
                .padding(.horizontal, layout.sideMargin)
                .padding(.bottom, layout.infoBottomPadding)
            }
            .frame(height: layout.posterHeight)

            // 评分/播放行下方 faint 分隔线，左右对齐信息块
            // 边距（左22、右22，与胶囊右沿一致），不顶屏边。
            Rectangle()
                .fill(pageTextColor.opacity(0.18))
                .frame(height: 0.5)
                .padding(.horizontal, layout.sideMargin)

            HStack(alignment: .top, spacing: 16) {
                // 简介左对齐宽约屏宽 60%，右侧让给操作键；
                // 点按展开全文保留。无简介时占位保操作键
                // 位置不跳（降级：左侧留空）。
                Text(synopsis)
                    .font(.system(size: 14, weight: .medium))
                    .lineSpacing(3)
                    .foregroundStyle(pageTextColor.opacity(0.88))
                    .frame(width: layout.synopsisWidth,
                           alignment: .leading)
                    .lineLimit(synopsisExpanded ? nil : 2)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                            synopsisExpanded.toggle()
                        }
                    }
                Spacer(minLength: 0)
                padActionRow(layout: layout)
            }
            .padding(.horizontal, layout.sideMargin)
            .padding(.top, 14)
        }
        .frame(maxWidth: .infinity)
    }

    /// iPad Logo：左对齐（横竖屏同左缘），尺寸口径不变
    /// （宽上限屏宽 70%、高上限 110，位置对齐为主）。
    @ViewBuilder
    private func padLogo(size: CGSize) -> some View {
        if let logoURL = tmdbMatch?.logoURL {
            CachedAsyncImage(url: logoURL, maxPixelSize: 800) { image in
                image.resizable().aspectRatio(contentMode: .fit)
            } placeholder: {
                Text(displayName)
                    .font(.system(size: 28, weight: .heavy))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
            }
            .frame(maxWidth: size.width * 0.70, maxHeight: 110,
                   alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
        } else {
            Text(displayName)
                .font(.system(size: 28, weight: .heavy))
                .foregroundStyle(.white)
                .lineSpacing(3)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
        }
    }

    /// iPad 播放胶囊：白 10%（alpha 0.10，用户
    /// 2026-12-18 17:39 改定，此前白 30%）、内容居中
    /// 成组；宽与下方五键图标行左右外沿对齐，横竖屏
    /// 同高 46（见 DetailHeroLayout）。底色几乎全透出
    /// 海报/取色底，文字/图标/描边改随 pageTextColor
    /// （停顶白、上滑过中线切黑，同元信息/五键口径）
    /// 保可读，不再用固定深色；进度浅灰（灰阶
    /// 0.85）单层填充 alpha 0.30。
    private func padPlayCapsule(layout: DetailHeroLayout) -> some View {
        Button { playTapped() } label: {
            ZStack(alignment: .leading) {
                if hasProgress, progressFraction > 0 {
                    Rectangle()
                        .fill(Color(
                            white: DetailHeroLayout
                                .playCapsuleProgressLightGray)
                            .opacity(DetailHeroLayout
                                .playCapsuleProgressOpacity))
                        .frame(width: layout.playCapsuleWidth
                               * progressFraction)
                }
                HStack(spacing: 10) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(hasProgress ? "继续播放" : "播放")
                            .font(.system(size: 15, weight: .bold))
                            .lineLimit(1)
                        Text(playSubtitle)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(pageSecondaryColor)
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(pageTextColor.opacity(0.92))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: layout.playCapsuleWidth,
                   height: layout.playCapsuleHeight)
            .background(Capsule().fill(Color.white.opacity(
                DetailHeroLayout.playCapsuleBackgroundOpacity)))
            .overlay(Capsule().strokeBorder(
                pageTextColor.opacity(0.22), lineWidth: 0.5))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hasProgress ? "继续播放" : "播放")
    }

    /// iPad 操作行：四键（音乐/换源/下载/追剧）+ 播出
    /// 日历放最后，共五裸图标无胶囊底衬；图标尺寸按
    /// 同行简介（14pt 两行）定 25。无日历数据时日历
    /// 图标隐藏（不做假入口），其余四键照常；收藏仍在
    /// 顶栏。日历入口由此图标承接，选集区玻璃整行
    /// 入口在 iPad 移除防重复（手机保留整行）。
    private func padActionRow(layout: DetailHeroLayout) -> some View {
        HStack(spacing: layout.actionSpacing) {
            padActionButton(icon: "music.note", label: "音乐",
                            layout: layout) {
                musicTapped()
            }
            padActionButton(icon: "arrow.left.arrow.right",
                            label: "换源", layout: layout) {
                showSourceSwitch = true
            }
            padActionButton(icon: "arrow.down.to.line",
                            label: "下载", layout: layout) {
                if viewModel.currentEpisodes.isEmpty {
                    showToast("暂无可播放的内容")
                } else {
                    showDownloadSelection = true
                }
            }
            padActionButton(
                icon: isFollowing
                    ? "calendar.badge.checkmark" : "calendar.badge.plus",
                label: isFollowing ? "已追剧" : "追剧",
                tint: isFollowing ? primary : pageTextColor,
                layout: layout) {
                toggleFollow()
            }
            if !calendarEpisodes.isEmpty {
                padActionButton(icon: "calendar", label: "播出日历",
                                layout: layout) {
                    showCalendar = true
                }
            }
        }
        .frame(height: 44)
    }

    private func padActionButton(icon: String, label: String,
                                 tint: Color? = nil,
                                 layout: DetailHeroLayout,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: layout.actionIconSize,
                              weight: .medium))
                .foregroundStyle(tint ?? pageTextColor)
                .frame(width: 38, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Logo 下一行：日期 · 地区 · 集数（评分走双评分行）。
    @ViewBuilder
    private var metaLine: some View {
        let parts = metaParts
        if !parts.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                    if index > 0 {
                        Text("·").foregroundStyle(.white.opacity(0.6))
                    }
                    if part.hasPrefix("★") {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Color(hex: "FFC107"))
                            Text(String(part.dropFirst()))
                        }
                    } else {
                        Text(part)
                    }
                }
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .shadow(color: .black.opacity(0.4), radius: 4, y: 1)
        }
    }

    private var metaParts: [String] {
        var parts: [String] = []
        if let dateText = releaseDateText { parts.append(dateText) }
        let region = tmdbMatch?.region
            ?? (info?.area ?? effectiveVideo.area).trimmingCharacters(in: .whitespaces)
        if !region.isEmpty { parts.append(region) }
        let total = tmdbMatch?.episodeCountTotal ?? viewModel.currentEpisodes.count
        if total > 1 { parts.append("\(total)集") }
        return parts
    }

    /// 上映/首播日期「2026年12月9日」，无 TMDB 日期回退年份。
    private var releaseDateText: String? {
        if let raw = tmdbMatch?.releaseDate, raw.count >= 10 {
            let y = raw.prefix(4)
            let m = Int(raw.dropFirst(5).prefix(2)) ?? 0
            let d = Int(raw.dropFirst(8).prefix(2)) ?? 0
            if m > 0, d > 0 { return "\(y)年\(m)月\(d)日" }
            return "\(y)年"
        }
        let year = displayYear.trimmingCharacters(in: .whitespaces)
        return year.isEmpty ? nil : "\(year)年"
    }

    /// 双评分行（豆瓣 + TMDB，首页同款图标）：有分显数字，
    /// 无分只显图标（用户 2026-12-12）。内容/顺序/豆瓣
    /// 数字不变，iPad 仅改左对齐（位置对齐 Rex）。
    private func dualRatingRow(alignment: Alignment = .center) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Text("豆")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 13, height: 13)
                    .background(RoundedRectangle(cornerRadius: 3)
                        .fill(Color(.sRGB, red: 0, green: 0.71, blue: 0.11, opacity: 1)))
                if let douban = Self.doubanRating(in: noteText) {
                    Text(douban)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(pageTextColor)
                }
            }
            HStack(spacing: 4) {
                Text("TMDB")
                    .font(.system(size: 8, weight: .heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 3)
                    .frame(height: 13)
                    .background(RoundedRectangle(cornerRadius: 3)
                        .fill(Color(.sRGB, red: 0.05, green: 0.72, blue: 0.65, opacity: 1)))
                if let tmdbRating = tmdbMatch?.ratingText {
                    Text(tmdbRating)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(pageTextColor)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment)
    }

    /// iOS 26 原生顶栏开关（同首页/dock 分流：新编译器 + iOS 26）。
    private var usesNativeTopBar: Bool {
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) { return true }
        return false
        #else
        return false
        #endif
    }

    /// iOS 26 原生 toolbar 内容：左返回、右收藏，玻璃与透明度全由
    /// 系统液态玻璃决定，跟随清透/着色/降低透明度。返回用自绘
    /// chevron 钮而非系统返回钮：详情有 sheet/cover 等非 push
    /// 入口，dismiss() 两路都通，系统返回钮在无导航栈时不出现；
    /// 滑动返回由 enableSwipeBack 探针保障，不受影响。收藏态
    /// 种子色、未收藏与页文字同切换点（浅色播放/四键行过屏幕
    /// 中线时白→黑直接切换、深色恒白，显式染色盖过根种子
    /// tint）；
    /// 长按开简介弹窗，松手误触收藏靠时间戳吞掉。
    #if os(iOS)
    @ToolbarContentBuilder
    private var nativeTopBarContent: some ToolbarContent {
        let chrome = pageTextColor
        ToolbarItem(placement: .topBarLeading) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(chrome)
            }
            .accessibilityLabel("返回")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                // 长按已开简介弹窗，紧随的松手动作不算收藏点击。
                if let at = favoriteLongPressAt,
                   Date().timeIntervalSince(at) < 0.8 {
                    favoriteLongPressAt = nil
                    return
                }
                toggleCollect()
            } label: {
                Image(systemName: isCollected ? "heart.fill" : "heart")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isCollected ? primary : chrome)
            }
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45)
                    .onEnded { _ in
                        favoriteLongPressAt = Date()
                        showSynopsisSheet = true
                    }
            )
            .accessibilityLabel(isCollected ? "已收藏，长按查看简介" : "收藏，长按查看简介")
        }
    }
    #endif

    /// 收藏长按简介弹窗：半屏玻璃→上滑全屏流光壁纸（同详情
    /// 其他弹窗口径），无简介如实显示暂无简介。
    private var synopsisSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(displayName)
                    .font(.system(size: 20, weight: .bold))
                Text(synopsis.isEmpty ? "暂无简介" : synopsis)
                    .font(.system(size: 15))
                    .lineSpacing(4)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .detailSheetStyle(detents: [.fraction(0.60), .large])
    }

    /// 固定顶栏：返回/收藏，首页同款真玻璃圆钮 44，文字图标与
    /// 页文字同切换点（浅色播放/四键行过屏幕中线时白→黑直接
    /// 切换、深色恒白，同首页顶栏口径），固定在屏幕顶部不随
    /// 上滑滑出（Rex 口径）。
    private var topBar: some View {
        let chrome = pageTextColor
        return HStack {
            // 命中区对齐首页顶栏按钮口径：contentShape(Circle) 把
            // 整圆纳入命中。旧版无 contentShape，命中只剩图标笔画，
            // 点圆心/玻璃面
            // 没反应、要点好几次（用户 2026-12-12 真机报告）。
            // 视觉圆 44，命中扩到 52。
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(chrome)
                    .frame(width: 44, height: 44)
                    .glassCircle(clear: true)
                    .frame(width: 52, height: 52)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")

            Spacer()

            Button { toggleCollect() } label: {
                Image(systemName: isCollected ? "heart.fill" : "heart")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(isCollected ? primary : chrome)
                    .frame(width: 44, height: 44)
                    .glassCircle(clear: true)
                    .frame(width: 52, height: 52)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isCollected ? "已收藏" : "收藏")
        }
        // 行高 52 容纳扩大的命中区；视觉圆 44 居中，顶距相应
        // 减 4（见 body 处 padding），圆面位置与首页站点行对齐。
        .frame(height: 52)
        .glassContainer(spacing: 8)
    }

    // MARK: 评分/元信息行

    private var synopsis: String {
        let des = (info?.des ?? "").stripHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        if !des.isEmpty { return des }
        let fallback = effectiveVideo.des.stripHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fallback.isEmpty { return fallback }
        return tmdbMatch?.overview.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var noteText: String {
        let note = (info?.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty
            ? effectiveVideo.note.trimmingCharacters(in: .whitespacesAndNewlines)
            : note
    }

    /// 评分优先 TMDB，无则从备注解析（复用首页卡片口径）。
    private var ratingText: String? {
        if let tmdbRating = tmdbMatch?.ratingText { return tmdbRating }
        guard let number = VodCardView.ratingNumber(in: noteText),
              let value = Double(number) else { return nil }
        return String(format: "%.1f", value)
    }

    /// 按 ,，、/|;； 切分并去空白/去空。
    static func splitTokens(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",，、/|;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: 播放行

    /// 有历史进度（或已在播放会话）时「继续播放」。
    private var hasProgress: Bool {
        viewModel.isPlaying
            || (restoredState?.progressSeconds ?? 0) > 0
            || viewModel.resumeSeconds > 0
    }

    /// 继续播放填充比例；总时长未知时为 0（只变文案不填充）。
    private var progressFraction: Double {
        let duration = viewModel.lastKnownDurationSeconds > 0
            ? viewModel.lastKnownDurationSeconds
            : (restoredState?.durationSeconds ?? 0)
        guard duration > 0 else { return 0 }
        let progress = max(restoredState?.progressSeconds ?? 0, viewModel.resumeSeconds)
        return min(max(progress / duration, 0), 1)
    }

    /// 播放行对齐 Rex 截图：白底两行胶囊（继续播放/第1季·1集 4:48，
    /// 带进度填充）+ 四键真玻璃胶囊；高度 48（原 56，用户 2026-12-12 对比 Rex 改窄），两胶囊等长均分一行。
    private var playRow: some View {
        GeometryReader { proxy in
            let spacing: CGFloat = 10
            let playWidth = (proxy.size.width - spacing) / 2
            HStack(spacing: spacing) {
                Button { playTapped() } label: {
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white)
                        if hasProgress, progressFraction > 0 {
                            Rectangle()
                                .fill(Color(hex: "E4E4E8"))
                                .frame(width: playWidth * progressFraction)
                        }
                        HStack(spacing: 8) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 18, weight: .semibold))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(hasProgress ? "继续播放" : "播放")
                                    .font(.system(size: 15, weight: .bold))
                                    .lineLimit(1)
                                Text(playSubtitle)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color(hex: "6E6E73"))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(Color(hex: "1A1A1C"))
                        .padding(.horizontal, 18)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .frame(width: playWidth, height: 48)
                .accessibilityLabel(hasProgress ? "继续播放" : "播放")

                // 四键 Rex 同款玻璃胶囊（dock 同款 clear 透明玻璃）：音乐/换源/下载/追剧。
                HStack(spacing: 0) {
                    fourKeyButton(icon: "music.note", label: "音乐", tint: pageTextColor) {
                        musicTapped()
                    }
                    fourKeyButton(icon: "arrow.left.arrow.right", label: "换源", tint: pageTextColor) {
                        showSourceSwitch = true
                    }
                    fourKeyButton(icon: "arrow.down.to.line", label: "下载", tint: pageTextColor) {
                        if viewModel.currentEpisodes.isEmpty {
                            showToast("暂无可播放的内容")
                        } else {
                            showDownloadSelection = true
                        }
                    }
                    fourKeyButton(
                        icon: isFollowing ? "calendar.badge.checkmark" : "calendar.badge.plus",
                        label: isFollowing ? "已追剧" : "追剧",
                        tint: isFollowing ? primary : pageTextColor
                    ) {
                        toggleFollow()
                    }
                }
                .frame(width: playWidth, height: 48)
                .glassCapsule(interactive: true, clear: true)
            }
        }
        .frame(height: 48)
    }

    /// 资源集名解析的 (季,集)（S01E01→(1,1)）：列表可乱序
    /// （28,29,30,1,2…，用户 2026-12-17），显示集号统一用
    /// 解析值，列表序号仅内部定位；解析不到/明显不合理
    /// （>集数+50，综艺日期名等）返回 nil 走序位映射兜底。
    private func parsedEpisodeRef(index: Int,
                                  fallbackSeason: Int? = nil) -> (season: Int, episode: Int)? {
        guard viewModel.currentEpisodes.indices.contains(index) else { return nil }
        let name = viewModel.currentEpisodes[index].name
        guard let episode = DetailEpisodeSheet.extractEpisodeNumber(from: name),
              episode > 0,
              episode <= viewModel.currentEpisodes.count + 50 else { return nil }
        var season = fallbackSeason
            ?? (episodeRefs.indices.contains(index)
                ? episodeRefs[index].season : 1)
        for pattern in [#"(?i)S(\d{1,2})\s*E\d{1,4}"#, #"第\s*(\d+)\s*季"#] {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(
                   in: name, range: NSRange(name.startIndex..., in: name)),
               match.numberOfRanges > 1,
               let range = Range(match.range(at: 1), in: name),
               let parsed = Int(name[range]), parsed > 0 {
                season = parsed
                break
            }
        }
        return (season, episode)
    }

    /// 显示集号：解析集号优先，序位映射/序号兜底。
    private func displayEpisodeNumber(index: Int) -> Int {
        if let parsed = parsedEpisodeRef(index: index) { return parsed.episode }
        if episodeRefs.indices.contains(index) { return episodeRefs[index].episode }
        return index + 1
    }

    /// 播放胶囊第二行：「第1季·1集 4:48」（季集取解析集号，
    /// 时间为续播进度；无进度只显季集）。
    private var playSubtitle: String {
        let index = viewModel.selectedEpisodeIndex
        let parsed = parsedEpisodeRef(index: index)
        let ref = episodeRefs.indices.contains(index) ? episodeRefs[index] : nil
        let season = parsed?.season ?? ref?.season ?? 1
        let episode = parsed?.episode ?? ref?.episode ?? (index + 1)
        var text = "第\(season)季·\(episode)集"
        let progress = max(restoredState?.progressSeconds ?? 0, viewModel.resumeSeconds)
        if hasProgress, progress > 0 {
            text += " " + Self.clockText(progress)
        }
        return text
    }

    static func clockText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func fourKeyButton(icon: String, label: String, tint: Color,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - 选集

    @AppStorage("detail_episode_descending") private var episodeDescending = false

    /// 显示顺序的绝对集索引（倒序时反转）。
    private var orderedEpisodeIndices: [Int] {
        let indices = Array(viewModel.currentEpisodes.indices)
        return episodeDescending ? indices.reversed() : indices
    }

    /// 当前季号（映射优先，无映射取 TMDB 首个正片季，再无为 1）。
    private var currentSeasonNumber: Int {
        if let ref = episodeRefs.first { return ref.season }
        if let season = tmdbMatch?.seasons?.first(where: { $0.seasonNumber > 0 }) {
            return season.seasonNumber
        }
        return 1
    }

    private func episodeSection(pageWidth: CGFloat,
                                isPad: Bool = false) -> some View {
        // 继续观看卡同宽（首页公式）：约半屏一张、第二张露出。
        let cardWidth = min(260, max(150, (pageWidth - 16 * 2 - 12) / 2))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("第\(currentSeasonNumber)季")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(pageTextColor)
                    .fixedSize()
                Spacer()
                // 右侧顺序（用户 2026-12-12）：来源、预告片、
                // 倒序、全部。来源原在播放行下独立一行，移入
                // 此行后原行删除、整页下移；点来源开换源弹窗
                // （同四键换源）。长站名截断，其余项不压缩。
                if !sourceName.isEmpty {
                    Button { showSourceSwitch = true } label: {
                        Text("来源：\(sourceName)")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(pageSecondaryColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .layoutPriority(-1)
                }
                if trailerKey != nil {
                    Button { showTrailer = true } label: {
                        Text("预告片")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(pageSecondaryColor)
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        episodeDescending.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 15, weight: .medium))
                        Text(episodeDescending ? "正序" : "倒序")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(pageTextColor)
                    .frame(minHeight: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                // 「全部」原在来源行右侧，移到倒序后面，点开选集弹窗。
                Button { showEpisodeSheet = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 13, weight: .medium))
                        Text("全部")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(pageTextColor)
                    .frame(minHeight: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
            .padding(.horizontal, 16)

            // iPad 日历入口已移到简介行末尾裸图标，整行
            // 入口移除防重复；手机保留玻璃整行。范围胶囊
            // 两边保留，选集卡片位置/大小不动。
            if !isPad, !calendarEpisodes.isEmpty {
                calendarRow
                    .padding(.horizontal, 16)
            }

            ScrollViewReader { proxy in
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(orderedEpisodeIndices, id: \.self) { index in
                                episodeCard(index: index, width: cardWidth)
                                    .id(index)
                            }
                        }
                        .horizontalDirectionLock()
                        .padding(.horizontal, 16)
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .scrollPosition(id: $episodeScrollID,
                                    anchor: .center)
                    .onAppear { scrollToCurrentEpisode(proxy) }
                    .onChange(of: viewModel.selectedEpisodeIndex) { _, _ in
                        scrollToCurrentEpisode(proxy)
                    }
                    .onChange(of: episodeDescending) { _, _ in
                        episodeRowParkedIndex = nil
                        scrollToCurrentEpisode(proxy)
                    }

                    rangeCapsule(proxy: proxy)
                        .padding(.horizontal, 16)
                }
            }
        }
    }

    /// 播出日历行（Rex）：玻璃整行，右侧「12-12 集 11/24 ›」，
    /// 点开底部弹窗播出表。无 TMDB 单集数据整行隐藏。
    private var calendarRow: some View {
        Button { showCalendar = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "calendar")
                    .font(.system(size: 16, weight: .medium))
                Text("播出日历")
                    .font(.system(size: 15, weight: .medium))
                Spacer()
                Text(calendarSummary)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(pageSecondaryColor)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(pageSecondaryColor)
            }
            .foregroundStyle(pageTextColor)
            .padding(.horizontal, 16)
            .frame(height: 46)
            .trueGlass(in: RoundedRectangle(cornerRadius: 16),
                       interactive: true, clear: true)
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }

    private var calendarSummary: String {
        let today = Self.todayText()
        let aired = calendarEpisodes.filter { !$0.airDate.isEmpty && $0.airDate <= today }
        let total = tmdbMatch?.episodeCountTotal ?? calendarEpisodes.count
        let latest = aired.last
        let datePart = latest.map { String($0.airDate.dropFirst(5)) } ?? ""
        let countPart = "集 \(aired.count)/\(total)"
        return datePart.isEmpty ? countPart : "\(datePart)  \(countPart)"
    }

    static func todayText() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    /// 集数范围胶囊（Rex「1 · 24」）：点开选范围滚到该段首集；
    /// 集数少时点开选集弹窗。
    private func rangeCapsule(proxy: ScrollViewProxy) -> some View {
        let count = viewModel.currentEpisodes.count
        let rangeSize = 20
        let start = min(episodeRangeStart, max(0, count - 1))
        let end = min(start + rangeSize, count)
        return Menu {
            if count > rangeSize {
                ForEach(Array(stride(from: 0, to: count, by: rangeSize)), id: \.self) { rangeStart in
                    Button("\(rangeStart + 1) - \(min(rangeStart + rangeSize, count))") {
                        episodeRangeStart = rangeStart
                        let target = episodeDescending
                            ? count - 1 - rangeStart : rangeStart
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                            proxy.scrollTo(target, anchor: .leading)
                        }
                    }
                }
            }
            Button("全部选集") { showEpisodeSheet = true }
        } label: {
            Text("\(start + 1) · \(end)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(pageTextColor)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .glassCapsule(interactive: true, clear: true)
                .contentShape(Capsule())
        }
    }

    private func scrollToCurrentEpisode(_ proxy: ScrollViewProxy) {
        let target = viewModel.selectedEpisodeIndex
        guard viewModel.currentEpisodes.indices.contains(target) else { return }
        // 已停在这集就不再滚：退出回来原地不动。出场
        // 时补一次瞬时定位（播放中切集时详情在 cover
        // 下，scrollTo 可能没真正落位），无动画不抢帧。
        guard episodeRowParkedIndex != target || discExiting
        else { return }
        episodeRowParkedIndex = target
        episodeScrollID = target
        episodeRangeStart = (target / 20) * 20
        // 播放/出场期间瞬时定位不带动画：退出时详情页
        // 从第一集滑到当前集与封面变详情抢帧，看上去
        // 很不流畅（用户 2026-12-15）。reveal 开始前
        // 已聚焦好，放大过程静止。
        let instant = discExiting || discRevealing
            || showFullScreen || discEntering
        DispatchQueue.main.async {
            if instant || reduceMotion {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    proxy.scrollTo(target, anchor: .center)
                }
            } else {
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
    }

    /// 选集卡（Rex）：16:9 剧照 + 日期 / 第X集·时长 / 集名 / 简介标题
    /// 一行；无 TMDB 单集数据回退海报图 + 站源集名。
    @ViewBuilder
    private func episodeCard(index: Int, width: CGFloat) -> some View {
        // 后台刷新换详情集数变少时 LazyHStack 可能残留旧
        // index 一帧，越界直接空视图不闪退（同选集弹窗
        // 换线越界口径）。
        if viewModel.currentEpisodes.indices.contains(index) {
            episodeCardContent(index: index, width: width)
        }
    }

    private func episodeCardContent(index: Int, width: CGFloat) -> some View {
        let episode = viewModel.currentEpisodes[index]
        let meta = tmdbEpisodeByIndex[index]
        let isCurrent = index == viewModel.selectedEpisodeIndex
        let ref = episodeRefs.indices.contains(index) ? episodeRefs[index] : nil
        return Button { playEpisode(index: index) } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .bottomLeading) {
                    CachedAsyncImage(
                        url: meta?.stillURL ?? tmdbMatch?.backdropURL
                            ?? URL.posterURL(from: displayPic),
                        maxPixelSize: 640,
                        keepPreviousOnURLChange: true,
                        previewURLs: [URL.posterURL(from: displayPic)]
                            .compactMap { $0 }
                    ) { image in
                        image.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: {
                        Rectangle().fill(Color.primary.opacity(0.08))
                            .overlay(Image(systemName: "film.fill")
                                .foregroundStyle(.secondary))
                    }
                    .frame(width: width, height: width * 9 / 16)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(isCurrent ? seedColor : Color.clear,
                                          lineWidth: 2)
                    )

                    if isCurrent, hasProgress {
                        let progress = max(restoredState?.progressSeconds ?? 0,
                                           viewModel.resumeSeconds)
                        if progress > 0 {
                            Text("看到 \(Self.clockText(progress))")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.65), in: Capsule())
                                .padding(8)
                        }
                    }
                }

                if let meta, !meta.airDate.isEmpty {
                    Text(meta.airDate)
                        .font(.system(size: 12))
                        .foregroundStyle(pageSecondaryColor)
                        .lineLimit(1)
                }
                Text(episodeTitleLine(index: index, meta: meta, ref: ref))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(pageSecondaryColor)
                    .lineLimit(1)
                Text(meta?.name.isEmpty == false ? meta!.name : episode.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isCurrent ? seedColor : pageTextColor)
                    .lineLimit(1)
                if let meta, !meta.overview.isEmpty {
                    Text(meta.overview)
                        .font(.system(size: 12))
                        .foregroundStyle(pageSecondaryColor)
                        .lineLimit(1)
                }
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(episode.name)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }

    private func episodeTitleLine(index: Int, meta: TmdbEpisodeInfo?,
                                  ref: (season: Int, episode: Int)?) -> String {
        var text = "第\(displayEpisodeNumber(index: index))集"
        if let runtime = meta?.runtimeMinutes ?? tmdbMatch?.runtimeMinutes, runtime > 0 {
            text += " · \(runtime)分钟"
        }
        return text
    }

    /// (季,集) → 站点集索引（日历弹窗点播用）。
    private func siteIndex(season: Int, episode: Int) -> Int? {
        episodeRefs.firstIndex { $0.season == season && $0.episode == episode }
    }

    // MARK: - 演职员 / 分类（站源字段降级，字段为空整段隐藏）

    struct CastMember: Identifiable {
        let name: String
        let role: String
        var profileURL: URL? = nil
        var personId: Int? = nil
        var id: String { "\(role)-\(name)" }
    }

    private var castMembers: [CastMember] {
        // TMDB 演职员（含头像）优先，无则站源导演/演员字段降级。
        if let cast = tmdbMatch?.cast, !cast.isEmpty {
            return cast.map {
                CastMember(
                    name: $0.name,
                    role: $0.character.isEmpty ? "演员" : $0.character,
                    profileURL: TmdbSettings.imageURL(path: $0.profilePath, size: "w185"),
                    personId: $0.personId
                )
            }
        }
        var seen = Set<String>()
        var members: [CastMember] = []
        let directors = Self.splitTokens(info?.director ?? effectiveVideo.director)
        let actors = Self.splitTokens(info?.actor ?? effectiveVideo.actor)
        for name in directors where seen.insert(name).inserted {
            members.append(CastMember(name: name, role: "导演"))
        }
        for name in actors where seen.insert(name).inserted {
            members.append(CastMember(name: name, role: "演员"))
        }
        return members
    }

    @ViewBuilder
    private var castSection: some View {
        if !castMembers.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "person.2")
                        .font(.system(size: 22, weight: .semibold))
                    Text("演职员")
                        .font(.system(size: 18, weight: .semibold))
                    Spacer()
                }
                .foregroundStyle(pageTextColor)
                .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(castMembers) { member in
                          Button { selectedCast = member } label: {
                            VStack(spacing: 6) {
                                CachedAsyncImage(url: member.profileURL, maxPixelSize: 240) { image in
                                    image.resizable().aspectRatio(contentMode: .fill)
                                } placeholder: {
                                    NeutralImagePlaceholder(
                                        systemImage: "person.fill",
                                        iconSize: 30)
                                }
                                .frame(width: 80, height: 80)
                                .clipShape(Circle())
                                Text(member.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(pageTextColor)
                                    .multilineTextAlignment(.center)
                                    .lineLimit(2)
                                Text(member.role)
                                    .font(.system(size: 11))
                                    .foregroundStyle(pageSecondaryColor)
                                    .lineLimit(1)
                            }
                            .frame(width: 92)
                            .contentShape(Rectangle())
                          }
                          .buttonStyle(.plain)
                          .accessibilityLabel("\(member.name) 简介")
                        }
                    }
                    .horizontalDirectionLock()
                    .padding(.horizontal, 16)
                }
            }
            .padding(.top, 20)
        }
    }

    private var categoryTokens: [String] {
        if let genres = tmdbMatch?.genres, !genres.isEmpty { return genres }
        let type = (info?.typeName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.splitTokens(type.isEmpty ? effectiveVideo.type : type)
    }

    // MARK: 平台 / 剧照 / 相似（TMDB 元数据，无数据隐藏）

    @ViewBuilder
    private var platformSection: some View {
        if let network = tmdbMatch?.networks?.first {
            Group {
                if let logoURL = network.logoURL {
                    CachedAsyncImage(url: logoURL, maxPixelSize: 370) { image in
                        image.resizable().aspectRatio(contentMode: .fit)
                    } placeholder: {
                        Text(network.name)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(pageTextColor)
                    }
                    .frame(height: 30)
                } else {
                    Text(network.name)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(pageTextColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 20)
            .accessibilityLabel("播出平台 \(network.name)")
        }
    }

    @ViewBuilder
    private var stillsSection: some View {
        let paths = tmdbMatch?.backdropPaths ?? []
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 20, weight: .semibold))
                    Text("剧照")
                        .font(.system(size: 18, weight: .semibold))
                    Spacer()
                }
                .foregroundStyle(pageTextColor)
                .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
                            Button { stillViewerIndex = index } label: {
                                CachedAsyncImage(
                                    url: TmdbSettings.imageURL(path: path, size: "w780"),
                                    maxPixelSize: 780
                                ) { image in
                                    image.resizable().aspectRatio(contentMode: .fill)
                                } placeholder: {
                                    Rectangle().fill(Color.primary.opacity(0.08))
                                }
                                .frame(width: 260, height: 146)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                                .contentShape(RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("剧照 \(index + 1)")
                        }
                    }
                    .horizontalDirectionLock()
                    .padding(.horizontal, 16)
                }
            }
            .padding(.top, 20)
        }
    }

    @ViewBuilder
    private var similarSection: some View {
        if !similarItems.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 20, weight: .semibold))
                    Text("相似作品")
                        .font(.system(size: 18, weight: .semibold))
                    Spacer()
                }
                .foregroundStyle(pageTextColor)
                .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(similarItems) { item in
                            Button { similarKeyword = item.title } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    CachedAsyncImage(url: item.posterURL, maxPixelSize: 420) { image in
                                        image.resizable().aspectRatio(contentMode: .fill)
                                    } placeholder: {
                                        Rectangle().fill(Color.primary.opacity(0.08))
                                            .overlay(Image(systemName: "film.fill")
                                                .foregroundStyle(.secondary))
                                    }
                                    .frame(width: HomeGrid.shelfCardWidth,
                                           height: HomeGrid.shelfCardHeight)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    Text(item.title)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(pageTextColor)
                                        .lineLimit(1)
                                    Text([item.year,
                                          item.rating > 0 ? String(format: "★ %.1f", item.rating) : ""]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.system(size: 11))
                                        .foregroundStyle(pageSecondaryColor)
                                        .lineLimit(1)
                                }
                                .frame(width: HomeGrid.shelfCardWidth, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(item.title)，查找片源")
                        }
                    }
                    .horizontalDirectionLock()
                    .padding(.horizontal, 16)
                }
            }
            .padding(.top, 20)
        }
    }

    @ViewBuilder
    private var categorySection: some View {
        if !categoryTokens.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "tag")
                        .font(.system(size: 22, weight: .semibold))
                    Text("分类")
                        .font(.system(size: 18, weight: .semibold))
                    Spacer()
                }
                .foregroundStyle(pageTextColor)
                DetailFlowLayout(spacing: 8) {
                    ForEach(categoryTokens, id: \.self) { token in
                        Text(token)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(pageTextColor)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .trueGlass(in: RoundedRectangle(cornerRadius: 20), clear: true)
                            .overlay(
                                RoundedRectangle(cornerRadius: 20)
                                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                            )
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 20)
        }
    }

    // MARK: - 状态（Loading / Empty）

    private func loadingState(topInset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            VStack(spacing: 16) {
                YimiPetalLoadingView(size: 32)
                    .controlSize(.large)
                    .scaleEffect(1.3)
                Text("正在加载…")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private func emptyState(topInset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 34))
                    .foregroundStyle(primary)
                // 错误不能吞：有具体失败原因就原样显示，否则才用通用文案。
                Text(viewModel.errorMessage ?? "暂无片源,可尝试换源或搜索")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Button {
                    // 手动重试允许再次跨源兜底搜索。
                    fallbackAttemptedIDs.remove(effectiveVideo.resourceID)
                    Task { await loadCurrentVideo() }
                } label: {
                    Text("重试")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 28)
                        .frame(height: 44)
                        .background(primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isLoading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    // MARK: - Toast / 票根

    private func toastView(_ message: String) -> some View {
        VStack {
            Spacer()
            Text(message)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .glassCapsule(clear: true)
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
                .padding(.horizontal, 32)
                .padding(.bottom, bottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .zIndex(3)
    }

    private func showToast(_ message: String) {
        toastGeneration += 1
        let generation = toastGeneration
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            toastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard toastGeneration == generation else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                toastMessage = nil
            }
        }
    }

    /// 加入票根数据（Android FollowTicketData 同口径：简介源优先 TMDB 回退，
    /// 日期行「YYYY年M月D日 上映」，双评分豆瓣备注解析 + TMDB；
    /// 票面色复用整页海报取色 posterColor，无海报/取色失败回退种子色）。
    private func makeTicketData() -> FollowTicketData {
        FollowTicketData(
            title: displayName,
            description: synopsis.replacingOccurrences(of: "\n", with: " "),
            dateText: ticketDateText,
            posterURL: URL.posterURL(from: displayPic),
            tintColor: posterColor ?? seedColor,
            tmdbRating: tmdbMatch?.ratingText,
            doubanRating: Self.doubanRating(in: noteText)
        )
    }

    private var ticketDateText: String {
        let year = Int(displayYear.filter(\.isNumber).prefix(4)) ?? 0
        return year > 0 ? "\(year)年 上映" : ""
    }

    private static func doubanRating(in note: String) -> String? {
        if let range = note.range(of: #"豆瓣[^0-9]{0,4}([0-9]+(?:\.[0-9])?)"#,
                                  options: .regularExpression) {
            let matched = String(note[range])
            if let number = matched.range(of: #"[0-9]+(?:\.[0-9])?"#,
                                          options: .regularExpression) {
                return String(matched[number])
            }
        }
        guard let score = Double(note.trimmingCharacters(in: .whitespaces)), score > 0
        else { return nil }
        return String(format: "%.1f", score)
    }

    private func showTicket() {
        ticketData = makeTicketData()
        ticketToken += 1
    }

    private func showRemovedToast(_ text: String) {
        removedToastText = text
        removedToken += 1
    }

    /// 出场：单时钟连续编舞（见 DetailDiscTransitionOverlay）。
    /// 托盘带碟推出→光碟到屏幕正中交棒（0.72s）→放大成
    /// 详情海报头（1.16s）。reveal 覆盖层在出场开始时就以
    /// 同一 startDate 预置在详情页 cover 之下，0.82s 无动画
    /// 关 cover 时它已在同一几何继续放大，无重启空帧。
    /// 方向时序（用户 2026-12-15 纠正）：点返回先独立
    /// 窗口黑屏盖满、黑屏内恢复竖屏，转屏动画真正
    /// 落定后碟机才从竖屏顶（灵动岛一侧）零旋转出现。
    /// 反向旋转补偿与系统动画不同步已弃用为显碟依据
    /// （慢放可见 45 度角）。完成计时归所有者
    /// （DispatchQueue），覆盖层 .task 被取消不提前关 cover。
    private func startDiscExit() {
        #if os(iOS)
        guard !discExiting else { return }
        if reduceMotion {
            closeFullScreenCoverAfterPortraitRestore()
            return
        }
        // 单层重做：整段出场（含放大成详情页）只在 cover
        // 内一层播完，详情页下不预置 reveal 层。旧版交棒时
        // 关 cover+插入 reveal 层，cover 关闭动画把上层整页
        // 下移飞出、与下层 reveal 同显=两层详情。
        discRevealing = false
        discRevealProgress = 0
        // 时钟与覆盖层同帧起步：首帧机身/光碟 alpha≈0
        // （淡入 0.08/0.15s），几何切换与反向补偿在淡入
        // 内完成，黑停顿为零。
        discExitStartDate = Date()
        discExiting = true
        // 黑底先盖满再恢复竖屏：旋转藏在黑屏里，动画
        // 真正落定后重置时钟播出碟，碟机竖屏顶部零
        // 旋转直接出现（等待判定见
        // waitForPortraitThenStartDiscExit）。
        discExitBlackWait = true
        discExitBlackWaitStart = Date()
        discExitWasLandscape = PlayerOrientation.isPhoneLandscape
        // 先盖独立窗口黑屏再恢复竖屏：窗口钉死竖屏几何、
        // 隐藏状态栏，横转竖全程藏在黑屏下。
        syncDiscTransitionWindow()
        PlayerOrientation.restore(force: true)
        waitForPortraitThenStartDiscExit(attempt: 0)
        #else
        isFullScreenDismissing = true
        showFullScreen = false
        #endif
    }

    #if os(iOS)
    /// 出场计时：出碟段到交棒点触发真页 reveal，
    /// reveal 播完收尾（与覆盖层同钟兜底）。
    private func beginDiscExitClock() {
        DispatchQueue.main.asyncAfter(
            deadline: .now() + DetailDiscTransitionOverlay.exitDuration
        ) {
            beginDiscReveal()
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + DetailDiscTransitionOverlay.exitTotalDuration
        ) {
            finishDiscExit()
        }
    }

    /// 交棒：光碟封面（海报图）落到交棒点，真详情页
    /// 从同一点同尺寸长开铺满（YMBox exitReveal：
    /// 200ms CubicBezier(0.18,0.92,0.22,1)，真页
    /// alpha 前 12% 淡入，光碟层 40ms 淡出交叉）。
    private func beginDiscReveal() {
        guard discExiting, !discExitBlackWait,
              !discRevealing else { return }
        discRevealProgress = 0
        discRevealing = true
        syncDiscTransitionWindow()
        // 交棒撤主窗黑盖层：快照/真页 reveal 与收尾
        // 淡出要露出主窗真详情，盖层只挡转屏段白底
        // （见 DiscTransitionWindow 盖层注释）。
        DiscTransitionWindowController.shared
            .removeMainWindowBlackCovers()
        // 主窗口黑底保持到出场收尾，淡出撤窗不露白屏。
        DiscTransitionWindowController.shared
            .keepMainWindowBlack = true
        // 快照 + Core Animation reveal（用户
        // 2026-12-16 选试）：合成器逐帧放大快照，
        // 真页在底下静止，收尾交叉淡出。无快照
        // 走下面真页逐帧兜底。
        if DiscTransitionWindowController.shared
            .revealSnapshot(duration: 0.26) {
            // 快照 reveal 期间真页 progress=1 全尺寸
            // 预渲染在不透明转场窗下（窗/黑幕/容器/
            // hosting/快照图全黑不透明，白底排查
            // 2026-12-19 已逐层封死）：收尾淡出时真页
            // 已是终帧几何，交叉淡出无黑闪无跳。旧版
            // progress=0 全隐垫黑，淡出先露黑底、真页
            // 再整页跳入（用户 2026-12-19 录屏）。
            discRevealProgress = 1
            return
        }
        DiscTransitionWindowController.shared
            .fadeOutAndDismiss(duration: 0.08)
        // CADisplayLink 逐帧驱动 reveal（0.26 秒，
        // easeInOut 两端慢中间匀）：withAnimation 驱动
        // AnimatableModifier 真机不插值（用户
        // 2026-12-15 录屏），asyncAfter 手动步进帧
        // 间隔不均，改 vsync 对齐 80–120Hz。
        discRevealLink.start(duration: 0.26) { progress in
            guard discRevealing else { return false }
            discRevealProgress = progress
            return true
        }
    }
    #endif

    /// 退出全屏重型清理：落历史、停引擎、删影视缓存。
    /// 光碟出场快照路径推迟到淡出完成再跑（见
    /// discExitDeferTeardown），其余退出立即跑。
    private func performExitTeardown() {
        audioMode = false
        audioReturnToDetail = false
        persistHistoryIfNeeded(force: true)
        sharedSystemController.stop()
        sharedAetherController.stop()
        viewModel.stopPlayback()
        // 退出播放器删除全部影视资源缓存（开关默认
        // 开）：返回退出才删，播放界面切后台不算
        // 退出不删；彻底关闭 App 由下次启动清理。
        // TMDB/弹幕/图片缓存与下载文件不受影响。
        viewModel.deleteAllMediaCacheOnExit()
    }

    /// 出场播完收尾：真页已放大铺满，无动画关播放层，
    /// 终帧即真详情本身，无快照交换、无闪。
    private func finishDiscExit() {
        guard discExiting, showFullScreen, !discExitBlackWait else { return }
        #if os(iOS)
        // 快照展开未真正播完先等齐：finish 计时与动画
        // 起点有同步差，提前淡出截断末段露黑边跳帧。
        if DiscTransitionWindowController.shared
            .snapshotRevealActive,
           !DiscTransitionWindowController.shared
            .snapshotRevealFinished {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.02) { finishDiscExit() }
            return
        }
        // 先锁撤窗再改状态：状态 onChange 的 dismiss
        // 抢在淡出前撤窗是黑闪根源（见控制器注释）。
        DiscTransitionWindowController.shared
            .holdDismissForRevealFinish()
        #endif
        isFullScreenDismissing = true
        // 选集行钉位在淡出前落定，真页终帧几何与快照
        // 交叉时不再滚动跳动。
        episodeScrollID = viewModel.selectedEpisodeIndex
        #if os(iOS)
        discExitBlackHold = true
        discExitAnimationHold = true
        discExitStatusBarHold = true
        // 状态翻转前先立推迟清理标记，onChange 据此
        // 让路（见 discExitDeferTeardown）。音频模式
        // 返回详情常无快照 reveal（音乐键进场快照未
        // 备/已清），旧版只快照路径推迟，音频退出同
        // 步删缓存堵真页提交仍淡黑——全路径推迟。
        discExitDeferTeardown = true
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            discExiting = false
            discRevealing = false
            discRevealProgress = 0
            showFullScreen = false
        }
        // 快照路径把退出后重活（选集再钉位/恢复预备+
        // 详情预载）推迟到淡出完成：播放过的剧退出时
        // 播放层卸载+历史落盘已堵主线程，再叠预载触发
        // 的状态发布，真页帧迟迟不提交，淡出先露黑垫
        // 整页闪黑（用户 2026-12-19：没播放不闪、播放
        // 过的闪）。淡出等真页渲染帧数见控制器
        // fadeOutAndDismissAfterRenderedFrames。
        var deferExitWorkToFadeCompletion = false
        // 黑垫在淡出前恢复、雾效冻到淡出后（见
        // discExitAnimationHold；2026-12-20 诊断：快照
        // 亮度 82 交棒成功，退出后捕获真页仅 53）：旧版
        // discExitBlackHold 拖到淡出完成 +0.25 秒才清，
        // 盖层交叉淡出期间真页垫黑底、雾效暂停、玻璃
        // 卡片透黑，整页比快照暗一截，淡出即淡黑、黑垫
        // 撤除后才亮回。改淡出前只清黑垫恢复主题底，
        // 雾效保持冻结与快照同相位，落定再淡。
        discExitBlackHold = false
        if DiscTransitionWindowController.shared
            .snapshotRevealActive {
            deferExitWorkToFadeCompletion = true
            // 不提前 clearSnapshotReveal：淡出要把快照
            // 交棒到主窗盖层再淡（见控制器），淡完自清。
            // 视频逐帧（2026-12-20 15:31）：reveal 铺满
            // 后整屏纯黑约 0.33 秒再回详情，不是真页显暗
            // （亮度 81.5→0.5→81.3）。showFullScreen 翻
            // false 启动 fullScreenCover 退场，其黑色播放层
            // 在主窗之上、转场窗之下；立即交棒撤转场窗就
            // 露出退场黑层。转场窗快照多盖 0.4 秒等退场
            // 结束，再交棒淡出。黑垫提前恢复只治显暗，
            // 盖不住这段纯黑。
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.4) {
            // 重型清理/选集钉位/恢复预备提前到盖层淡出
            // 前、在不透明快照下跑完：旧版拖到淡出完成，
            // teardown 翻 isPlaying/音频态、钉位滚动、
            // 预载状态发布全在真页露出后同帧发生，动画
            // 结束后详情闪一下（2026-12-21 手机音频）。
            // 淡出前的等帧等待在清理之后，真页终帧帧
            // 提交有保证；清理堵主线程只延长快照保持，
            // 不露黑垫。期间转场窗盖满不可点播，无重入。
            discExitDeferTeardown = false
            if discExitTeardownPending {
                discExitTeardownPending = false
                performExitTeardown()
            }
            episodeScrollID = viewModel.selectedEpisodeIndex
            viewModel.restorePreparedAfterExit()
            // 雾效先恢复：等帧+淡出期间盖层不透明到半透，
            // 相位跳变被盖住并与快照交叉，不再淡完后跳。
            discExitAnimationHold = false
            // 退场快照重拍（用户 2026-12-22 拍板）：入场前
            // 快照的继续播放进度/选集钉位/雾效相位已过期，
            // 收尾交叉淡出露差异偶发闪详情。出碟段开始时
            // 主窗顶层是播放层黑垫+黑盖层、详情与播放
            // overlay 同一 hosting 视图，整窗重拍必纯黑；
            // 故在保持段——播放层已撤、teardown/钉位/
            // 恢复预备跑完、旧快照仍不透明盖满——按真页
            // 终帧重拍直换盖层（去 crossfade）再交棒
            // 只淡最后一段。重拍
            // 失败保留旧快照走原路径，不阻塞退场（见
            // DiscTransitionWindow.refreshDetailSnapshotForExit）。
            DiscTransitionWindowController.shared
                .refreshDetailSnapshotForExit {
                DiscTransitionWindowController.shared
                    .fadeOutAndDismissAfterRenderedFrames(
                        frames: 16, duration: 0.2,
                        onFadeStart: { discExitStatusBarHold = false }) {
                        DiscTransitionWindowController.shared
                            .restoreMainWindowBackgrounds()
                        // 撤窗后界面若仍横屏（转屏被收尾撤层
                        // 打断），自愈重申竖屏，不卡横屏。
                        PlayerOrientation.reassertPortraitAfterExit()
                        discExitBlackHold = false
                        discExitAnimationHold = false
                        discExitStatusBarHold = false
                    }
            }
            }
        } else {
            // 无快照路径（音频返回详情等）：同样等真页
            // 帧提交后淡出撤窗，再跑推迟清理，不同步
            // 删缓存堵主线程露黑垫淡黑。
            deferExitWorkToFadeCompletion = true
            // 视频逐帧（2026-12-20 15:31）：reveal 铺满
            // 后整屏纯黑约 0.33 秒再回详情，不是真页显暗
            // （亮度 81.5→0.5→81.3）。showFullScreen 翻
            // false 启动 fullScreenCover 退场，其黑色播放层
            // 在主窗之上、转场窗之下；立即交棒撤转场窗就
            // 露出退场黑层。转场窗快照多盖 0.4 秒等退场
            // 结束，再交棒淡出。黑垫提前恢复只治显暗，
            // 盖不住这段纯黑。
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.4) {
            // 重型清理/选集钉位/恢复预备提前到盖层淡出
            // 前、在不透明快照下跑完：旧版拖到淡出完成，
            // teardown 翻 isPlaying/音频态、钉位滚动、
            // 预载状态发布全在真页露出后同帧发生，动画
            // 结束后详情闪一下（2026-12-21 手机音频）。
            // 淡出前的等帧等待在清理之后，真页终帧帧
            // 提交有保证；清理堵主线程只延长快照保持，
            // 不露黑垫。期间转场窗盖满不可点播，无重入。
            discExitDeferTeardown = false
            if discExitTeardownPending {
                discExitTeardownPending = false
                performExitTeardown()
            }
            episodeScrollID = viewModel.selectedEpisodeIndex
            viewModel.restorePreparedAfterExit()
            // 雾效先恢复：等帧+淡出期间盖层不透明到半透，
            // 相位跳变被盖住并与快照交叉，不再淡完后跳。
            discExitAnimationHold = false
            // 退场快照重拍（用户 2026-12-22 拍板）：入场前
            // 快照的继续播放进度/选集钉位/雾效相位已过期，
            // 收尾交叉淡出露差异偶发闪详情。出碟段开始时
            // 主窗顶层是播放层黑垫+黑盖层、详情与播放
            // overlay 同一 hosting 视图，整窗重拍必纯黑；
            // 故在保持段——播放层已撤、teardown/钉位/
            // 恢复预备跑完、旧快照仍不透明盖满——按真页
            // 终帧重拍直换盖层（去 crossfade）再交棒
            // 只淡最后一段。重拍
            // 失败保留旧快照走原路径，不阻塞退场（见
            // DiscTransitionWindow.refreshDetailSnapshotForExit）。
            DiscTransitionWindowController.shared
                .refreshDetailSnapshotForExit {
                DiscTransitionWindowController.shared
                    .fadeOutAndDismissAfterRenderedFrames(
                        frames: 16, duration: 0.2,
                        onFadeStart: { discExitStatusBarHold = false }) {
                        DiscTransitionWindowController.shared
                            .restoreMainWindowBackgrounds()
                        PlayerOrientation.reassertPortraitAfterExit()
                        discExitBlackHold = false
                        discExitAnimationHold = false
                        discExitStatusBarHold = false
                    }
            }
            }
        }
        #else
        discExiting = false
        discRevealing = false
        showFullScreen = false
        #endif
        #if os(iOS)
        // 快照路径已把下面两项推迟到淡出完成回调。
        guard !deferExitWorkToFadeCompletion else { return }
        #endif
        // 退出落定再钉一次选集行到在播集，详情一
        // 出来就看到（用户 2026-12-16）。
        episodeScrollID = viewModel.selectedEpisodeIndex
        // 回详情即恢复预备地址+重触发详情预载：短时
        // 再点播免重新解析（用户 2026-12-15）。
        viewModel.restorePreparedAfterExit()
    }

    /// 无光碟动画的关 cover（减动效退出、解析占位关闭）：
    /// 同样先恢复竖屏掩码+几何，界面转回竖屏后才关，
    /// 详情页不闪横屏；已竖屏/iPad 立即关。等待封顶
    /// 3×0.12s 防方向请求被拒时卡死。
    private func closeFullScreenCoverAfterPortraitRestore(attempt: Int = 0) {
        #if os(iOS)
        if attempt == 0 {
            PlayerOrientation.restore(force: true)
        }
        if PlayerOrientation.isPhoneLandscape, attempt < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                closeFullScreenCoverAfterPortraitRestore(attempt: attempt + 1)
            }
            return
        }
        #endif
        isFullScreenDismissing = true
        showFullScreen = false
    }

    // MARK: - 动作

    private func loadCurrentVideo() async {
        synopsisExpanded = false
        scrollOffset = 0
        restoredState = nil
        let isOriginal = switchedVideo == nil
        let freshInfo = isOriginal
            && initialInfoCheckedAt.map { Date().timeIntervalSince($0) < 60 } == true
            ? initialInfo : nil
        // 豆瓣推荐等目录源只提供推荐列表、没有媒体详情 id，拿它的 id
        // 请求详情必然返回空（真机「未找到资源详情」）；这类条目直接
        // 跨源搜片名进首个可用源详情，同 Android 换源匹配机制。
        let source = ApiConfig.shared.getSource(key: effectiveVideo.sourceKey)
        if isOriginal, freshInfo == nil, source?.isRecommendationCatalog == true {
            if await resolveViaCrossSourceSearch() { return }
            refreshCollectState()
            return
        }
        await viewModel.loadDetail(video: effectiveVideo, initialInfo: freshInfo)
        // 详情为空/无剧集时跨源兜底（仅入参影片，手动换源失败不自动
        // 再跳，避免在坏源之间来回弹）；兜底成功会切源重载。
        if isOriginal, info == nil || viewModel.currentEpisodes.isEmpty {
            if await resolveViaCrossSourceSearch() { return }
        }
        restorePlaybackFromHistory(applyPreferredFlag: isOriginal)
        refreshCollectState()
    }

    /// 跨源兜底：按片名多源搜索，取同名（年份一致优先）候选逐个验
    /// 详情有剧集，首个可用即切源进详情；全失败给可见错误文案。
    private func resolveViaCrossSourceSearch() async -> Bool {
        let target = effectiveVideo
        let name = target.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              !fallbackAttemptedIDs.contains(target.resourceID) else { return false }
        fallbackAttemptedIDs.insert(target.resourceID)
        isResolvingFallback = true
        viewModel.errorMessage = nil
        defer { isResolvingFallback = false }

        // 早停：同名候选一出现就停全站搜（旧版等 93 站全搜完
        // 才验详情，继续观看进详情一直加载）；结果增量到达。
        let results = await SourceService.shared.searchAll(
            keyword: name,
            shouldStop: { videos in
                videos.contains {
                    $0.sourceKey != target.sourceKey
                        && Self.normalizedTitle($0.name) == Self.normalizedTitle(name)
                }
            })
        guard !Task.isCancelled else { return false }
        let normalizedName = Self.normalizedTitle(name)
        let targetYear = Self.yearDigits(target.year)
        let candidates = results
            .filter {
                $0.sourceKey != target.sourceKey
                    && Self.normalizedTitle($0.name) == normalizedName
            }
            .sorted { lhs, rhs in
                let lhsYearMatch = !targetYear.isEmpty
                    && Self.yearDigits(lhs.year) == targetYear
                let rhsYearMatch = !targetYear.isEmpty
                    && Self.yearDigits(rhs.year) == targetYear
                if lhsYearMatch != rhsYearMatch { return lhsYearMatch }
                return false
            }
        // 候选详情并行验（最多 6 个同批），首个有剧集者胜出，
        // 不再逐个串行等单站超时。
        let shortlist = Array(candidates.prefix(6))
        let verified = await withTaskGroup(of: (Int, Movie.Video?).self) { group in
            for (index, candidate) in shortlist.enumerated() {
                group.addTask {
                    guard let candidateSource = ApiConfig.shared.getSource(key: candidate.sourceKey),
                          let detail = try? await SourceService.shared.getDetail(
                              sourceBean: candidateSource, vodId: candidate.id),
                          !detail.playFlags.isEmpty,
                          detail.playUrlMap.values.contains(where: { !$0.isEmpty })
                    else { return (index, nil) }
                    return (index, candidate)
                }
            }
            var best: (Int, Movie.Video)?
            for await (index, candidate) in group {
                if let candidate, best == nil || index < best!.0 {
                    best = (index, candidate)
                    if index == 0 { group.cancelAll(); break }
                }
            }
            return best?.1
        }
        if let verified, !Task.isCancelled {
            switchSource(to: verified)
            return true
        }
        viewModel.errorMessage = "未在其他来源找到《\(name)》，请换源或搜索"
        return false
    }

    /// 标题归一化：大小写/全半角折叠后只留字母数字，同名判定用。
    private static func normalizedTitle(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "zh_CN"))
            .filter { $0.isLetter || $0.isNumber }
            .lowercased()
    }

    /// 提取首个四位年份数字串，无则空。
    private static func yearDigits(_ text: String) -> String {
        let digits = text.filter(\.isNumber)
        return digits.count >= 4 ? String(digits.prefix(4)) : ""
    }

    /// 换源：停掉当前播放，切到新源影片重载详情（task 以 resourceID 为键自动重跑）。
    private func switchSource(to newVideo: Movie.Video) {
        guard newVideo.resourceID != effectiveVideo.resourceID else { return }
        CrashLogStore.breadcrumb("换源 播放中\(viewModel.isPlaying)")
        viewModel.commitPlaybackProgressSnapshot()
        persistHistoryIfNeeded(force: true)
        sharedSystemController.stop()
        sharedAetherController.stop()
        posterColor = nil
        switchedVideo = newVideo
    }

    private func playTapped() {
        audioMode = false
        audioReturnToDetail = false
        guard !viewModel.currentEpisodes.isEmpty else {
            showToast("暂无可播放的内容")
            return
        }
        if viewModel.isPlaying {
            openFullScreenPlayer()
            return
        }
        guard viewModel.playCurrent() else {
            showToast("暂无可播放的内容")
            return
        }
        saveHistoryForCurrentEpisode()
        openFullScreenPlayer()
    }

    /// 详情音乐键：同播放口径起播（续播进度），直接进音频
    /// 模式唱片页；返回回详情并停播存进度（无小窗）。
    private func musicTapped() {
        guard !viewModel.currentEpisodes.isEmpty else {
            showToast("暂无可播放的内容")
            return
        }
        audioMode = true
        audioReturnToDetail = true
        if viewModel.isPlaying {
            openFullScreenPlayer()
            return
        }
        guard viewModel.playCurrent() else {
            audioMode = false
            audioReturnToDetail = false
            showToast("暂无可播放的内容")
            return
        }
        saveHistoryForCurrentEpisode()
        openFullScreenPlayer()
    }

    private func playEpisode(index: Int, afterSheetDismiss: Bool = false) {
        audioMode = false
        audioReturnToDetail = false
        guard viewModel.currentEpisodes.indices.contains(index) else {
            showToast("暂无可播放的内容")
            return
        }
        if index == viewModel.selectedEpisodeIndex {
            // 同集再点：播放中直接回全屏；已退出则按续播进度
            // 重新起播，不走 selectEpisode（会清零进度）。
            if !viewModel.isPlaying {
                guard viewModel.playCurrent() else {
                    showToast("暂无可播放的内容")
                    return
                }
                saveHistoryForCurrentEpisode()
            }
            openFullScreenPlayer(afterSheetDismiss: afterSheetDismiss)
            return
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            viewModel.selectEpisode(index: index)
        }
        saveHistoryForCurrentEpisode()
        openFullScreenPlayer(afterSheetDismiss: afterSheetDismiss)
    }

    private var canPlayNextEpisode: Bool {
        viewModel.selectedEpisodeIndex + 1 < viewModel.currentEpisodes.count
    }

    private var canPlayPreviousEpisode: Bool {
        viewModel.selectedEpisodeIndex > 0
    }

    private func playPreviousEpisode() {
        guard viewModel.selectedEpisodeIndex > 0 else { return }
        // 同 playNextEpisodeIfNeeded：暂停保帧不 stop，
        // 新集 play() 接管/换源时再处置旧机。
        sharedSystemController.stop()
        sharedAetherController.pauseForEpisodeSwitch()
        var moved = false
        // 切集不带动画事务：surface 身份切换被
        // withAnimation 做成 crossfade 是黑闪来源，
        // 盖层交棒直换（见 Aether 切集盖层）。
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            moved = viewModel.playPrevious()
        }
        if moved {
            lastPersistedProgress = 0
            saveHistoryForCurrentEpisode()
        }
    }

    /// TMDB 集元数据按集号索引（选集弹窗切线路对齐用；
    /// 多季同集号取靠前季，序位映射仍优先）。
    private var episodeMetaByNumber: [Int: TmdbEpisodeInfo] {
        var byNumber: [Int: TmdbEpisodeInfo] = [:]
        let sorted = tmdbEpisodeByIndex.values.sorted {
            ($0.seasonNumber, $0.episodeNumber)
                < ($1.seasonNumber, $1.episodeNumber)
        }
        for meta in sorted where byNumber[meta.episodeNumber] == nil {
            byNumber[meta.episodeNumber] = meta
        }
        return byNumber
    }

    /// 全屏播放页宿主上下文：标题/集名/线路 + 选集弹窗数据（播放中切集切线切清晰度）。
    private var fullScreenHostContext: FullScreenHostContext {
        let episodeName = viewModel.vodInfo?.currentEpisode?.name
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 左上标题（用户 2026-12-14）：片名只显 TMDB 刮削名，
        // 不含资源名（臻彩）等后缀；无 TMDB 匹配用 cleanTitle
        // 清洗名。格式「片名 第X集 - TMDB 集简介标题」，无集
        // 标题只「片名 第X集」；单集/电影只片名。详情页
        // displayName 保留资源名后缀，不受影响。
        let tmdbTitle = tmdbMatch?.title
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var playerTitle = tmdbTitle.isEmpty
            ? TmdbService.cleanTitle(displayName) : tmdbTitle
        if viewModel.currentEpisodes.count > 1 {
            // 集号按资源集名解析（用户 2026-12-15：E03/S01E08/
            // 第3集/03），解析不到或明显不合理（综艺日期名等
            // >集数+50，同选集弹窗 metaAt 口径）回退列表顺序；
            // TMDB 集简介标题按解析集号对齐，不再按列表下标。
            // 弹幕季/集号仍走序位映射，口径不变。
            let extracted = DetailEpisodeSheet
                .extractEpisodeNumber(from: episodeName)
            let parsed = (extracted ?? 0) > 0
                && (extracted ?? 0) <= viewModel.currentEpisodes.count + 50
                ? extracted : nil
            let episodeNumber = parsed
                ?? viewModel.selectedEpisodeIndex + 1
            playerTitle += " 第\(episodeNumber)集"
            let byIndex = tmdbEpisodeByIndex[viewModel.selectedEpisodeIndex]
            let meta: TmdbEpisodeInfo?
            if let byIndex,
               parsed == nil || parsed == byIndex.episodeNumber {
                meta = byIndex
            } else if let parsed {
                meta = episodeMetaByNumber[parsed]
            } else {
                meta = episodeMetaByNumber[episodeNumber]
            }
            let plotTitle = meta?.name
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !plotTitle.isEmpty {
                playerTitle += " - \(plotTitle)"
            }
        }
        return FullScreenHostContext(
            title: displayName,
            episodeName: episodeName.isEmpty
                ? "第\(displayEpisodeNumber(index: viewModel.selectedEpisodeIndex))集" : episodeName,
            danmakuCorrectedTitle: tmdbMatch?.title ?? "",
            danmakuSeason: tmdbEpisodeByIndex[viewModel.selectedEpisodeIndex]?
                .seasonNumber ?? 0,
            danmakuEpisodeNumber: tmdbEpisodeByIndex[
                viewModel.selectedEpisodeIndex]?.episodeNumber ?? 0,
            theOtherDBIdentity: theOtherDBDetailIdentity,
            theOtherDBDurationHint:
                viewModel.lastKnownDurationSeconds,
            // 身份自解析提示：详情未匹配时播放器内兜底
            // 查 TMDB（详情身份优先，提示不覆盖）。
            theOtherDBIdentityHint: TheOtherDBIdentityHint(
                title: displayName,
                year: displayYear,
                altName: displayAltName,
                episodeName: episodeName,
                episodeIndex: viewModel.selectedEpisodeIndex,
                episodeCount: viewModel.currentEpisodes.count,
                seasonHint: Self.seasonHint(
                    in: displayName + " " + noteText
                        + " " + episodeName)),
            flagName: viewModel.selectedFlag,
            flags: viewModel.flags,
            episodes: viewModel.currentEpisodes,
            selectedIndex: viewModel.selectedEpisodeIndex,
            isPlaying: viewModel.isPlaying,
            qualityOptions: viewModel.qualityOptions,
            selectedQualityId: viewModel.selectedQualityId,
            primary: primary,
            // 当前歌 artwork 优先于 TMDB/详情海报（歌单合集
            // 切歌封面随歌变）；无 artwork 回退原海报。
            posterURL: viewModel.playbackArtworkURL
                ?? tmdbMatch?.selectedPosterURL(name: displayName, size: "w500")
                ?? URL.posterURL(from: displayPic),
            playerTitle: playerTitle,
            logoURL: tmdbMatch?.logoURL,
            // 徽章候选（对齐 Android playerBadgeSources 的 vod 字段
            // + rawSource 集名/原始地址；iOS 无 en/lang/state 字段）。
            badgeSources: [
                displayName,
                info?.note ?? "",
                info?.area ?? "",
                info?.typeName ?? "",
                info?.year ?? "",
                sourceName,
                effectiveVideo.sourceKey,
                viewModel.selectedFlag,
                [episodeName,
                 viewModel.vodInfo?.currentEpisode?.url ?? ""]
                    .filter { !$0.isEmpty }
                    .joined(separator: " "),
            ],
            episodeMetaByIndex: tmdbEpisodeByIndex,
            episodeMetaByNumber: episodeMetaByNumber,
            canPlayPrevious: canPlayPreviousEpisode,
            onPlayPrevious: playPreviousEpisode,
            onSelectFlag: { flag in
                viewModel.selectFlag(flag)
                if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
            },
            onSelectQuality: { option in
                viewModel.selectQuality(option)
                if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
            },
            onAutoSwitchLine: {
                let beforeFlag = viewModel.selectedFlag
                let switched = viewModel.autoSwitchLine()
                if switched {
                    // 同地址缓存重试/重解析重试不换线，文案
                    // 区分便于截图定位（诊断段有具体一级）。
                    showToast(viewModel.selectedFlag == beforeFlag
                        ? "重试中"
                        : "线路切换至\(viewModel.selectedFlag)")
                }
                return switched
            },
            onSelectEpisode: { index in
                selectEpisodeForPlayback(index: index)
            },
            isCollected: isCollected,
            // 音频页收藏不弹票根/提示（详情在全屏层下，
            // 动画与 toast 都看不见），只落库+刷新状态，
            // 回详情心形即新态。
            onToggleCollect: { toggleCollect(showFeedback: false) }
        )
    }

    /// 选集点播（选集弹窗/音频播放列表/列表循环回首共用）：
    /// 同集忽略（安卓 playAt 同位 no-op），切集暂停保帧。
    private func selectEpisodeForPlayback(index: Int) {
        guard index != viewModel.selectedEpisodeIndex,
              viewModel.currentEpisodes.indices.contains(index)
        else { return }
        sharedAetherController.pauseForEpisodeSwitch()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            viewModel.selectEpisode(index: index)
        }
        saveHistoryForCurrentEpisode()
    }

    /// 音乐播放页自动打开（对齐 YMBox，开关默认开）：纯音频
    /// 内容起播自动进音频模式。判定：地址音频后缀（起播前）或
    /// KS 轨道判定（音频轨非空且无视频轨）；同一地址只进一次，
    /// 手动入口不受影响，开关关不自动进。
    private func maybeAutoOpenAudioMode(url: String?) {
        guard AppSettings.musicAutoOpenPage, showFullScreen,
              !audioMode, let url, !url.isEmpty,
              autoAudioOpenedURL != url else { return }
        let ext = URL(string: url)?.pathExtension.lowercased() ?? ""
        let audioExtensions = ["mp3", "m4a", "aac", "flac", "wav",
                               "ogg", "oga", "opus", "wma"]
        // 网盘/极速线伪装 mp3 后缀不算纯音频，只认引擎
        // route 判定；自家代理地址后缀同样不可信。
        let netdiskFlag = ["极速", "原画", "夸克", "百度", "UC",
                           "123", "迅雷", "阿里", "115", "天翼"]
            .contains { viewModel.selectedFlag.contains($0) }
        // 网盘/极速硬守卫：引擎 isAudioOnly 可能是
        // 音频轨先到/route 闩锁误判，不得旁路进音频。
        guard !netdiskFlag else { return }
        guard (!PrebufferCacheService.isOwnProxyURL(url)
               && audioExtensions.contains(ext))
                || sharedAetherController.isAudioOnly else { return }
        autoAudioOpenedURL = url
        audioReturnToDetail = true
        audioMode = true
    }

    private func saveHistoryForCurrentEpisode(progressOverride: Double? = nil) {
        let episodeName = viewModel.vodInfo?.currentEpisode?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let episodeLabel = episodeName.isEmpty ? "第\(displayEpisodeNumber(index: viewModel.selectedEpisodeIndex))集" : episodeName
        let progress = max(progressOverride ?? viewModel.currentPlaybackSeconds(), 0)
        let timeLabel = progress > 0 ? Int(progress).durationString : ""
        let playNote = timeLabel.isEmpty ? episodeLabel : "\(episodeLabel) \(timeLabel)"

        let duration = viewModel.lastKnownDurationSeconds > 0
            ? viewModel.lastKnownDurationSeconds
            : restoredState?.durationSeconds
        let parsedRef = parsedEpisodeRef(index: viewModel.selectedEpisodeIndex)
        let playbackState = VodPlaybackState(
            flag: viewModel.selectedFlag,
            episodeIndex: viewModel.selectedEpisodeIndex,
            progressSeconds: progress,
            durationSeconds: duration,
            episodeNumber: displayEpisodeNumber(
                index: viewModel.selectedEpisodeIndex),
            seasonNumber: parsedRef?.season
                ?? (episodeRefs.indices.contains(viewModel.selectedEpisodeIndex)
                    ? episodeRefs[viewModel.selectedEpisodeIndex].season : 1),
            episodeName: episodeName.isEmpty ? nil : episodeName
        )
        restoredState = playbackState

        // 无痕模式（偏好设置）：不写播放历史，内存续播状态照常更新。
        guard !AppSettings.incognitoMode else { return }
        // 只有播放成功（出首帧）才出现在继续观看：点播/切集/
        // 重试时先调的 save 只更新内存续播状态，确认成功后
        // confirmHistoryEpisode 会补写；解析/load 失败不写，
        // 已有记录也不被失败的集覆盖。
        guard confirmedHistoryEpisodeKey == historyEpisodeKey else { return }
        let target = effectiveVideo
        Task { @MainActor in
            CacheStore.shared.addRecord(
                target,
                playNote: playNote,
                playbackState: playbackState,
                context: modelContext
            )
        }
    }

    /// 当前集的历史身份键（影片|线路|集序号）。
    private var historyEpisodeKey: String {
        "\(effectiveVideo.resourceID)|\(viewModel.selectedFlag)|\(viewModel.selectedEpisodeIndex)"
    }

    /// 播放成功确认：标记当前集可写继续观看并立即补写一笔
    /// （点播时被门控拦下的那笔在此落地）。
    private func confirmHistoryEpisode() {
        let key = historyEpisodeKey
        guard confirmedHistoryEpisodeKey != key else { return }
        confirmedHistoryEpisodeKey = key
        saveHistoryForCurrentEpisode()
    }

    /// 进度回调带地址身份：切集解析期间旧集单例引擎仍在
    /// tick，旧进度写进新集会让下一集起播跳到片尾（设片尾
    /// 后自动切集失效/下一集跳片尾根源）。地址不符直接丢。
    private func handlePlaybackProgress(url: String, _ seconds: Double, _ duration: Double?) {
        // 切集解析期保留旧地址尾帧：旧集进度不回写新集。
        guard viewModel.playUrl == url,
              !viewModel.isResolvingPlayback else { return }
        // 播放成功确认兜底：AE 首帧地址对上，或真播放中进度
        // 真推进（音频无首帧/系统核）；只报进度不推进不算成功。
        let actuallyPlaying = sharedSystemController.isActuallyPlaying
            || sharedAetherController.isActuallyPlaying
        if actuallyPlaying {
            if sharedAetherController.firstFrameURLString == url {
                confirmHistoryEpisode()
            } else if confirmationSampleURL == url,
                      seconds > confirmationSampleSeconds + 0.3 {
                confirmHistoryEpisode()
            }
            confirmationSampleURL = url
            confirmationSampleSeconds = seconds
        }
        viewModel.observePlaybackEvidence(seconds: seconds, playing: sharedSystemController.isActuallyPlaying || sharedAetherController.isActuallyPlaying)
        viewModel.updatePlaybackProgress(seconds: seconds, duration: duration)
        persistHistoryIfNeeded(force: false, currentProgress: seconds)
    }

    private func persistHistoryIfNeeded(force: Bool, currentProgress: Double? = nil) {
        guard viewModel.isPlaying else { return }
        let progress = max(currentProgress ?? viewModel.currentPlaybackSeconds(), 0)
        guard progress.isFinite else { return }

        if !force && abs(progress - lastPersistedProgress) < 20 {
            return
        }

        lastPersistedProgress = progress
        saveHistoryForCurrentEpisode(progressOverride: progress)
    }

    private func restorePlaybackFromHistory(applyPreferredFlag: Bool) {
        guard var playbackState = CacheStore.shared.getPlaybackState(
            vodId: effectiveVideo.id,
            sourceKey: effectiveVideo.sourceKey,
            context: modelContext
        ) else { return }
        if applyPreferredFlag,
           let preferredPlaybackFlag,
           initialInfoCheckedAt.map({ Date().timeIntervalSince($0) < 60 }) == true,
           viewModel.flags.contains(preferredPlaybackFlag) {
            playbackState.flag = preferredPlaybackFlag
        }

        restoredState = playbackState
        // 只恢复线路/集/进度，不自动播放；点「继续播放」起播。
        viewModel.applyPlaybackState(playbackState)
        lastPersistedProgress = max(playbackState.progressSeconds, 0)
    }

    private func refreshCollectState() {
        isCollected = CacheStore.shared.isCollected(
            vodId: effectiveVideo.id,
            sourceKey: effectiveVideo.sourceKey,
            context: modelContext
        )
    }

    private func toggleCollect(showFeedback: Bool = true) {
        if isCollected {
            CacheStore.shared.removeCollect(
                vodId: effectiveVideo.id,
                sourceKey: effectiveVideo.sourceKey,
                context: modelContext
            )
            refreshCollectState()
            if showFeedback { showRemovedToast("已移出收藏夹") }
        } else {
            var target = effectiveVideo
            target.name = displayName
            target.pic = displayPic
            CacheStore.shared.addCollect(target, context: modelContext)
            refreshCollectState()
            if showFeedback { showTicket() }
        }
    }

    private func toggleFollow() {
        if isFollowing {
            followStore.remove(vodId: effectiveVideo.id, sourceKey: effectiveVideo.sourceKey)
            showRemovedToast("已从追剧日历移除")
        } else {
            followStore.add(
                vodId: effectiveVideo.id,
                sourceKey: effectiveVideo.sourceKey,
                name: displayName,
                pic: displayPic,
                note: noteText,
                year: displayYear
            )
            showTicket()
        }
    }

    /// 播完/跳过片尾的自动切集入口：自动连播关闭时停住（手动下一集走
    /// playNextEpisodeIfNeeded，不受此开关影响）。
    @discardableResult
    private func handlePlaybackEnded(url: String) -> Bool {
        // 旧集迟到的 ended/片尾触发身份不符丢弃；
        // 解析中收到的同集触发排队，解析结束执行
        // （旧版直接丢弃且触发方已消费，到片尾不切）。
        guard viewModel.playUrl == url else { return false }
        // 音频模式播完/片尾由循环档决定（照安卓音乐页
        // onSongCompleted，不受自动连播开关管）；视频
        // 模式维持自动连播口径不变。
        if audioMode {
            return handleMusicPlaybackEnded()
        }
        guard AppSettings.autoPlayNext, canPlayNextEpisode
        else { return false }
        if viewModel.isResolvingPlayback {
            pendingAutoNextURL = url
            AppDiagnosticStore.shared.appendPreloadNote(
                "片尾自动切集排队 解析中待执行")
            return true
        }
        return playNextEpisodeIfNeeded()
    }

    /// 音频模式播完分流（照安卓 songCompletedAction）：
    /// 单曲重播本曲；列表下一曲、末曲回首曲、单曲表重播；
    /// 顺序下一曲、末曲停住（返回 false 不消费片尾触发，
    /// 播到自然结束停，安卓 playAt 越界 no-op 同义）。
    @discardableResult
    private func handleMusicPlaybackEnded() -> Bool {
        if viewModel.isResolvingPlayback {
            pendingAutoNextURL = viewModel.playUrl
            AppDiagnosticStore.shared.appendPreloadNote(
                "音乐播完排队 解析中待执行 档=\(AppSettings.musicPlayMode.label)")
            return true
        }
        switch AppSettings.musicPlayMode {
        case .single:
            replayCurrentEpisode()
            return true
        case .list:
            if viewModel.currentEpisodes.count <= 1 {
                replayCurrentEpisode()
            } else if canPlayNextEpisode {
                playNextEpisodeIfNeeded()
            } else {
                selectEpisodeForPlayback(index: 0)
            }
            return true
        case .order:
            return canPlayNextEpisode
                ? playNextEpisodeIfNeeded() : false
        }
    }

    /// 单曲重播（照安卓 replayCurrent：清本曲进度从头播）。
    /// AE ended 态 seek(0) 走 reloadAt(0) 重载起播、片尾
    /// 触发时 seek(0) 继续播；系统核（macOS）同义重播。
    private func replayCurrentEpisode() {
        sharedAetherController.seek(to: 0)
        sharedSystemController.replayFromStart()
        lastPersistedProgress = 0
        saveHistoryForCurrentEpisode(progressOverride: 0)
    }

    @discardableResult
    private func playNextEpisodeIfNeeded() -> Bool {
        guard canPlayNextEpisode else { return false }
        // 切集只暂停保帧不 stop：stop 毁尾帧+卸载播放器
        // 挂黑屏解析占位（片尾触发自动切集约 3 秒）。
        // 新地址发布后 play() 接管备机时 stop 旧机/正式
        // load 同机换源，所有权不被清、不会成孤儿；
        // 解析期进度/ended 回调由 isResolvingPlayback 封死。
        sharedSystemController.stop()
        sharedAetherController.pauseForEpisodeSwitch()
        var moved = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            moved = viewModel.playNext()
        }

        if moved {
            lastPersistedProgress = 0
            saveHistoryForCurrentEpisode()
        }
        return moved
    }

    /// 光碟进场结束（或 Reduce Motion）后无动画呈现全屏播放器，
    /// 与转场末帧黑底衔接不跳帧。
    private func presentFullScreenPlayer(afterSheetDismiss: Bool = false) {
        #if os(iOS)
        let present = {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { showFullScreen = true }
        }
        if afterSheetDismiss {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: present)
        } else {
            present()
        }
        #else
        openFullScreenPlayer(afterSheetDismiss: afterSheetDismiss)
        #endif
    }

    /// 入场：置覆盖层并由所有者计时收尾呈现播放器。旧版完成
    /// 只靠覆盖层 .task sleep，任务被取消即瞬间 onFinished
    /// 直达播放器（真机光碟出场动画整个没了）；DispatchQueue
    /// 计时不随覆盖层身份取消，时长必满入场总时长。
    private func startDiscEnter() {
        guard !discEntering, !showFullScreen else { return }
        // 落定后半秒内重进播放：作废状态栏淡入排程，
        // 进场段状态栏由 discEntering 继续隐藏。
        #if os(iOS)
        // 快照已在详情空闲时提前拍好；缺失才同步补拍
        // （首帧卡顿只剩兜底路径）。
        if !DiscTransitionWindowController.shared
            .hasDetailSnapshot {
            DiscTransitionWindowController.shared
                .captureDetailSnapshot()
        }
        #endif
        discEntering = true
        discEnterRotationRequestedAt = nil
        // 独立窗口先盖上（隐藏状态栏、压住返回/收藏），
        // 碟机段在钉死的竖屏几何里播。
        #if os(iOS)
        syncDiscTransitionWindow()
        // 旋转与动画并行：黑底全满（约 0.55s）即请求
        // 横屏，光碟后段在钉死容器里继续播，旋转藏在
        // 黑底下与动画重叠；播完多半已落定，黑屏等待
        // 只补尾巴（旧版串行：播完才转、再等 0.35s+）。
        if UIDevice.current.userInterfaceIdiom == .phone,
           !PlayerOrientation.isPhoneLandscape {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                guard discEntering, !discEnterBlackWait,
                      discEnterRotationRequestedAt == nil else { return }
                discEnterRotationRequestedAt = Date()
                PlayerOrientation.allowLandscape()
            }
        }
        #endif
        DispatchQueue.main.asyncAfter(
            deadline: .now() + DetailDiscTransitionOverlay.enterDuration
        ) {
            finishDiscEnter()
        }
    }

    /// 入场播完（覆盖层兜底与所有者计时谁先到谁执行，状态位防双发）：
    /// 撤覆盖层与呈现播放器同一无动画事务，末帧纯黑底与
    /// 播放器首帧之间不露详情页一帧。
    private func finishDiscEnter() {
        guard discEntering, !discEnterBlackWait else { return }
        #if os(iOS)
        // 碟机段播完（光碟进碟机、碟机消失）：旋转已在
        // 黑底全满时并行请求（见 startDiscEnter），多半
        // 已落定直接挂播放器出花瓣；未落定才黑屏补等，
        // 下限 0.35 秒从请求时刻算、上限 1.5 秒兜底。
        if UIDevice.current.userInterfaceIdiom == .phone,
           !PlayerOrientation.isPhoneLandscape
            || !DiscTransitionWindowController.shared
                .isRotationSettled {
            discEnterBlackWait = true
            syncDiscTransitionWindow()
            if discEnterRotationRequestedAt == nil {
                discEnterRotationRequestedAt = Date()
                PlayerOrientation.allowLandscape()
            }
            waitForLandscapeThenFinishDiscEnter(
                started: discEnterRotationRequestedAt ?? Date(),
                attempt: 0)
            return
        }
        if discEnterRotationRequestedAt != nil {
            discEnterPetalImmediate = true
        }
        discEnterBlackWait = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            discEntering = false
            showFullScreen = true
        }
        // 黑窗快速淡出而非硬撤：硬撤与播放器首帧之间
        // 露一帧横屏详情海报图（用户 2026-12-15）；
        // 淡出期间底下已是黑底+缓冲花瓣，直接缓冲。
        DiscTransitionWindowController.shared
            .fadeOutAndDismiss(duration: 0.05)
        #else
        discEntering = false
        presentFullScreenPlayer()
        #endif
    }

    #if os(iOS)
    private func waitForLandscapeThenFinishDiscEnter(
        started: Date, attempt: Int
    ) {
        guard discEntering, discEnterBlackWait else { return }
        let elapsed = Date().timeIntervalSince(started)
        let settled = PlayerOrientation.isPhoneLandscape
            && DiscTransitionWindowController.shared
                .isRotationSettled
        if (settled && elapsed >= 0.35) || elapsed >= 1.5 {
            discEnterBlackWait = false
            discEnterPetalImmediate = true
            finishDiscEnter()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            waitForLandscapeThenFinishDiscEnter(
                started: started, attempt: attempt + 1)
        }
    }

    private func waitForPortraitThenStartDiscExit(attempt: Int) {
        // 落定判定三件套，缺一不可：①黑屏已盖满系统
        // 转屏动画时长（约 0.5 秒下限，coordinator 未
        // 触发时兜底）；②界面方向已竖屏；③独立窗口
        // 转屏动画结束且容器 transform 回恒等。旧版只
        // 看②，而 interfaceOrientation 动画一开始就翻
        // 成竖屏，碟机在旋转中段露出、45 度角转竖屏
        // （用户 2026-12-15 慢放录屏）。竖屏出场无
        // 旋转直接过；iPad 不钉竖屏走封顶；iPhone
        // 封顶 40×0.05=2 秒防方向请求被拒卡死黑屏。
        let blackElapsed = Date().timeIntervalSince(discExitBlackWaitStart)
        let settled = !discExitWasLandscape
            || (blackElapsed >= 0.5
                && !PlayerOrientation.isPhoneLandscape
                && DiscTransitionWindowController.shared
                    .isRotationSettledPortrait)
        if settled || attempt >= 40 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard discExiting, discExitBlackWait else { return }
                discExitBlackWait = false
                discExitStartDate = Date()
                // 黑屏换碟机段：方向已落定、容器零旋转，
                // 碟机从灵动岛一侧屏顶直接出现。
                syncDiscTransitionWindow()
                beginDiscExitClock()
            }
            return
        }
        // 等待过半仍横屏：首发几何请求可能被拒/被转场窗
        // 呈现吞掉，重发一次恢复，不等封顶硬闯 reveal
        // 撞转屏尾段（尾部闪屏/卡横屏同源）。
        if attempt == 20, PlayerOrientation.isPhoneLandscape {
            PlayerOrientation.restore(force: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard discExiting, discExitBlackWait else { return }
            waitForPortraitThenStartDiscExit(attempt: attempt + 1)
        }
    }
    #endif

    private func openFullScreenPlayer(afterSheetDismiss: Bool = false) {
        #if os(iOS)
        // 显式点播解锁退出竖屏锁；出场期间播放层重挂载
        // 的方向请求不经此入口，被锁拦截不拉回横屏。
        PlayerOrientation.beginExplicitPlaybackEntry()
        if reduceMotion {
            presentFullScreenPlayer(afterSheetDismiss: afterSheetDismiss)
        } else if afterSheetDismiss {
            // 等选集弹窗收起后再放光碟进场，避免呈现冲突被吞。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                startDiscEnter()
            }
        } else {
            startDiscEnter()
        }
        #else
        guard viewModel.playUrl != nil else { return }
        appState.enterPlayerFullScreen()

        if let window = NSApp.keyWindow ?? NSApp.mainWindow,
           window.styleMask.contains(.fullScreen) {
            showFullScreen = true
            return
        }

        pendingMacWindowFullScreen = requestMacWindowFullScreen(enter: true)
        if !pendingMacWindowFullScreen {
            showFullScreen = true
        }
        #endif
    }

    // MARK: 海报取色

    private func extractPosterColor() async {
        // 取色源 = 当前展示的头图本身（Rex 口径），不再取 backdrop 色。
        guard let url = detailHeroPosterURL(size: detailContainerSize)
            ?? URL.posterURL(from: displayPic) else {
            posterColor = nil
            return
        }
        let image: PlatformImage?
        if let cached = ImageCache.shared.get(forKey: url.absoluteString + "|420") {
            image = cached
        } else {
            image = try? await ImageLoader.shared.load(url: url)
        }
        guard !Task.isCancelled, let image,
              let color = Self.averageColor(of: image) else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.4)) {
            posterColor = color
        }
    }

    /// 海报鲜艳主色（与首页同口径）：整页底经 backdropTint
    /// 鲜活化，票根直接用此色。
    private static func averageColor(of image: PlatformImage) -> Color? {
        HeroCarouselView.vividColor(of: image)
    }
    #if os(macOS)
    @discardableResult
    private func requestMacWindowFullScreen(enter: Bool) -> Bool {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return false }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        guard enter != isFullScreen else { return false }
        window.toggleFullScreen(nil)
        return true
    }

    private func closeMacFullScreenOverlay() {
        pendingMacWindowFullScreen = false
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if window?.styleMask.contains(.fullScreen) == true {
            requestMacWindowFullScreen(enter: false)
            return
        }
        showFullScreen = false
        appState.exitPlayerFullScreen()
    }
    #endif
}

// MARK: - 流式布局（分类 chip 换行）

private struct DetailFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                totalWidth = max(totalWidth, x - spacing)
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        totalWidth = max(totalWidth, x - spacing)
        return CGSize(
            width: maxWidth == .infinity ? totalWidth : maxWidth,
            height: y + rowHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// 全屏播放页宿主上下文（详情页下传；下载页等无宿主时为 nil）。
struct FullScreenHostContext {
    var title: String
    var episodeName: String
    /// 弹幕 TMDB 校正标题与季/集映射（无 TMDB 匹配时空/0，
    /// 弹幕只走站内标题档；TMDB 迟到后播放器自动重拉校正档）。
    var danmakuCorrectedTitle: String = ""
    var danmakuSeason: Int = 0
    var danmakuEpisodeNumber: Int = 0
    /// TheOtherDB 身份（TMDB ID+类型+季集；无匹配 nil，
    /// 社区标记/雪碧图不查，手动标记与本地抽帧照常）。
    var theOtherDBIdentity: TheOtherDBIdentity? = nil
    /// 时长提示（上一集/历史时长）：load 前选版取
    /// 社区片头尾作起播点，与备机同一提示。
    var theOtherDBDurationHint: Double = 0
    /// 身份自解析提示（身份缺失时播放器内兜底）。
    var theOtherDBIdentityHint: TheOtherDBIdentityHint? = nil
    var flagName: String
    var flags: [String]
    var episodes: [VodInfo.Episode]
    var selectedIndex: Int
    var isPlaying: Bool
    var qualityOptions: [PlaybackQualityOption]
    var selectedQualityId: String
    var primary: Color
    /// 音频模式封面（TMDB 海报优先，方裁显示）。
    var posterURL: URL? = nil
    /// 播放器左上标题（片名 第X集 - TMDB 剧情标题）；空回落 title。
    var playerTitle: String = ""
    /// 左下 TMDB 片名 Logo（详情同源，语言口径一致）。
    var logoURL: URL? = nil
    /// 徽章匹配片源元数据候选（见 PlayerChromeContext.badgeSources）。
    var badgeSources: [String] = []
    /// 选集图文模式 TMDB 集元数据（按序位/按集号，见选集弹窗）。
    var episodeMetaByIndex: [Int: TmdbEpisodeInfo] = [:]
    var episodeMetaByNumber: [Int: TmdbEpisodeInfo] = [:]
    var canPlayPrevious: Bool
    var onPlayPrevious: () -> Void
    var onSelectFlag: (String) -> Void
    var onSelectQuality: (PlaybackQualityOption) -> Void
    var onAutoSwitchLine: () -> Bool = { false }
    var onSelectEpisode: (Int) -> Void
    /// 音频模式收藏（整张专辑/影片级，详情持有状态与切换）。
    var isCollected: Bool = false
    var onToggleCollect: () -> Void = {}
}

/// 全屏播放器：顶栏/底栏由共享 PlayerChrome 渲染（随控制栏显隐），
/// 选集抽屉在此呈现（内含线路/清晰度），播放中可打开切集切线。
struct FullScreenPlayerView: View {
    let urlString: String
    var headers: [String: String] = [:]
    var sourceSubtitles: [SourceSubtitle] = []
    /// 同地址强制重载信号（同地址经缓存重试）：递增时
    /// 播放器重建引擎 load 同一地址，不重新解析。
    var reloadToken: Int = 0
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Bool)? = nil
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    /// 无宿主（下载连播）上一集；有宿主时以宿主为准。
    var canPlayPrevious: Bool = false
    var onPlayPrevious: (() -> Void)? = nil
    var systemController: SystemPlayerSessionController? = nil
    var aetherController: AetherPlayerSessionController? = nil
    var onCloseRequested: (() -> Void)? = nil
    var hostContext: FullScreenHostContext? = nil
    /// 无宿主（下载页）徽章候选标题；地址候选由内核模型补。
    var fallbackBadgeTitle: String = ""
    /// 站点配置 danmaku=0 时关该站弹幕。
    var danmakuSiteEnabled: Bool = true
    /// 音频模式开关/返回语义（详情页持有；下载页默认关且无入口）。
    var audioMode: Binding<Bool> = .constant(false)
    var audioReturnToDetail: Binding<Bool> = .constant(false)
    @Environment(\.dismiss) private var dismiss
    @State private var showEpisodeSheet = false
    #if os(iOS)
    @State private var overlayMountID = UUID()
    #endif

    private func close() {
        #if os(iOS)
        // 详情页路径不在此先恢复竖屏：startDiscExit 要先
        // 捕获 discExitWasLandscape、盖黑窗，再 restore。
        // 旧版此处先 restore，几何请求一发界面方向即被
        // 系统翻成竖屏，startDiscExit 捕获到 wasLandscape
        // =false，黑屏等待判定被绕过，出碟在横转竖动画
        // 中段就起播；出碟 0.47 秒时 reveal 落在转屏结束
        // 后看不出，压缩到 0.27 秒后 reveal/收尾正撞转屏
        // 尾段尾部闪屏，偶发收尾撤层打断转屏、整界面卡
        // 横屏不回竖（用户 2026-12-19）。无宿主路径
        // （下载页）在此恢复并等转回竖屏再 dismiss，
        // 底层页不闪横屏。播放器 onDisappear 的恢复只作兜底。
        if let onCloseRequested {
            onCloseRequested()
        } else {
            PlayerOrientation.restore(force: true)
            dismissAfterPortraitRestore()
        }
        #else
        if let onCloseRequested {
            onCloseRequested()
        } else {
            dismiss()
        }
        #endif
    }

    #if os(iOS)
    /// 无宿主关闭：界面转回竖屏后才 dismiss（已竖屏/iPad
    /// 立即关；封顶 3×0.12s 防方向请求被拒时卡死）。
    private func dismissAfterPortraitRestore(attempt: Int = 0) {
        if PlayerOrientation.isPhoneLandscape, attempt < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                dismissAfterPortraitRestore(attempt: attempt + 1)
            }
            return
        }
        dismiss()
    }
    #endif

    private var chromeContext: PlayerChromeContext {
        var context = PlayerChromeContext()
        context.title = hostContext.map {
            $0.playerTitle.isEmpty ? $0.title : $0.playerTitle
        } ?? ""
        context.logoURL = hostContext?.logoURL
        context.showName = hostContext?.title ?? ""
        context.badgeSources = hostContext?.badgeSources
            ?? (fallbackBadgeTitle.isEmpty ? [] : [fallbackBadgeTitle])
        if let hostContext {
            context.subtitle = [hostContext.episodeName, hostContext.flagName]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            if !hostContext.episodes.isEmpty {
                context.onShowEpisodes = { showEpisodeSheet = true }
            }
            context.qualityOptions = hostContext.qualityOptions.map {
                PlayerQualityChoice(id: $0.id, name: $0.name)
            }
            context.selectedQualityID = hostContext.selectedQualityId
            context.onSelectQuality = { id in
                if let option = hostContext.qualityOptions.first(where: { $0.id == id }) {
                    hostContext.onSelectQuality(option)
                }
            }
            context.canPlayPrevious = hostContext.canPlayPrevious
            context.onPlayPrevious = hostContext.onPlayPrevious
        } else if onPlayPrevious != nil {
            context.canPlayPrevious = canPlayPrevious
            context.onPlayPrevious = onPlayPrevious
        }
        context.isFullScreen = true
        context.onClose = close
        return context
    }

    /// 音频模式信息：无宿主（下载页）不提供音频入口。
    private var audioInfo: AudioModeInfo? {
        guard let hostContext else { return nil }
        return AudioModeInfo(
            title: hostContext.title,
            episode: hostContext.episodeName,
            posterURL: hostContext.posterURL,
            canPrevious: hostContext.canPlayPrevious,
            canNext: canPlayNext,
            onPrevious: hostContext.onPlayPrevious,
            onNext: onPlayNext,
            queueNames: hostContext.episodes.map(\.name),
            queueIndex: hostContext.selectedIndex,
            onSelectQueue: hostContext.onSelectEpisode,
            isCollected: hostContext.isCollected,
            onToggleCollect: hostContext.onToggleCollect,
            onBack: {
                if audioReturnToDetail.wrappedValue {
                    close()
                } else {
                    audioMode.wrappedValue = false
                }
            })
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            PlayerView(
                urlString: urlString,
                headers: headers,
                sourceSubtitles: sourceSubtitles,
                hostReloadToken: reloadToken,
                startPosition: startPosition,
                onProgressChanged: onProgressChanged,
                onPlaybackEnded: onPlaybackEnded,
                onToggleFullScreen: close,
                canPlayNext: canPlayNext,
                onPlayNext: onPlayNext,
                systemController: systemController,
                aetherController: aetherController,
                chromeContext: chromeContext,
                danmakuTitle: hostContext?.title ?? "",
                danmakuEpisode: hostContext?.episodeName ?? "",
                danmakuCorrectedTitle: hostContext?.danmakuCorrectedTitle ?? "",
                danmakuSeason: hostContext?.danmakuSeason ?? 0,
                danmakuEpisodeNumber: hostContext?.danmakuEpisodeNumber ?? 0,
                danmakuSiteEnabled: danmakuSiteEnabled,
                theOtherDBIdentity: hostContext?.theOtherDBIdentity,
                theOtherDBIdentityHint:
                    hostContext?.theOtherDBIdentityHint,
                theOtherDBDurationHint:
                    hostContext?.theOtherDBDurationHint ?? 0,
                audioMode: audioMode,
                audioInfo: audioInfo,
                onShowAudioMode: {
                    audioReturnToDetail.wrappedValue = false
                    audioMode.wrappedValue = true
                },
                onAutoSwitchLine: hostContext?.onAutoSwitchLine
            )
                .ignoresSafeArea()

        }
        #if os(iOS)
        .onAppear { PlayerOrientation.registerPlaybackOverlay(overlayMountID) }
        .onDisappear { PlayerOrientation.unregisterPlaybackOverlay(overlayMountID) }
        #endif
        // 选集弹窗（横屏右侧抽屉玻璃白字；竖屏系统 sheet
        // 半屏玻璃透视频→上滑全屏流光壁纸，主题字色）。
        .episodeSheetPresenter(isPresented: $showEpisodeSheet) {
            if let hostContext {
                DetailEpisodeSheet(
                    title: hostContext.title,
                    flags: hostContext.flags,
                    selectedFlag: hostContext.flagName,
                    episodes: hostContext.episodes,
                    selectedIndex: hostContext.selectedIndex,
                    isPlaying: hostContext.isPlaying,
                    qualityOptions: hostContext.qualityOptions,
                    selectedQualityId: hostContext.selectedQualityId,
                    primary: hostContext.primary,
                    episodeMetaByIndex: hostContext.episodeMetaByIndex,
                    episodeMetaByNumber: hostContext.episodeMetaByNumber,
                    overPlayer: true,
                    onSelectFlag: hostContext.onSelectFlag,
                    onSelectQuality: hostContext.onSelectQuality,
                    onSelectEpisode: { index in
                        hostContext.onSelectEpisode(index)
                    },
                    onClose: { showEpisodeSheet = false },
                    inSystemSheet: true
                )
            }
        } drawerContent: {
            if let hostContext {
                DetailEpisodeSheet(
                    title: hostContext.title,
                    flags: hostContext.flags,
                    selectedFlag: hostContext.flagName,
                    episodes: hostContext.episodes,
                    selectedIndex: hostContext.selectedIndex,
                    isPlaying: hostContext.isPlaying,
                    qualityOptions: hostContext.qualityOptions,
                    selectedQualityId: hostContext.selectedQualityId,
                    primary: hostContext.primary,
                    episodeMetaByIndex: hostContext.episodeMetaByIndex,
                    episodeMetaByNumber: hostContext.episodeMetaByNumber,
                    overPlayer: true,
                    onSelectFlag: hostContext.onSelectFlag,
                    onSelectQuality: hostContext.onSelectQuality,
                    onSelectEpisode: { index in
                        hostContext.onSelectEpisode(index)
                    },
                    onClose: { showEpisodeSheet = false }
                )
            }
        }
    }
}

// MARK: - TMDB 元数据加载与集映射（口径同 Android TmdbApi.mapEpisodes）

extension DetailView {
    /// 单集/日历/预告/相似真接通：映射成功才显剧照卡与日历，
    /// 失败回退集名卡且日历隐藏，不做假入口。
    func loadTmdbMetadata() async {
        guard let match = tmdbMatch else {
            tmdbEpisodeByIndex = [:]
            episodeRefs = []
            calendarEpisodes = []
            trailerKey = nil
            similarItems = []
            return
        }
        trailerKey = await TmdbService.shared.trailerKey(match: match)
        similarItems = await TmdbService.shared.similar(match: match)
        let count = viewModel.currentEpisodes.count
        guard match.mediaType == "tv", count > 0,
              let refs = Self.mapEpisodes(
                seasons: match.seasons ?? [],
                episodeCount: count,
                seasonHint: Self.seasonHint(in: displayName + " " + noteText)
              ) else {
            tmdbEpisodeByIndex = [:]
            episodeRefs = []
            calendarEpisodes = []
            return
        }
        // 列表乱序（28,29,30,1,2…）时序位映射集号全错位：
        // 解析集号在该季集数内则以解析值为准，剧照/简介/
        // 弹幕集号随之对齐；绝对编号（多季连续数）超该季
        // 集数时保留序位映射，不拿错季元数据凑数。
        let adjustedRefs = refs.enumerated().map { index, ref in
            guard let parsed = parsedEpisodeRef(index: index,
                                                fallbackSeason: ref.season),
                  let seasonInfo = (match.seasons ?? []).first(where: {
                      $0.seasonNumber == parsed.season
                  }),
                  parsed.episode <= seasonInfo.episodeCount else { return ref }
            return parsed
        }
        episodeRefs = adjustedRefs
        var byIndex: [Int: TmdbEpisodeInfo] = [:]
        var calendar: [TmdbEpisodeInfo] = []
        for season in Set(adjustedRefs.map(\.season)).sorted() {
            let episodes = await TmdbService.shared.seasonEpisodes(match: match, season: season)
            calendar.append(contentsOf: episodes)
            let byNumber = Dictionary(uniqueKeysWithValues: episodes.map { ($0.episodeNumber, $0) })
            for (index, ref) in adjustedRefs.enumerated() where ref.season == season {
                if let info = byNumber[ref.episode] { byIndex[index] = info }
            }
        }
        tmdbEpisodeByIndex = byIndex
        calendarEpisodes = calendar.sorted {
            ($0.airDate, $0.seasonNumber, $0.episodeNumber)
                < ($1.airDate, $1.seasonNumber, $1.episodeNumber)
        }
    }

    /// 站点集数 → TMDB (季,集) 映射（Android mapEpisodes 全口径：
    /// 季号提示精确 / 单季精确 / 单季更新中取前 N / 多季总和 /
    /// 特别篇并入 / 分段折叠）。
    static func mapEpisodes(seasons: [TmdbMatch.TmdbSeasonInfo],
                            episodeCount: Int,
                            seasonHint: Int?) -> [(season: Int, episode: Int)]? {
        guard episodeCount > 0 else { return nil }
        let ordered = seasons
            .filter { $0.seasonNumber > 0 && $0.episodeCount > 0 }
            .sorted { $0.seasonNumber < $1.seasonNumber }
        guard !ordered.isEmpty else { return nil }
        func refs(_ season: TmdbMatch.TmdbSeasonInfo, _ count: Int)
            -> [(season: Int, episode: Int)] {
            (1...count).map { (season.seasonNumber, $0) }
        }
        if let hint = seasonHint,
           let hinted = ordered.first(where: {
               $0.seasonNumber == hint && $0.episodeCount == episodeCount
           }) {
            return refs(hinted, episodeCount)
        }
        let exact = ordered.filter { $0.episodeCount == episodeCount }
        if exact.count == 1 { return refs(exact[0], episodeCount) }
        if seasonHint == nil, ordered.count == 1,
           episodeCount < ordered[0].episodeCount {
            return refs(ordered[0], episodeCount)
        }
        if ordered.reduce(0, { $0 + $1.episodeCount }) == episodeCount {
            return ordered.flatMap { refs($0, $0.episodeCount) }
        }
        if seasonHint == nil {
            let specials = seasons.filter { $0.seasonNumber == 0 && $0.episodeCount > 0 }
            let specialsTotal = specials.reduce(0) { $0 + $1.episodeCount }
            let orderedTotal = ordered.reduce(0) { $0 + $1.episodeCount }
            if specialsTotal > 0, episodeCount <= specialsTotal + orderedTotal {
                var result: [(season: Int, episode: Int)] = []
                for season in specials + ordered {
                    for episode in 1...season.episodeCount {
                        if result.count >= episodeCount { return result }
                        result.append((season.seasonNumber, episode))
                    }
                }
                return result
            }
        }
        // 分段折叠：站点把一集拆成多段（集数成倍）。
        if seasonHint == nil, ordered.count == 1 {
            let seasonCount = ordered[0].episodeCount
            if seasonCount > 0, episodeCount % seasonCount == 0 {
                let ratio = episodeCount / seasonCount
                if (2...4).contains(ratio) {
                    return (1...episodeCount).map {
                        (ordered[0].seasonNumber, ($0 + ratio - 1) / ratio)
                    }
                }
            }
        }
        return nil
    }

    /// 片名/备注季号提示：「第2季」「Season 2」「S02」。
    static func seasonHint(in text: String) -> Int? {
        let patterns = [#"第\s*([0-9]+)\s*季"#, #"(?i)season\s*([0-9]+)"#, #"(?i)\bS([0-9]{1,2})\b"#]
        for pattern in patterns {
            if let range = text.range(of: pattern, options: .regularExpression) {
                let matched = String(text[range])
                let digits = matched.filter(\.isNumber)
                if let value = Int(digits), value > 0 { return value }
            }
        }
        let cn: [Character: Int] = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
                                    "六": 6, "七": 7, "八": 8, "九": 9, "十": 10]
        if let range = text.range(of: #"第[一二三四五六七八九十]季"#,
                                  options: .regularExpression) {
            let matched = String(text[range])
            for char in matched {
                if let value = cn[char] { return value }
            }
        }
        return nil
    }
}

private struct SimilarKeywordBox: Identifiable {
    let keyword: String
    var id: String { keyword }
}

private struct StillIndexBox: Identifiable {
    let index: Int
    var id: Int { index }
}

// MARK: - 播出日历弹窗（Rex 排版，TMDB 单集 air_date 驱动）

private struct DetailCalendarSheet: View {
    let title: String
    let posterURL: URL?
    let seasonNumber: Int
    let totalEpisodes: Int
    let synopsis: String
    let doubanRating: String?
    let tmdbRating: String?
    let networkName: String?
    let networkLogoURL: URL?
    let brushColor: Color
    let episodes: [TmdbEpisodeInfo]
    let primary: Color
    let playableIndex: (TmdbEpisodeInfo) -> Int?
    let onPlay: (Int) -> Void

    @Environment(\.dismiss) private var dismiss

    /// 按播出日期分组：yyyy-MM-dd -> 当日集（按季集排序）。
    private var episodesByDate: [String: [TmdbEpisodeInfo]] {
        Dictionary(grouping: episodes.filter { $0.airDate.count >= 10 },
                   by: { String($0.airDate.prefix(10)) })
    }

    /// 涉及月份（yyyy-MM）升序。
    private var months: [String] {
        Array(Set(episodesByDate.keys.map { String($0.prefix(7)) })).sorted()
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    ForEach(months, id: \.self) { month in
                        monthSection(month)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 12)
            }
            Divider()
            HStack {
                Spacer()
                Button { dismiss() } label: {
                    Text("完成")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 26)
                        .frame(height: 48)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        #if os(iOS)
        .detailSheetStyle(detents: [.fraction(0.88), .large])
        #else
        .frame(minWidth: 520, idealWidth: 620, minHeight: 560, idealHeight: 720)
        #endif
    }

    /// 顶部：海报 + 片名/季集/简介/双评分，右上平台 Logo（Rex）。
    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            CachedAsyncImage(url: posterURL, maxPixelSize: 420) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle().fill(Color.primary.opacity(0.08))
                    .overlay(Image(systemName: "film.fill").foregroundStyle(.secondary))
            }
            .frame(width: 92, height: 138)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Text(title)
                        .font(.system(size: 24, weight: .bold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let networkLogoURL {
                        CachedAsyncImage(url: networkLogoURL, maxPixelSize: 370) { image in
                            image.resizable().aspectRatio(contentMode: .fit)
                        } placeholder: {
                            Text(networkName ?? "")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(height: 22)
                    } else if let networkName {
                        Text(networkName)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text("第\(seasonNumber)季 · 共\(totalEpisodes)集")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                if !synopsis.isEmpty {
                    Text(synopsis)
                        .font(.system(size: 14))
                        .lineSpacing(3)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        Text("豆")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 13, height: 13)
                            .background(RoundedRectangle(cornerRadius: 3)
                                .fill(Color(.sRGB, red: 0, green: 0.71, blue: 0.11, opacity: 1)))
                        if let doubanRating {
                            Text(doubanRating)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 4) {
                        Text("TMDB")
                            .font(.system(size: 8, weight: .heavy))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 3)
                            .frame(height: 13)
                            .background(RoundedRectangle(cornerRadius: 3)
                                .fill(Color(.sRGB, red: 0.05, green: 0.72, blue: 0.65, opacity: 1)))
                        if let tmdbRating {
                            Text(tmdbRating)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    /// 单月：月份标题（两侧横线）+ 星期行 + 日期网格。
    private func monthSection(_ month: String) -> some View {
        let year = Int(month.prefix(4)) ?? 0
        let monthNumber = Int(month.suffix(2)) ?? 0
        return VStack(spacing: 14) {
            HStack(spacing: 14) {
                Rectangle().fill(Color.primary.opacity(0.15)).frame(height: 1)
                Text(verbatim: "\(year)年\(monthNumber)月")
                    .font(.system(size: 22, weight: .bold))
                    .fixedSize()
                Rectangle().fill(Color.primary.opacity(0.15)).frame(height: 1)
            }
            .padding(.top, 26)

            HStack(spacing: 0) {
                ForEach(["周日", "周一", "周二", "周三", "周四", "周五", "周六"], id: \.self) { day in
                    Text(day)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }

            VStack(spacing: 10) {
                ForEach(weeks(year: year, month: monthNumber), id: \.self) { week in
                    HStack(spacing: 0) {
                        ForEach(week, id: \.self) { day in
                            dayCell(year: year, month: monthNumber, day: day, week: week)
                        }
                    }
                }
            }
        }
    }

    /// 月历周行：每行 7 格，0 为空位（周日起始）。
    private func weeks(year: Int, month: Int) -> [[Int]] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 1
        guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let range = calendar.range(of: .day, in: .month, for: first) else { return [] }
        let lead = calendar.component(.weekday, from: first) - 1
        var cells = Array(repeating: 0, count: lead) + Array(range)
        while cells.count % 7 != 0 { cells.append(0) }
        return stride(from: 0, to: cells.count, by: 7).map {
            Array(cells[$0..<min($0 + 7, cells.count)])
        }
    }

    private func dateText(year: Int, month: Int, day: Int) -> String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// 日期格：播出日深色笔刷连段（同周连续播出日连成一段），
    /// 日期下集数范围，今天绿点；点已播出日播当日首集。
    private func dayCell(year: Int, month: Int, day: Int, week: [Int]) -> some View {
        let text = day > 0 ? dateText(year: year, month: month, day: day) : ""
        let dayEpisodes = episodesByDate[text] ?? []
        let isAiring = !dayEpisodes.isEmpty
        let isToday = text == DetailView.todayText()
        let aired = isAiring && text <= DetailView.todayText()
        // 笔刷连段端点：同周相邻日也播出则连通。
        let column = week.firstIndex(of: day) ?? 0
        let prevAiring = column > 0 && week[column - 1] > 0
            && episodesByDate[dateText(year: year, month: month, day: week[column - 1])] != nil
        let nextAiring = column < 6 && week[column + 1] > 0
            && episodesByDate[dateText(year: year, month: month, day: week[column + 1])] != nil
        let playable = aired
            ? dayEpisodes.compactMap { playableIndex($0) }.first : nil

        return Button {
            if let playable { onPlay(playable) }
        } label: {
            VStack(spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    Text(day > 0 ? "\(day)" : " ")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(isAiring ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                    if isToday {
                        Circle().fill(AppTheme.primary)
                            .frame(width: 7, height: 7)
                            .offset(x: -4, y: 2)
                    }
                }
                Text(episodeRangeText(dayEpisodes))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(height: 15)
            }
            .frame(maxWidth: .infinity)
            .background(alignment: .top) {
                if isAiring {
                    // 连段：同高同基线无缝直线，圆角只在整段首尾，
                    // 不倾斜不外扩，避免段间错位感。
                    UnevenRoundedRectangle(
                        cornerRadii: .init(
                            topLeading: prevAiring ? 0 : 9,
                            bottomLeading: prevAiring ? 0 : 9,
                            bottomTrailing: nextAiring ? 0 : 9,
                            topTrailing: nextAiring ? 0 : 9))
                        .fill(brushColor)
                        .frame(height: 34)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(playable == nil)
        .accessibilityLabel(day > 0
            ? "\(month)月\(day)日\(isAiring ? "，播出\(episodeRangeText(dayEpisodes))集" : "")"
            : "")
    }

    /// 当日集数范围「1-5」/ 单集「24」/ 无播出空占位。
    private func episodeRangeText(_ dayEpisodes: [TmdbEpisodeInfo]) -> String {
        let numbers = dayEpisodes.map(\.episodeNumber).sorted()
        guard let first = numbers.first, let last = numbers.last else { return " " }
        return first == last ? "\(first)" : "\(first)-\(last)"
    }
}

// MARK: - 演职员简介弹窗（同 YMBox Android TmdbCastSheet：底部 60%）

private struct DetailCastSheet: View {
    let member: DetailView.CastMember
    let primary: Color

    @State private var person: TmdbPersonInfo?
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                CachedAsyncImage(url: person?.profileURL ?? member.profileURL,
                                 maxPixelSize: 370) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    NeutralImagePlaceholder(
                        systemImage: "person.fill",
                        iconSize: 36)
                }
                .frame(width: 96, height: 96)
                .clipShape(Circle())

                VStack(spacing: 4) {
                    Text(person?.name.isEmpty == false ? person!.name : member.name)
                        .font(.system(size: 20, weight: .bold))
                    Text(member.role)
                        .font(.system(size: 14))
                        .foregroundStyle(primary)
                    let meta = [person?.birthday ?? "", person?.placeOfBirth ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: " · ")
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }

                if loading {
                    YimiPetalLoadingView(size: 32).padding(.top, 12)
                } else if let biography = person?.biography, !biography.isEmpty {
                    Text(biography)
                        .font(.system(size: 15))
                        .lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("暂无简介")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .padding(.top, 12)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        #if os(iOS)
        .detailSheetStyle(detents: [.fraction(0.60), .large])
        #else
        .frame(minWidth: 440, idealWidth: 520, minHeight: 420, idealHeight: 560)
        #endif
        .task {
            if let personId = member.personId {
                person = await TmdbService.shared.person(id: personId)
            } else {
                person = await TmdbService.shared.personByName(member.name)
            }
            loading = false
        }
    }
}

// MARK: - 预告片弹窗（TMDB videos YouTube 内嵌播放）

private struct DetailTrailerSheet: View {
    let title: String
    let youtubeKey: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TrailerWebView(youtubeKey: youtubeKey)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("\(title) 预告片")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { dismiss() } label: { Text("关闭") }
                    }
                }
        }
        #if os(iOS)
        .detailSheetStyle(detents: [.large])
        #else
        .frame(minWidth: 640, idealWidth: 800, minHeight: 420, idealHeight: 520)
        #endif
    }
}

private struct TrailerWebView {
    let youtubeKey: String

    func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []
        let webView = WKWebView(frame: .zero, configuration: config)
        let html = """
        <!doctype html><html><head><meta name="viewport" \
        content="width=device-width,initial-scale=1">\
        <style>body{margin:0;background:#000}iframe{width:100vw;height:100vh;border:0}</style>\
        </head><body><iframe src="https://www.youtube-nocookie.com/embed/\(youtubeKey)?autoplay=1&playsinline=1&rel=0" \
        allow="autoplay; encrypted-media; picture-in-picture" allowfullscreen></iframe></body></html>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "https://www.youtube-nocookie.com"))
        return webView
    }
}

#if os(iOS)
extension TrailerWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView() }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#else
extension TrailerWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView() }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif

// MARK: - 详情头图轮播（同首页滑动）

/// 轮播单页图层内容：等值只看键（图 URL+几何），跟手
/// 逐帧内容不变、HeroLayeredView 不重设 rootView，只改
/// layer transform/mask（同首页图层平移口径）。
private struct DetailPosterLayeredPage: View, Equatable {
    let key: String
    let content: AnyView
    static func == (lhs: DetailPosterLayeredPage,
                    rhs: DetailPosterLayeredPage) -> Bool {
        lhs.key == rhs.key
    }
    var body: some View { content }
}

/// 详情头图轮播容器：与首页大海报同一套滑动（用户
/// 2026-12-25）——原生 UIScrollView 分页物理驱动，
/// 进场海报静止落位、裁切随硬边扩张揭露覆盖，旧页
/// 0.5 视差慢退；手动横滑与 10 秒自动轮播同路，
/// Logo/元信息固定不动（详情信息层不随海报换张）。
/// 只渲染当前±1 三页，落位提交下标后分页器回中页。
/// 拖动态只在本容器内，逐帧不重算详情整页。
private struct DetailPosterCarousel<Page: View>: View {
    let urls: [URL]
    @Binding var index: Int
    let width: CGFloat
    let height: CGFloat
    let featherExtension: CGFloat
    /// 自动轮播指令代次（详情 10 秒任务递增）。
    let autoGeneration: Int
    /// 落位回调（手动/自动）：详情据此重启自动计时。
    let onSettled: () -> Void
    let page: (URL) -> Page

    init(urls: [URL], index: Binding<Int>,
         width: CGFloat, height: CGFloat,
         featherExtension: CGFloat, autoGeneration: Int,
         onSettled: @escaping () -> Void,
         @ViewBuilder page: @escaping (URL) -> Page) {
        self.urls = urls
        self._index = index
        self.width = width
        self.height = height
        self.featherExtension = featherExtension
        self.autoGeneration = autoGeneration
        self.onSettled = onSettled
        self.page = page
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffset: CGFloat = 0
    @State private var commandGeneration = 0
    @State private var commandStep = 0
    @State private var sliding = false
    @State private var settling = false

    private struct PageItem: Identifiable {
        let relative: Int
        let url: URL
        var id: String { url.absoluteString }
    }

    private var items: [PageItem] {
        guard urls.count > 1 else {
            return urls.map { PageItem(relative: 0, url: $0) }
        }
        // 两张时前后同图：只渲染当前+进场侧，身份按
        // URL 不重复；三张以上三页身份恒为各自 URL，
        // 落位轮换不重建图层。
        let relatives = urls.count == 2
            ? [0, dragOffset < 0 ? 1 : -1] : [-1, 0, 1]
        return relatives.map { relative in
            let i = (index + relative) % urls.count
            return PageItem(
                relative: relative,
                url: urls[(i + urls.count) % urls.count])
        }
    }

    var body: some View {
        ZStack {
            ForEach(items) { item in
                pageView(item)
            }
        }
        .frame(width: width, height: height)
        #if os(iOS)
        .overlay {
            if urls.count > 1 {
                HeroNativePager(
                    commandGeneration: commandGeneration,
                    commandStep: commandStep,
                    onDragBegan: { sliding = true },
                    onOffsetChanged: { handleOffset($0) },
                    onDragEnded: { if $0 { settling = true } },
                    onSettled: { handleSettled(step: $0) },
                    onTap: {})
            }
        }
        #else
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    sliding = true
                    dragOffset = min(max(value.translation.width,
                                         -width), width)
                }
                .onEnded { value in
                    handleMacDragEnded(value)
                })
        #endif
        .onChange(of: autoGeneration) { _, _ in autoSlide() }
        .onChange(of: urls) { _, _ in resetSlide() }
        .onChange(of: width) { _, _ in resetSlide() }
    }

    @ViewBuilder
    private func pageView(_ item: PageItem) -> some View {
        let visible = HeroCarouselView.pageVisibleRect(
            relative: item.relative,
            dragOffset: dragOffset, pageWidth: width)
        let translationX: CGFloat = HeroCarouselView.pageOffset(
            relative: item.relative,
            dragOffset: dragOffset, pageWidth: width)
        let isCurrentOrIdle: Bool =
            item.relative == 0 || dragOffset == 0
        let isEnteringSide: Bool =
            (dragOffset < 0) == (item.relative > 0)
        let opacity: Double =
            (isCurrentOrIdle || isEnteringSide) ? 1 : 0
        let z: Double = HeroCarouselView.pageZIndex(
            relative: item.relative, dragOffset: dragOffset)
        Group {
            #if os(iOS)
            let layeredHeight: CGFloat = height + 2 + featherExtension
            HeroLayeredView(
                content: DetailPosterLayeredPage(
                    key: "\(item.url.absoluteString)|\(width)|\(height)|\(featherExtension)",
                    content: AnyView(
                        page(item.url).allowsHitTesting(false))),
                size: CGSize(width: width, height: layeredHeight),
                contentHeight: height,
                topInset: 2,
                translation: CGPoint(x: translationX, y: 0),
                clipRect: CGRect(x: visible.x, y: 0,
                                 width: visible.width,
                                 height: layeredHeight),
                alpha: opacity)
            .frame(width: width, height: height)
            #else
            page(item.url)
                .clipShape(HeroPageVisibleClip(
                    x: visible.x, width: visible.width,
                    topExtra: 2, bottomExtra: featherExtension))
                .offset(x: translationX)
                .opacity(opacity)
                .allowsHitTesting(false)
            #endif
        }
        .zIndex(z)
    }

    private func handleOffset(_ offset: CGFloat) {
        guard sliding || settling, width > 0 else { return }
        dragOffset = min(max(offset, -width), width)
    }

    private func handleSettled(step: Int) {
        settling = false
        sliding = false
        if step != 0, urls.count > 1 {
            index = (index + step) % urls.count
            if index < 0 { index += urls.count }
        }
        dragOffset = 0
        onSettled()
    }

    private func resetSlide() {
        dragOffset = 0
        sliding = false
        settling = false
        commandStep = 0
        commandGeneration += 1
    }

    /// 自动轮播：指令原生分页器滑到下一张（途中手动
    /// 抓回由分页器 willBeginDragging 接管）；滑动中
    /// 不叠加指令。Reduce Motion 直接切张（自动任务
    /// 本已门控，此为兜底）。
    private func autoSlide() {
        guard urls.count > 1, width > 0,
              !sliding, !settling else { return }
        if reduceMotion {
            handleSettled(step: 1)
            return
        }
        #if os(iOS)
        settling = true
        commandStep = 1
        commandGeneration += 1
        #else
        settling = true
        withAnimation(.easeInOut(duration: 0.65)) {
            dragOffset = -width
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard settling else { return }
            handleSettled(step: 1)
        }
        #endif
    }

    #if os(macOS)
    private func handleMacDragEnded(
        _ value: DragGesture.Value) {
        let velocity = value.predictedEndTranslation.width
            - value.translation.width
        let step = HeroCarouselView.settleStep(
            dragOffset: dragOffset, velocityX: velocity,
            pageWidth: width)
        let target: CGFloat = step == 0 ? 0
            : (step > 0 ? -width : width)
        let duration = min(
            max(Double(abs(target - dragOffset)) / 1400, 0.18), 0.45)
        settling = true
        withAnimation(.easeOut(duration: duration)) {
            dragOffset = target
        }
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(duration * 1_000_000_000))
            guard settling else { return }
            handleSettled(step: step)
        }
    }
    #endif
}

// MARK: - 剧照查看器

private struct DetailStillViewer: View {
    let paths: [String]
    let initialIndex: Int
    @Environment(\.dismiss) private var dismiss
    @State private var selection = 0

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            #if os(iOS)
            TabView(selection: $selection) {
                ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
                    CachedAsyncImage(
                        url: TmdbSettings.imageURL(path: path, size: "original"),
                        maxPixelSize: 1600
                    ) { image in
                        image.resizable().aspectRatio(contentMode: .fit)
                    } placeholder: {
                        YimiPetalLoadingView(size: 30)
                    }
                    .tag(index)
                }
            }
            .tabViewStyle(.page)
            #else
            CachedAsyncImage(
                url: TmdbSettings.imageURL(
                    path: paths.indices.contains(selection) ? paths[selection] : nil,
                    size: "original"),
                maxPixelSize: 1600
            ) { image in
                image.resizable().aspectRatio(contentMode: .fit)
            } placeholder: {
                YimiPetalLoadingView(size: 32)
            }
            #endif

            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.85))
                    .padding()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
        .onAppear { selection = initialIndex }
    }
}

#if os(iOS)
extension View {
    /// 详情顶栏分流：iOS 26 原生 toolbar（背景隐藏，海报延伸到
    /// 栏下保持沉浸，滚动边缘效果由系统处理；隐藏系统返回钮，
    /// 用自绘 chevron 钮统一 push/sheet 入口）/ 低版本隐藏系统
    /// 导航栏走自绘圆钮。
    @ViewBuilder
    func detailTopBar<Content: ToolbarContent>(
        native: Bool,
        @ToolbarContentBuilder content: () -> Content
    ) -> some View {
        if native {
            self.toolbar(content: content)
                .toolbarBackground(.hidden, for: .navigationBar)
                .navigationBarBackButtonHidden(true)
        } else {
            self.toolbar(.hidden, for: .navigationBar)
        }
    }
}

#endif
