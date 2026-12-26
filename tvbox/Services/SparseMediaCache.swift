import Foundation
import Network
#if os(iOS)
import UIKit
#endif

/// 全资源落盘缓存（用户 2026-12-14：所有资源都可以缓存，
/// 暂停切后台回来应秒播）：直链/网盘（spider 回环）/远程
/// 直链统一经本机代理 Range 稀疏落盘——4MB 一块存
/// Caches/PrebufferCache/sparse/<集键哈希>/，索引即块文件
/// 本身 + meta.json（总长/ETag/类型/最近使用）。代理应答
/// 先查块命中直喂，未命中向上游 Range 拉一块、边喂边落盘；
/// 上游不支持 Range（回 200 整文件）/无总长/探活失败则
/// fail-open 原样转发不缓存，绝不为缓存拖垮播放。
/// HLS 仍走分片落盘（segments/），本类负责其暂停预拉与
/// 进度条缓存区间统计。缓存上限 = 预缓冲设置（Wi-Fi/蜂窝），
/// 超限滚动淘汰：最旧集/散文件先删，当前集只删播放点
/// 后方最早块/分片、整集永不删，腾位继续往前拉；写块
/// 前查全局占用与磁盘余量，腾不出只转发不落盘。
final class SparseMediaCache: @unchecked Sendable {
    static let shared = SparseMediaCache()

    static let blockSize: Int64 = 4 * 1024 * 1024

    struct Context {
        var key: String            // 集键哈希（目录名）
        var identity: String       // 集身份原文（诊断/校验）
        var upstream: String       // 直链上游或 HLS 原 playlist
        var headers: [String: String]
        var isHLS: Bool
        var playlistProxyURL: String?
        var limitBytes: Int64
    }

    private struct Meta: Codable {
        var total: Int64
        var etag: String?
        var contentType: String
        var lastAccess: Double
        var identity: String
    }

    private let lock = NSLock()
    private var contexts: [String: Context] = [:]
    private var contextOrder: [String] = []
    private var validatedUpstream: [String: String] = [:]
    private var uncacheableUpstream: [String: String] = [:]
    /// 代理喂数内存索引（2026-12-21 优化代理）：旧版
    /// 每条引擎连接 validate 都读 meta.json 解 JSON、
    /// 每块 hasBlock 都 stat 一次，seek 探索多条小
    /// Range 连接时全压在喂数链上。meta 与块大小索引
    /// 进内存，写块/删块/整集删同步维护；索引未加载
    /// 的集首次 hasBlock 扫一次目录建索引（扫+存持
    /// feedCacheLock，写块删块的索引更新同锁排队，
    /// 不漏记扫描期间落盘/删除的块）。索引与磁盘不
    /// 一致时读块失败会摘掉该条目回落未命中现拉，
    /// 不喂假数据。LRU 封顶防长会话无界增长。
    private let feedCacheLock = NSLock()
    private var metaCache: [String: Meta] = [:]
    private var metaCacheOrder: [String] = []
    private var blockIndex: [String: [Int64: Int64]] = [:]
    private var blockIndexOrder: [String] = []
    private static let metaCacheCap = 64
    private static let blockIndexCap = 8
    /// 命中块分片喂数粒度：整块 4MB 读进内存再整
    /// 发，引擎要等整块读完才见首字节；256KB 分片
    /// pread 直发，首字节早、内存拷贝小（回环吞吐
    /// 仍远高于播放码率）。
    static let feedChunkBytes: Int64 = 256 * 1024

    static func feedChunkLength(remaining: Int64) -> Int64 {
        min(max(remaining, 0), feedChunkBytes)
    }

    /// 块文件名→块号（建索引扫描用）；.tmp 等非块
    /// 文件返回 nil。
    static func blockIndex(fromFileName name: String) -> Int64? {
        guard name.hasPrefix("block-"),
              name.hasSuffix(".bin") else { return nil }
        return Int64(name.dropFirst(6).dropLast(4))
    }
    private var hlsSegments: [String: [String]] = [:]
    private var hlsDurations: [String: [Double]] = [:]
    /// 每片生效的 EXT-X-KEY/EXT-X-MAP 头行（URI 已
    /// 绝对化，与 hlsSegments 平行）：单分片预览
    /// playlist 必须带上，加密/fMP4 分片才解得开。
    private var hlsPreviewHeaderLines: [String: [[String]]] = [:]
    private var materializedBlocks: [String: Set<Int64>] = [:]
    private var currentKey: String?
    private var approxTotalBytes: Int64 = -1
    private var lastEvictScanAt = Date.distantPast
    /// 上次淘汰扫描实际释放字节：只有「扫了却删不掉」
    /// 才节流复扫，删得掉时不许节流挡住滚动淘汰。
    private var lastEvictFreedBytes: Int64 = -1
    /// 淘汰串行锁：预缓存调度与写块两路并发曾同时全盘
    /// 扫描淘汰（缓存满每 4MB 一轮、两路叠加），同步
    /// 文件 IO 占满协作线程池、播放喂数被拖住，提示
    /// 出现同刻画面卡数秒（2026-12-18）。串行后后到者
    /// 复查账面总量，已腾够直接返回不扫盘。
    private let evictLock = NSLock()
    /// 账面总量与磁盘对账时刻：淘汰以账面总量为准免
    /// 每轮全目录扫描，最多每 60 秒真扫一次纠偏
    /// （片头等未记账写入靠对账回收）。
    private var lastEvictReconcileAt = Date.distantPast
    /// 淘汰日志节流：每 4MB 一条诊断曾逐条跳主线程
    /// 写 @Published，与提示同刻抢主线程。
    private var lastEvictLogAt = Date.distantPast
    /// 播放器最近上报的播放点（5 秒轮询更新）：滚动
    /// 淘汰只删播放点后方最早块/分片，永不删当前集
    /// 整集、永不删播放点前方。
    private var lastReportedFraction: [String: Double] = [:]
    /// 暂停且达上限停住的记录：暂停期间轮询不反复
    /// 空转重启（旧版缓存满后每十几秒启动一次刷日志/
    /// 抢连接），恢复播放或播放点明显推进才重启。
    private var capStoppedKey: String?
    private var capStoppedFraction: Double = 0
    /// 本轮未拉满（单片洞/上游失败）结束记录：轮询
    /// 60 秒内不反复重启扫已缓存分片重试坏片，播放点
    /// 越过前沿或冷却过后才续拉到上限/片尾。
    private var incompletePrefetchKey: String?
    private var incompletePrefetchAt = Date.distantPast
    /// 本轮真失败（上游失败中断/HLS 补洞后仍留洞）
    /// 标记：只有真失败收尾才记 incomplete 走 60 秒
    /// 守卫；被独占远停取消/卡顿让路收尾不记，轮询
    /// 5 秒即可续拉，不再停等一分钟（2026-12-21 1+2）。
    private var prefetchFailedRoundKey: String?
    /// 滚动淘汰保留播放点后方余量：直链 16 块=64MB、
    /// HLS 20 个分片，小回拖/引擎回读不至于立刻重拉。
    private static let rollingKeepBehindBlocks: Int64 = 16
    private static let rollingKeepBehindSegments = 20
    private var hitBytes: Int64 = 0
    private var missBytes: Int64 = 0
    private var prefetchTask: Task<Void, Never>?
    private var prefetchKey: String?
    private var prefetchState = "未预拉"
    /// 串行拉取状态机（2026-12-23 用户重定）：任一时刻
    /// 宿主拉取只有一个阶段活跃——正式预缓存→静默5秒→
    /// 下一集首段16MB→备机挂载→静默5秒→下一集200MB。
    /// 正式 demand 不占阶段、永远最高；备机引擎 demand
    /// 是引擎层，不冒充宿主阶段。阶段切换统一记诊断，
    /// 爬坡档位变化也记，卡点可与阶段/静默/lead 对账。
    enum SerialPullStage: String {
        case idle = "空闲"
        case formalPrecache = "正式预缓存"
        case quietAfterPrecache = "预缓存后静默"
        case nextHead = "下一集首段16MB"
        case standbyMount = "备机挂载"
        case quietAfterStandby = "备机后静默"
        case nextPrecache = "下一集200MB预缓存"
        case detailStandby = "详情备机"
    }
    static let serialQuietSeconds: Double = 5
    private var serialPullStage: SerialPullStage = .idle
    private var serialPullStageStartedAt = Date.distantPast
    private var serialPullStageKey: String?
    private var serialRampTierLogged = ""
    /// 本轮正式预缓存目标起点（锚点分数）：真正拉完
    /// 按本轮锚点→片尾开始连续无洞判定，不拿 frontier
    /// 百分比冒充，也不要求续播点之前早已播过的段。
    private var prefetchRoundStartFraction: Double?
    private var serialNoHoleVerifiedKey: String?
    private var serialNoHoleVerifiedStart: Double?
    private var serialNoHoleVerifiedUpper: Double?
    /// 预载优先闸门：详情预载/预载下一集/备机 load 期间
    /// 暂停缓存预拉，防抢上游连接致预拉片头 0KB、备机
    /// load 拖到十几秒。计数嵌套，归零恢复被挂起的预拉。
    private var preloadPriorityCount = 0
    /// 预载串行队列：下一集预载只在本集预缓存真
    /// 完成后再起；预载期间新一轮预缓存（seek/补洞）
    /// 先挂起排队，不与预载并行抢同一上游。
    private var preloadPausesPrefetch = false
    private var preloadPriorityGeneration = 0
    private var preloadPriorityWatchdog: Task<Void, Never>?
    private var suspendedPrefetch: (proxyURL: String?, fraction: Double,
                                    playing: Bool,
                                    range: ClosedRange<Double>)?
    private var lastPrefetchRequest: (proxyURL: String?, fraction: Double,
                                      playing: Bool,
                                      range: ClosedRange<Double>)?
    /// 最近一次 startPrefetch 成功解析出的集键。
    /// 绕代理直连地址无 k 参数，事后从地址反推
    /// 集键必 nil（2026-12-22 百度直链预缓存拉满
    /// 后预载闸门取键 nil、永不放行）；启动时
    /// resolvedKey 已算出键，直接存下供完成判定/
    /// 正式集识别用，不再反推。判定函数持非递归
    /// 锁也不能调 resolvedKey（其内部再取锁自锁）。
    private var lastPrefetchKey: String?
    /// 预载闸门判定 false 且已有完成记录时的节流
    /// 诊断时刻：静默 guard 卡住一眼定性，不刷屏。
    private var lastPreloadGateNoteAt = Date.distantPast
    /// 本集连续预缓存范围（片头结束→片尾开始，分数口径，
    /// 播放器按本剧片头片尾标记+时长换算传入）：范围外
    /// 不预缓存（Rex 口径，片头前/片尾后播不到、缓存
    /// 白费流量耗电），拖到范围外播放经代理按需拉取
    /// 不受影响。无标记=0...1 整集。缓存条只画范围内。
    private var prefetchRanges: [String: ClosedRange<Double>] = [:]
    /// 连续预缓存（用户 2026-12-14：从播放点一直往前连续
    /// 缓存，不是一段一段）：滑动窗口并发拉取（远程 4 路、
    /// spider 回环 2 路护 Node 上游），最近块优先派发。
    /// 全速策略：首帧后立即网速拉满到上限/集尾，拉完即停
    /// （射频突发后闲置，比全程限速慢拉更省电）；全速档
    /// 不让路不限速，仅播放缓冲不足/卡顿时收至 1 路并
    /// 全局限速让路，暂停全速，低电量播放限速。上游
    /// 403/429 并发减半冷却、成功后逐步恢复。anchor 为
    /// 本轮连续起点，缓存条只画 anchor 起的连续区间，
    /// 并发乱序完成只推进连续段，散段不画，条连贯增长。
    private var prefetchPlaying = false
    /// 播放健康度（播放器上报）：缓冲领先墙钟秒数与是否
    /// 卡顿/重缓冲，决定全速还是让路降速。
    private var playbackBufferAheadSeconds: Double?
    private var playbackStruggling = false
    /// 当前倍速（播放器上报）：>=1.5x 时播放吃带宽/解码
    /// 翻倍，预缓存改自适应全速——领先充足不限速、掉到
    /// 阈值下立即让路（见 throttleModeLocked），防 2x
    /// 音画不同步又不牺牲源快时的缓存速度。
    private var playbackRate: Double = 1
    /// Rex 预缓存策略（2026-12-18 用户观察）：播放领先
    /// 达标全速；暂停先全速拉约 15 分钟时长、之后
    /// 渐降到 4MB/s；恢复播放 10 秒渐提速到全速；
    /// 切后台（非播放）停预缓存、回前台续拉，不靠
    /// 静音保活在后台续拉（预载下一集/详情预载的
    /// 保活口径不变，息屏播放 wantsPlay 不停）。
    private var prefetchDurationSeconds: Double = 0
    /// 正式集总长（直链 meta，startPrefetch 轮询刷新）：
    /// 算媒体码率给正式预缓存速率下限，防 lead 低压
    /// 0.25 自伤环（2026-12-23 21:36 夸克 4.6GB/2729s
    /// 码率约1.7MB/s、2倍速需3.4，lead<2 压0.25、
    /// lead<4 压2 都低于播放消耗，越压 lead 越低）。
    private var formalTotalBytes: Int64 = 0
    private var formalTotalBytesKey: String?
    private var lastReportedPlaying: Bool?
    private var resumeRampStartedAt: Date?
    private var appInBackground = false
    private var backgroundStoppedPrefetch = false
    static let pausedFullSpeedLeadSeconds: Double = 900
    static let pausedFloorRateMBps: Double = 4
    /// 暂停限速纯函数：领先 <15 分钟全速（nil）；
    /// 之后每多 5 分钟领先速率减半、地板 4MB/s
    /// （15 分钟 32、20 分钟 16、25 分钟 8、
    /// 30 分钟起 4MB/s），渐降不陡降。
    static func pausedPrefetchRateMBps(
        leadSeconds: Double) -> Double? {
        guard leadSeconds >= pausedFullSpeedLeadSeconds
        else { return nil }
        let halvings = (leadSeconds
            - pausedFullSpeedLeadSeconds) / 300
        return max(pausedFloorRateMBps,
                   32 * pow(0.5, halvings))
    }
    /// 恢复播放提速纯函数：0-3 秒 4MB/s、3-6 秒
    /// 8MB/s、6-10 秒 16MB/s、10 秒后全速（nil）；
    /// 健康门/卡顿让路仍优先于提速档。
    static func resumeRampRateMBps(
        elapsedSeconds: Double) -> Double? {
        switch elapsedSeconds {
        case ..<3: return 4
        case ..<6: return 8
        case ..<10: return 16
        default: return nil
        }
    }
    /// 切后台是否停连续预缓存：播放中（息屏/PiP）
    /// 不停，暂停才停（Rex 口径，省电且不与系统
    /// 抢后台资源）。
    static func shouldStopPrefetchInBackground(
        playing: Bool) -> Bool { !playing }
    private var lastThrottleMode = "全速"
    /// 让路滞回：1x 领先 <12 秒进让路、>20 秒回全速；
    /// >=1.5x 提前到 <16 进、>24 回（自适应全速）。
    /// 旧版单阈值 10 秒，领先在 9.7↔11.7 间每 2 秒
    /// 全速/让路横跳（2026-12-15 诊断），全速突发抢
    /// spider 上游致播放卡帧几下再恢复。
    private var throttleYielding = false
    /// seek/重启后全速宽限截止：seek 瞬间 bufferedPosition
    /// 还是旧位置、phase 必经 seeking/rebuffering，健康度
    /// 必然报「缓冲领先 0 + 卡顿」，旧版据此把新锚点预
    /// 缓存压到 0.5~2MB/s 让路档，滑到新位置缓存很慢
    /// 很慢（用户 2026-12-15）。宽限内忽略让路判定全速
    /// 拉，缓冲真跟不上宽限过后自然回到让路档。
    private var seekGraceUntil = Date.distantPast
    /// 预载闸门归零后的恢复冷却截止：就绪提示在备机
    /// 就绪 +0.8 秒弹出、显示 1.8 秒，备机生产者暂停
    /// 后仍涨缓冲/生成预览帧；连续预缓存若同刻 2 路
    /// 重启抢同一 spider 上游，4K 2x 播放领先仅约
    /// 11 墙钟秒时画面卡（2026-12-18 fbb536d 诊断：
    /// 缓存仅 486MB 未达上限，淘汰风暴已证伪，提示
    /// 10:10:54、预缓存 10:10:55 即恢复——旧版 3 秒
    /// 延迟恢复被播放器 5 秒自愈轮询绕过）。冷却期内
    /// 轮询只更新恢复点不启动，冷却后爬坡恢复。
    private var prefetchResumeCooldownUntil = Date.distantPast
    /// 恢复爬坡截止：冷却后头 10 秒收 2 路限速
    /// 6MB/s，再回自适应全速，避免重启首块突发与
    /// 正式播放/备机三路抢上游。暂停不爬坡（全速）。
    private var prefetchRampUntil = Date.distantPast
    /// 冷却延后日志去重（同一冷却期只记一条）。
    private var lastCooldownLogUntil = Date.distantPast
    static let preloadResumeCooldownSeconds: Double = 6
    static let preloadResumeRampSeconds: Double = 10
    /// 接管渐进升速（2026-12-23）：备机领先门 30 媒体
    /// 秒、诊断接管领先 34/33 媒体秒，2x 只够约 17 墙
    /// 钟秒；旧版接管重启 forceRestart 恒开 seek 宽限
    /// 15 秒全速 4 路不限速，正压在这段有限缓冲上与
    /// 正式 demand 抢同一上游单连接，过约 10 秒缓冲
    /// 吃掉大半即卡。接管后改爬坡：头 10 秒限速
    /// 4/8/16MB/s 渐升、媒体领先 <60 秒收 2 路，领先
    /// 达 60 且满 10 秒才回自适应全速，硬封顶 45 秒
    /// 防引擎缓冲上限够不到 60 时长期压速。爬坡期不
    /// 开 seek 宽限（宽限是给 seek 假卡顿的，接管后
    /// 卡顿/领先都是真信号）。暂停不爬坡（全速口径
    /// 不变，throttleModeLocked 暂停分支先行）。
    private var takeoverRampStartedAt: Date?
    private var takeoverRampKey: String?
    static let takeoverRampFullSpeedMediaLeadSeconds:
        Double = 60
    static let takeoverRampMinSeconds: Double = 10
    static let takeoverRampMaxSeconds: Double = 45
    /// 爬坡是否生效纯函数：未起/已过硬封顶不生效；
    /// 满最短时长且媒体领先达标提前结束；领先未知
    /// 按未达标继续爬坡（不因一帧无数据跳回全速）。
    static func takeoverRampActive(
        startedAt: Date?, now: Date,
        mediaLeadSeconds: Double?) -> Bool {
        guard let startedAt else { return false }
        let elapsed = now.timeIntervalSince(startedAt)
        guard elapsed >= 0,
              elapsed < takeoverRampMaxSeconds
        else { return false }
        if elapsed >= takeoverRampMinSeconds,
           let mediaLeadSeconds,
           mediaLeadSeconds
               >= takeoverRampFullSpeedMediaLeadSeconds {
            return false
        }
        return true
    }
    /// 爬坡限速纯函数：0-3 秒 4MB/s、3-6 秒 8、
    /// 6 秒后 16MB/s 封顶到爬坡结束（领先 <60 时
    /// 不因满 10 秒直接不限速，2 路+16MB/s 仍给
    /// demand 留上游份额）。
    static func takeoverRampRateMBps(
        elapsedSeconds: Double) -> Double {
        switch elapsedSeconds {
        case ..<3: return 4
        case ..<6: return 8
        default: return 16
        }
    }
    /// 媒体领先秒纯函数：墙钟领先×倍速；未知 nil。
    static func mediaLeadSeconds(
        aheadWallSeconds: Double?, rate: Double) -> Double? {
        aheadWallSeconds.map {
            max($0, 0) * max(rate, 0.25)
        }
    }
    /// 前台优先健康门（TV AutoPreloadPolicy 口径，
    /// 2026-12-18 真机：提示时不卡、冷却 6 秒恢复
    /// 时卡、缓存条不动播不了）：冷却只错开提示，
    /// 恢复时缓冲领先可能已见底，旧版无健康门槛
    /// 照样重启，首块 4MB 全速突发（限速是拉完
    /// 后补睡）与正式播放抢同一 spider 上游，领先
    /// 掉到 0.1 秒反复卡顿/全速横跳。闸门归零与
    /// 正式播放卡顿都武装健康门：卡顿立即停预
    /// 缓存（含在途预缓存块），恢复须等卡顿结束
    /// + 保持期过 + 缓冲领先达阈值，再爬坡恢复。
    private var prefetchHealthHoldUntil = Date.distantPast
    private var prefetchHealthGateArmed = false
    private var prefetchResumeRetryTask: Task<Void, Never>?
    /// 延后恢复代次：seek 换锚点后旧冷却/健康门
    /// 定时器捕获的恢复点作废，不得把预缓存拉回
    /// seek 前的旧位置（用户 2026-12-18 疑拖动后
    /// 仍从后面缓存）。
    private var prefetchResumeGeneration = 0
    private var lastHealthHoldLogUntil = Date.distantPast
    static let foregroundHoldSeconds: Double = 10
    /// 恢复健康阈值（墙钟秒）：AE 前向缓冲 10 段
    /// 约 40 媒体秒，2x 折墙钟上限约 20 秒、常态
    /// 10-16 秒，旧阈值 16 贴上限、恢复长期被健康
    /// 门挡住（2026-12-19 同线对比 Rex 预缓存慢）。
    /// 改 2x 10 秒/1x 8 秒：领先见底（0.1 秒级）
    /// 仍挡，正常缓冲放行爬坡。
    static func resumeHealthThresholdSeconds(rate: Double) -> Double {
        rate >= 1.5 ? 10 : 8
    }
    /// 让路滞回阈值纯函数（墙钟秒）：旧版 2x <16
    /// 进让路、>24 回全速，但 AE 2x 缓冲领先上限
    /// 约 20 墙钟秒，>24 永不可达——进一次让路档
    /// （1 路 1MB/s）就锁死到暂停/seek，用户视频
    /// 网速恒 1.26MB/s 即此档，Rex 同线 50-70MB/s。
    /// 改 <8 进、>12 回（1x >14），都在引擎缓冲
    /// 可达区间内，领先健康即真全速多路并行。
    static func yieldThresholds(rate: Double)
        -> (enter: Double, exit: Double) {
        rate >= 1.5 ? (8, 12) : (8, 14)
    }
    /// 健康门判定纯函数：仅播放中非 seek 重启受
    /// 门控（seek 换锚点/暂停全速口径不变）；卡顿
    /// 中或保持期内不恢复；门武装后领先未知/不足
    /// 阈值不恢复。
    static func shouldHoldPrefetchResume(
        now: Date, holdUntil: Date, gateArmed: Bool,
        playing: Bool, forceRestart: Bool,
        struggling: Bool, bufferAheadSeconds: Double?,
        rate: Double) -> Bool {
        // Rex 对齐（2026-12-20）：健康门降级——仅真卡顿
        // 期间暂停，恢复首帧（struggling 转 false）即放行
        // 全速，不再保持期长 hold、不再卡缓冲领先阈值。
        playing && !forceRestart && struggling
    }
    /// 健康上报是否真停下一集预载在途块（纯函数，
    /// 2026-12-26 E11）：正式预缓存拉满后健康门
    /// gateArmed 不再清（拉满轮询早退不重启新轮），
    /// 旧版第二次起 rebuffer 被 alreadyHeld 去重
    /// 挡掉预载真停，200MB 在途块只压到 0.25MB/s
    /// 继续占 spider 单连接至块超时，正式反复
    /// rebuffer。真停与 alreadyHeld 去重解耦：
    /// 播放中、过 seek 宽限时，卡顿或领先见底
    /// （<4 墙钟秒）每次上报都真停（无在途块时
    /// 取消为空操作）；seek 宽限内假卡顿不真停。
    static func shouldStopPreloadFlightsOnHealthReport(
        struggling: Bool, prefetchPlaying: Bool,
        pastSeekGrace: Bool,
        aheadSeconds: Double?) -> Bool {
        guard prefetchPlaying, pastSeekGrace else {
            return false
        }
        return struggling
            || (aheadSeconds.map { $0 < 4 } ?? false)
    }
    /// 缓存 frontier 领先播放头秒数（Rex 口径让路判据）：
    /// frontier/anchor 为分数、duration 为集时长。
    static let frontierYieldExemptSeconds: Double = 30
    static func frontierLeadSeconds(frontier: Double,
                                    anchor: Double,
                                    durationSeconds: Double) -> Double {
        guard durationSeconds > 0, durationSeconds.isFinite
        else { return 0 }
        return max(frontier - anchor, 0) * durationSeconds
    }
    /// 串行阶段切换：同阶段同集不重复记；切换即重置
    /// 爬坡计时（每阶段慢速起步）。key 只记前8位防
    /// 诊断串集误判，不记地址/凭据。
    func beginSerialPullStage(_ stage: SerialPullStage,
                              key: String? = nil,
                              reason: String = "") {
        lock.lock()
        let changed = serialPullStage != stage
            || serialPullStageKey != key
        if changed {
            serialPullStage = stage
            serialPullStageStartedAt = Date()
            serialPullStageKey = key
            serialRampTierLogged = ""
        }
        let ahead = playbackBufferAheadSeconds.map {
            String(format: "%.1f", $0)
        } ?? "未知"
        let struggling = playbackStruggling
        lock.unlock()
        guard changed else { return }
        let note = "串行拉取阶段 \(stage.rawValue)"
            + (key.map { " 集键\(String($0.prefix(8)))" } ?? "")
            + " 正式lead\(ahead)s 卡顿\(struggling)"
            + (reason.isEmpty ? "" : " \(reason)")
        log(note)
        CrashLogStore.breadcrumb(note)
    }

    func endSerialPullStage(_ stage: SerialPullStage,
                            key: String? = nil) {
        lock.lock()
        if serialPullStage == stage,
           key == nil || serialPullStageKey == key {
            serialPullStage = .idle
            serialPullStageStartedAt = Date()
            serialPullStageKey = nil
            serialRampTierLogged = ""
        }
        lock.unlock()
    }

    /// 让路解除后恢复爬坡：让路时长不计入健康爬坡，
    /// 但保留让路前档位。旧版整段清零，首段每被
    /// miss 让路一次回最低档、miss 约10秒一次时永远
    /// 爬不上去（2026-12-23 19:43 首段只拉11MB）。
    /// 长让路（>10秒）封顶保留10秒进度（8MB/s档）。
    func restartSerialPullRamp(reason: String,
                               pausedSeconds: Double = 0) {
        lock.lock()
        let now = Date()
        var elapsed = max(
            now.timeIntervalSince(serialPullStageStartedAt)
                - max(pausedSeconds, 0), 0)
        if pausedSeconds > 10 {
            elapsed = min(elapsed, 10)
        }
        serialPullStageStartedAt =
            now.addingTimeInterval(-elapsed)
        serialRampTierLogged = ""
        let stage = serialPullStage
        lock.unlock()
        log("串行爬坡恢复 \(stage.rawValue) \(reason)"
            + " 保留进度\(String(format: "%.1f", elapsed))s")
    }

    var serialPullStageNote: String {
        lock.lock(); defer { lock.unlock() }
        let elapsed = max(
            Date().timeIntervalSince(serialPullStageStartedAt), 0)
        return "阶段\(serialPullStage.rawValue)"
            + " 已\(String(format: "%.1f", elapsed))s"
            + " 爬坡\(Self.serialRampTierName(rateMBps: serialRampRateMBpsLocked()))"
            + " 正式lead墙钟\(playbackBufferAheadSeconds.map { String(format: "%.1f", $0) } ?? "未知")s"
            + "/媒体\(Self.mediaLeadSeconds(aheadWallSeconds: playbackBufferAheadSeconds, rate: playbackRate).map { String(format: "%.1f", $0) } ?? "未知")s"
            + "@\(String(format: "%g", playbackRate))x"
            + " 卡顿\(playbackStruggling)"
    }

    /// 爬坡速率纯函数（MB/s，nil=全速）：每阶段慢速
    /// 起步 2→4→8→16，满15秒且播放正常才全速。
    /// aheadSeconds 是墙钟秒（媒体领先/倍速，2倍速
    /// lead20墙钟=40媒体秒），阈值一律墙钟口径。
    /// 正式预缓存阶段 miss 不压档（旧版近10秒miss压
    /// 0.25、miss约10秒刷新，lead20s+永久最低档，
    /// 5分钟只拉44MB，2026-12-23 19:43）；下一集
    /// 阶段严格让路。暂停只按阶段计时爬坡。
    /// 路数只是实现手段：限速期单路保证聚合速率不翻倍，
    /// 全速期才放开内部并发。
    /// 正式预缓存速率下限纯函数：媒体码率×倍速×1.5，
    /// 钳 [2, 32]MB/s；总长/时长未知（HLS 等）回退
    /// 4MB/s——低于播放消耗的限速只会让 lead 越掉
    /// 越压（自伤环），下限保证预缓存至少跑赢播放
    /// 1.5 倍、lead 能回升。真卡顿时 updatePlayback-
    /// Health 已整段停预缓存，速率下限不与正式
    /// demand 抢（seek 宽限内假卡顿除外，正要快拉）。
    static func formalPrecacheFloorMBps(
        totalBytes: Int64, durationSeconds: Double,
        rate: Double) -> Double {
        guard totalBytes > 0, durationSeconds > 0,
              durationSeconds.isFinite else { return 4 }
        let bitrateMBps = Double(totalBytes)
            / durationSeconds / 1024 / 1024
        let floor = min(max(bitrateMBps * max(rate, 0.5) * 1.5, 2), 32)
        return (floor * 10).rounded() / 10
    }

    static func serialRampRateMBps(
        elapsedSeconds: Double, aheadSeconds: Double?,
        struggling: Bool, playing: Bool,
        recentFormalMiss: Bool = false,
        stage: SerialPullStage = .nextHead,
        formalFloorMBps: Double? = nil) -> Double? {
        if playing {
            if stage == .formalPrecache {
                // demand miss 是预缓存要治的病，不压档；
                // lead 见底只收到码率下限，不再 0.25/2
                // 低于播放消耗自伤（见 formalPrecache-
                // FloorMBps）。下限未知退回旧档。
                let floor = formalFloorMBps ?? 0
                if struggling { return max(0.25, floor) }
                if let aheadSeconds {
                    if aheadSeconds < 2 {
                        return max(0.25, floor)
                    }
                    if aheadSeconds < 4 {
                        return max(2, floor)
                    }
                }
                // 爬坡起步档同样不低于下限：每轮重启
                // 2MB/s 起步在 2 倍速大码率下必掉 lead。
                let tier: Double? = switch max(elapsedSeconds, 0) {
                case ..<3: 2
                case ..<6: 4
                case ..<10: 8
                case ..<15: 16
                default: nil
                }
                guard let tier else { return nil }
                return max(tier, floor)
            } else {
                if struggling || recentFormalMiss {
                    return 0.25
                }
                if let aheadSeconds {
                    if aheadSeconds < 4 { return 0.25 }
                    if aheadSeconds < 8 { return 2 }
                }
            }
        }
        switch max(elapsedSeconds, 0) {
        case ..<3: return 2
        case ..<6: return 4
        case ..<10: return 8
        case ..<15: return 16
        default: return nil
        }
    }

    static func serialRampTierName(rateMBps: Double?) -> String {
        rateMBps.map { "\(String(format: "%g", $0))MB/s" }
            ?? "全速"
    }

    static func serialRampLaneCap(rateMBps: Double?) -> Int {
        rateMBps == nil ? 4 : 1
    }

    /// 须持 lock：当前阶段爬坡速率。近10秒 miss 只压
    /// 下一集阶段，正式预缓存阶段不认（阶段分档）。
    private func serialRampRateMBpsLocked() -> Double? {
        // 只认正式demand让路未命中；探索远读/备机miss
        // 不把串行拉取持续压到最低档。
        let recentMiss =
            Date().timeIntervalSince(lastDemandMissAt) < 10
        return Self.serialRampRateMBps(
            elapsedSeconds: Date().timeIntervalSince(
                serialPullStageStartedAt),
            aheadSeconds: playbackBufferAheadSeconds,
            struggling: playbackStruggling,
            // 正式预缓存已完成/被串行闸门暂停时
            // prefetchPlaying可能残留，认播放器最近申报。
            playing: lastReportedPlaying ?? prefetchPlaying,
            recentFormalMiss: recentMiss,
            stage: serialPullStage,
            formalFloorMBps: Self.formalPrecacheFloorMBps(
                totalBytes: formalTotalBytesKey
                    == (prefetchKey ?? lastPrefetchKey)
                    ? formalTotalBytes : 0,
                durationSeconds: prefetchDurationSeconds,
                rate: playbackRate))
    }

    /// 当前串行爬坡速率（字节/秒，nil=全速），供首段/
    /// 下一集200MB/HLS分片共用；档位变化记诊断。
    func serialPullPaceRateBytesPerSecond() -> Double? {
        lock.lock()
        let rate = serialRampRateMBpsLocked()
        let tier = Self.serialRampTierName(rateMBps: rate)
        let stage = serialPullStage
        let ahead = playbackBufferAheadSeconds
        let changed = tier != serialRampTierLogged
        if changed { serialRampTierLogged = tier }
        lock.unlock()
        if changed {
            log("串行爬坡 \(stage.rawValue) 档位\(tier)"
                + " 正式lead\(ahead.map { String(format: "%.1f", $0) } ?? "未知")s")
        }
        return rate.map { $0 * 1024 * 1024 }
    }

    func serialPullLaneCap() -> Int {
        lock.lock(); defer { lock.unlock() }
        return Self.serialRampLaneCap(
            rateMBps: serialRampRateMBpsLocked())
    }

    /// 静默阶段：无宿主拉取，正式demand不受影响。
    /// 取消（切集/退出/seek换目标）立即返回 false。
    func waitSerialQuiet(stage: SerialPullStage,
                         key: String? = nil) async -> Bool {
        beginSerialPullStage(stage, key: key,
                             reason: "静默\(Int(Self.serialQuietSeconds))s开始")
        let startedAt = Date()
        while Date().timeIntervalSince(startedAt)
                < Self.serialQuietSeconds {
            if Task.isCancelled {
                endSerialPullStage(stage, key: key)
                log("串行静默取消 \(stage.rawValue)"
                    + " 已静默\(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s")
                return false
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        log("串行静默结束 \(stage.rawValue)"
            + " 静默\(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s "
            + formalHealthNote)
        return !Task.isCancelled
    }

    /// 下一集首段启动判定纯函数：正式预缓存真正拉完
    /// 即进入静默→首段，不再等80%；慢线/不可用/达上限
    /// 拉不完时兜底启动（普通集进度80%+片尾前600秒窗，
    /// 短集过半或片尾前45秒），正式预缓存让位串行阶段，
    /// 不让预载永远不触发。预缓冲关无正式预缓存阶段，
    /// 沿用80%/片尾+600窗启动。
    static func shouldStartNextHead(
        precacheFinished: Bool, prebufferEnabled: Bool,
        precacheUnavailableOrCapped: Bool,
        duration: Double, remaining: Double,
        outroSeconds: Int) -> Bool {
        if precacheFinished { return true }
        guard duration > 0, remaining > Double(max(outroSeconds, 0))
        else { return false }
        let progress = 1 - remaining / duration
        if !prebufferEnabled {
            return progress >= 0.8
                || remaining <= 600 + Double(max(outroSeconds, 0))
        }
        if duration <= 180 {
            return progress >= 0.5
                || remaining <= Double(max(outroSeconds, 0)) + 45
        }
        // 慢线兜底提前：进度≥80%且剩余进片尾+600窗
        // 放行。旧版等片尾+180（2倍速只剩约90墙钟秒
        // 到片尾），解析+静默后首段与正式尾段demand
        // 正面抢、备机来不及挂（2026-12-23 19:43）。
        if progress >= 0.8,
           remaining <= Double(max(outroSeconds, 0)) + 600 {
            return true
        }
        if remaining <= Double(max(outroSeconds, 0)) + 180 {
            return true
        }
        return precacheUnavailableOrCapped
            && remaining <= Double(max(outroSeconds, 0)) + 600
    }

    /// 预缓存完成判定纯函数：frontier到终点只是必要
    /// 条件，还须任务收尾且目标范围连续无洞扫描通过。
    /// completed标记本身不冒充真完成；不可用/达上限/
    /// 播放点进片尾的假frontier都不放行（此前已真完成
    /// 且无洞扫描通过时，播放点进片尾仍认完成）。
    static func prefetchFinishedForPreload(
        completed: Bool, frontier: Double, upper: Double,
        taskRunning: Bool, unavailable: Bool,
        capStopped: Bool, playheadFraction: Double?,
        noHoles: Bool = false) -> Bool {
        guard !taskRunning, !unavailable, !capStopped,
              frontier >= upper - 0.001, noHoles else {
            return false
        }
        if let playheadFraction,
           playheadFraction >= upper - 0.001,
           !completed {
            return false
        }
        return true
    }

    /// 目标范围连续无洞扫描：直链查锚点块→片尾块每块
    /// 完整落盘；HLS查锚点片→片尾片每片文件非空。
    /// 扫描结果按集键+起点+终点缓存，避免进度tick反复
    /// stat；新一轮预缓存/seek重启时失效。
    func prefetchTargetHasNoHoles(key: String) -> Bool {
        lock.lock()
        let ctx = contexts[key]
        let range = prefetchRanges[key] ?? 0...1
        let startFraction = prefetchRoundStartFraction
            ?? continuousAnchor[key] ?? range.lowerBound
        if serialNoHoleVerifiedKey == key,
           serialNoHoleVerifiedStart == startFraction,
           serialNoHoleVerifiedUpper == range.upperBound {
            lock.unlock()
            return true
        }
        let segments = hlsSegments[key] ?? []
        let durations = hlsDurations[key] ?? []
        lock.unlock()
        guard let ctx else { return false }
        let verified: Bool
        if ctx.isHLS {
            guard !segments.isEmpty,
                  durations.count == segments.count,
                  durations.reduce(0, +) > 0 else {
                return false
            }
            let totalDuration = durations.reduce(0, +)
            var cumulative: [Double] = [0]
            for duration in durations {
                cumulative.append(
                    cumulative.last! + duration / totalDuration)
            }
            func segmentIndex(at fraction: Double) -> Int {
                var index = 0
                while index < segments.count - 1,
                      cumulative[index + 1] <= fraction {
                    index += 1
                }
                return index
            }
            let start = segmentIndex(at: startFraction)
            let end = range.upperBound >= 1
                ? segments.count
                : segmentIndex(at: range.upperBound) + 1
            verified = (start..<end).allSatisfy { index in
                let file = PrebufferCacheService.segmentsDirectory
                    .appendingPathComponent(
                        PrebufferCacheService.cacheKey(
                            for: segments[index]) + ".seg")
                let size = (try? file.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize ?? 0
                return size > 0
            }
        } else {
            guard let total = loadMeta(key)?.total, total > 0
            else { return false }
            let marginBlocks = min(Int64(64), max(Int64(16),
                Int64(Double(total) * 0.03) / Self.blockSize))
            let startBlock = max(
                Int64(startFraction * Double(total))
                    / Self.blockSize - marginBlocks, 0)
            let endBlock = Self.prefetchEndBlock(
                total: total, upperFraction: range.upperBound)
            verified = (startBlock..<endBlock).allSatisfy { index in
                hasBlock(
                    key: key, index: index,
                    expected: min(
                        Self.blockSize,
                        total - index * Self.blockSize))
            }
        }
        if verified {
            lock.lock()
            serialNoHoleVerifiedKey = key
            serialNoHoleVerifiedStart = startFraction
            serialNoHoleVerifiedUpper = range.upperBound
            lock.unlock()
            log("正式预缓存真正拉完 目标范围连续无洞"
                + " 起点\(Int(startFraction * 100))%"
                + " 终点\(Int(range.upperBound * 100))%")
        }
        return verified
    }

    /// 本集预缓存是否已真完成、可接着预载下一集。
    func currentPrefetchFinishedForPreload() -> Bool {
        lock.lock()
        let key = prefetchKey ?? lastPrefetchKey
            ?? lastPrefetchRequest.flatMap {
                Self.cacheKey(fromProxyURL: $0.proxyURL)
            }
        let completed = key.map { prefetchCompletedKey == $0 }
            ?? false
        let frontier = continuousFrontier
        let upper = key.flatMap { prefetchRanges[$0]?.upperBound }
            ?? 1
        let taskRunning = prefetchTask != nil
        let unavailable = key.map {
            prefetchUnavailableKey == $0
        } ?? false
        let capStopped = key.map { capStoppedKey == $0 } ?? false
        let playhead = lastPrefetchRequest?.fraction
        lock.unlock()
        guard let key else { return false }
        // frontier未到终点/任务在途时不扫盘；到终点才
        // 做无洞扫描，frontier百分比不冒充真正拉完。
        let noHoles = !taskRunning && !unavailable && !capStopped
            && frontier >= upper - 0.001
            && prefetchTargetHasNoHoles(key: key)
        let finished = Self.prefetchFinishedForPreload(
            completed: completed, frontier: frontier,
            upper: upper, taskRunning: taskRunning,
            unavailable: unavailable, capStopped: capStopped,
            playheadFraction: playhead, noHoles: noHoles)
        if !finished, completed,
           Date().timeIntervalSince(lastPreloadGateNoteAt) >= 30 {
            lastPreloadGateNoteAt = Date()
            log("预载闸门未放行 precacheFinished=false"
                + " 取键\(String(key.prefix(8)))"
                + " 任务在途\(taskRunning)"
                + " 前沿\(String(format: "%.3f", frontier))"
                + " 无洞\(noHoles)")
        }
        return finished
    }

    /// 正式预缓存不可用/达上限：真正拉完不可达，
    /// 临近片尾兜底启动首段时用。
    var currentPrefetchUnavailableOrCapped: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let key = prefetchKey ?? lastPrefetchKey else {
            return false
        }
        return prefetchUnavailableKey == key
            || capStoppedKey == key
    }
    /// 恢复冷却判定纯函数：播放中非 seek 重启才延后；
    /// seek 换锚点不被冷却挡（拖动后缓存要跟上），
    /// 暂停恢复全速口径不变不延后。
    static func shouldDeferPrefetchResume(
        now: Date, cooldownUntil: Date,
        forceRestart: Bool, playing: Bool) -> Bool {
        playing && !forceRestart && now < cooldownUntil
    }
    /// seek 落地是否换锚点重启连续预缓存纯函数：
    /// 强制重启且离开锚点超过 0.2% 才重启（小幅
    /// seek 已缓存段内继续原流）；非强制轮询发现
    /// 播放点回拖到锚点后方或越过连续前沿 1%
    /// 以上也重启，覆盖 seek 未带 forceRestart 的
    /// 路径（首帧前拖动/远程 seek），不然预缓存
    /// 一直在旧位置后方补、缓存条不跟新点。
    static func shouldRestartPrefetchForPosition(
        fraction: Double, anchor: Double, frontier: Double,
        forceRestart: Bool) -> Bool {
        if forceRestart {
            return abs(fraction - anchor) >= 0.002
        }
        return fraction < anchor - 0.002
            || fraction > frontier + 0.01
    }
    /// 片头片尾→预缓存范围分数纯函数：起点片头结束、
    /// 终点片尾开始；无标记/时长未知/范围不足 10 秒
    /// （短集，片尾触发同口径防起播即切）整集。
    static func prefetchRange(durationSeconds: Double,
                              introSeconds: Int,
                              outroSeconds: Int)
        -> ClosedRange<Double> {
        guard durationSeconds > 0, durationSeconds.isFinite
        else { return 0...1 }
        // 上限 600 与社区标记校验口径一致（手动
        // 存档本身封顶 300，社区片头尾可达 600）：
        // 旧封顶 300 使长片头范围下界与起播锚点
        // 错位，锚点→片尾连续判定留洞。
        let intro = min(max(Double(introSeconds), 0), 600)
        let outro = min(max(Double(outroSeconds), 0), 600)
        guard intro > 0 || outro > 0 else { return 0...1 }
        let lower = intro / durationSeconds
        let upper = 1 - outro / durationSeconds
        guard upper > lower,
              (upper - lower) * durationSeconds >= 10
        else { return 0...1 }
        return lower...upper
    }
    /// 播放点钳进预缓存范围：片头前拖动/续播时预缓存
    /// 从片头结束处起拉，不拉片头段；片尾后钳到终点
    /// （调用方据此判定不启动）。
    static func clampedPrefetchFraction(
        _ fraction: Double,
        range: ClosedRange<Double>) -> Double {
        min(max(fraction, range.lowerBound), range.upperBound)
    }
    /// 直链预缓存终点块（不含）：片尾开始处所在块整块
    /// 拉（块内片尾前部分播放要用，4MB 粒度与分片同理），
    /// 其后块不拉。
    static func prefetchEndBlock(total: Int64,
                                 upperFraction: Double) -> Int64 {
        let blockCount = (total + blockSize - 1) / blockSize
        guard upperFraction < 1 else { return blockCount }
        let upperByte = Int64(max(upperFraction, 0) * Double(total))
        return min(max((upperByte + blockSize - 1) / blockSize, 0),
                   blockCount)
    }

    /// 预缓存自适应并发上限：远程 4 路起步，403/429
    /// 减半（最低 1 路）并冷却 60 秒，连续成功 32 块/
    /// 片且冷却过后 +1 逐步恢复，防网盘同链并发风控
    /// 时反复撞墙。spider 回环另有 2 路硬顶（见
    /// prefetchConcurrencyCap），本值只向下收。
    private var prefetchConcurrencyLimit = 4
    private var prefetchConcurrencyCooldownUntil = Date.distantPast
    private var prefetchSuccessStreak = 0
    /// 在途预缓存预留字节：派发前预留、写盘后释放，
    /// 并发写块不超上限（旧版串行假设下 4 路同时
    /// canWrite 会超 (N-1)×4MB 且白拉被拒块）。
    private var prefetchReservedBytes: Int64 = 0
    /// 让路限速全局虚拟完成时刻：并发完成按字节在
    /// 同一时间轴排队补睡，聚合速率=档位速率（旧版
    /// 每路各睡各的，N 路聚合变 N 倍档位、让路失效）。
    private var throttleVirtualFinish = Date.distantPast
    private var prefetchGeneration = 0
    private var continuousAnchor: [String: Double] = [:]
    private var continuousFrontier: Double = 0
    private var prefetchFetchedBytes: Int64 = 0
    /// 连续预缓存累计拉取（耗电诊断专用口径：只计连续流
    /// 自己拉的字节，不混正式播放/备机经代理的 miss）。
    private var cumulativeContinuousFetchedBytes: Int64 = 0
    private var prefetchCompletedKey: String?
    private var prefetchStartedAt: Date?
    /// 预缓存不可用退避（上游不支持 Range/playlist 空）：
    /// 旧版 finish 不记完成、播放器 5 秒轮询每轮重启
    /// 空转刷日志（2026-12-19 诊断每 5 秒启动/结束
    /// 拉 0MB、已连续到播放点假象）。退避期内轮询只
    /// 更新锚点不启动；seek 强制重启清退避重试一次。
    private var prefetchUnavailableKey: String?
    private var prefetchUnavailableUntil = Date.distantPast
    private var prefetchUnavailableAttempts = 0
    static func unavailableBackoffSeconds(attempt: Int) -> Double {
        min(30 * pow(2, Double(max(attempt - 1, 0))), 240)
    }
    /// 标记不可用并起退避（须持 lock 外调用，内部加锁）。
    private func markPrefetchUnavailable(key: String, state: String) {
        lock.lock()
        if prefetchUnavailableKey != key {
            prefetchUnavailableKey = key
            prefetchUnavailableAttempts = 0
        }
        prefetchUnavailableAttempts += 1
        let backoff = Self.unavailableBackoffSeconds(
            attempt: prefetchUnavailableAttempts)
        prefetchUnavailableUntil = Date()
            .addingTimeInterval(backoff)
        prefetchState = state + "（退避\(Int(backoff))秒）"
        lock.unlock()
    }
    private func clearPrefetchUnavailable(key: String) {
        lock.lock()
        if prefetchUnavailableKey == key {
            prefetchUnavailableKey = nil
            prefetchUnavailableAttempts = 0
            prefetchUnavailableUntil = .distantPast
        }
        lock.unlock()
    }
    /// 块级单飞：同集同块并发请求（引擎多路 Range/预拉/
    /// 抽帧）合并为一次上游拉取，等待者吃同一结果；
    /// 首拉者边收边喂，其余等整块落盘后读切片。
    /// prefetchOwned 标记连续预缓存首拉的块：卡顿/
    /// 预载优先真停时只取消这类块（旧版只取消调度
    /// 任务，在途 4MB 块是非结构化 Task 继续抢上游，
    /// 「让路」停不掉）；externalWaiters>0 说明正式
    /// 播放也在等同一块，取消会断正式播放，不取消。
    private var inflightBlocks: [String: (token: UUID,
        task: Task<BlockFetchOutcome, Never>,
        prefetchOwned: Bool, preloadOwned: Bool,
        holeFillOwned: Bool,
        externalWaiters: Int, hub: BlockChunkHub)] = [:]
    private var blockFailureCount = 0
    private var blockCancelCount = 0
    private var blockRetryCount = 0
    /// 块失败熔断（2026-12-19 诊断：块184 error=-1004
    /// 失败/重试各19261次刷屏）：上游连接拒绝时引擎
    /// 立即重发同一 Range，每次又重试一遍形成风暴，
    /// 耗电且把诊断刷没。同集同上游连续失败3次熔断
    /// 5秒，期间立即回失败让引擎走换线/重解析，不再
    /// 真连上游；过期或换上游自动恢复。日志10秒节流。
    private var blockFailureCircuit: [String: (upstream: String,
        until: Date, consecutive: Int, errorCode: Int?)] = [:]
    private var blockFailureLogAt = Date.distantPast
    private var blockFailureSuppressed = 0
    /// 直链块尝试日志节流（与块失败汇总分开）：
    /// 上游挂起时尝试 30 秒超时×2、引擎断开取消
    /// 后旧版静默，诊断只有未命中块、无上游记录
    /// （2026-12-25 夸克原画无首帧盲区）。
    private var blockAttemptLogAt = Date.distantPast
    /// 删除前快照：诊断常在退出删除后导出，实扫0/
    /// 登记集0是删后口径，与会话累计命中/拉取对不上
    /// 易误判没缓存。删前留实扫/登记集/前沿供对账。
    private var lastDeleteSnapshot = ""

    /// 单飞块边收边喂广播：首拉者收到的 chunk 带块内
    /// 起始偏移广播给全部等待者，后到等待者先回放已收
    /// 前缀再跟直播。旧版只有首拉者边收边喂，正式播放
    /// 等预缓存首拉的块须等整块 4MB 拉完才喂一口，慢源
    /// +预载竞争时每块等数百毫秒、领先贴 0 反复卡顿
    /// （2026-12-20 嫁金钗 ep5：前沿 95% 仍卡、命中
    /// 仅 55%）。publish 持锁广播，订阅者 sendBlocking
    /// 背压与旧首拉路径一致（30 秒封顶）。
    final class BlockChunkHub: @unchecked Sendable {
        private let hubLock = NSLock()
        private var buffer = Data()
        private var subscribers: [(Data, Int64) -> Void] = []

        func publish(_ chunk: Data, start: Int64) {
            hubLock.lock()
            if start == Int64(buffer.count) {
                buffer.append(chunk)
            }
            let targets = subscribers
            for target in targets { target(chunk, start) }
            hubLock.unlock()
        }

        func subscribe(_ callback: @escaping (Data, Int64) -> Void) {
            hubLock.lock()
            subscribers.append(callback)
            if !buffer.isEmpty {
                callback(buffer, 0)
            }
            hubLock.unlock()
        }
    }

    struct BlockFetchOutcome {
        var http: HTTPURLResponse?
        var data: Data
        var errorCode: Int?
        var cancelled: Bool
        var isSuccess: Bool {
            http?.statusCode == 206 || (http == nil && !data.isEmpty)
        }
    }
    #if os(iOS)
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif

    private init() {
        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.handleAppBackgrounded()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.handleAppForegrounded()
        }
        #endif
    }

    /// 切后台：暂停态停连续预缓存（含在途块、释放
    /// 保活），挂起恢复点；播放中不停（息屏播放）。
    /// 预载下一集/详情预载走 beginPreloadPriority
    /// 自己的保活，不受此停影响。
    private func handleAppBackgrounded() {
        lock.lock()
        appInBackground = true
        let playing = lastReportedPlaying ?? prefetchPlaying
        if Self.shouldStopPrefetchInBackground(
            playing: playing),
           prefetchTask != nil {
            suspendedPrefetch = lastPrefetchRequest
            backgroundStoppedPrefetch = true
            lock.unlock()
            cancelPrefetch(reason: "切后台停预缓存",
                           keepSuspended: true)
            log("切后台停预缓存 回前台续拉")
            return
        }
        lock.unlock()
    }

    /// 回前台：续拉挂起的连续预缓存（播放器 5 秒
    /// 轮询也会申报，这里主动续不等轮询）。
    private func handleAppForegrounded() {
        lock.lock()
        appInBackground = false
        // 只续拉后台停掉的那份，不抢预载冷却/健康门
        // 的挂起点（那份由其定时器按门控恢复）。
        let resume = backgroundStoppedPrefetch
            ? suspendedPrefetch : nil
        backgroundStoppedPrefetch = false
        let duration = prefetchDurationSeconds
        if resume != nil { suspendedPrefetch = nil }
        lock.unlock()
        guard let resume else { return }
        log("回前台续拉预缓存")
        startPrefetch(proxyURL: resume.proxyURL,
                      positionFraction: resume.fraction,
                      playing: resume.playing,
                      range: resume.range,
                      durationSeconds: duration)
    }

    /// 预载已备字节跟踪：完成块字节+在途块已收
    /// 前缀（部分块），百分比随涓流推进。块完成
    /// 时摘掉其部分计数防重复计。上报节流
    /// 256KB 一次防逐 chunk 刷 UI/诊断。
    final class PreloadPartialTracker: @unchecked Sendable {
        private let trackerLock = NSLock()
        private var completedBytes: Int64 = 0
        private var partialBytes: [Int64: Int64] = [:]
        private var lastReported: Int64 = 0

        var total: Int64 {
            trackerLock.lock(); defer { trackerLock.unlock() }
            return completedBytes
                + partialBytes.values.reduce(0, +)
        }

        /// 在途块已收更新；返回应上报总量（增长
        /// 不足 256KB 返回 nil 节流）。
        func notePartial(index: Int64, bytes: Int64) -> Int64? {
            trackerLock.lock(); defer { trackerLock.unlock() }
            if bytes > (partialBytes[index] ?? 0) {
                partialBytes[index] = bytes
            }
            let current = completedBytes
                + partialBytes.values.reduce(0, +)
            guard current - lastReported >= 256 * 1024
            else { return nil }
            lastReported = current
            return current
        }

        /// 块收尾：bytes 为完成字节（断块/取消为
        /// 已存部分字节，仍计入已备可续拉）。
        func noteFinished(index: Int64, bytes: Int64) -> Int64 {
            trackerLock.lock(); defer { trackerLock.unlock() }
            partialBytes.removeValue(forKey: index)
            completedBytes += bytes
            let current = completedBytes
            lastReported = max(lastReported, current)
            return current
        }
    }

    // MARK: - 目录

    nonisolated static var sparseDirectory: URL {
        PrebufferCacheService.cacheDirectory
            .appendingPathComponent("sparse", isDirectory: true)
    }

    private func episodeDirectory(_ key: String) -> URL {
        Self.sparseDirectory.appendingPathComponent(key, isDirectory: true)
    }

    private func blockURL(_ key: String, _ index: Int64) -> URL {
        episodeDirectory(key)
            .appendingPathComponent("block-\(index).bin")
    }

    /// 部分块文件：拉取被让路取消/断流/超时时已收
    /// 前缀存这里，下次拉同一块从前缀末尾续拉，
    /// 不再整块重拉（2026-12-21 20:35 诊断：百度
    /// 限速涓流 118 秒没凑满整块、部分字节取消
    /// 即丢弃，预载百分比恒 0%、切集 0KB 不消费）。
    /// 后缀 .part 不进块索引（只认 .bin），代理
    /// 不会把半块当整块喂引擎；整块落盘后删除。
    private func partialBlockURL(_ key: String,
                                 _ index: Int64) -> URL {
        episodeDirectory(key)
            .appendingPathComponent("block-\(index).part")
    }

    /// 部分块可续拉偏移：0<已存<整块才续；已存
    /// >=整块视为坏文件（整块应已转 .bin），丢弃
    /// 整块重拉防拼错数据。
    static func partialResumeOffset(partialBytes: Int64,
                                    expected: Int64) -> Int64 {
        guard partialBytes > 0, partialBytes < expected
        else { return 0 }
        return partialBytes
    }

    /// Content-Range 起点解析（"bytes 123-456/789"）：
    /// 续拉校验上游真从请求偏移给数据，起点不符
    /// 说明上游忽略了续拉偏移，拼上去必错位。
    static func contentRangeStart(_ header: String?) -> Int64? {
        guard let header,
              header.lowercased().hasPrefix("bytes ") else {
            return nil
        }
        let rest = header.dropFirst(6)
        guard let dash = rest.firstIndex(of: "-") else {
            return nil
        }
        return Int64(rest[..<dash])
    }

    /// 读部分块前缀（无/坏/越界返回空并清坏文件）。
    private func loadPartialBlock(key: String, index: Int64,
                                  expected: Int64) -> Data {
        let url = partialBlockURL(key, index)
        guard let data = try? Data(contentsOf: url),
              !data.isEmpty else { return Data() }
        guard Self.partialResumeOffset(
            partialBytes: Int64(data.count),
            expected: expected) > 0 else {
            try? FileManager.default.removeItem(at: url)
            return Data()
        }
        return data
    }

    /// 存部分块前缀（只增不减：新前缀不比已存长
    /// 不覆盖，防并发/重试短数据冲掉长前缀）。
    private func savePartialBlock(key: String, index: Int64,
                                  data: Data, expected: Int64) {
        guard Self.partialResumeOffset(
            partialBytes: Int64(data.count),
            expected: expected) > 0 else { return }
        let url = partialBlockURL(key, index)
        let existing = Int64((try? url.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        guard Int64(data.count) > existing else { return }
        let dir = episodeDirectory(key)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(
            "block-\(index).part.tmp")
        do {
            try? FileManager.default.removeItem(at: tmp)
            try data.write(to: tmp)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: tmp, to: url)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return
        }
        lock.lock()
        if approxTotalBytes >= 0 {
            approxTotalBytes += Int64(data.count) - existing
        }
        lock.unlock()
    }

    /// 整块落盘后清部分块并回扣占用账（.part 字节
    /// 已计入 approx，整块写入又计一遍）。
    private func removePartialBlock(key: String, index: Int64) {
        let url = partialBlockURL(key, index)
        let size = Int64((try? url.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        guard size > 0 else { return }
        try? FileManager.default.removeItem(at: url)
        lock.lock()
        if approxTotalBytes >= 0 {
            approxTotalBytes = max(approxTotalBytes - size, 0)
        }
        lock.unlock()
    }

    // MARK: - 上下文登记（代理改写时由 PrebufferCacheService 调）

    func register(identity: String, upstream: String,
                  headers: [String: String], isHLS: Bool,
                  playlistProxyURL: String?, limitBytes: Int64) -> String {
        let key = PrebufferCacheService.cacheKey(for: identity)
        lock.lock()
        // 同集换线/重解析上游变了：旧分片清单作废，
        // 等新 playlist 登记再用，防预缓存拉旧线分片。
        if let existing = contexts[key],
           existing.upstream != upstream {
            hlsSegments.removeValue(forKey: key)
            hlsDurations.removeValue(forKey: key)
            hlsPreviewHeaderLines.removeValue(forKey: key)
        }
        contexts[key] = Context(key: key, identity: identity,
                                upstream: upstream, headers: headers,
                                isHLS: isHLS,
                                playlistProxyURL: playlistProxyURL,
                                limitBytes: limitBytes)
        contextOrder.removeAll { $0 == key }
        contextOrder.append(key)
        while contextOrder.count > 16 {
            let old = contextOrder.removeFirst()
            if old != currentKey { contexts.removeValue(forKey: old) }
        }
        currentKey = key
        lock.unlock()
        return key
    }

    func context(forKey key: String) -> Context? {
        lock.lock(); defer { lock.unlock() }
        return contexts[key]
    }

    /// 从代理地址解析集键（k 参数）。
    static func cacheKey(fromProxyURL urlString: String?) -> String? {
        guard let urlString,
              let components = URLComponents(string: urlString) else {
            return nil
        }
        return components.queryItems?.first { $0.name == "k" }?.value
    }

    /// 播放地址→集键：自家代理带 k 直接取；绕代理
    /// 直连（失败链直连档，spider 回环/远程原址）无 k，
    /// 按已登记上下文的上游原址精确匹配找回集键，
    /// 连续预缓存/缓存条/预览不因绕代理整条停摆
    /// （2026-12-20 夸克线绕代理后 kfalse 预缓存未启动、
    /// 网速恒 0）。无登记（从未套过代理）返回 nil。
    func resolvedKey(forPlaybackURL urlString: String?) -> String? {
        if let key = Self.cacheKey(fromProxyURL: urlString) {
            return key
        }
        guard let urlString, !urlString.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        return contextOrder.reversed().first {
            contexts[$0]?.upstream == urlString
        }
    }

    func noteHLSPlaylist(key: String, segmentUpstreams: [String],
                         durations: [Double] = [],
                         previewHeaderLines: [[String]] = []) {
        guard !segmentUpstreams.isEmpty else { return }
        lock.lock()
        hlsSegments[key] = segmentUpstreams
        if durations.count == segmentUpstreams.count {
            hlsDurations[key] = durations
        }
        if previewHeaderLines.count == segmentUpstreams.count {
            hlsPreviewHeaderLines[key] = previewHeaderLines
        }
        lock.unlock()
    }

    // MARK: - meta

    private func loadMeta(_ key: String) -> Meta? {
        // 持 feedCacheLock 读盘+入缓存：整集删除的
        // 索引摘除同锁排队，删后不会把旧 meta 重新
        // 缓存回来。meta 文件小，持锁读盘可忽略。
        feedCacheLock.lock()
        defer { feedCacheLock.unlock() }
        if let cached = metaCache[key] {
            touchFeedCacheOrder(&metaCacheOrder, key: key)
            return cached
        }
        let url = episodeDirectory(key).appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: url),
              let meta = try? JSONDecoder().decode(Meta.self, from: data)
        else { return nil }
        storeMetaLocked(key, meta)
        return meta
    }

    private func saveMeta(_ key: String, _ meta: Meta) {
        let dir = episodeDirectory(key)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: dir.appendingPathComponent("meta.json"),
                            options: .atomic)
        }
        feedCacheLock.lock()
        storeMetaLocked(key, meta)
        feedCacheLock.unlock()
    }

    /// 调用方须持 feedCacheLock。
    private func storeMetaLocked(_ key: String, _ meta: Meta) {
        metaCache[key] = meta
        touchFeedCacheOrder(&metaCacheOrder, key: key)
        while metaCacheOrder.count > Self.metaCacheCap {
            metaCache.removeValue(
                forKey: metaCacheOrder.removeFirst())
        }
    }

    /// 调用方须持 feedCacheLock。
    private func touchFeedCacheOrder(_ order: inout [String],
                                     key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    /// 整集删除/淘汰后摘内存索引（meta+块），防删后
    /// hasBlock/validate 还按旧索引喂数。
    private func dropFeedCache(key: String) {
        feedCacheLock.lock()
        metaCache.removeValue(forKey: key)
        metaCacheOrder.removeAll { $0 == key }
        blockIndex.removeValue(forKey: key)
        blockIndexOrder.removeAll { $0 == key }
        feedCacheLock.unlock()
    }

    private func dropAllFeedCache() {
        feedCacheLock.lock()
        metaCache.removeAll()
        metaCacheOrder.removeAll()
        blockIndex.removeAll()
        blockIndexOrder.removeAll()
        feedCacheLock.unlock()
    }

    private func touchMeta(_ key: String) {
        guard var meta = loadMeta(key) else { return }
        meta.lastAccess = Date().timeIntervalSince1970
        saveMeta(key, meta)
    }

    // MARK: - 校验（跨会话复用防串片）

    /// 探活结论分类（纯函数，2026-12-26 E7/E8 定性）：
    /// spider 回环地址在单连接被占/上游瞬时拒绝时回
    /// 非 206（400/401/403/429/5xx 等），旧版一律记
    /// 永久 uncacheableUpstream，同地址备机/首段/200MB/
    /// 正式经代理全被毒化（首段拉满备机挂不上、首段
    /// 0KB）。只有 200 且无 Content-Range 才是真不
    /// 支持 Range、记永久；其余非 206 与 206 无总长
    /// （Content-Range 缺失/总长不可解析）都按瞬时
    /// 失败记负缓存，过期自动重试探活。
    enum ProbeVerdict: Equatable {
        case cacheable(total: Int64)
        case permanentlyUncacheable
        case transientFailure
    }

    /// 探活瞬时失败负缓存时长：旧版 30 秒，spider
    /// 地址一过性拒绝要等满 30 秒才重试，首段/备机
    /// 窗口内等于判死；缩到 10 秒（探活本身封顶
    /// 8 秒，负缓存期内直转不堵连接，过期重试）。
    static let probeFailureNegativeTTLSeconds: TimeInterval = 10

    static func probeVerdict(statusCode: Int,
                             contentRange: String?) -> ProbeVerdict {
        if statusCode == 206,
           let contentRange,
           let tail = contentRange.split(separator: "/").last,
           let total = Int64(tail), total > 0 {
            return .cacheable(total: total)
        }
        let hasContentRange = contentRange.map {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        } ?? false
        if statusCode == 200, !hasContentRange {
            return .permanentlyUncacheable
        }
        return .transientFailure
    }

    /// 记探活瞬时失败负缓存（无响应与非 206 共用）：
    /// 同集同上游 TTL 内直转不重复探活，过期重试。
    private func recordProbeFailure(key: String, upstream: URL) {
        lock.lock()
        probeFailureUntil[key] = (
            upstream.absoluteString,
            Date().addingTimeInterval(
                Self.probeFailureNegativeTTLSeconds))
        lock.unlock()
    }

    /// 首次用某上游地址服务前探活：Range 取总长/ETag，
    /// 与已存 meta 比对，不一致整集作废重拉；仅上游回
    /// 200 且无 Content-Range（真不支持 Range）判永久
    /// 不可缓存，其余非 206/206 无总长记负缓存过期
    /// 重试，调用方 fail-open 原样转发。同上游已校验
    /// 过直接放行（不重复探活抢连接）。返回 meta
    /// （可缓存）或 nil（不可缓存/负缓存期内）。
    func validate(key: String, upstream: URL,
                  headers: [String: String]) async -> (total: Int64, contentType: String)? {
        lock.lock()
        let already = validatedUpstream[key] == upstream.absoluteString
        let uncacheable = uncacheableUpstream[key] == upstream.absoluteString
        lock.unlock()
        if uncacheable { return nil }
        // 集键已含源+剧+线+集+集地址+清晰度，meta 总长可
        // 跨上游地址复用：spider 地址每次解析 uuid/pst 都变，
        // 旧版按地址判已校验恒不命中、每集必探活，探活与
        // 正式播放/备机抢 spider 单连接超时 20 秒，预缓存
        // 恒 0MB、备机 load 被堵。块拉取仍逐块验 206/字节数，
        // 串片风险由集键+块校验兜底。
        if let meta = loadMeta(key), meta.total > 0 {
            lock.lock()
            validatedUpstream[key] = upstream.absoluteString
            lock.unlock()
            noteProbe("命中meta 总长\(meta.total / 1024 / 1024)MB 集键\(String(key.prefix(8)))")
            return (meta.total, meta.contentType)
        }
        _ = already
        // 片头总长优先于探活：预载 heads 兜底已拉到总长时
        // 不再探活抢 spider 单连接（旧版探活先行 8 秒超时
        // -1001 才查 headmeta，备机 load 被堵到 No response、
        // 续拉被跳过，百分比停 11%）。种子块一并切入。
        if let total = headMetaTotal(upstream: upstream), total > 0 {
            let identity = context(forKey: key)?.identity ?? key
            saveMeta(key, Meta(
                total: total, etag: nil,
                contentType: "application/octet-stream",
                lastAccess: Date().timeIntervalSince1970,
                identity: identity))
            seedHeadBlocks(key: key, upstream: upstream, total: total)
            lock.lock()
            validatedUpstream[key] = upstream.absoluteString
            probeFailureUntil.removeValue(forKey: key)
            lock.unlock()
            noteProbe("片头总长免探活 total=\(total / 1024 / 1024)MB 集键\(String(key.prefix(8)))")
            log("缓存用片头总长免探活 total=\(total / 1024 / 1024)MB")
            return (total, "application/octet-stream")
        }
        // 探活失败负缓存期内直接直转，不重复 8 秒探活。
        lock.lock()
        let negative = probeFailureUntil[key]
        lock.unlock()
        if let negative, negative.upstream == upstream.absoluteString,
           Date() < negative.until {
            noteProbe("负缓存直转 剩余\(Int(negative.until.timeIntervalSinceNow))s 集键\(String(key.prefix(8)))")
            return nil
        }
        var request = URLRequest(url: upstream)
        // 探活封顶 8 秒：旧版 20 秒与片头预拉再叠 20 秒，
        // 预载下一集 41 秒预拉 0KB 即此。
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        // 探活不用 bytes=0-0：部分网盘代理对 1 字节 Range
        // 挂起/拒答；拉首 1MB 顺带暖连接，Content-Range
        // 总长口径不变。
        request.setValue("bytes=0-1048575", forHTTPHeaderField: "Range")
        let probeStartedAt = Date()
        let probeResult = await RangeBlockFetcher.fetchDetailed(
            request: request, cap: 1024 * 1024, onChunk: nil)
        guard let http = probeResult.http else {
            // 探活失败先查片头预拉留下的 headmeta 总长：
            // 有总长即可按块拉取验 206，不因一次探活超时
            // 整集放弃缓存。
            if let total = headMetaTotal(upstream: upstream), total > 0 {
                let identity = context(forKey: key)?.identity ?? key
                saveMeta(key, Meta(
                    total: total, etag: nil,
                    contentType: "application/octet-stream",
                    lastAccess: Date().timeIntervalSince1970,
                    identity: identity))
                lock.lock()
                validatedUpstream[key] = upstream.absoluteString
                lock.unlock()
                log("缓存探活失败 用片头总长继续缓存 total=\(total / 1024 / 1024)MB")
                return (total, "application/octet-stream")
            }
            // 探活失败不判死刑（可能瞬时断网）：负缓存
            // 10 秒直转不重复探活堵连接，过期自动重试；
            // 正式转发由调用方 fail-open。
            recordProbeFailure(key: key, upstream: upstream)
            noteProbe("探活失败 error=\(probeResult.errorCode.map(String.init) ?? "无") 耗时\(Int(Date().timeIntervalSince(probeStartedAt) * 1000))ms 负缓存\(Int(Self.probeFailureNegativeTTLSeconds))s 集键\(String(key.prefix(8))) 上游\(AppDiagnosticStore.maskedURL(upstream.absoluteString))")
            log("缓存探活失败 本次直转不缓存 error=\(probeResult.errorCode.map(String.init) ?? "无") 耗时\(Int(Date().timeIntervalSince(probeStartedAt) * 1000))ms 负缓存\(Int(Self.probeFailureNegativeTTLSeconds))s")
            return nil
        }
        let contentRange = http.value(
            forHTTPHeaderField: "Content-Range")
        let total: Int64
        switch Self.probeVerdict(statusCode: http.statusCode,
                                 contentRange: contentRange) {
        case .cacheable(let value):
            total = value
        case .permanentlyUncacheable:
            lock.lock()
            uncacheableUpstream[key] = upstream.absoluteString
            lock.unlock()
            noteProbe("不支持Range(200无Content-Range) 永久不缓存 status=\(http.statusCode) 集键\(String(key.prefix(8)))")
            log("上游不支持Range(200无Content-Range) 永久不缓存直转 status=\(http.statusCode)")
            return nil
        case .transientFailure:
            // 非 206（spider 回环瞬时拒绝/单连接被占）
            // 或 206 无总长：不记永久，负缓存过期后
            // 同地址可重试探活自愈（E7/E8 毒化修复）。
            recordProbeFailure(key: key, upstream: upstream)
            noteProbe("探活瞬时失败 status=\(http.statusCode) 有Content-Range=\(contentRange != nil) 负缓存\(Int(Self.probeFailureNegativeTTLSeconds))s 集键\(String(key.prefix(8))) 上游\(AppDiagnosticStore.maskedURL(upstream.absoluteString))")
            log("缓存探活瞬时失败 本次直转不缓存 status=\(http.statusCode) 负缓存\(Int(Self.probeFailureNegativeTTLSeconds))s")
            return nil
        }
        let etag = http.value(forHTTPHeaderField: "ETag")
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
            ?? "application/octet-stream"
        if let old = loadMeta(key),
           old.total != total
            || (old.etag != nil && etag != nil && old.etag != etag) {
            // 同集键但文件已变（换源/换清晰度串片风险）：
            // 整集作废，绝不混喂旧块。
            log("缓存校验不一致 整集作废重拉 旧总长\(old.total) 新总长\(total)")
            purgeEpisodeFiles(key)
        }
        let identity = context(forKey: key)?.identity ?? key
        saveMeta(key, Meta(total: total, etag: etag,
                           contentType: contentType,
                           lastAccess: Date().timeIntervalSince1970,
                           identity: identity))
        seedHeadBlocks(key: key, upstream: upstream, total: total)
        lock.lock()
        validatedUpstream[key] = upstream.absoluteString
        probeFailureUntil.removeValue(forKey: key)
        lock.unlock()
        noteProbe("探活成功 total=\(total / 1024 / 1024)MB 耗时\(Int(Date().timeIntervalSince(probeStartedAt) * 1000))ms 集键\(String(key.prefix(8)))")
        return (total, contentType)
    }

    /// 片头预拉 headmeta 总长（探活失败兜底）。
    private func headMetaTotal(upstream: URL) -> Int64? {
        let headKey = PrebufferCacheService.cacheKey(
            for: upstream.absoluteString)
        let url = PrebufferCacheService.headsDirectory
            .appendingPathComponent(headKey + ".headmeta")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let total = (object["total"] as? NSNumber)?.int64Value,
              total > 0 else { return nil }
        return total
    }

    /// 预载片头（heads/*.head）按块切入稀疏缓存：详情预载/
    /// 预载下一集已拉的 8/16MB 不浪费，起播直接命中。
    private func seedHeadBlocks(key: String, upstream: URL, total: Int64) {
        let headKey = PrebufferCacheService.cacheKey(
            for: upstream.absoluteString)
        let headURL = PrebufferCacheService.headsDirectory
            .appendingPathComponent(headKey + ".head")
        guard let head = try? Data(contentsOf: headURL), !head.isEmpty
        else { return }
        var index: Int64 = 0
        while (index + 1) * Self.blockSize <= Int64(head.count),
              (index + 1) * Self.blockSize <= total {
            let start = Int(index * Self.blockSize)
            let slice = head.subdata(
                in: start..<(start + Int(Self.blockSize)))
            writeBlock(key: key, index: index, data: slice,
                       expected: Self.blockSize, countTowardLimit: false)
            index += 1
        }
    }

    // MARK: - 块读写

    func readBlockSlice(key: String, index: Int64,
                        offset: Int64, length: Int64) -> Data? {
        let url = blockURL(key, index)
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            let data = try handle.read(upToCount: Int(length))
            return (data?.count ?? 0) == Int(length) ? data : nil
        } catch {
            return nil
        }
    }

    /// 打开已落盘块供分片 pread 喂数：句柄打开后
    /// 滚动淘汰 unlink 不影响已打开文件，整块喂完
    /// 再关，不会喂到一半被删断流。调用方负责关。
    func openBlock(key: String, index: Int64) -> FileHandle? {
        try? FileHandle(forReadingFrom: blockURL(key, index))
    }

    /// 读块失败（索引与磁盘不一致）：摘掉该块索引，
    /// 后续 hasBlock 按未命中现拉，不反复撞坏条目。
    func noteBlockMissing(key: String, index: Int64) {
        feedCacheLock.lock()
        blockIndex[key]?.removeValue(forKey: index)
        feedCacheLock.unlock()
    }

    func hasBlock(key: String, index: Int64, expected: Int64) -> Bool {
        feedCacheLock.lock()
        if blockIndex[key] == nil {
            // 首次扫目录建索引：持锁扫+存，扫描期间
            // 写块/删块的索引更新排队在锁后补记，
            // 不漏不重。目录不存在=空索引（新集）。
            var scanned: [Int64: Int64] = [:]
            let dir = episodeDirectory(key)
            let items = (try? FileManager.default
                .contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.fileSizeKey]))
                ?? []
            for item in items {
                guard let block = Self.blockIndex(
                    fromFileName: item.lastPathComponent)
                else { continue }
                let size = Int64((try? item.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize ?? -1)
                if size >= 0 { scanned[block] = size }
            }
            blockIndex[key] = scanned
            touchFeedCacheOrder(&blockIndexOrder, key: key)
            while blockIndexOrder.count > Self.blockIndexCap {
                blockIndex.removeValue(
                    forKey: blockIndexOrder.removeFirst())
            }
        } else {
            touchFeedCacheOrder(&blockIndexOrder, key: key)
        }
        let size = blockIndex[key]?[index] ?? -1
        feedCacheLock.unlock()
        return size == expected
    }

    @discardableResult
    func writeBlock(key: String, index: Int64, data: Data,
                    expected: Int64, countTowardLimit: Bool = true) -> Bool {
        guard Int64(data.count) == expected else { return false }
        if hasBlock(key: key, index: index, expected: expected) {
            removePartialBlock(key: key, index: index)
            return true
        }
        if countTowardLimit, !canWrite(bytes: Int64(data.count), key: key) {
            return false
        }
        let dir = episodeDirectory(key)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent("block-\(index).tmp")
        let dst = blockURL(key, index)
        do {
            // 直写 tmp 再 move：.atomic 会再套一层临时文件
            // 写+rename，播放期每 4MB 一次纯多余 IO。
            try? FileManager.default.removeItem(at: tmp)
            FileManager.default.createFile(atPath: tmp.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tmp)
            try handle.write(contentsOf: data)
            try handle.close()
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        // 索引已加载才补记：未加载时只记这一块会
        // 造出残缺索引、把已落盘块误判未命中。
        feedCacheLock.lock()
        if blockIndex[key] != nil {
            blockIndex[key]?[index] = Int64(data.count)
        }
        feedCacheLock.unlock()
        lock.lock()
        if approxTotalBytes >= 0 { approxTotalBytes += Int64(data.count) }
        lock.unlock()
        removePartialBlock(key: key, index: index)
        return true
    }

    func noteHit(bytes: Int64) {
        lock.lock(); hitBytes += bytes; lock.unlock()
    }

    func noteMiss(bytes: Int64) {
        lock.lock(); missBytes += bytes; lock.unlock()
    }

    private var demandMissLogAt = Date.distantPast

    /// 预载让路取消日志去重状态（签名→上次日志时刻
    /// +抑制条数）：同块 0 字节被领先见底/正式未命
    /// 中反复真停时，取消日志十几条刷屏把真因冲掉
    /// （项5b）。同签名 10 秒一条，下一条附抑制数。
    private var yieldLogState: [String: (at: Date, suppressed: Int)] = [:]

    /// 让路日志是否到期（纯函数）：无记录/满间隔才记。
    static func yieldLogDue(lastLogAt: Date?, now: Date,
                            interval: TimeInterval = 10) -> Bool {
        guard let lastLogAt else { return true }
        return now.timeIntervalSince(lastLogAt) >= interval
    }

    /// 同块 0 字节连取消退避（纯函数）：第一次取消
    /// 多半是正式真需要上游，短退避 2 秒；连取消
    /// 说明健康门与真停口径打架（预缓存已完成豁免
    /// 让路、领先见底每 tick 真停），逐级拉长到
    /// 30 秒封顶，不再刚重启就被掐、0 字节空转。
    /// 退避中正式恢复健康/切集提升即提前结束
    /// （preloadCancelBackoffShouldEnd），不拖预载。
    static func preloadYieldCancelBackoff(
        consecutiveZeroByteCancels: Int) -> TimeInterval {
        switch consecutiveZeroByteCancels {
        case ..<1: return 0
        case 1: return 2
        case 2: return 5
        case 3: return 10
        case 4: return 20
        default: return 30
        }
    }

    /// 让路取消/暂停日志节流：同签名 10 秒一条，
    /// 抑制条数附在下一条尾部，诊断仍可对账次数。
    func logYieldThrottled(signature: String, message: String) {
        lock.lock()
        let now = Date()
        // 签名含集键+块号，长会话防无界增长：
        // 满 256 条整表清，至多多记一条日志。
        if yieldLogState[signature] == nil,
           yieldLogState.count >= 256 {
            yieldLogState.removeAll()
        }
        let state = yieldLogState[signature]
        guard Self.yieldLogDue(lastLogAt: state?.at, now: now) else {
            yieldLogState[signature] = (
                at: state?.at ?? now,
                suppressed: (state?.suppressed ?? 0) + 1)
            lock.unlock()
            return
        }
        let suppressed = state?.suppressed ?? 0
        yieldLogState[signature] = (at: now, suppressed: 0)
        lock.unlock()
        log(message + (suppressed > 0
            ? "（同类让路日志节流抑制\(suppressed)条）" : ""))
    }

    /// 同块退避提前结束判定：已切集提升为正式目标、
    /// 正式已暂停、或正式领先恢复 >=8 秒且不卡顿
    /// 时不再等退避，预载立即续拉。
    private func preloadCancelBackoffShouldEnd(key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if key == promotedPreloadKey { return true }
        guard prefetchPlaying else { return true }
        return !playbackStruggling
            && (playbackBufferAheadSeconds ?? 0) >= 8
    }

    /// 未命中是否武装独占窗口：三条件全满足才独占
    /// 让路（停远端预缓存+派发排到窗后+1 路
    /// 256KB/s）：
    /// 1. 真洞：未命中整块在连续前沿内。旧版前沿后
    ///    +2 块容差，正式读点贴着前沿时（起播预缓存
    ///    刚从片头起拉、播放点就在前沿边）把「前沿
    ///    没追上」误判成洞，独占窗每 10 秒被新未
    ///    命中刷新、预缓存派发排到窗后，前沿永远追
    ///    不上自锁（2026-12-21 16:15 诊断：第 4 集
    ///    前沿 5%→6% 正式未命中块 50/53/56 连环
    ///    独占、领先 20-27 秒预缓存仍 1 路让路，
    ///    本轮均速 3.9MB/s 拉不上去）。
    /// 2. 贴近正式需求：未命中在播放点到缓冲位附近
    ///    （±1% 容差）。scrub 关键帧爬帧/引擎探索引
    ///    的探索远读落在已跳过区间的洞里，离播放点
    ///    很远，武装独占只会反复掐停预缓存（同诊断
    ///    第 3 集拖动后块 665/617/585/490… 递减远
    ///    读连环独占，前沿 86%→94% 爬了两分钟）。
    ///    但播放点是时间分数、未命中是字节分数，变
    ///    码率下两者可差 8 个百分点以上（2026-12-22
    ///    百度长集：时间约 80%、未命中字节 72-73%、
    ///    前沿 94%，±1% 窗把真洞挡在窗外，领先掉
    ///    0 四次卡顿独占/洞填永不武装）。正式不健
    ///    康（真卡顿或领先 <8 秒）时下界放宽到播放
    ///    点 -15%：真洞条件仍挡前沿前方现拉，15%
    ///    下界挡几十个百分点的探索远读；领先健康
    ///    时仍 ±1%，不误掐预缓存。
    /// 3. 正式不健康：真卡顿、领先未知或领先 <8
    ///    墙钟秒。领先健康时正式块单飞现拉、预缓存
    ///    全速追赶填洞即可，停预缓存反而让洞留得
    ///    更久；领先真被吃掉跌破 8 秒后下一次未命
    ///    中自然武装，自纠正。
    /// 播放点未知（无轮询申报）时退回旧口径只看真
    /// 洞，防漏让路饿死正式。
    static func demandMissArmsExclusiveHold(
        missIndex: Int64, total: Int64, frontier: Double,
        playheadFraction: Double? = nil,
        bufferAheadFraction: Double? = nil,
        aheadSeconds: Double? = nil,
        struggling: Bool = false,
        mediaLeadSeconds: Double? = nil,
        takeoverRampActive: Bool = false
    ) -> Bool {
        guard total > 0 else { return false }
        let missEnd = Double((missIndex + 1) * blockSize)
        guard missEnd <= frontier * Double(total)
        else { return false }
        guard let playheadFraction else { return true }
        let missFraction = Double(missIndex * blockSize)
            / Double(total)
        let demandUpper = playheadFraction
            + max(bufferAheadFraction ?? 0, 0) + 0.01
        // 不健康时下界放宽 -15% 吃时间/字节分数错位
        // （见上）；健康时保持 -1% 防探索远读误武装。
        // 领先未知同条件 3 算不健康，一并放宽。
        // 接管爬坡期下界全放（2026-12-23）：接管后
        // demand 块 1 类文件头/demux 回读洞离播放点
        // 几十个百分点、领先 34 媒体秒判健康，旧窗
        // 把它挡在独占外，预缓存 4 路全速与它抢同一
        // 上游、引擎等头块卡住而缓冲领先虚高。爬坡
        // 期只有接管后几十秒，真洞未命中一律独占真
        // 停+洞填，探索远读误掐的代价也只限这段。
        let unhealthy = struggling
            || (aheadSeconds.map { $0 < 8 } ?? true)
        let demandLower = takeoverRampActive
            ? 0
            : playheadFraction
                - (unhealthy ? 0.15 : 0.01)
        guard missFraction >= demandLower,
              missFraction <= demandUpper
        else { return false }
        if struggling || takeoverRampActive {
            return true
        }
        guard let aheadSeconds else { return true }
        if aheadSeconds < 8 { return true }
        // 媒体领先 <60 秒近洞也独占（2026-12-23）：
        // 领先大判健康全速、但洞就在需求窗内时，
        // demand 块与预缓存多路抢单连接，等领先跌
        // 破 8 墙钟秒才武装缓冲已见底、在途 4MB
        // 块排空还要数秒。真洞+需求窗两条件仍挡
        // 前沿前方现拉与探索远读，自锁口径不变。
        if let mediaLeadSeconds,
           mediaLeadSeconds
               < takeoverRampFullSpeedMediaLeadSeconds {
            return true
        }
        return false
    }

    /// 正式播放 demand 未命中（诊断 10 秒节流）：
    /// 块字节位置 vs 预缓存前沿，区分区间有洞与
    /// 前沿未追上；独占让路只对前者武装（见上）。
    /// 预载让路保持时长：洞内未命中独占窗 10 秒；
    /// 前沿前方未命中（片尾段/拖动远跳，正式正在
    /// 现拉未缓存块）只短停预载 3 秒，未命中持续
    /// 刷新即持续让路，孤立探索远读不长期堵百分比。
    static func preloadMissHoldSeconds(
        armsExclusive: Bool) -> TimeInterval {
        armsExclusive ? 10 : 3
    }

    /// 正式 miss 是否真停下一集在途块：只独占洞、
    /// 真卡顿或 lead 见底（墙钟<4）才取消整块；
    /// lead 健康的非独占 miss 只短停后续派发，在途
    /// 块拉完落盘。旧版每次 miss 都取消，首段块
    /// 反复拉一半被掐、重建连接重拉前缀浪费上游
    /// （2026-12-23 19:43 块47两次被取消）。
    static func demandMissCancelsPreloadFlight(
        armsExclusive: Bool, struggling: Bool,
        aheadSeconds: Double?) -> Bool {
        if armsExclusive || struggling { return true }
        guard let aheadSeconds else { return true }
        return aheadSeconds < 4
    }

    /// 未命中是否让预载让路（真停在途块+短停保持）：
    /// 与独占窗同口径区分正式需求与探索远读。旧版
    /// 正式集任何未命中都真停预载，scrub 关键帧爬
    /// 帧每约 5-10 秒一次远读（离播放点几十个百分
    /// 点）连环取消预载块、续拉反复暂停重拉，50MB
    /// 不限速仍拉 36-45 秒（2026-12-21 17:54 诊断
    /// 块 537/525/800/514… 非独占连环真停）。
    /// 让路条件：真卡顿、领先未知、领先 <8 墙钟秒
    /// （正式不健康，任何未命中都是信号），或未命
    /// 中贴近正式需求窗（播放点到缓冲位 ±1%，含片
    /// 尾段前沿前方现拉，领先虚高也要让）。播放点
    /// 未知退回旧口径让路，防漏让路饿死正式。
    static func demandMissYieldsPreload(
        missIndex: Int64, total: Int64,
        playheadFraction: Double? = nil,
        bufferAheadFraction: Double? = nil,
        aheadSeconds: Double? = nil,
        struggling: Bool = false
    ) -> Bool {
        if struggling { return true }
        guard let aheadSeconds else { return true }
        if aheadSeconds < 8 { return true }
        guard total > 0, let playheadFraction else {
            return true
        }
        let missFraction = Double(missIndex * blockSize)
            / Double(total)
        let demandUpper = playheadFraction
            + max(bufferAheadFraction ?? 0, 0) + 0.01
        return missFraction >= playheadFraction - 0.01
            && missFraction <= demandUpper
    }

    func noteDemandMiss(key: String, index: Int64, total: Int64) {
        // 落点校准跳读判据（锁外查，防与
        // feedCacheLock 嵌套）：demand 前一块已
        // 缓存=缓冲前沿推进到此（锚点段盖住落点
        // 后备机/正式向前缓冲的首个未命中在前沿，
        // 不是落点，校准会把锚点推过真实落点）；
        // 前一块未缓存=引擎跳读到此块（seek 落点
        // 或文件头/尾索引探针），再由校准窗与头
        // 探针排除区分。调用方刚 hasBlock(index)
        // 建过索引，此查只是字典命中。
        let previousBlockCached = index > 0 && total > 0
            && hasBlock(
                key: key, index: index - 1,
                expected: min(
                    Self.blockSize,
                    total - (index - 1) * Self.blockSize))
        lock.lock()
        let frontier = continuousFrontier
        let formalKey = prefetchKey ?? lastPrefetchKey
            ?? lastPrefetchRequest.flatMap {
                Self.cacheKey(fromProxyURL: $0.proxyURL)
            }
        // 正式集未命中分两档：洞内未命中武装独占窗
        // （停远端预缓存+洞填）；前沿前方未命中不武装
        // 独占（防预缓存自锁），但预载是第三优先级，
        // 停它不挡前沿追赶——旧版前沿前方未命中完全
        // 不停预载，片尾段正式现拉与预载续拉 4MB/s
        // 抢同一 spider/网盘上游，领先虚高（缓冲位
        // 在洞后）让路门也看不见，拉预载就卡
        // （2026-12-21 13:26 诊断片尾未命中 95.6%/
        // 97.9%、领先 41.7 秒预载照拉）。
        // promoted 集含入正式口径（2026-12-23）：旧版
        // 排除提升集，切集提升后整集 demand 未命中永
        // 不武装独占/洞填、预载也不让路。提升集就是
        // 正式播放，它的未命中更该独占；停预载侧
        // cancelPreloadOwnedFlights 已自排除提升集在
        // 途块，不会误停本集续拉。
        let isFormalMiss = prefetchPlaying && formalKey == key
        // 缓冲位分数：领先墙钟秒×倍速=媒体秒领先，
        // 除时长得分数；时长未知时 nil，需求窗只剩
        // 播放点+1% 容差。
        let bufferAheadFraction: Double? =
            if let ahead = playbackBufferAheadSeconds,
               prefetchDurationSeconds > 0 {
                ahead * max(playbackRate, 0.25)
                    / prefetchDurationSeconds
            } else { nil }
        let mediaLead = Self.mediaLeadSeconds(
            aheadWallSeconds: playbackBufferAheadSeconds,
            rate: playbackRate)
        let rampActive = Self.takeoverRampActive(
            startedAt: takeoverRampKey == key
                ? takeoverRampStartedAt : nil,
            now: Date(), mediaLeadSeconds: mediaLead)
        let armsExclusive = isFormalMiss
            && Self.demandMissArmsExclusiveHold(
                missIndex: index, total: total,
                frontier: frontier,
                playheadFraction: lastPrefetchRequest?.fraction,
                bufferAheadFraction: bufferAheadFraction,
                aheadSeconds: playbackBufferAheadSeconds,
                struggling: playbackStruggling,
                mediaLeadSeconds: mediaLead,
                takeoverRampActive: rampActive)
        // 预载让路只认正式需求/不健康未命中，探索
        // 远读不真停预载（见 demandMissYieldsPreload）。
        let yieldsPreload = isFormalMiss
            && (armsExclusive || Self.demandMissYieldsPreload(
                missIndex: index, total: total,
                playheadFraction: lastPrefetchRequest?.fraction,
                bufferAheadFraction: bufferAheadFraction,
                aheadSeconds: playbackBufferAheadSeconds,
                struggling: playbackStruggling))
        if yieldsPreload {
            lastDemandMissAt = Date()
            preloadMissHoldUntil = Date().addingTimeInterval(
                Self.preloadMissHoldSeconds(
                    armsExclusive: armsExclusive))
            preloadYielding = true
        }
        // 备机 demand 未命中（项3）：备机经代理 load
        // 在片头落点等处未命中时，宿主续拉 4 路不限
        // 速正抢同一 spider 单连接，备机块排队到
        // No response 回退直连。备机需求优先于同集
        // 续拉：真停同集预载块（未命中同块除外，
        // demand 随后单飞加入该块不白取消）并短
        // 保持让路 3 秒，备机缓冲完未命中停了续拉
        // 自行恢复。已切集提升的集是正式播放，
        // 不走此路（cancel 侧同样排除提升集）。
        let isPreloadTargetMiss = formalKey != key
            && key != promotedPreloadKey
        if isPreloadTargetMiss {
            preloadMissHoldUntil = max(
                preloadMissHoldUntil,
                Date().addingTimeInterval(3))
            preloadYielding = true
        }
        if armsExclusive {
            demandMissHoldUntil = Date().addingTimeInterval(10)
            // 预缓存派发节拍排到独占窗口后，防真停
            // 远端块后调度器立刻补位 4 路抢正式块。
            throttleVirtualFinish = max(
                throttleVirtualFinish, demandMissHoldUntil)
        }
        let shouldLog = Date().timeIntervalSince(
            demandMissLogAt) >= 10
        if shouldLog { demandMissLogAt = Date() }
        // 同集记正式集口径 formalKey==key：旧口径
        // prefetchKey==key 在预缓存任务结束置 nil 后
        // 恒 false，误导定性成集键不匹配（2026-12-22
        // 百度洞诊断）。另记播放点时间分数与未命中
        // 字节分数差，变码率错位一眼可见。
        let isFormalKey = formalKey == key
        let playheadFraction = lastPrefetchRequest?.fraction
        lastDemandMiss = (key, index, Date())
        // demand 块号回喂校准落点估偏（2026-12-23
        // 项3，校准门收紧见
        // shouldCalibratePreloadAnchor）：备机跳读
        // 落点/接管后正式贴近估落点的 demand miss
        // 块即实际落点附近（ep7 估 113 实 105），
        // 记为校准落点，下一轮首段/续拉计划退 8
        // 起拉不再偏。旧 ±64 窗把备机 load 文件头
        // moov/索引探针（估 51 demand 块 1 偏 -50）
        // 误校成落点、锚点退回文件头污染整轮。
        // 接管后正式口径含 promoted 集：旧
        // isFormalMiss 排除 promoted，切集提升后
        // 正式 demand 永不校准，现单独判正式集。
        let isFormalDemandMiss = prefetchPlaying
            && formalKey == key
        var calibrationNote: String?
        if let estimated = preloadAnchorEstimates[key],
           Self.shouldCalibratePreloadAnchor(
               index: index, estimated: estimated,
               alreadyCalibrated:
                   preloadAnchorCalibrated[key] != nil,
               isStandbyTargetMiss: isPreloadTargetMiss,
               isFormalDemandMiss: isFormalDemandMiss,
               previousBlockCached: previousBlockCached) {
            preloadAnchorCalibrated[key] = index
            calibrationNote = "落点校准 估块\(estimated) "
                + "demand块\(index) 估偏\(index - estimated)块 "
                + "来源\(isFormalDemandMiss ? "正式" : "备机")跳读 "
                + "下一轮锚点退8从块\(max(index - Self.preloadAnchorBackoffBlocks, 0))起拉"
        } else if preloadAnchorCalibrated[key] == nil,
                  let estimated = preloadAnchorEstimates[key],
                  index <= 2,
                  estimated - index
                      > Self.preloadAnchorBackoffBlocks,
                  isPreloadTargetMiss || isFormalDemandMiss {
            // 头探针拒绝留痕（真机判读校准门是否
            // 生效）：只记文件头探针这一低频情形，
            // 窗外/前沿推进拒绝不刷日志。
            calibrationNote = "落点校准拒绝 头探针 "
                + "估块\(estimated) demand块\(index) "
                + "估偏\(index - estimated)块 不校准"
        }
        lock.unlock()
        if let calibrationNote { log(calibrationNote) }
        if isPreloadTargetMiss {
            let stopped = cancelPreloadOwnedFlights(
                onlyKey: key, excludingIndex: index)
            if stopped > 0 {
                logYieldThrottled(
                    signature: "standbyDemandMissYield",
                    message: "备机未命中 宿主续拉让路真停\(stopped)块 块\(index)")
            }
        }
        if yieldsPreload, !armsExclusive,
           Self.demandMissCancelsPreloadFlight(
               armsExclusive: armsExclusive,
               struggling: playbackStruggling,
               aheadSeconds: playbackBufferAheadSeconds) {
            let stopped = cancelPreloadOwnedFlights()
            if stopped > 0 {
                logYieldThrottled(
                    signature: "demandMissNonExclusiveYield",
                    message: "正式未命中 非独占 预载让路真停\(stopped)块 块\(index)")
            }
        }
        if armsExclusive {
            // 正式需求独占窗口：不等领先跌破阈值/卡顿
            // 上报，真停预载、旧洞填与远端预缓存块，只
            // 留正式块及紧邻 2 块。旧版只停预载，洞填
            // 6 块与预缓存 4 路仍和当前正式块并行抢同一
            // spider/网盘上游（2026-12-20 20:01 诊断
            // 前沿 94-100% 仍连续未命中/花瓣）。
            // 连续缺段：新未命中落在洞填目标段内不
            // 取消旧洞填，延长目标到未命中+4 让它跑
            // 在播放点前方；段外未命中才取消重排。
            // 旧版每块未命中都取消重排+等 2 秒安静，
            // 连续缺段逐块未命中时洞填一块都填不出
            // （2026-12-22 百度块 613→622）。
            let extended = extendHoleFillIfNeeded(
                key: key, missIndex: index)
            if !extended { cancelHoleFill() }
            let stopped = cancelPreloadOwnedFlights()
            let farStopped = cancelFarPrefetchFlights(
                formalKey: key, missIndex: index)
            if stopped > 0 || farStopped > 0 {
                logYieldThrottled(
                    signature: "demandMissExclusiveYield",
                    message: "正式未命中 独占上游 预载真停\(stopped)块"
                        + " 预缓存真停\(farStopped)块 块\(index)"
                        + " 媒体领先\(mediaLead.map { String(Int($0)) } ?? "未知")s"
                        + " 接管爬坡\(rampActive)")
            }
            if !extended {
                startHoleFillIfNeeded(key: key, missIndex: index,
                                      total: total, frontier: frontier)
            }
        }
        guard shouldLog else { return }
        let percent = total > 0
            ? Double(index * Self.blockSize) / Double(total) * 100 : 0
        let playheadText = playheadFraction.map {
            String(format: "%.1f", $0 * 100) + "%"
        } ?? "未知"
        let gapText = playheadFraction.map {
            String(format: "%.1f", $0 * 100 - percent)
        } ?? "未知"
        log("正式播放未命中块 块\(index) 字节位置"
            + "\(String(format: "%.1f", percent))% 预缓存前沿"
            + "\(Int(frontier * 100))% 同集\(isFormalKey)"
            + " 播放点时间\(playheadText) 时间字节差\(gapText)个百分点"
            + " 独占\(armsExclusive) 预载让路\(yieldsPreload)")
    }

    /// 探索远读延后上限：20:35 诊断延后 6 秒
    /// 后探索照样拉块，每约 8 秒一块抢限速后
    /// 的百度上游，首段 118 秒无一整块落盘。
    /// 延后到预载优先期结束或封顶 30 秒；期间
    /// 每 0.5 秒复判，领先跌破/卡顿/落点进需
    /// 求窗（真 seek）立即放行。
    static let explorationDeferCapSeconds: TimeInterval = 30

    /// 探索远读延后：预载优先期（下一集首段/
    /// 续拉在途）正式健康时，scrub 关键帧爬帧的
    /// 远端未命中先等给预载让上游。
    /// 2026-12-21 20:00 诊断第 3 集：预载触发后
    /// 解析约 18 秒，首段 5 块并行 76 秒无一
    /// 落盘（0KB 切集），期间正式探索远读每约
    /// 10 秒拉一块抢同一百度上游；退出后详情
    /// 预载立刻拉到 8MB，竞争是主因。20:35
    /// 第 4 集延后 6 秒仍 0KB（见上）。贴近正式
    /// 需求/领先不足/卡顿的未命中不延后。
    func waitExplorationMissForPreload(
        key: String, index: Int64, total: Int64) async {
        var waited: TimeInterval = 0
        var logged = false
        while waited < Self.explorationDeferCapSeconds,
              !Task.isCancelled {
            lock.lock()
            let formalKey = prefetchKey ?? lastPrefetchKey
                ?? lastPrefetchRequest.flatMap {
                    Self.cacheKey(fromProxyURL: $0.proxyURL)
                }
            let bufferAheadFraction: Double? =
                if let ahead = playbackBufferAheadSeconds,
                   prefetchDurationSeconds > 0 {
                    ahead * max(playbackRate, 0.25)
                        / prefetchDurationSeconds
                } else { nil }
            let shouldWait = preloadPriorityCount > 0
                && prefetchPlaying && formalKey == key
                && key != promotedPreloadKey
                && !Self.demandMissYieldsPreload(
                    missIndex: index, total: total,
                    playheadFraction:
                        lastPrefetchRequest?.fraction,
                    bufferAheadFraction: bufferAheadFraction,
                    aheadSeconds: playbackBufferAheadSeconds,
                    struggling: playbackStruggling)
            lock.unlock()
            guard shouldWait else { break }
            if !logged {
                logged = true
                log("探索远读延后让预载 块\(index)")
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            waited += 0.5
        }
        if logged, waited >= 6 {
            log("探索远读延后结束 块\(index) "
                + "等了\(Int(waited))s")
        }
    }

    /// 洞填目标延长（纯函数）：新未命中落在当前
    /// 目标段内（missIndex <= currentEnd）时延长到
    /// missIndex+4 跑在播放点前方；段外返回 nil，
    /// 调用方取消旧洞填重排。连续缺段逐块未命中
    /// 时旧版每块取消重排，洞填一块都填不出
    /// （2026-12-22 百度块 613→622、领先掉 0）。
    static func holeFillExtendedEnd(currentEnd: Int64,
                                    segmentStart: Int64,
                                    missIndex: Int64) -> Int64? {
        // 下界防向后 seek/段后方探索远读误判段内：
        // 未命中远低于段起点时旧洞填与新播放点无关，
        // 必须取消重排，不能保住旧段继续填。
        guard missIndex >= segmentStart,
              missIndex <= currentEnd else { return nil }
        return max(currentEnd, missIndex + 4)
    }

    /// 新未命中尝试延长在途洞填：同集且落在目标
    /// 段内才延长，返回是否已延长（已延长则调用
    /// 方不取消、不重排）。与洞填任务完成清理同
    /// 持 lock 原子判定：延长先到则任务完成前复查
    /// 续填，清理先到则状态已空、返回 false 走重
    /// 排，不丢延长。
    private func extendHoleFillIfNeeded(key: String,
                                        missIndex: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard holeFillToken != nil, holeFillKey == key,
              let end = holeFillEndIndex,
              let start = holeFillStartIndex,
              let extended = Self.holeFillExtendedEnd(
                currentEnd: end, segmentStart: start,
                missIndex: missIndex)
        else { return false }
        holeFillEndIndex = extended
        return true
    }

    /// 洞填排队：正式未命中且前沿已越过未命中点
    /// （区间有洞/淘汰散块）时，等当前正式块落盘
    /// 后单路补紧邻 2 块；连续缺段新未命中落在目
    /// 标段内时延长到未命中+4（见上），洞填动态
    /// 读目标段续填。旧版等 2 秒无新未命中才开填，
    /// 连续缺段每块未命中都重置安静期，洞填永远
    /// 等不到开填；改只等首个未命中块落盘（正式
    /// 已在推进），同块单飞合并、填的都是正式马
    /// 上要播的块。封顶 15 秒防正式块失败时洞填
    /// 永久挂起占位。
    private func startHoleFillIfNeeded(key: String,
                                       missIndex: Int64,
                                       total: Int64,
                                       frontier: Double) {
        guard total > 0,
              frontier * Double(total)
                > Double((missIndex + 1) * Self.blockSize)
        else { return }
        lock.lock()
        // token 非空即已有洞填在排队/在途（task 赋值
        // 在建任务后，只看 task 会漏并发重排双任务）。
        guard holeFillToken == nil else { lock.unlock(); return }
        holeFillKey = key
        holeFillStartIndex = missIndex
        holeFillEndIndex = missIndex + 2
        let token = UUID()
        holeFillToken = token
        lock.unlock()
        guard let ctx = context(forKey: key), !ctx.isHLS,
              let upstream = URL(string: ctx.upstream) else {
            lock.lock()
            if holeFillToken == token {
                holeFillKey = nil; holeFillToken = nil
                holeFillEndIndex = nil
                holeFillStartIndex = nil
            }
            lock.unlock()
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            let missExpected = min(
                Self.blockSize,
                total - missIndex * Self.blockSize)
            let deadline = Date().addingTimeInterval(15)
            while !Task.isCancelled, Date() < deadline {
                if hasBlock(key: key, index: missIndex,
                            expected: missExpected) {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            var filled = 0
            var index = missIndex + 1
            // 外层复查：填到目标段尾与清理之间若有段
            // 内未命中延长目标（extend 持 lock 更新
            // end），清理前复查 end>=index 则续填，
            // 延长不丢；清理先持 lock 则 extend 看到
            // 空状态返回 false、调用方重排。
            var resumeFill = true
            while resumeFill, !Task.isCancelled {
                resumeFill = false
                while !Task.isCancelled {
                // 动态读目标段：段内新未命中已延长到
                // 未命中+4，续填到新目标；读不到（已
                // 被取消清理）或越过目标即收尾复查。
                lock.lock()
                let end = holeFillToken == token
                    ? holeFillEndIndex : nil
                lock.unlock()
                guard let end, index <= end else { break }
                let expected = min(Self.blockSize,
                                   total - index * Self.blockSize)
                guard expected > 0 else { break }
                if hasBlock(key: key, index: index,
                            expected: expected) {
                    index += 1
                    continue
                }
                // 不标 preloadOwned：洞填是正式马上要
                // 播的块，卡顿/领先见底的预载真停若连
                // 它一起停，连续缺段永远填不出（旧版
                // 标了，每次未命中真停先杀洞填在途块）。
                // 段外新未命中/切集/删集经 cancelHoleFill
                // 取消本任务并真停在途洞填块（holeFillOwned
                // 标记，无正式等待者才杀）；同块单飞合并。
                let (outcome, _) = await fetchBlock(
                    key: key, index: index, expected: expected,
                    upstream: upstream, headers: ctx.headers,
                    holeFillOwned: true)
                if Int64(outcome.data.count) == expected {
                    filled += 1
                }
                    index += 1
                }
                lock.lock()
                if holeFillToken == token,
                   let end = holeFillEndIndex, end >= index,
                   index * Self.blockSize < total,
                   !Task.isCancelled {
                    resumeFill = true
                    lock.unlock()
                    continue
                }
                if holeFillToken == token {
                    holeFillTask = nil
                    holeFillKey = nil
                    holeFillToken = nil
                    holeFillEndIndex = nil
                    holeFillStartIndex = nil
                }
                lock.unlock()
            }
            if filled > 0 {
                log("洞填优先完成 块\(missIndex)后补\(filled)块")
            }
        }
        lock.lock()
        if holeFillToken == token, holeFillKey == key {
            holeFillTask = task
        } else {
            // 排队期间已被取消/换段：任务自查 token
            // 读不到目标段会直接收尾，这里再取消兜底。
            task.cancel()
        }
        lock.unlock()
    }

    /// 预载续拉是否应让路正式播放：正式卡顿或领先
    /// <4 墙钟秒且预载的不是正在播的集。下一集预载
    /// 改 frontier 到片尾触发后仍与正式 demand miss
    /// 抢同一 spider/网盘上游（ep5 备机起后 1 秒卡顿
    /// 领先 0.2s），续拉 180MB 不让路会把领先压死。
    /// 预载让路迟滞状态：领先跌破 12 墙钟秒进入让路，
    /// 回到 15 秒才恢复全速，防阈值附近反复启停突发。
    private var preloadYielding = false
    /// 正式 demand 未命中让路保持期：健康门只看领先，
    /// 洞内未命中时领先还高、预载不让路，正式块与
    /// 预载续拉抢同一上游饿死（50MB 仍卡花瓣，
    /// 2026-12-20 17:24 诊断领先 21.5s 触发预载、
    /// 洞内 miss 后卡顿领先 2.6s）。正式集一未命中
    /// 立即真停预载在途块并保持让路 10 秒（每次
    /// 未命中刷新），未命中停了才恢复续拉。
    private var demandMissHoldUntil = Date.distantPast
    /// 预载专用未命中让路保持期（前沿前方未命中只
    /// 停预载、不进 demandMissHoldUntil，防预缓存
    /// 派发被排到窗口后自锁）。
    private var preloadMissHoldUntil = Date.distantPast
    private var lastDemandMissAt = Date.distantPast

    /// 正式是否真卡顿（首段让路封顶判定：卡顿中
    /// 不适用 5 秒短让路硬推）。
    var formalStruggling: Bool {
        lock.lock(); defer { lock.unlock() }
        return (lastReportedPlaying ?? prefetchPlaying)
            && playbackStruggling
    }
    /// 洞填优先任务（正式未命中后方缺块单路串行填，
    /// 替代预载占用的上游做正式马上要用的活）。
    private var holeFillTask: Task<Void, Never>?
    private var holeFillKey: String?
    private var holeFillToken: UUID?
    /// 洞填目标段尾（含）：首排未命中+2，段内新
    /// 未命中延长到未命中+4，任务动态读续填。
    private var holeFillEndIndex: Int64?
    /// 洞填段起点（首个未命中块）：延长下界。
    private var holeFillStartIndex: Int64?

    /// 已切集提升为正式目标的预载集键：用户切到该集
    /// 后它就是正式播放，不再让路/被卡顿真停。旧版
    /// 切集等待在途复用时预载仍按下一集口径让路
    /// （正式集还是上一集、卡顿即暂停+取消在途块），
    /// 首段被断块/让路拖住时等待无上限，切第6集
    /// 解析占位 20 秒未出画（2026-12-20 14:17 诊断：
    /// 预载 06:14:36 触发、断块补拉、卡顿真停块2，
    /// 06:17:07 切集等复用到退出取消）。
    private var promotedPreloadKey: String?

    func promotePreloadToFormal(identity: String) {
        lock.lock()
        promotedPreloadKey =
            PrebufferCacheService.cacheKey(for: identity)
        preloadYielding = false
        lock.unlock()
    }

    func shouldYieldPreloadContinuation(key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if key == promotedPreloadKey {
            preloadYielding = false
            return false
        }
        guard lastReportedPlaying ?? prefetchPlaying else {
            preloadYielding = false
            return false
        }
        let formalKey = prefetchKey ?? lastPrefetchKey
            ?? lastPrefetchRequest.flatMap {
                Self.cacheKey(fromProxyURL: $0.proxyURL)
            }
        // 串行模型下只保留三类真让路：正式demand未命中
        // 独占、真卡顿、lead见底；以及正式预缓存阶段
        // 重新活跃（seek/补洞）时下一集阶段暂停。lead
        // 8-15不再整段停拉，改由爬坡速率收回，健康后
        // 逐步放开，避免旧15/18滞回门与串行阶段叠门。
        if Date() < demandMissHoldUntil
            || Date() < preloadMissHoldUntil
            || playbackStruggling
            || (playbackBufferAheadSeconds.map { $0 < 4 }
                ?? false)
            || (prefetchTask != nil
                && formalKey != nil && formalKey != key) {
            preloadYielding = true
            return true
        }
        preloadYielding = false
        return false
    }

    /// 正式健康快照（预载触发面包屑对账）。
    var formalHealthNote: String {
        lock.lock(); defer { lock.unlock() }
        let ahead = playbackBufferAheadSeconds.map {
            String(format: "%.1f", $0)
        } ?? "未知"
        return "领先\(ahead)s 卡顿\(playbackStruggling)"
            + " 阶段\(serialPullStage.rawValue)"
    }

    /// 上游实际到达字节累计（网速平滑口径）：正式
    /// 播放 miss、连续预缓存、预载预拉、HLS 分片
    /// 经代理到达都计；本地缓存命中不计。
    private var upstreamReceivedBytes: Int64 = 0
    /// 上游到达采样（真实拉取速率诊断）：累计字节时间序列，
    /// 导出时算近 3/10 秒速率，与播放器网速文案对账
    /// （网速 100+MB/s 而缓存条不动时定性回环交付/遥测）。
    private var upstreamSamples: [(at: Date, bytes: Int64)] = []
    /// 最近探活结果（真实数据诊断）：成功/失败/负缓存命中，
    /// 含错误码与耗时。探活 -1001 超时是没缓存的头号嫌疑，
    /// 旧诊断只有一行日志、导出时可能已被刷掉。
    private var lastProbeNote = "未探活"
    /// 探活失败负缓存：同集同上游 10 秒内不再重复 8 秒
    /// 探活堵备机/正式 load（旧版每次代理请求都探活，
    /// spider 单连接被探活占满、备机 No response、正式
    /// load 失败后绕代理直连，缓存条恒空）。过期自动重试。
    private var probeFailureUntil: [String: (upstream: String, until: Date)] = [:]
    /// 最近连续预缓存守卫结果（k/ctx/地址形态）：kfalse
    /// 即播放地址没带缓存键（绕代理直连/纯转发/代理失败
    /// 回退），与探活失败区分。
    private var lastPrefetchGuardNote = "未申报"
    /// 片头预拉真实状态（预载诊断）：目标/已备/总长/断点
    /// 原因/更新时刻。续拉断块或被跳过时旧诊断无记录，
    /// 百分比停在 11% 无从定性。
    struct HeadPrefetchState {
        var key: String
        var targetBytes: Int
        var preparedBytes: Int
        var totalBytes: Int64
        var state: String
        var updatedAt: Date
    }
    private var headPrefetchStates: [String: HeadPrefetchState] = [:]
    private var lastHeadPrefetchKey: String?
    /// 锚点落点估算/校准（2026-12-23）：计划时记
    /// 估落点块，备机跳读/接管后正式贴近落点的
    /// demand miss 经校准门（±16 窗、非头探针、
    /// 前块未缓存，只校一次，见
    /// shouldCalibratePreloadAnchor）回喂为校准
    /// 落点，下一轮首段/续拉计划按校准落点退 8
    /// 起拉；估偏块数进诊断。key=集键哈希。
    private var preloadAnchorEstimates: [String: Int64] = [:]
    private var preloadAnchorCalibrated: [String: Int64] = [:]
    /// 最近 demand miss（大领先卡顿诊断：demand 块
    /// 与播放点块差、是否落在已缓存连续段内）。
    private var lastDemandMiss: (key: String, index: Int64,
                                 at: Date)?

    func noteUpstreamReceived(bytes: Int64) {
        guard bytes > 0 else { return }
        lock.lock()
        upstreamReceivedBytes += bytes
        let now = Date()
        if upstreamSamples.last.map({
            now.timeIntervalSince($0.at) >= 0.25
        }) ?? true {
            upstreamSamples.append((now, upstreamReceivedBytes))
            let cutoff = now.addingTimeInterval(-15)
            upstreamSamples.removeAll { $0.at < cutoff }
        }
        lock.unlock()
    }

    /// 近 window 秒上游真实到达速率 MB/s（须持 lock）。
    private func upstreamRateMBpsLocked(window: TimeInterval) -> Double {
        let now = Date()
        guard let last = upstreamSamples.last,
              now.timeIntervalSince(last.at) < window,
              let first = upstreamSamples.first(where: {
                  now.timeIntervalSince($0.at) <= window
              }) else { return 0 }
        let span = last.at.timeIntervalSince(first.at)
        guard span >= 0.5 else { return 0 }
        return Double(last.bytes - first.bytes) / 1048576 / span
    }

    private func noteProbe(_ note: String) {
        lock.lock()
        lastProbeNote = note
            + " @\(ISO8601DateFormatter().string(from: Date()))"
        lock.unlock()
    }

    private func noteHeadPrefetch(key: String, target: Int,
                                  prepared: Int, total: Int64,
                                  state: String) {
        lock.lock()
        headPrefetchStates[key] = HeadPrefetchState(
            key: key, targetBytes: target, preparedBytes: prepared,
            totalBytes: total, state: state, updatedAt: Date())
        lastHeadPrefetchKey = key
        lock.unlock()
    }

    func upstreamReceivedBytesSnapshot() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return upstreamReceivedBytes
    }

    func noteExternalWrite(bytes: Int64) {
        lock.lock()
        if approxTotalBytes >= 0 { approxTotalBytes += bytes }
        lock.unlock()
    }

    // MARK: - 预载优先闸门

    /// 预载优先租约：返回代次，end 时带回。闸门最长持有
    /// 20 秒——备机 load 曾超时 41 秒、片头拉取也可能久
    /// 挂，旧版计数闸门一直不归零，连续预缓存被停后永
    /// 不恢复（真机缓存条基本不动）。超时强制释放并恢
    /// 复预缓存，旧租约迟到 end 按代次忽略，不误关新闸门。
    @discardableResult
    func beginPreloadPriority(
        pauseCurrentPrefetch: Bool = false) -> Int {
        lock.lock()
        if preloadPriorityCount == 0 {
            preloadPriorityGeneration += 1
            prefetchResumeCooldownUntil = .distantPast
            prefetchRampUntil = .distantPast
            preloadPausesPrefetch = pauseCurrentPrefetch
            if pauseCurrentPrefetch, suspendedPrefetch == nil {
                suspendedPrefetch = lastPrefetchRequest
            }
        } else if pauseCurrentPrefetch {
            preloadPausesPrefetch = true
            if suspendedPrefetch == nil {
                suspendedPrefetch = lastPrefetchRequest
            }
        }
        preloadPriorityCount += 1
        let generation = preloadPriorityGeneration
        let first = preloadPriorityCount == 1
        let pauses = preloadPausesPrefetch
        lock.unlock()
        if pauses {
            cancelPrefetch(reason: "预载串行队列",
                           keepSuspended: true)
        }
        if first {
            BackgroundKeepAlive.shared.begin(.preload)
            log(pauses
                ? "预载开始 串行队列暂停本集连续预缓存"
                : "预载开始 不暂停本集连续预缓存")
            // 串行队列封顶 180 秒（解析+首段+续拉150MB
            // 自适应限速+备机），普通闸门 20 秒防挂死；
            // 超时恢复预缓存，预载靠正式未命中独占/
            // 自适应限速继续让路。
            let cap: UInt64 = pauses
                ? 180_000_000_000 : 20_000_000_000
            let watchdog = Task { [weak self] in
                try? await Task.sleep(nanoseconds: cap)
                guard let self, !Task.isCancelled else { return }
                // 串行首段/挂备机/静默阶段不因闸门到期被
                // 正式预缓存反抢饿死；每60秒复查，阶段
                // 结束或闸门释放后才强制释放防挂死。
                while !Task.isCancelled {
                    self.lock.lock()
                    let deferRelease =
                        self.preloadPriorityGeneration == generation
                        && self.preloadPriorityCount > 0
                        && [.quietAfterPrecache, .nextHead,
                            .standbyMount, .quietAfterStandby]
                            .contains(self.serialPullStage)
                    self.lock.unlock()
                    guard deferRelease else { break }
                    try? await Task.sleep(
                        nanoseconds: 60_000_000_000)
                }
                guard !Task.isCancelled else { return }
                self.forceReleasePreloadPriority(generation: generation)
            }
            // watchdog 赋值须持锁：end/forceRelease 在
            // 锁内取消置 nil，锁外赋值与之并发写同一
            // 引用是数据竞争（2026-12-22 延后期崩审计）。
            lock.lock()
            if preloadPriorityGeneration == generation,
               preloadPriorityCount > 0 {
                preloadPriorityWatchdog?.cancel()
                preloadPriorityWatchdog = watchdog
                lock.unlock()
            } else {
                lock.unlock()
                watchdog.cancel()
            }
        }
        return generation
    }

    func endPreloadPriority(generation: Int) {
        lock.lock()
        guard generation == preloadPriorityGeneration,
              preloadPriorityCount > 0 else {
            lock.unlock()
            return
        }
        preloadPriorityCount -= 1
        var resume: (proxyURL: String?, fraction: Double, playing: Bool,
                     range: ClosedRange<Double>)?
        if preloadPriorityCount == 0 {
            preloadPausesPrefetch = false
            BackgroundKeepAlive.shared.end(.preload)
            resume = suspendedPrefetch
            suspendedPrefetch = nil
            preloadPriorityWatchdog?.cancel()
            preloadPriorityWatchdog = nil
        }
        let gateZero = preloadPriorityCount == 0
        lock.unlock()
        // Rex 对齐：无冷却/爬坡；仅健康门挂起的恢复点
        // 立即全速恢复。
        if gateZero, let resume {
            startPrefetch(proxyURL: resume.proxyURL,
                          positionFraction: resume.fraction,
                          playing: resume.playing,
                          range: resume.range)
        }
    }

    /// 闸门归零后错峰恢复：先冷却 6 秒（盖住就绪
    /// 提示 1.8 秒显示 + 备机生产者涨缓冲尾段），
    /// 再爬坡 10 秒 2 路 6MB/s，最后回自适应全速。
    /// 冷却期内播放器 5 秒轮询的 startPrefetch 被
    /// shouldDeferPrefetchResume 挡下只更新恢复点，
    /// 不再绕过延迟（2026-12-18 提示后 1 秒即恢复
    /// 实证）。恢复时取最新恢复点（轮询已更新播放
    /// 点），期间新预载起闸则放弃、由新闸门归零再排。
    private func scheduleResumeAfterCooldown(
        _ resume: (proxyURL: String?, fraction: Double,
                   playing: Bool,
                   range: ClosedRange<Double>)?) {
        // Rex 对齐：去冷却/爬坡/健康门武装，立即全速恢复。
        lock.lock()
        prefetchResumeCooldownUntil = .distantPast
        prefetchRampUntil = .distantPast
        suspendedPrefetch = nil
        lock.unlock()
        guard let resume else { return }
        startPrefetch(proxyURL: resume.proxyURL,
                      positionFraction: resume.fraction,
                      playing: resume.playing,
                      range: resume.range)
    }

    private func forceReleasePreloadPriority(generation: Int) {
        lock.lock()
        guard generation == preloadPriorityGeneration,
              preloadPriorityCount > 0 else {
            lock.unlock()
            return
        }
        preloadPriorityCount = 0
        preloadPausesPrefetch = false
        BackgroundKeepAlive.shared.end(.preload)
        preloadPriorityGeneration += 1
        let resume = suspendedPrefetch
        suspendedPrefetch = nil
        preloadPriorityWatchdog = nil
        lock.unlock()
        log("预载优先超20秒 强制恢复连续预缓存（预载继续后台跑）")
        scheduleResumeAfterCooldown(resume)
    }

    /// 健康门/冷却延后后的恢复重试：播放器 5 秒轮询
    /// 只在缓冲位置更新时跑，卡死时 buffered 不动
    /// 轮询可能不来，靠自有定时每 5 秒重试恢复点，
    /// 健康门在 startPrefetch 内复判，不过继续延后。
    private func schedulePrefetchResumeRetry() {
        lock.lock()
        guard prefetchResumeRetryTask == nil,
              suspendedPrefetch != nil else {
            lock.unlock()
            return
        }
        let generation = prefetchResumeGeneration
        prefetchResumeRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.lock.lock()
            self.prefetchResumeRetryTask = nil
            let latest = self.prefetchResumeGeneration == generation
                ? self.suspendedPrefetch : nil
            self.lock.unlock()
            guard let latest else { return }
            self.startPrefetch(proxyURL: latest.proxyURL,
                               positionFraction: latest.fraction,
                               playing: latest.playing,
                               range: latest.range)
        }
        lock.unlock()
    }

    /// 真停在途预缓存块：只取消连续预缓存首拉且无
    /// 正式播放等待者的单飞块。旧版 cancelPrefetch
    /// 只取消调度任务，在途 4MB 块继续拉满抢上游，
    /// 卡顿让路/预载优先都停不掉它。
    @discardableResult
    private func cancelPrefetchOwnedFlights() -> Int {
        lock.lock()
        var tasks: [Task<BlockFetchOutcome, Never>] = []
        for (flightKey, flight) in inflightBlocks
        where flight.prefetchOwned
            && flight.externalWaiters == 0 {
            tasks.append(flight.task)
            inflightBlocks.removeValue(forKey: flightKey)
        }
        lock.unlock()
        tasks.forEach { $0.cancel() }
        return tasks.count
    }

    /// 真停在途预载块：正式卡顿/领先见底时取消下一集
    /// 预载首拉且无正式等待者的单飞块。旧版预载块未
    /// 标记 owned，让路只在块间检查，单块拉取+重试
    /// 最长占上游数十秒，健康门形同虚设（f066a1b
    /// 预载 10% 全速起卡约 10 秒）。被取消的续拉在
    /// prefetchHeadBlocks 内识别为让路暂停、恢复后
    /// 重拉同块，不当失败断续拉。
    /// onlyKey/excludingIndex：备机 demand 未命中只
    /// 停同集续拉、且不取消未命中同块（demand 随
    /// 后单飞加入该块，取消只会白重拉一遍）。
    @discardableResult
    private func cancelPreloadOwnedFlights(
        onlyKey: String? = nil,
        excludingIndex: Int64? = nil) -> Int {
        lock.lock()
        var tasks: [Task<BlockFetchOutcome, Never>] = []
        for (flightKey, flight) in inflightBlocks
        where flight.preloadOwned
            && flight.externalWaiters == 0
            && !(promotedPreloadKey.map {
                flightKey.hasPrefix($0 + "|")
            } ?? false) {
            if let onlyKey,
               !flightKey.hasPrefix(onlyKey + "|") {
                continue
            }
            if let excludingIndex,
               flightKey.split(separator: "|").last
                   .flatMap({ Int64($0) }) == excludingIndex {
                continue
            }
            tasks.append(flight.task)
            inflightBlocks.removeValue(forKey: flightKey)
        }
        lock.unlock()
        tasks.forEach { $0.cancel() }
        return tasks.count
    }

    /// 取消旧洞填：段外新正式未命中到来时旧洞填目
    /// 标已过时，继续拉只抢当前正式块上游。段内未
    /// 命中走 extendHoleFillIfNeeded 延长不取消。
    private func cancelHoleFill() {
        lock.lock()
        // 在途洞填块一并真停：只取消外层任务杀不掉
        // fetchBlock 内层单飞 flight，旧块会拉满整块
        // 与新正式块并行、删集后还会把目录写回来。
        // 有正式等待者的块不杀（正式正在等它）。
        var flightTasks: [Task<BlockFetchOutcome, Never>] = []
        for (flightKey, flight) in inflightBlocks
        where flight.holeFillOwned
            && flight.externalWaiters == 0 {
            flightTasks.append(flight.task)
            inflightBlocks.removeValue(forKey: flightKey)
        }
        let task = holeFillTask
        holeFillTask = nil
        holeFillKey = nil
        holeFillToken = nil
        holeFillEndIndex = nil
        holeFillStartIndex = nil
        lock.unlock()
        task?.cancel()
        flightTasks.forEach { $0.cancel() }
    }

    /// 正式未命中独占上游：真停预缓存块，只留未命
    /// 中同块（单飞与 demand 共享、不白取消）；旧版
    /// 保留未命中..+2 三块，单连接上游上 demand 只
    /// 分到约四分之一带宽、独占不真独占（2026-12-23
    /// 接管后卡顿）。紧邻块由洞填在 demand 块落盘后
    /// 单路补（洞优先），其余独占窗后调度自行补位。
    /// 有正式等待者的块不取消，调度任务不取消。
    @discardableResult
    private func cancelFarPrefetchFlights(
        formalKey: String, missIndex: Int64) -> Int {
        lock.lock()
        var tasks: [Task<BlockFetchOutcome, Never>] = []
        for (flightKey, flight) in inflightBlocks
        where flight.prefetchOwned
            && flight.externalWaiters == 0 {
            let parts = flightKey.split(separator: "|")
            let key = parts.first.map(String.init) ?? ""
            let index = parts.last.flatMap {
                Int64($0)
            } ?? Int64.max
            if key != formalKey || index != missIndex {
                tasks.append(flight.task)
                inflightBlocks.removeValue(forKey: flightKey)
            }
        }
        lock.unlock()
        tasks.forEach { $0.cancel() }
        return tasks.count
    }

    var isPreloadPriorityActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return preloadPriorityCount > 0
    }

    // MARK: - 块级单飞拉取

    /// 同块单飞：已有在途拉取等同一结果，带 onChunk 的
    /// 等待者订阅广播边收边喂（先回放已收前缀）；
    /// streamed=true 表示已边收边喂，调用方只补缺口。
    /// 真失败重试 1 次；取消类错误
    /// （引擎断开/切集）不记失败、不重试。诊断只汇总计数，
    /// 不逐块刷屏。成功整块落盘；取消/断流已收前缀存部分块续拉。
    func fetchBlock(key: String, index: Int64, expected: Int64,
                    upstream: URL, headers: [String: String],
                    prefetchOwned: Bool = false,
                    preloadOwned: Bool = false,
                    holeFillOwned: Bool = false,
                    pacePreload: Bool = false,
                    requestTimeout: TimeInterval = 30,
                    onChunk: ((Data, Int64) -> Void)? = nil) async
        -> (outcome: BlockFetchOutcome, streamed: Bool) {
        if hasBlock(key: key, index: index, expected: expected),
           let data = try? Data(contentsOf: blockURL(key, index)),
           Int64(data.count) == expected {
            return (BlockFetchOutcome(http: nil, data: data,
                                      errorCode: nil, cancelled: false),
                    false)
        }
        let flightKey = "\(key)|\(index)"
        lock.lock()
        if var existing = inflightBlocks[flightKey] {
            // 正式播放/预拉等同一块：记外部等待者，
            // 卡顿真停时不取消这块断正式播放。
            if !prefetchOwned, !preloadOwned, !holeFillOwned {
                existing.externalWaiters += 1
                inflightBlocks[flightKey] = existing
            }
            let existingTask = existing.task
            let existingToken = existing.token
            let existingHub = existing.hub
            lock.unlock()
            // 等待者边收边喂：回放已收前缀+跟直播，不再
            // 等整块拉完（正式播放等预缓存首拉块的卡顿源）。
            if let onChunk { existingHub.subscribe(onChunk) }
            let outcome = await existingTask.value
            if !prefetchOwned, !preloadOwned, !holeFillOwned {
                lock.lock()
                if var current = inflightBlocks[flightKey],
                   current.token == existingToken {
                    current.externalWaiters = max(
                        current.externalWaiters - 1, 0)
                    inflightBlocks[flightKey] = current
                }
                lock.unlock()
            }
            return (outcome, onChunk != nil)
        }
        let token = UUID()
        let hub = BlockChunkHub()
        if let onChunk { hub.subscribe(onChunk) }
        let task = Task<BlockFetchOutcome, Never> { [weak self] in
            guard let self else {
                return BlockFetchOutcome(http: nil, data: Data(),
                                         errorCode: nil, cancelled: true)
            }
            return await self.fetchBlockWithRetry(
                key: key, index: index, expected: expected,
                upstream: upstream, headers: headers,
                pacePreload: pacePreload,
                requestTimeout: requestTimeout
            ) { chunk, start in
                hub.publish(chunk, start: start)
            }
        }
        inflightBlocks[flightKey] = (token, task, prefetchOwned,
            preloadOwned, holeFillOwned, 0, hub)
        lock.unlock()
        let outcome = await task.value
        lock.lock()
        if inflightBlocks[flightKey]?.token == token {
            inflightBlocks.removeValue(forKey: flightKey)
        }
        lock.unlock()
        return (outcome, true)
    }

    private func fetchBlockWithRetry(
        key: String, index: Int64, expected: Int64,
        upstream: URL, headers: [String: String],
        pacePreload: Bool = false,
        requestTimeout: TimeInterval = 30,
        onChunk: ((Data, Int64) -> Void)?) async -> BlockFetchOutcome {
        let blockStart = index * Self.blockSize
        lock.lock()
        if let circuit = blockFailureCircuit[key],
           circuit.upstream == upstream.absoluteString,
           circuit.until > Date() {
            blockFailureSuppressed += 1
            let errorCode = circuit.errorCode
            lock.unlock()
            return BlockFetchOutcome(http: nil, data: Data(),
                                     errorCode: errorCode,
                                     cancelled: false)
        }
        lock.unlock()
        var last = BlockFetchOutcome(http: nil, data: Data(),
                                     errorCode: nil, cancelled: false)
        // 部分块续拉：已存前缀直接续，涓流饿死/让路
        // 取消不再整块重拉。首拉先把前缀喂等待者
        // （正式播放等这块时先有数据），再续拉尾部。
        var prefix = loadPartialBlock(key: key, index: index,
                                      expected: expected)
        if !prefix.isEmpty {
            log("部分块续拉 块\(index) 已存\(prefix.count)/\(expected)字节")
            onChunk?(prefix, 0)
        }
        for attempt in 0..<2 {
            if attempt > 0 {
                lock.lock(); blockRetryCount += 1; lock.unlock()
                // 重试不重复喂流：首拉已喂的部分由调用方按
                // 整块数据补齐缺口（forwarded 计数对账）。
                // 重试从首拉已收前缀续拉，不整块重拉。
            }
            let resumeOffset = Int64(prefix.count)
            var request = URLRequest(url: upstream)
            request.timeoutInterval = requestTimeout
            request.cachePolicy = .reloadIgnoringLocalCacheData
            for (name, value) in headers {
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.setValue(
                "bytes=\(blockStart + resumeOffset)-\(blockStart + expected - 1)",
                forHTTPHeaderField: "Range")
            var received: Int64 = resumeOffset
            let chunkCallback: ((Data) -> Void)? = attempt == 0
                ? { chunk in
                    onChunk?(chunk, received)
                    received += Int64(chunk.count)
                } : nil
            // 预载块块内真限速：连接收数据逐片按当前
            // 档挂起/恢复，速率复评含提升/正式等待
            // 解除；正式/预缓存块不传 paceRate 全速。
            let paceRate: (() -> Double?)? = pacePreload
                ? { [weak self] in
                    self?.preloadPaceRateBytesPerSecond(

                        flightKey: "\(key)|\(index)")
                } : nil
            let attemptStartedAt = Date()
            let result = await RangeBlockFetcher.fetchDetailed(
                request: request,
                cap: Int(expected - resumeOffset),
                require206: true,
                expectedRangeStart: blockStart + resumeOffset,
                onChunk: chunkCallback, paceRate: paceRate)
            let attemptElapsedMs = Int(
                Date().timeIntervalSince(attemptStartedAt) * 1000)
            // 续拉起点校验：上游 206 但 Content-Range
            // 起点不是请求偏移（忽略续拉偏移从块头
            // 给），拼前缀必错位。丢弃前缀整块重拉；
            // 拉取器在响应头阶段已取消，正文未喂出。
            if result.http?.statusCode == 206,
               let rangeStart = Self.contentRangeStart(
                   result.http?.value(
                       forHTTPHeaderField: "Content-Range")),
               rangeStart != blockStart + resumeOffset {
                log("部分块续拉起点不符 块\(index) "
                    + "请求\(blockStart + resumeOffset) "
                    + "上游\(rangeStart) 丢弃前缀整块重拉")
                prefix = Data()
                removePartialBlock(key: key, index: index)
                last = BlockFetchOutcome(
                    http: result.http, data: Data(),
                    errorCode: result.errorCode,
                    cancelled: false)
                continue
            }
            // 已收口径含续拉前缀：调用方已收/百分比
            // 按整块累计，不因续拉清零。
            var merged = prefix
            if result.http?.statusCode == 206 {
                merged.append(result.data)
            }
            last = BlockFetchOutcome(
                http: result.http, data: merged,
                errorCode: result.errorCode,
                cancelled: result.errorCode == NSURLErrorCancelled)
            // 尝试级定性（10 秒节流，只记状态/错误码/
            // 耗时/字节/头形态，不记地址参数与 cookie
            // 值）：挂起被引擎断开取消也记，区分上游
            // 拒绝、挂起无响应与慢速涓流。
            if last.cancelled
                || !(last.http?.statusCode == 206
                     && Int64(last.data.count) == expected) {
                lock.lock()
                let shouldLogAttempt = Date()
                    .timeIntervalSince(blockAttemptLogAt) >= 10
                if shouldLogAttempt {
                    blockAttemptLogAt = Date()
                }
                lock.unlock()
                if shouldLogAttempt {
                    log("直链块尝试未成 块\(index) 第\(attempt + 1)试 "
                        + "status=\(last.http?.statusCode ?? 0) "
                        + "error=\(last.errorCode.map(String.init) ?? "无") "
                        + "耗时\(attemptElapsedMs)ms "
                        + "已收\(last.data.count)/\(expected)字节 "
                        + "头形态=\(PrebufferCacheService.headerShapeNote(headers))")
                }
            }
            if last.cancelled {
                // 让路真停/切集取消：已收前缀存盘，
                // 恢复后从断点续拉不整块重来。
                savePartialBlock(key: key, index: index,
                                 data: merged, expected: expected)
                lock.lock(); blockCancelCount += 1; lock.unlock()
                return last
            }
            if last.http?.statusCode == 206,
               Int64(last.data.count) == expected {
                writeBlock(key: key, index: index, data: last.data,
                           expected: expected)
                lock.lock()
                blockFailureCircuit.removeValue(forKey: key)
                lock.unlock()
                return last
            }
            // 断流/超时收到部分：存盘+本轮重试续拉。
            if last.http?.statusCode == 206, !merged.isEmpty {
                prefix = merged
                savePartialBlock(key: key, index: index,
                                 data: merged, expected: expected)
            }
            // 403/429 是上游拒绝（签名失效/并发风控）：
            // 同地址立即重试只会再撞一次、并发下放大
            // 请求量。直接返回，预缓存调度降并发后
            // 退避重试一次，正式播放则更快 fail-open
            // 重解析拿新鲜地址，保起播/解析速度。
            if last.http?.statusCode == 403
                || last.http?.statusCode == 429 {
                break
            }
        }
        lock.lock()
        blockFailureCount += 1
        let prior = blockFailureCircuit[key]
        let consecutive = (prior?.upstream
            == upstream.absoluteString ? prior!.consecutive : 0) + 1
        blockFailureCircuit[key] = (
            upstream: upstream.absoluteString,
            until: consecutive >= 3
                ? Date().addingTimeInterval(5) : .distantPast,
            consecutive: consecutive, errorCode: last.errorCode)
        lock.unlock()
        return last
    }

    /// 块失败日志节流：10秒一条，附抑制条数。
    func shouldLogBlockFailure() -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard Date().timeIntervalSince(blockFailureLogAt) >= 10
        else {
            blockFailureSuppressed += 1
            return nil
        }
        blockFailureLogAt = Date()
        let suppressed = blockFailureSuppressed
        blockFailureSuppressed = 0
        return suppressed
    }

    /// 首段/下一集200MB统一串行爬坡速率：不再首段
    /// 固定2MB/s、续拉不限速。已切集提升为正式目标
    /// 的块解除限速，正式demand永远最高。
    func preloadPaceRateBytesPerSecond(
        flightKey: String? = nil) -> Double? {
        if let flightKey {
            lock.lock()
            let promoted = promotedPreloadKey.map {
                flightKey.hasPrefix($0 + "|")
            } ?? false
            lock.unlock()
            if promoted { return nil }
        }
        return serialPullPaceRateBytesPerSecond()
    }

    /// 块内真限速挂起时长纯函数：已收字节按速率
    /// 应耗时减实际耗时，差额即连接挂起时长。
    /// 头 256KB 免限速额度（小分片/起步不延迟，
    /// 突发上限也压在 256KB 量级）；旧版整 4MB
    /// 块全速拉完再睡摊平均，0.22 秒全速突发抢
    /// spider/网盘/代理通道，正式领先一升档预载
    /// 就卡（2026-12-21 15:45 诊断，用户定改
    /// 块内真限速）。
    static let preloadPaceBurstAllowanceBytes: Int64 =
        256 * 1024
    static func paceSuspendDelay(
        receivedBytes: Int64, elapsed: TimeInterval,
        rateBytesPerSecond: Double) -> TimeInterval {
        guard rateBytesPerSecond > 0 else { return 0 }
        let paced = max(
            receivedBytes - preloadPaceBurstAllowanceBytes, 0)
        return max(0, Double(paced) / rateBytesPerSecond
                   - elapsed)
    }

    /// 预载限速延迟（直链块/HLS 分片窗口共用）：
    /// 块内真限速生效后此为兜底——连接挂起若被
    /// 上游/系统缓冲吞掉仍突发，拉完后按平均补睡；
    /// 真限速正常时 elapsed 已含挂起，延迟约 0。
    func preloadPaceDelay(bytes: Int64,
                          elapsed: TimeInterval)
        -> TimeInterval {
        guard let rate = preloadPaceRateBytesPerSecond()
        else { return 0 }
        return max(0, Double(bytes) / rate - elapsed)
    }

    /// 预载块计划（2026-12-23 锚点落点向前连续）：
    /// 片头>0 时首段/续拉不再文件头连续+落点±1
    /// 窗口——百度原画 ep7 片头 234s 估落点块 113、
    /// 实际 demand 块 105 偏 8 块，续拉 66MB 全拉
    /// 文件头、落点前方无连续段，备机缓冲 235s
    /// 领先 1s 接管即卡。改从估落点块退 8 块起
    /// 向后连续拉（退 8 吸收估偏+demux 回读），
    /// 连续段盖住落点并向前延伸；头块/尾块只作
    /// 容器探测辅助块另拉、不计百分比。片头为 0
    /// 或时长未知保持文件头连续（落点即头）。
    /// demand miss 块号经校准门回喂校准估偏（见
    /// shouldCalibratePreloadAnchor：±16 窗、非
    /// 文件头探针、跳读非前沿推进、只校一次），
    /// 下一轮计划按校准落点退 8 起拉。百分比只
    /// 计锚点连续段字节，
    /// 与就绪口径同步（头/尾辅助块不虚报进度）。
    /// 内部并发只是实现手段：爬坡限速期单路保证聚合
    /// 速率等于档位，全速期才放开到4路。
    static func preloadLanes(rateMBps: Double?) -> Int {
        serialRampLaneCap(rateMBps: rateMBps)
    }

    static func preloadBlockIndices(
        total: Int64, byteLimit: Int) -> [Int64] {
        guard total > 0, byteLimit > 0 else { return [] }
        let budget = max(
            (Int64(byteLimit) + blockSize - 1) / blockSize, 1)
        let lastIndex = (total - 1) / blockSize
        return Array(0..<min(budget, lastIndex + 1))
    }

    /// 锚点回退块数：估落点退 8 块（32MB）起拉，
    /// 吸收变码率估偏（ep7 偏 8 块）与 demux 在
    /// 落点前回读索引/关键帧的余量。
    static let preloadAnchorBackoffBlocks: Int64 = 8

    /// 落点校准窗（块）：demand 与估落点偏
    /// ±16 块（64MB）内才认。论证：实测估偏
    /// ep7 -8 块，16=2 倍实测，吸收片头低码率
    /// （落点字节比线性估算靠前）/时长估偏的
    /// 余量；再大（旧 ±64）文件头探针偏 -50、
    /// scrub 探索远读、尾索引读都混进来，一次
    /// 误校锚点整轮偏掉且只校一次无自愈。校准
    /// 偏早（负）代价小：锚点多退几块、连续段
    /// 仍盖落点；偏晚靠前块未缓存判据挡前沿
    /// 推进误报（见下）。
    static let preloadAnchorCalibrationWindowBlocks:
        Int64 = 16

    /// 落点校准门（纯函数）：demand miss 块可否
    /// 记为校准落点。条件全须满足：
    /// 1. 未校准过（只校一次，首个可信跳读即
    ///    落点附近，后续 demand 是缓冲推进）；
    /// 2. 来源是备机/详情预载目标，或接管后
    ///    正式集（含 promoted 提升集，调用方
    ///    口径）；无关集探索读不校；
    /// 3. 贴近估落点 ±16 块（窗外是探针/探索/
    ///    尾索引，不是落点）；
    /// 4. 非文件头探针：块 <=2 且估落点超出
    ///    回退可达（估-块>8）时是备机 load 读
    ///    moov/索引，校准会把锚点拉回文件头
    ///    （估 51 demand 块 1 偏 -50 实证；估
    ///    16 demand 块 0 偏 -16 在窗内同理）；
    /// 5. 跳读而非前沿推进：前一块未缓存。锚点
    ///    段盖住落点后，备机/正式向前缓冲的首个
    ///    未命中在缓存前沿（前块刚消费已缓存），
    ///    拿它校准锚点推过真实落点、下一轮落点
    ///    前留洞；真落点 seek 是跳读、前块是洞。
    ///    锚点恰盖到落点前一块时落点 miss 被此
    ///    挡下——估算已够准，无需校准。
    /// 备机缓冲领先信号不在本文件（正式领先是
    /// 上一集口径、不能冒充备机领先），且领先
    /// 达标时的 demand 本就是前沿推进块、校准
    /// 必偏晚，故备机侧以跳读+贴近+非头探针
    /// 证明引擎已 seek 到落点，不等领先数值。
    static func shouldCalibratePreloadAnchor(
        index: Int64, estimated: Int64,
        alreadyCalibrated: Bool,
        isStandbyTargetMiss: Bool,
        isFormalDemandMiss: Bool,
        previousBlockCached: Bool
    ) -> Bool {
        guard !alreadyCalibrated,
              isStandbyTargetMiss || isFormalDemandMiss,
              abs(index - estimated)
                  <= preloadAnchorCalibrationWindowBlocks,
              !previousBlockCached
        else { return false }
        if index <= 2,
           estimated - index > preloadAnchorBackoffBlocks {
            return false
        }
        return true
    }

    /// 估落点块（纯函数）：片头点字节位置按
    /// 总长×片头秒/估算时长（本集时长估下一集）。
    /// 片头为 0/时长未知返回 nil（文件头连续）。
    static func preloadLandingBlock(
        total: Int64, introSeconds: Int,
        estimatedDurationSeconds: Double) -> Int64? {
        guard total > 0, introSeconds > 0,
              estimatedDurationSeconds > Double(introSeconds)
        else { return nil }
        let landingByte = Double(total)
            * Double(introSeconds) / estimatedDurationSeconds
        return min(Int64(landingByte) / blockSize,
                   (total - 1) / blockSize)
    }

    /// 旧落点±1 窗口（保留纯函数兼容既有测试/
    /// 诊断口径；计划已改锚点向前连续，不再用它
    /// 派发）。
    static func preloadLandingBlockIndices(
        total: Int64, introSeconds: Int,
        estimatedDurationSeconds: Double) -> [Int64] {
        guard let landing = preloadLandingBlock(
            total: total, introSeconds: introSeconds,
            estimatedDurationSeconds: estimatedDurationSeconds)
        else { return [] }
        let lastIndex = (total - 1) / blockSize
        return [landing - 1, landing, landing + 1]
            .filter { $0 >= 0 && $0 <= lastIndex }
    }

    /// 锚点计划（纯函数）：片头>0 从估落点（或
    /// demand 校准落点）退 8 块向后连续拉
    /// byteLimit 预算块；endFraction<1 时不越片尾
    /// 开始块。片头 0/时长未知退回文件头连续。
    static func preloadAnchorBlockIndices(
        total: Int64, byteLimit: Int, introSeconds: Int,
        estimatedDurationSeconds: Double,
        calibratedLandingBlock: Int64? = nil,
        endFraction: Double = 1) -> [Int64] {
        guard total > 0, byteLimit > 0 else { return [] }
        let landing = calibratedLandingBlock
            ?? preloadLandingBlock(
                total: total, introSeconds: introSeconds,
                estimatedDurationSeconds:
                    estimatedDurationSeconds)
        guard let landing else {
            return preloadBlockIndices(
                total: total, byteLimit: byteLimit)
        }
        let budget = max(
            (Int64(byteLimit) + blockSize - 1) / blockSize, 1)
        let lastIndex = (total - 1) / blockSize
        // 小目标检查点不能被回退吃光：16MB只退2块，
        // 计划覆盖落点-2…落点+1；大目标才退满8块。
        let backoff = min(
            preloadAnchorBackoffBlocks,
            max(budget / 2, 1))
        let start = max(landing - backoff, 0)
        var end = min(start + budget - 1, lastIndex)
        if endFraction < 1 {
            let endBlock = Int64(
                Double(total)
                    * min(max(endFraction, 0), 1)) / blockSize
            end = min(end, max(endBlock, start))
        }
        guard end >= start else { return [start] }
        return Array(start...end)
    }

    /// 首段工作序（纯函数）：头块→尾块→锚点连续
    /// 段。单路串行时切集提前消费也先有容器头/
    /// 尾索引，再拉落点前方连续段；片头 0 时锚点
    /// 段即连头段，工作序头→尾→其余连头。
    static func preloadInitialWorkIndices(
        total: Int64, byteLimit: Int, introSeconds: Int,
        estimatedDurationSeconds: Double,
        calibratedLandingBlock: Int64? = nil) -> [Int64] {
        let plan = preloadAnchorBlockIndices(
            total: total, byteLimit: byteLimit,
            introSeconds: introSeconds,
            estimatedDurationSeconds: estimatedDurationSeconds,
            calibratedLandingBlock: calibratedLandingBlock)
        guard total > 0, !plan.isEmpty else { return plan }
        let lastIndex = (total - 1) / blockSize
        var work: [Int64] = []
        func appendUnique(_ index: Int64) {
            if !work.contains(index) { work.append(index) }
        }
        plan.forEach(appendUnique)
        appendUnique(0)
        appendUnique(lastIndex)
        return work
    }

    /// 预载走稀疏缓存块：已落盘块直接复用计数，
    /// 缺块经单飞拉取落盘（含头/尾辅助块供容器
    /// 探测），不再与正式播放/缓存预拉重复拉。
    /// 块计划见 preloadAnchorBlockIndices（落点
    /// 退 8 向前连续，片头 0 连头）。
    /// 返回已备字节数（只计锚点连续段），
    /// 不可缓存返回 0。
    func prefetchHeadBlocks(
        identity: String, upstreamString: String,
        headers: [String: String], byteLimit: Int,
        yieldToFormalPlayback: Bool = false,
        endFraction: Double = 1,
        stopAtCacheLimit: Bool = false,
        introSeconds: Int = 0,
        estimatedDurationSeconds: Double = 0,
        onProgress: (@Sendable (Int, Int64) -> Void)? = nil
    ) async -> Int {
        guard let upstream = URL(string: upstreamString) else { return 0 }
        let key = PrebufferCacheService.cacheKey(for: identity)
        if context(forKey: key) == nil {
            _ = register(identity: identity, upstream: upstreamString,
                         headers: headers, isHLS: false,
                         playlistProxyURL: nil, limitBytes: 0)
        }
        noteHeadPrefetch(key: key, target: byteLimit, prepared: 0,
                         total: 0, state: "开始")
        guard let validated = await validate(
            key: key, upstream: upstream, headers: headers)
        else {
            noteHeadPrefetch(key: key, target: byteLimit, prepared: 0,
                             total: 0, state: "探活失败返回0")
            return 0
        }
        let total = validated.total
        // 锚点落点向前连续（2026-12-23）：首段与
        // 续拉同计划——片头>0 从估/校准落点退 8
        // 块向后连续拉，endFraction 截到片尾开始
        // 块；片头 0 文件头连续。头/尾辅助块另拉
        // 供容器探测，不计百分比/已备字节。
        lock.lock()
        let calibratedLanding =
            preloadAnchorCalibrated[key]
        lock.unlock()
        let estimatedLanding = Self.preloadLandingBlock(
            total: total, introSeconds: introSeconds,
            estimatedDurationSeconds: estimatedDurationSeconds)
        if let estimatedLanding {
            lock.lock()
            preloadAnchorEstimates[key] = estimatedLanding
            lock.unlock()
        }
        let plan = Self.preloadAnchorBlockIndices(
            total: total, byteLimit: byteLimit,
            introSeconds: introSeconds,
            estimatedDurationSeconds: estimatedDurationSeconds,
            calibratedLandingBlock: calibratedLanding,
            endFraction: endFraction)
        let planSet = Set(plan)
        var work: [Int64] = []
        func appendWork(_ index: Int64) {
            if !work.contains(index) { work.append(index) }
        }
        plan.forEach(appendWork)
        appendWork(0)
        appendWork((total - 1) / Self.blockSize)
        let landingNote = (calibratedLanding
            ?? estimatedLanding).map {
            " 落点块\($0)\(calibratedLanding != nil ? "(校准)" : "(估)")"
        } ?? ""
        log("预载锚点向前连续 计划块\(plan.count) 工作块\(work.count) 起始块\(plan.first ?? 0)\(landingNote) 目标\(byteLimit / 1024 / 1024)MB \(introSeconds > 0 ? " 片头\(introSeconds)s估时长\(Int(estimatedDurationSeconds))s" : " 片头0连头")")
        // 串行爬坡：限速期内部单路保证聚合速率等于档位，
        // 满15秒且正式lead健康全速后才放开内部并发。
        // 详情预载无正式播放竞争，保持内部4路。
        log("串行拉块 计划块\(work.count) 目标\(byteLimit / 1024 / 1024)MB  " + serialPullStageNote)
        // 已备字节含部分块：完成块+在途块已收前缀，
        // 百分比随涓流推进不再等整块落盘才动。
        let tracker = PreloadPartialTracker()
        var prepared: Int64 = 0
        var completed = 0
        var breakState: String?
        var nextPosition = 0
        await withTaskGroup(
            of: (Int64, Int64, String?, Bool).self
        ) { group in
            var inFlight = 0
            // 派发下一块：在途部分字节经 tracker
            // 节流上报，百分比不等整块落盘。
            func dispatch() {
                // 下一集预缓存达缓存上限停派发：
                // 已拉块保留、切集正式预缓存滚动
                // 淘汰接管，不白拉写不进的块。
                if stopAtCacheLimit, breakState == nil,
                   let limit = self.context(forKey: key)?
                       .limitBytes,
                   limit > 0,
                   self.totalCachedBytes() >= limit {
                    breakState = "缓存上限停续拉"
                    self.log("下一集预缓存达缓存上限"
                             + "\(limit / 1024 / 1024)MB 停续拉")
                }
                while nextPosition < work.count,
                      inFlight < (yieldToFormalPlayback
                          ? self.serialPullLaneCap() : 4),
                      breakState == nil, !Task.isCancelled {
                    let index = work[nextPosition]
                    nextPosition += 1
                    inFlight += 1
                    group.addTask {
                        let (bytes, state, cancelled) =
                            await self.fetchPreloadBlock(
                                key: key, index: index,
                                total: total,
                                upstream: upstream,
                                headers: headers,
                                yieldToFormalPlayback:
                                    yieldToFormalPlayback,
                                onPartial: { received in
                                    // 百分比只计锚点连续段：
                                    // 头/尾辅助块不虚报进度。
                                    guard planSet.contains(index)
                                    else { return }
                                    if let report = tracker
                                        .notePartial(
                                            index: index,
                                            bytes: received) {
                                        onProgress?(
                                            Int(report), total)
                                    }
                                })
                        return (index, bytes, state, cancelled)
                    }
                }
            }
            dispatch()
            // 慢块锁死单路时定时重评路数：爬坡到全速后
            // 不等首块完成就补派，防百度单连接首段饿死。
            group.addTask {
                try? await Task.sleep(
                    nanoseconds: 1_000_000_000)
                return (-1, 0, nil, false)
            }
            while let (index, bytes, state, cancelled)
                = await group.next() {
                if index == -1 {
                    if nextPosition < work.count,
                       !Task.isCancelled {
                        dispatch()
                        group.addTask {
                            try? await Task.sleep(
                                nanoseconds: 1_000_000_000)
                            return (-1, 0, nil, false)
                        }
                    }
                    continue
                }
                inFlight -= 1
                if planSet.contains(index) {
                    prepared = tracker.noteFinished(
                        index: index, bytes: bytes)
                }
                completed += 1
                if let state, breakState == nil {
                    breakState = state
                }
                if cancelled, Task.isCancelled {
                    group.cancelAll()
                }
                noteHeadPrefetch(
                    key: key, target: byteLimit,
                    prepared: Int(prepared), total: total,
                    state: "进行中 块\(completed)/\(work.count)")
                onProgress?(Int(prepared), total)
                dispatch()
            }
        }
        prepared = tracker.total
        noteHeadPrefetch(
            key: key, target: byteLimit, prepared: Int(prepared),
            total: total,
            state: breakState ?? (Task.isCancelled ? "取消收尾" : "完成"))
        onProgress?(Int(prepared), total)
        return Int(prepared)
    }

    /// 预载单块拉取：已落盘直接计数；让路暂停/
    /// 卡顿真停取消/断块退避补拉都在块内循环。
    /// 返回（已备字节， 断块状态， 是否取消）。
    private func fetchPreloadBlock(
        key: String, index: Int64, total: Int64,
        upstream: URL, headers: [String: String],
        yieldToFormalPlayback: Bool,
        onPartial: (@Sendable (Int64) -> Void)? = nil
    ) async -> (Int64, String?, Bool) {
        let expected = min(Self.blockSize,
                           total - index * Self.blockSize)
        guard expected > 0 else { return (0, nil, false) }
        if hasBlock(key: key, index: index, expected: expected) {
            return (expected, nil, false)
        }
        // 已存部分字节（取消/断块收尾计数）：部分块
        // 存盘可续拉，已备口径含它不再记 0。
        func storedPartialBytes() -> Int64 {
            let size = Int64((try? partialBlockURL(key, index)
                .resourceValues(forKeys: [.fileSizeKey]))?
                .fileSize ?? 0)
            return Self.partialResumeOffset(
                partialBytes: size, expected: expected)
        }
        if storedPartialBytes() > 0 {
            onPartial?(storedPartialBytes())
        }
        var blockRounds = 0
        // 同块 0 字节连取消计数（项5b）：有新字节
        // 进账即清零，只对零进账空转退避。
        var consecutiveZeroByteCancels = 0
        while true {
            if yieldToFormalPlayback {
                var waited: TimeInterval = 0
                // 真让路无封顶硬推：正式demand独占/真卡顿/
                // lead见底/正式预缓存阶段重新活跃时暂停，
                // 条件解除或切集取消才恢复。lead不足但未
                // 见底不整段停拉，由爬坡速率收回。
                while shouldYieldPreloadContinuation(key: key),
                      !Task.isCancelled {
                    if waited == 0 {
                        logYieldThrottled(
                            signature: "preloadYieldWait-\(key)-\(index)",
                            message: "串行拉取让路正式播放 暂停 块\(index) " + serialPullStageNote)
                    }
                    try? await Task.sleep(
                        nanoseconds: 500_000_000)
                    waited += 0.5
                }
                if waited > 0 {
                    restartSerialPullRamp(
                        reason: "让路解除",
                        pausedSeconds: waited)
                }
            }
            if Task.isCancelled {
                return (storedPartialBytes(), nil, true)
            }
            let blockStartedAt = Date()
            let bytesBeforeAttempt = storedPartialBytes()
            let (outcome, _) = await fetchBlock(
                key: key, index: index, expected: expected,
                upstream: upstream, headers: headers,
                preloadOwned: yieldToFormalPlayback,
                pacePreload: yieldToFormalPlayback,
                // 首段块 15 秒超时（正式/预缓存 30）：
                // 慢线单块挂满 30 秒×2 次重试，首段
                // 76 秒 0KB 无日志（2026-12-21 20:00
                // 第 3 集），早失败早补拉/定性。超时
                // 已收前缀存部分块，补拉从断点续。
                requestTimeout: 30,
                onChunk: { chunk, start in
                    onPartial?(start + Int64(chunk.count))
                })
            if outcome.cancelled {
                if Task.isCancelled || !yieldToFormalPlayback {
                    return (storedPartialBytes(), nil, true)
                }
                // 项5b：同块 0 新字节反复被真停时旧版
                // 立即 continue 重拉、健康 tick 再掐，
                // 十几条取消日志刷屏且上游空转。日志
                // 同块去重，零进账连取消逐级退避
                // （2/5/10/20/30 秒），正式恢复健康/
                // 切集提升提前结束退避；有新字节进账
                // 说明上游在给数据，清零不退避。
                let newBytes = max(
                    Int64(outcome.data.count)
                        - bytesBeforeAttempt, 0)
                if newBytes == 0 {
                    consecutiveZeroByteCancels += 1
                } else {
                    consecutiveZeroByteCancels = 0
                }
                let cancelBackoff =
                    Self.preloadYieldCancelBackoff(
                        consecutiveZeroByteCancels:
                            consecutiveZeroByteCancels)
                logYieldThrottled(
                    signature: "preloadBlockYieldCancel-\(key)-\(index)",
                    message: "预载在途块被卡顿让路取消 块\(index) "
                        + "已收\(outcome.data.count)/\(expected)字节 "
                        + "部分块已存恢复后续拉"
                        + (consecutiveZeroByteCancels > 1
                            ? " 同块0字节连取消\(consecutiveZeroByteCancels)次 退避\(Int(cancelBackoff))s"
                            : ""))
                if cancelBackoff > 0 {
                    var slept: TimeInterval = 0
                    while slept < cancelBackoff,
                          !Task.isCancelled,
                          !preloadCancelBackoffShouldEnd(
                            key: key) {
                        try? await Task.sleep(
                            nanoseconds: 500_000_000)
                        slept += 0.5
                    }
                }
                continue
            }
            if Int64(outcome.data.count) == expected {
                if yieldToFormalPlayback {
                    let delay = preloadPaceDelay(
                        bytes: expected,
                        elapsed: Date().timeIntervalSince(
                            blockStartedAt),
)
                    if delay > 0 {
                        var remaining = delay
                        while remaining > 0, !Task.isCancelled {
                            lock.lock()
                            let promoted = promotedPreloadKey == key
                            lock.unlock()
                            if promoted { break }
                            let step = min(remaining, 0.5)
                            try? await Task.sleep(
                                nanoseconds: UInt64(
                                    step * 1_000_000_000))
                            remaining -= step
                        }
                    }
                }
                return (expected, nil, false)
            }
            blockRounds += 1
            let state = "断块\(index) status=\(outcome.http?.statusCode ?? 0) error=\(outcome.errorCode.map(String.init) ?? "无") 已收\(outcome.data.count)/\(expected)"
            guard blockRounds <= 3 else {
                return (storedPartialBytes(), state, false)
            }
            let backoff = [2.0, 5.0, 10.0][blockRounds - 1]
            log("预载断块补拉 块\(index) 第\(blockRounds)轮 退避\(Int(backoff))s")
            var slept: TimeInterval = 0
            while slept < backoff, !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: 500_000_000)
                slept += 0.5
            }
        }
    }

    /// 写盘守卫：全局占用达上限或磁盘余量不足 1GB 时只
    /// 转发不落盘（先淘汰最旧非当前集腾位）。
    private func canWrite(bytes: Int64, key: String) -> Bool {
        let limit = context(forKey: key)?.limitBytes ?? 0
        if limit > 0 {
            var total = totalCachedBytes()
            if total + bytes > limit {
                // 淘汰必须腾到「上限-待写块」以下：旧版只
                // 淘汰到上限本身，腾完仍装不下这一块，
                // 预缓存一满就停、再被轮询空转重启。
                evict(limitBytes: limit, protecting: key,
                      targetBytes: limit - bytes)
                total = totalCachedBytes()
            }
            if total + bytes > limit { return false }
        }
        if let available = try? PrebufferCacheService.cacheDirectory
            .resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage,
           available < 1024 * 1024 * 1024 {
            return false
        }
        return true
    }

    /// 代理 /seg 落盘守卫：引擎按需分片旧版无上限
    /// 直写，片尾缓冲/预载分片把总量顶过设置上限，
    /// 连续预缓存再被预留挡住只拉一部分。超上限先
    /// 滚动淘汰，仍装不下只转发不落盘。
    func shouldCacheExternalWrite(bytes: Int64,
                                  key: String?) -> Bool {
        guard let key else { return true }
        return canWrite(bytes: bytes, key: key)
    }

    func totalCachedBytes() -> Int64 {
        lock.lock()
        let cached = approxTotalBytes
        lock.unlock()
        if cached >= 0 { return cached }
        let computed = Self.directorySize(PrebufferCacheService.cacheDirectory)
        lock.lock()
        approxTotalBytes = computed
        lock.unlock()
        return computed
    }

    private static func directorySize(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    // MARK: - 淘汰 / 删除

    /// 单轮淘汰批量腾位：腾到目标以下再多腾一批，
    /// 下一批块写入不再触发淘汰扫描。旧版只腾到目标
    /// 本身，缓存满时每写 4MB 就全盘扫描一轮。
    /// 用户 2026-12-18 定 1GB 一批：淘汰只删别的集
    /// 最旧与当前集播放点后方最早块，前方永不删，
    /// 大批不让前方缓存条后退。小上限按目标一半
    /// 封顶，避免一次删空（如 512MB 上限批 256MB）。
    static func evictionBatchBytes(targetBytes: Int64) -> Int64 {
        min(1024 * 1024 * 1024, max(targetBytes / 2, 0))
    }

    /// 实际淘汰目标 = 腾位目标 - 批量余量（不低于 0）。
    static func effectiveEvictTarget(limitBytes: Int64,
                                     targetBytes: Int64?) -> Int64 {
        let target = max(min(targetBytes ?? limitBytes, limitBytes), 0)
        return max(target - evictionBatchBytes(targetBytes: target), 0)
    }

    /// 超上限滚动淘汰（用户 2026-12-17：上限满了删
    /// 最早、继续往前拉，永不删当前集）：依次删最旧
    /// 整集（非当前/非预载集）→最旧散文件（分片/片
    /// 头，跳过当前集的）→当前集播放点后方最早块/
    /// 分片（保留后方余量与首块）。当前集整集与播放
    /// 点前方永不删。targetBytes 为腾位目标（上限减
    /// 待写块），只淘汰到上限本身装不下新块。
    func evict(limitBytes: Int64, protecting key: String?,
               targetBytes: Int64? = nil) {
        guard limitBytes > 0 else { return }
        evictLock.lock()
        defer { evictLock.unlock() }
        let target = Self.effectiveEvictTarget(
            limitBytes: limitBytes, targetBytes: targetBytes)
        // 串行复查：并发淘汰先行者已腾够（账面总量已
        // 到目标以下）直接返回，不再重复扫盘删除。
        lock.lock()
        let approxNow = approxTotalBytes
        lock.unlock()
        if approxNow >= 0, approxNow <= target { return }
        // 耗电节流只挡「扫了却删不掉」的复扫：旧版
        // 达上限 30s 内一律不扫，恰把能删的最旧集/
        // 最早块也挡住，预缓存满后停摆再空转重启。
        lock.lock()
        let sinceScan = Date().timeIntervalSince(lastEvictScanAt)
        if sinceScan < 10, lastEvictFreedBytes == 0,
           approxTotalBytes > target {
            lock.unlock()
            return
        }
        lastEvictScanAt = Date()
        // 保护集：调用方指定集 + 当前登记集 + 正在预
        // 缓存集 + 最近申报播放集（预载下一集登记后
        // currentKey 会变成下一集，只护一个会把正在
        // 播的集整集删掉）。
        var protected: Set<String> = []
        if let key { protected.insert(key) }
        if let currentKey { protected.insert(currentKey) }
        if let prefetchKey { protected.insert(prefetchKey) }
        if let lastPrefetchKey {
            protected.insert(lastPrefetchKey)
        }
        if let last = lastPrefetchRequest,
           let lastKey = Self.cacheKey(fromProxyURL: last.proxyURL) {
            protected.insert(lastKey)
        }
        if let suspended = suspendedPrefetch,
           let suspendedKey = Self.cacheKey(
               fromProxyURL: suspended.proxyURL) {
            protected.insert(suspendedKey)
        }
        // 最近登记两集（正式集+预载下一集）一并
        // 保护：首段拉满触发 evictIfNeeded 时预载
        // 集分片/块不在保护集会被扫盘删掉，与正式
        // 引擎读片并发（2026-12-22 100% 崩嫌疑二）。
        for recent in contextOrder.suffix(2) {
            protected.insert(recent)
        }
        let reported = lastReportedFraction
        let anchors = continuousAnchor
        let protectedSegments: Set<String> = Set(
            protected.flatMap { hlsSegments[$0] ?? [] }.map {
                PrebufferCacheService.cacheKey(for: $0) + ".seg"
            })
        let protectedHeads: Set<String> = Set(
            protected.compactMap { contexts[$0]?.upstream }.flatMap {
                let headKey = PrebufferCacheService.cacheKey(for: $0)
                return [headKey + ".head", headKey + ".tail",
                        headKey + ".headmeta"]
            })
        lock.unlock()
        // 总量以账面为准（写块/外部写/删除均记账），
        // 免每轮递归枚举整个缓存目录逐文件取大小；
        // 账面未知或对账过期（60 秒）才真扫一次。
        lock.lock()
        let approx = approxTotalBytes
        let reconcileDue = approx < 0
            || Date().timeIntervalSince(lastEvictReconcileAt) >= 60
        if reconcileDue { lastEvictReconcileAt = Date() }
        lock.unlock()
        var total = reconcileDue
            ? Self.directorySize(PrebufferCacheService.cacheDirectory)
            : approx
        let initialTotal = total
        guard total > target else {
            lock.lock()
            approxTotalBytes = total
            lastEvictFreedBytes = 0
            lock.unlock()
            return
        }
        // 真删轮次面包屑：延后期崩窗内淘汰是否真
        // 在删此前无记录，只能靠时序猜。
        CrashLogStore.breadcrumb(
            "缓存淘汰开始 总量\(total / 1024 / 1024)MB 目标\(target / 1024 / 1024)MB")
        let fm = FileManager.default
        // 整集按 meta 最近使用升序（保护集除外）。
        let sparse = Self.sparseDirectory
        let episodeDirs = (try? fm.contentsOfDirectory(
            at: sparse, includingPropertiesForKeys: nil)) ?? []
        // lastAccess 只读一次预计算：旧版排序比较器里
        // 逐次 loadMeta 读盘解 JSON，集数多时 O(n log n)
        // 次文件 IO 全压在淘汰同步路径上。
        let sorted = episodeDirs
            .filter { !protected.contains($0.lastPathComponent) }
            .map { (dir: $0,
                    lastAccess: loadMeta($0.lastPathComponent)?
                        .lastAccess ?? 0) }
            .sorted { $0.lastAccess < $1.lastAccess }
            .map { $0.dir }
        for dir in sorted {
            if total <= target { break }
            let size = Self.directorySize(dir)
            try? fm.removeItem(at: dir)
            total -= size
            dropFeedCache(key: dir.lastPathComponent)
            lock.lock()
            validatedUpstream.removeValue(forKey: dir.lastPathComponent)
            lock.unlock()
        }
        // 散文件（分片/片头）按 mtime 升序，跳过保护
        // 集自己的分片/片头（其最早部分走下面滚动段
        // 按播放点顺序删，不按 mtime 误删前方）。
        if total > target {
            var files: [(URL, Int64, Date)] = []
            for dir in [PrebufferCacheService.segmentsDirectory,
                        PrebufferCacheService.headsDirectory] {
                for item in (try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.fileSizeKey,
                                                 .contentModificationDateKey]))
                    ?? [] {
                    if protectedSegments.contains(item.lastPathComponent)
                        || protectedHeads.contains(
                            item.lastPathComponent) {
                        continue
                    }
                    let values = try? item.resourceValues(
                        forKeys: [.fileSizeKey, .contentModificationDateKey])
                    files.append((item, Int64(values?.fileSize ?? 0),
                                  values?.contentModificationDate
                                      ?? .distantPast))
                }
            }
            for file in files.sorted(by: { $0.2 < $1.2 }) {
                if total <= target { break }
                try? fm.removeItem(at: file.0)
                total -= file.1
            }
        }
        // 滚动段：保护集（当前集）只删播放点后方最早
        // 块/分片，腾位继续往前拉；整集与前方永不删。
        // 播放点取最近上报与 anchor 的较小值，seek 回
        // 退未重启时不误删即将播到的块。
        if total > target {
            for protectedKey in protected {
                if total <= target { break }
                let fraction = min(reported[protectedKey] ?? 0,
                                   anchors[protectedKey]
                                       ?? reported[protectedKey] ?? 0)
                guard fraction > 0 else { continue }
                // 直链稀疏块：删 [1, 播放块-余量) 最早块，
                // 首块保留（预览物化/起播探针要头部）。
                if let meta = loadMeta(protectedKey), meta.total > 0 {
                    let playBlock = Int64(fraction * Double(meta.total))
                        / Self.blockSize
                    let deletableBefore = playBlock
                        - Self.rollingKeepBehindBlocks
                    if deletableBefore > 1 {
                        let dir = episodeDirectory(protectedKey)
                        let items = (try? fm.contentsOfDirectory(
                            at: dir,
                            includingPropertiesForKeys: [.fileSizeKey]))
                            ?? []
                        var blocks: [(Int64, URL, Int64)] = []
                        for item in items
                        where item.pathExtension == "bin" {
                            let name = item.deletingPathExtension()
                                .lastPathComponent
                            guard name.hasPrefix("block-"),
                                  let index = Int64(name.dropFirst(6)),
                                  index >= 1,
                                  index < deletableBefore else { continue }
                            let size = Int64((try? item.resourceValues(
                                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                            blocks.append((index, item, size))
                        }
                        for block in blocks.sorted(by: { $0.0 < $1.0 }) {
                            if total <= target { break }
                            try? fm.removeItem(at: block.1)
                            noteBlockMissing(key: protectedKey,
                                             index: block.0)
                            total -= block.2
                        }
                    }
                }
                // HLS 分片：删播放分片-余量之前的最早分片。
                lock.lock()
                let segments = hlsSegments[protectedKey] ?? []
                lock.unlock()
                if total > target, !segments.isEmpty {
                    let playIndex = Int(fraction
                        * Double(segments.count))
                    let deletableBefore = min(
                        playIndex - Self.rollingKeepBehindSegments,
                        segments.count)
                    if deletableBefore > 0 {
                        for segment in segments[..<deletableBefore] {
                            if total <= target { break }
                            let file = PrebufferCacheService
                                .segmentsDirectory.appendingPathComponent(
                                    PrebufferCacheService.cacheKey(
                                        for: segment) + ".seg")
                            let size = Int64((try? file.resourceValues(
                                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                            if size > 0 {
                                try? fm.removeItem(at: file)
                                total -= size
                            }
                        }
                    }
                }
            }
        }
        let freed = max(initialTotal - total, 0)
        lock.lock()
        approxTotalBytes = max(total, 0)
        lastEvictFreedBytes = freed
        lock.unlock()
        if freed > 0,
           Date().timeIntervalSince(lastEvictLogAt) >= 30 {
            lastEvictLogAt = Date()
            log("缓存滚动淘汰释放\(freed / 1024 / 1024)MB 至\(total / 1024 / 1024)MB 上限\(limitBytes / 1024 / 1024)MB")
        }
    }

    private func purgeEpisodeFiles(_ key: String) {
        let dir = episodeDirectory(key)
        let size = Self.directorySize(dir)
        try? FileManager.default.removeItem(at: dir)
        dropFeedCache(key: key)
        lock.lock()
        if approxTotalBytes >= 0 {
            approxTotalBytes = max(approxTotalBytes - size, 0)
        }
        validatedUpstream.removeValue(forKey: key)
        lock.unlock()
    }

    /// 删除单集影视缓存（切集删上一集调用；预载下一集
    /// 的缓存是另一集身份，不受影响）。含稀疏块、HLS
    /// 分片、预载片头/片尾、预览物化文件。只取消本集
    /// 预拉，不误停新集预拉。
    func deleteEpisode(identity: String, reason: String) {
        let key = PrebufferCacheService.cacheKey(for: identity)
        lock.lock()
        let ownPrefetch = prefetchKey == key
        if let suspended = suspendedPrefetch,
           Self.cacheKey(fromProxyURL: suspended.proxyURL) == key {
            suspendedPrefetch = nil
        }
        if let last = lastPrefetchRequest,
           Self.cacheKey(fromProxyURL: last.proxyURL) == key {
            lastPrefetchRequest = nil
        }
        if lastPrefetchKey == key {
            lastPrefetchKey = nil
            // 直链地址无 k，上面按 k 匹配清不掉挂起/
            // 最近请求，认存键一并清，防残留错位。
            suspendedPrefetch = nil
            lastPrefetchRequest = nil
        }
        if prefetchCompletedKey == key {
            prefetchCompletedKey = nil
        }
        lock.unlock()
        // 删集先停洞填，防删后洞填把缓存目录写回来。
        lock.lock()
        let ownHoleFill = holeFillKey == key
        lock.unlock()
        if ownHoleFill { cancelHoleFill() }
        if ownPrefetch { cancelPrefetch(reason: reason) }
        var removed = Self.directorySize(episodeDirectory(key))
        purgeEpisodeFiles(key)
        lock.lock()
        let segments = hlsSegments.removeValue(forKey: key) ?? []
        hlsDurations.removeValue(forKey: key)
        hlsPreviewHeaderLines.removeValue(forKey: key)
        uncacheableUpstream.removeValue(forKey: key)
        let ctx = contexts.removeValue(forKey: key)
        contextOrder.removeAll { $0 == key }
        if currentKey == key { currentKey = nil }
        lock.unlock()
        let fm = FileManager.default
        for segment in segments {
            let file = PrebufferCacheService.segmentsDirectory
                .appendingPathComponent(
                    PrebufferCacheService.cacheKey(for: segment) + ".seg")
            removed += Int64((try? file.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            try? fm.removeItem(at: file)
        }
        if let upstream = ctx?.upstream {
            let headKey = PrebufferCacheService.cacheKey(for: upstream)
            for suffix in [".head", ".tail", ".headmeta"] {
                try? fm.removeItem(
                    at: PrebufferCacheService.headsDirectory
                        .appendingPathComponent(headKey + suffix))
            }
        }
        try? FileManager.default.removeItem(at: previewFileURL(key))
        lock.lock()
        materializedBlocks.removeValue(forKey: key)
        continuousAnchor.removeValue(forKey: key)
        lastReportedFraction.removeValue(forKey: key)
        if capStoppedKey == key { capStoppedKey = nil }
        lock.unlock()
        log("删除本集影视缓存 \(reason) 释放\(removed / 1024 / 1024)MB")
    }

    /// 启动清理：开关开时上次会话（返回退出未删净/后台被
    /// 彻底关闭）全部影视资源缓存整清；开关关保留复用。
    func handleLaunchCleanup() {
        guard AppSettings.prebufferClearOnClose else {
            log("启动保留影视缓存（退出删除开关关）")
            return
        }
        // 启动期不整树枚举+删除：缓存可达数 GB/上千稀疏块，
        // App.init 同步 clearAll 会把首帧与目录加载全堵在
        // 文件系统上（2026-12-19 启动闪退排查）。先原子改名
        // 隔离（O(1)，新会话缓存目录另建、旧块永不复用），
        // 枚举计大小与删除放后台 utility 队列。
        cancelPrefetch(reason: "启动清理上次会话")
        let cacheDir = PrebufferCacheService.cacheDirectory
        let trashDir = cacheDir.deletingLastPathComponent()
            .appendingPathComponent(
                "PrebufferCache-launch-trash-\(UUID().uuidString)",
                isDirectory: true)
        lock.lock()
        approxTotalBytes = 0
        validatedUpstream.removeAll()
        uncacheableUpstream.removeAll()
        hlsSegments.removeAll()
        hlsDurations.removeAll()
        hlsPreviewHeaderLines.removeAll()
        contexts.removeAll()
        contextOrder.removeAll()
        materializedBlocks.removeAll()
        continuousAnchor.removeAll()
        lastReportedFraction.removeAll()
        capStoppedKey = nil
        lastEvictFreedBytes = -1
        prefetchCompletedKey = nil
        suspendedPrefetch = nil
        lastPrefetchRequest = nil
        lastPrefetchKey = nil
        currentKey = nil
        lock.unlock()
        dropAllFeedCache()
        CrashLogStore.breadcrumb("启动清理缓存改名隔离")
        guard FileManager.default.fileExists(atPath: cacheDir.path) else {
            log("删除全部影视缓存 启动清理上次会话 释放0MB"
                + "（TMDB/弹幕/图片缓存保留）")
            return
        }
        do {
            try FileManager.default.moveItem(at: cacheDir, to: trashDir)
        } catch {
            // 改名失败（跨卷/权限）回退原同步整清，宁慢勿留。
            clearAll(reason: "启动清理上次会话")
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let size = Self.directorySize(trashDir)
            try? FileManager.default.removeItem(at: trashDir)
            // 上次启动后台删除没跑完就崩/被杀的残留隔离目录
            // 一并清，防数 GB 垃圾堆积占满缓存卷。
            let parent = trashDir.deletingLastPathComponent()
            for item in (try? FileManager.default
                .contentsOfDirectory(atPath: parent.path)) ?? []
            where item.hasPrefix("PrebufferCache-launch-trash-") {
                try? FileManager.default.removeItem(
                    at: parent.appendingPathComponent(item))
            }
            let tmp = FileManager.default.temporaryDirectory
            for item in (try? FileManager.default
                .contentsOfDirectory(atPath: tmp.path)) ?? []
            where item.hasPrefix("ymbox-cache-preview-") {
                try? FileManager.default.removeItem(
                    at: tmp.appendingPathComponent(item))
            }
            self?.log("删除全部影视缓存 启动清理上次会话 释放\(size / 1024 / 1024)MB"
                + "（TMDB/弹幕/图片缓存保留）")
            CrashLogStore.breadcrumb("启动清理缓存后台删完")
        }
    }

    /// 删除全部影视资源缓存：只清 PrebufferCache 目录
    /// （所有集稀疏块/HLS 分片/预载片头片尾）与预览
    /// 物化临时文件。TMDB 海报/Logo/匹配、弹幕、图片、
    /// 详情缓存不在此目录，不受影响；下载文件亦然。
    func clearAll(reason: String) {
        cancelHoleFill()
        cancelPrefetch(reason: reason)
        let size = Self.directorySize(PrebufferCacheService.cacheDirectory)
        lock.lock()
        lastDeleteSnapshot = "删前快照 \(reason) 实扫\(size / 1024 / 1024)MB"
            + " 登记集\(contexts.count)"
            + " 已连续\(Int(continuousFrontier * 100))%"
            + " @\(ISO8601DateFormatter().string(from: Date()))"
        lock.unlock()
        try? FileManager.default.removeItem(
            at: PrebufferCacheService.cacheDirectory)
        let tmp = FileManager.default.temporaryDirectory
        for item in (try? FileManager.default
            .contentsOfDirectory(atPath: tmp.path)) ?? []
        where item.hasPrefix("ymbox-cache-preview-") {
            try? FileManager.default.removeItem(
                at: tmp.appendingPathComponent(item))
        }
        lock.lock()
        approxTotalBytes = 0
        validatedUpstream.removeAll()
        uncacheableUpstream.removeAll()
        hlsSegments.removeAll()
        hlsDurations.removeAll()
        hlsPreviewHeaderLines.removeAll()
        contexts.removeAll()
        contextOrder.removeAll()
        materializedBlocks.removeAll()
        continuousAnchor.removeAll()
        lastReportedFraction.removeAll()
        capStoppedKey = nil
        lastEvictFreedBytes = -1
        prefetchCompletedKey = nil
        suspendedPrefetch = nil
        lastPrefetchRequest = nil
        lastPrefetchKey = nil
        currentKey = nil
        lock.unlock()
        dropAllFeedCache()
        log("删除全部影视缓存 \(reason) 释放\(size / 1024 / 1024)MB"
            + "（TMDB/弹幕/图片缓存保留）")
    }

    // MARK: - 进度条缓存区间（实际落盘）

    /// 缓存条连续段筛选：画范围内全部连续落盘段，
    /// 不只画 anchor 向前一段。旧版拖动/seek 后 anchor
    /// 跟到新播放点，anchor 之前已预缓存完整的整段被
    /// 丢弃，缓存条突然空出一大段（2026-12-21 拖到
    /// 35 分钟）。引擎探针/抽帧落的孤立小段仍不画：
    /// 连续段至少 3 个单位，或贴近 anchor（±2 单位，
    /// 吸收 VBR 时间/字节比例偏差）才画。
    static func cachedBarRuns(
        units: [(start: Double, end: Double, present: Bool)],
        anchor: Double, range: ClosedRange<Double>,
        minimumRunUnits: Int = 3
    ) -> [ClosedRange<Double>] {
        guard !units.isEmpty else { return [] }
        let anchorIndex = units.firstIndex {
            anchor < $0.end
        } ?? units.count - 1
        var runs: [ClosedRange<Double>] = []
        var runStartIndex: Int?
        func finishRun(endIndex: Int) {
            guard let startIndex = runStartIndex else { return }
            runStartIndex = nil
            let count = endIndex - startIndex + 1
            let nearAnchor = startIndex - 2 <= anchorIndex
                && anchorIndex <= endIndex + 2
            guard count >= minimumRunUnits || nearAnchor
            else { return }
            let drawnStart = max(units[startIndex].start,
                                 range.lowerBound)
            let drawnEnd = min(units[endIndex].end,
                               range.upperBound)
            guard drawnEnd > drawnStart else { return }
            runs.append(drawnStart...drawnEnd)
        }
        for (index, unit) in units.enumerated() {
            if unit.present {
                if runStartIndex == nil { runStartIndex = index }
            } else {
                finishRun(endIndex: index - 1)
            }
        }
        finishRun(endIndex: units.count - 1)
        return runs
    }

    /// 缓存条显示区间：范围内全部连续已缓存段整条
    /// 连起来画（见 cachedBarRuns），散段不画。
    func cachedFractions(proxyURL: String?) -> [ClosedRange<Double>] {
        guard let key = resolvedKey(forPlaybackURL: proxyURL),
              let ctx = context(forKey: key) else { return [] }
        lock.lock()
        let rawAnchor = continuousAnchor[key]
        let range = prefetchRanges[key] ?? 0...1
        lock.unlock()
        guard let rawAnchor else { return [] }
        // 不可用退避期不画缓存条：无落盘连续段时锚点
        // 跟随播放点会画出假连续到播放点。
        lock.lock()
        let unavailable = prefetchUnavailableKey == key
            && Date() < prefetchUnavailableUntil
        lock.unlock()
        if unavailable { return [] }
        // 缓存条只画片头片尾范围内连续段：anchor 钳进
        // 范围，段端点再钳，范围外已落盘散段不画。
        let anchor = Self.clampedPrefetchFraction(
            rawAnchor, range: range)
        if ctx.isHLS {
            lock.lock()
            let segments = hlsSegments[key] ?? []
            let durations = hlsDurations[key] ?? []
            lock.unlock()
            guard !segments.isEmpty else { return [] }
            let weights = durations.count == segments.count
                && durations.reduce(0, +) > 0
                ? durations
                : [Double](repeating: 1, count: segments.count)
            let totalWeight = weights.reduce(0, +)
            let onDisk = Set((try? FileManager.default
                .contentsOfDirectory(
                    atPath: PrebufferCacheService
                        .segmentsDirectory.path)) ?? [])
            var cursor = 0.0
            let units: [(start: Double, end: Double,
                         present: Bool)] = segments.enumerated()
                .map { index, segment in
                    let start = cursor / totalWeight
                    cursor += weights[index]
                    return (start: start,
                            end: min(cursor / totalWeight, 1.0),
                            present: onDisk.contains(
                                PrebufferCacheService.cacheKey(
                                    for: segment) + ".seg"))
                }
            return Self.cachedBarRuns(
                units: units, anchor: anchor, range: range)
        }
        guard let meta = loadMeta(key), meta.total > 0 else { return [] }
        func expected(_ index: Int64) -> Int64 {
            min(Self.blockSize, meta.total - index * Self.blockSize)
        }
        // 只枚举与预缓存范围相交的块：范围外散块不画，
        // 也不为画条逐块 stat 整集。
        let firstIndex = max(
            Int64(range.lowerBound * Double(meta.total))
                / Self.blockSize, 0)
        let lastIndex = min(
            Int64(range.upperBound * Double(meta.total))
                / Self.blockSize,
            (meta.total - 1) / Self.blockSize)
        guard lastIndex >= firstIndex else { return [] }
        let units: [(start: Double, end: Double,
                     present: Bool)] = (firstIndex...lastIndex)
            .map { index in
                let startByte = index * Self.blockSize
                let endByte = startByte + expected(index)
                return (start: Double(startByte) / Double(meta.total),
                        end: Double(endByte) / Double(meta.total),
                        present: hasBlock(
                            key: key, index: index,
                            expected: expected(index)))
            }
        return Self.cachedBarRuns(
            units: units, anchor: anchor, range: range)
    }

    /// 全部落盘区间（含散段，预览命中判定用，不上缓存条）。
    func allCachedFractions(proxyURL: String?) -> [ClosedRange<Double>] {
        guard let key = resolvedKey(forPlaybackURL: proxyURL),
              let ctx = context(forKey: key) else { return [] }
        if ctx.isHLS {
            lock.lock()
            let segments = hlsSegments[key] ?? []
            let durations = hlsDurations[key] ?? []
            lock.unlock()
            guard !segments.isEmpty else { return [] }
            // 按 EXTINF 时长累计映射（无时长退化为等分估算）：
            // 缓存条长度 = 已落盘分片时长占总时长比例。
            let weights = durations.count == segments.count
                && durations.reduce(0, +) > 0
                ? durations
                : [Double](repeating: 1, count: segments.count)
            let totalWeight = weights.reduce(0, +)
            let onDisk = Set((try? FileManager.default
                .contentsOfDirectory(
                    atPath: PrebufferCacheService
                        .segmentsDirectory.path)) ?? [])
            var ranges: [ClosedRange<Double>] = []
            var runStart: Double?
            var cursor = 0.0
            for (index, segment) in segments.enumerated() {
                let exists = onDisk.contains(
                    PrebufferCacheService.cacheKey(for: segment)
                        + ".seg")
                let segStart = cursor / totalWeight
                cursor += weights[index]
                let segEnd = cursor / totalWeight
                if exists, runStart == nil { runStart = segStart }
                if !exists, let start = runStart {
                    ranges.append(start...segStart)
                    runStart = nil
                }
                if index == segments.count - 1, let start = runStart {
                    ranges.append(start...min(segEnd, 1.0))
                }
            }
            return ranges
        }
        guard let meta = loadMeta(key), meta.total > 0 else { return [] }
        let dir = episodeDirectory(key)
        let items = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var blocks: [(index: Int64, size: Int64)] = []
        for item in items where item.lastPathComponent.hasPrefix("block-")
            && item.pathExtension == "bin" {
            let name = item.deletingPathExtension().lastPathComponent
            guard let index = Int64(name.dropFirst(6)) else { continue }
            let size = Int64((try? item.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            blocks.append((index, size))
        }
        var ranges: [ClosedRange<Double>] = []
        var runStartByte: Int64?
        var runEndByte: Int64 = 0
        for block in blocks.sorted(by: { $0.index < $1.index }) {
            let start = block.index * Self.blockSize
            let end = min(start + block.size, meta.total)
            if let runStart = runStartByte, start <= runEndByte {
                runEndByte = max(runEndByte, end)
                _ = runStart
            } else {
                if let runStart = runStartByte {
                    ranges.append(Double(runStart) / Double(meta.total)
                        ... Double(runEndByte) / Double(meta.total))
                }
                runStartByte = start
                runEndByte = end
            }
        }
        if let runStart = runStartByte {
            ranges.append(Double(runStart) / Double(meta.total)
                ... Double(runEndByte) / Double(meta.total))
        }
        return ranges
    }

    // MARK: - 连续预缓存

    /// 连续预缓存：首帧后从播放点滑动窗口并发全速向前
    /// 拉到上限/集尾，播放/暂停都继续（全速档不让路，
    /// 缓冲不足收 1 路全局限速、暂停全速）；seek 后
    /// forceRestart 从新位置重新连续
    /// 拉，已缓存块跳过不重拉。预载下一集期间闸门挂起
    /// 让路。开关关不拉。切后台申请有限后台时间，系统
    /// 回收即停，回前台由播放器再次调用续拉。
    /// 大领先卡顿诊断（2026-12-23 项4）：已缓存
    /// 区间连续性（段数/播放点起连续到哪/首洞块）、
    /// 最近 demand 块与播放点估块差。领先 82.6s 仍
    /// 卡 -1001 疑洞：bufferedPosition 是引擎缓冲
    /// 尾，中间有洞时尾领先虚高，本行区分真连续
    /// 与洞后虚高。HLS 只报区间段数。
    func cacheContinuityNote(proxyURL: String?,
                             positionFraction: Double) -> String {
        guard let key = resolvedKey(forPlaybackURL: proxyURL),
              let ctx = context(forKey: key) else {
            return "缓存连续性 无登记集"
        }
        let ranges = allCachedFractions(proxyURL: proxyURL)
        lock.lock()
        let miss = lastDemandMiss
        let calibrated = preloadAnchorCalibrated[key]
        let estimated = preloadAnchorEstimates[key]
        lock.unlock()
        var note = "缓存区间\(ranges.count)段"
        if !ranges.isEmpty {
            note += " [" + ranges.prefix(6).map {
                "\(Int($0.lowerBound * 100))-\(Int($0.upperBound * 100))%"
            }.joined(separator: ",") + "]"
        }
        if !ctx.isHLS, let meta = loadMeta(key), meta.total > 0 {
            let playBlock = Int64(
                min(max(positionFraction, 0), 1)
                    * Double(meta.total)) / Self.blockSize
            func expected(_ index: Int64) -> Int64 {
                min(Self.blockSize,
                    meta.total - index * Self.blockSize)
            }
            // 播放点块起向前扫连续段（封顶 512 块防
            // 诊断本身扫整集），首洞即连续性断点。
            var cursor = playBlock
            let cap = min(playBlock + 512,
                          (meta.total - 1) / Self.blockSize)
            while cursor <= cap,
                  hasBlock(key: key, index: cursor,
                           expected: expected(cursor)) {
                cursor += 1
            }
            note += " 播放点估块\(playBlock) 连续到块\(cursor - 1)"
                + (cursor <= cap
                    ? " 首洞块\(cursor)(距播放点\(cursor - playBlock)块)"
                    : " 连续512块+无洞")
            if let miss, miss.key == key {
                note += " 最近demand块\(miss.index)"
                    + " 距播放点\(miss.index - playBlock)块"
                    + " \(Int(Date().timeIntervalSince(miss.at)))s前"
            } else {
                note += " 最近demand 无同集记录"
            }
        }
        if let estimated {
            note += " 落点估块\(estimated)"
                + (calibrated.map { " 校准块\($0) 估偏\($0 - estimated)" }
                   ?? " 未校准")
        }
        return note
    }

    /// 接管后正式预缓存立即重启（2026-12-23 项3）：
    /// 清恢复冷却/健康保持/未拉满守卫后以播放点
    /// 锚 forceRestart，消接管后 28s 空窗（旧版
    /// 健康门武装+领先 1s，5 秒轮询被保持期挡住，
    /// 领先耗尽才重启）。只清本集守卫，不动预载
    /// 闸门（闸门在时 startPrefetch 仍挂起排队，
    /// 闸门归零从最新点恢复）。
    func restartPrefetchAfterTakeover(
        proxyURL: String?, positionFraction: Double,
        playing: Bool, range: ClosedRange<Double>,
        durationSeconds: Double) {
        if let key = resolvedKey(forPlaybackURL: proxyURL) {
            lock.lock()
            prefetchResumeCooldownUntil = .distantPast
            prefetchHealthHoldUntil = .distantPast
            prefetchHealthGateArmed = false
            // 接管后进入正式预缓存串行阶段，统一慢速
            // 爬坡护住备机有限领先，不再独立接管爬坡。
            seekGraceUntil = .distantPast
            if incompletePrefetchKey == key {
                incompletePrefetchKey = nil
            }
            if capStoppedKey == key { capStoppedKey = nil }
            if prefetchCompletedKey == key {
                prefetchCompletedKey = nil
            }
            lock.unlock()
        }
        log("接管后正式预缓存立即重启 播放点\(Int(min(max(positionFraction, 0), 1) * 100))% 清冷却/健康保持 串行爬坡")
        startPrefetch(proxyURL: proxyURL,
                      positionFraction: positionFraction,
                      playing: playing, forceRestart: true,
                      range: range,
                      durationSeconds: durationSeconds)
    }

    func startPrefetch(proxyURL: String?, positionFraction: Double,
                       playing: Bool = false,
                       forceRestart: Bool = false,
                       range: ClosedRange<Double> = 0...1,
                       durationSeconds: Double = 0) {
        guard AppSettings.prebufferToFile,
              let key = resolvedKey(forPlaybackURL: proxyURL),
              let ctx = context(forKey: key) else {
            // 缓存条一直不动定位：记守卫失败原因
            // （用户 2026-12-16 百度原画无缓存条）。
            let urlNote = proxyURL.map {
                AppDiagnosticStore.maskedURL($0)
            } ?? "无地址"
            let form = proxyURL.map { url -> String in
                if PrebufferCacheService.isOwnProxyURL(url) {
                    return Self.cacheKey(fromProxyURL: url) != nil
                        ? "自家缓存代理" : "自家纯转发代理无k"
                }
                if PrebufferCacheService.isLoopbackHost(
                    URL(string: url)?.host) {
                    return "spider回环直连"
                }
                return url.hasPrefix("file://") ? "本地文件" : "远程直连"
            } ?? "无"
            let reason = "连续预缓存未启动 开关\(AppSettings.prebufferToFile) "
                + "k\(resolvedKey(forPlaybackURL: proxyURL) != nil) "
                + "ctx\(resolvedKey(forPlaybackURL: proxyURL).flatMap { context(forKey: $0) } != nil)"
                + " 形态\(form) 地址\(urlNote)"
            lock.lock()
            let changed = prefetchState != reason
            prefetchState = reason
            lastPrefetchGuardNote = reason
            // 换集后新集守卫失败（ctx 未登记/预缓冲
            // 关）：旧集存键/最近请求不清，完成判定
            // 可能凭旧 completedKey 误放行、让路判定
            // formalKey 指向旧集。地址已换即清存键与
            // 最近请求；同地址 transient 失败保留。
            if let proxyURL,
               lastPrefetchRequest?.proxyURL != proxyURL {
                lastPrefetchKey = nil
                lastPrefetchRequest = nil
            }
            lock.unlock()
            if changed { log(reason) }
            return
        }
        lock.lock()
        lastPrefetchGuardNote = "守卫通过 集键\(String(key.prefix(8))) HLS\(ctx.isHLS) 上限\(ctx.limitBytes / 1024 / 1024)MB"
        // 存集键供完成判定/正式集识别：绕代理直连
        // 地址无 k，事后反推必 nil（见 lastPrefetchKey）。
        if lastPrefetchKey != key {
            // 换集重置闸门诊断节流，新集卡住首行不延迟。
            lastPreloadGateNoteAt = .distantPast
        }
        lastPrefetchKey = key
        lock.unlock()
        let rawFraction = min(max(positionFraction, 0), 1)
        let rangeLo = min(max(range.lowerBound, 0), 1)
        let rangeHi = min(max(range.upperBound, 0), 1)
        let range: ClosedRange<Double> = rangeHi > rangeLo
            ? rangeLo...rangeHi
            : 0...1
        // 范围外不预缓存：片头前钳到片头结束处起拉；
        // 片尾后不启动（见下）。拖到范围外播放经代理
        // 按需拉取 fetchBlock 不受此限。
        let fraction = Self.clampedPrefetchFraction(
            rawFraction, range: range)
        // 极速真单拉：正式预缓存不再做第二拉取者
        // （旧版首帧后 4 路并发拉分片+失败重试+
        // 补洞轮，与引擎生产者并发抢同一签名上游；
        // 同片单飞只合并在途，失败后引擎/预缓存
        // 轮流重拉）。只登记锚点/范围供缓存条按
        // 引擎已落盘分片画条，不启拉取任务；下一集
        // 预载走片尾窗兜底，地址更新鲜。引擎经
        // 代理拉的分片照常落盘复用。
        if ctx.isHLS,
           PrebufferCacheService.isQuarkFastURL(ctx.upstream)
            || (proxyURL.map {
                PrebufferCacheService.isQuarkFastURL($0)
            } ?? false) {
            lock.lock()
            continuousAnchor[key] = fraction
            prefetchRanges[key] = range
            lastReportedFraction[key] = rawFraction
            lastPrefetchRequest = (proxyURL, fraction,
                                   playing, range)
            let state = "极速真单拉 正式预缓存停拉 引擎单拉落盘"
            let changed = prefetchState != state
            prefetchState = state
            let runningSameKey = prefetchKey == key
                && prefetchTask != nil
            lock.unlock()
            if runningSameKey {
                cancelPrefetch(reason: "极速真单拉")
            }
            if changed { log(state) }
            return
        }
        lock.lock()
        if durationSeconds > 0 {
            prefetchDurationSeconds = durationSeconds
        }
        // 正式集总长供码率下限（见 formalTotalBytes）：
        // 5 秒轮询刷新，meta 探活后到也能补上；换集
        // 旧总长不串（key 对不上时下限走回退档）。
        if !ctx.isHLS, let total = loadMeta(key)?.total,
           total > 0 {
            formalTotalBytes = total
            formalTotalBytesKey = key
        }
        // 暂停→播放渐提速（Rex）：只在真切换时起
        // 提速计时，首启/切集不提速直接按健康档。
        if playing, lastReportedPlaying == false {
            resumeRampStartedAt = Date()
        } else if !playing {
            resumeRampStartedAt = nil
        }
        lastReportedPlaying = playing
        if appInBackground,
           Self.shouldStopPrefetchInBackground(
               playing: playing) {
            // 后台暂停态轮询/定时器申报只挂起不启动，
            // 回前台续拉，不在后台续拉耗电。
            suspendedPrefetch = (proxyURL, fraction,
                                 playing, range)
            lock.unlock()
            return
        }
        let rangeChanged = prefetchRanges[key].map {
            abs($0.lowerBound - range.lowerBound) > 0.000_1
                || abs($0.upperBound - range.upperBound) > 0.000_1
        } ?? (range != 0...1)
        prefetchRanges[key] = range
        // 设置中途改片头片尾：范围变化按 seek 换锚点
        // 重启（新终点截停/新起点起拉），5 秒轮询带
        // 新范围进来即生效，不等切集。
        let forceRestart = forceRestart || rangeChanged
        lastPrefetchRequest = (proxyURL, fraction, playing, range)
        // 范围变化（中途设片尾/时长后到）：旧任务终点
        // 是旧范围，锚点距离小旧版不重启、继续拉过
        // 片尾。先真停旧任务，后面按新范围重启/挂起。
        let rangeChangedRunning = rangeChanged
            && prefetchKey == key && prefetchTask != nil
        if preloadPausesPrefetch, preloadPriorityCount > 0 {
            // 预载串行队列：轮询只更新挂起点，不重启
            // 本集预缓存与下一集预载并行抢上游；闸门
            // 归零/超时后从最新点恢复（切集后新集请求
            // 覆盖挂起点）。
            suspendedPrefetch = (proxyURL, fraction, playing, range)
            prefetchState = "预载串行队列暂停本集预缓存"
            lock.unlock()
            return
        }
        // 滚动淘汰的播放点依据：轮询每次都更新，预缓
        // 存满等待期间靠它判断哪些最早块已可删。用真实
        // 播放点（范围外拖动时淘汰口径不钳）。
        lastReportedFraction[key] = rawFraction
        if forceRestart, prefetchUnavailableKey == key {
            // seek 换锚点：清退避重试一次（上游可能已恢复/
            // 新位置形态不同），仍不可用再起更长退避。
            prefetchUnavailableKey = nil
            prefetchUnavailableAttempts = 0
            prefetchUnavailableUntil = .distantPast
        } else if prefetchTask == nil,
                  prefetchUnavailableKey == key,
                  Date() < prefetchUnavailableUntil {
            // 退避期内 5 秒轮询不空转重启；锚点跟随播放
            // 点但前沿不假推进，缓存条不画（见
            // cachedFractions 不可用守卫）。
            continuousAnchor[key] = fraction
            lock.unlock()
            return
        }
        if rawFraction >= range.upperBound {
            // 已在片尾段（或集尾）：不预缓存。正在跑的
            // 连续流停掉，锚点/前沿收至范围终点，缓存
            // 条只画到片尾开始处。拖回范围内 seek 重启。
            let running = prefetchKey == key && prefetchTask != nil
            continuousAnchor[key] = range.upperBound
            continuousFrontier = range.upperBound
            suspendedPrefetch = nil
            lock.unlock()
            if running {
                cancelPrefetch(reason: "进入片尾范围外")
            }
            return
        }
        let previousAnchor = continuousAnchor[key] ?? fraction
        if forceRestart {
            // seek 落地立即换锚点：缓存条马上跟到新
            // 点；旧延后恢复点作废。实际重启被预载
            // 闸门挡时挂起点即新点，闸门归零后从
            // 最新播放点恢复，不回旧位置。
            prefetchResumeGeneration += 1
            continuousAnchor[key] = fraction
            if prefetchTask == nil {
                continuousFrontier = fraction
            }
        }
        if Self.shouldDeferPrefetchResume(
            now: Date(),
            cooldownUntil: prefetchResumeCooldownUntil,
            forceRestart: forceRestart, playing: playing) {
            // 恢复冷却期：5 秒自愈轮询只更新恢复点，
            // 不绕过错峰延迟提前重启（旧版提示后 1 秒
            // 即恢复 2 路抢上游，画面卡）。seek 已在
            // 冷却期强制启动时轮询不挂起，避免旧恢复
            // 点残留被后续闸门误用。
            if prefetchTask != nil {
                lock.unlock()
                return
            }
            if prefetchTask == nil,
               Self.shouldRestartPrefetchForPosition(
                fraction: fraction, anchor: previousAnchor,
                frontier: continuousFrontier,
                forceRestart: forceRestart) {
                continuousAnchor[key] = fraction
                continuousFrontier = fraction
            }
            suspendedPrefetch = (proxyURL, fraction, playing, range)
            let until = prefetchResumeCooldownUntil
            let shouldLog = lastCooldownLogUntil != until
            if shouldLog { lastCooldownLogUntil = until }
            lock.unlock()
            if shouldLog {
                log("连续预缓存恢复冷却中 轮询延后至冷却结束再恢复")
            }
            return
        }
        if prefetchTask == nil,
           Self.shouldHoldPrefetchResume(
            now: Date(), holdUntil: prefetchHealthHoldUntil,
            gateArmed: prefetchHealthGateArmed,
            playing: playing, forceRestart: forceRestart,
            struggling: playbackStruggling,
            bufferAheadSeconds: playbackBufferAheadSeconds,
            rate: playbackRate) {
            // 前台优先健康门：恢复时缓冲领先不足/
            // 卡顿中/保持期内不重启预缓存，先养正式
            // 播放缓冲（旧版冷却一过无条件恢复，领先
            // 见底时首块突发把播放拖卡死）。
            if prefetchTask == nil,
               Self.shouldRestartPrefetchForPosition(
                fraction: fraction, anchor: previousAnchor,
                frontier: continuousFrontier,
                forceRestart: forceRestart) {
                continuousAnchor[key] = fraction
                continuousFrontier = fraction
            }
            suspendedPrefetch = (proxyURL, fraction, playing, range)
            let until = prefetchHealthHoldUntil
            let shouldLog = lastHealthHoldLogUntil != until
            if shouldLog { lastHealthHoldLogUntil = until }
            let ahead = playbackBufferAheadSeconds.map {
                String(format: "%.1f", $0)
            } ?? "未知"
            let threshold = Int(Self.resumeHealthThresholdSeconds(
                rate: playbackRate))
            let strugglingNow = playbackStruggling
            lock.unlock()
            if shouldLog {
                log("连续预缓存卡顿暂停中 缓冲领先\(ahead)s 卡顿=\(strugglingNow) 恢复首帧即全速")
            }
            schedulePrefetchResumeRetry()
            return
        }
        if prefetchKey == key, prefetchTask != nil {
            // 同集连续流已在跑：只切换限速档（播放/暂停），
            // seek 到远处才重启换 anchor，避免反复断流。
            // 播放点已越过连续前沿 1% 以上（限速追不上
            // 2 倍速播放点）也重启到播放点重新向前拉，
            // 不然一直在播放点后面补、缓存条看着不动。
            prefetchPlaying = playing
            if !rangeChangedRunning,
               !Self.shouldRestartPrefetchForPosition(
                fraction: fraction, anchor: previousAnchor,
                frontier: continuousFrontier,
                forceRestart: forceRestart) {
                // anchor 跟随播放点（不越过前沿）：缓存条
                // 从当前点向连续前沿画，增长可见。小幅
                // 回拖锚点也跟回新点，不留在前方。
                if forceRestart {
                    continuousAnchor[key] = fraction
                    suspendedPrefetch = nil
                } else if fraction > previousAnchor {
                    continuousAnchor[key] = min(
                        fraction, continuousFrontier)
                }
                lock.unlock()
                return
            }
        }
        if prefetchTask == nil, incompletePrefetchKey == key,
           !forceRestart,
           Date().timeIntervalSince(incompletePrefetchAt) < 60,
           fraction <= continuousFrontier + 0.01 {
            lock.unlock()
            return
        }
        if prefetchTask == nil, prefetchCompletedKey == key,
           !forceRestart,
           fraction >= previousAnchor - 0.002,
           fraction <= continuousFrontier + 0.01 {
            // 本轮已拉到集尾且播放点没越过前沿：播放器
            // 5 秒自愈轮询不反复重启刷日志。
            lock.unlock()
            return
        }
        if prefetchTask == nil, capStoppedKey == key,
           !forceRestart, !playing,
           fraction >= capStoppedFraction - 0.002,
           fraction - capStoppedFraction < 0.005 {
            // 暂停且缓存达上限、播放点没推进：最早块还
            // 删不掉（都在保留余量内），轮询不空转重启；
            // 恢复播放（playing）或推进 0.5% 后再重启
            // 滚动淘汰继续往前拉。
            lock.unlock()
            return
        }
        prefetchTask?.cancel()
        prefetchGeneration += 1
        let generation = prefetchGeneration
        // 已按当前点（重）启动：旧挂起恢复点清掉，
        // 延后定时器不得再按旧点重启。
        suspendedPrefetch = nil
        prefetchKey = key
        prefetchPlaying = playing
        continuousAnchor[key] = fraction
        continuousFrontier = fraction
        prefetchFetchedBytes = 0
        prefetchCompletedKey = nil
        if prefetchFailedRoundKey == key {
            prefetchFailedRoundKey = nil
        }
        if capStoppedKey == key { capStoppedKey = nil }
        prefetchStartedAt = Date()
        prefetchRoundStartFraction = fraction
        serialNoHoleVerifiedKey = nil
        serialNoHoleVerifiedStart = nil
        serialNoHoleVerifiedUpper = nil
        prefetchState = "连续预缓存中"
        // 新一轮并发恢复满档：上一集的 403 降级不带到
        // 新集/新锚点（同集同轮内降级靠 success streak
        // 自恢复）。预留字节不重置——旧在途块写盘后
        // 自行释放，重置会让释放扣成负数。
        prefetchConcurrencyLimit = 4
        prefetchConcurrencyCooldownUntil = .distantPast
        prefetchSuccessStreak = 0
        throttleVirtualFinish = .distantPast
        // 串行阶段慢速起步；seek宽限只用于区分seek假
        // 卡顿，不再给预缓存全速豁免。
        prefetchHealthGateArmed = false
        prefetchRampUntil = .distantPast
        seekGraceUntil = Date().addingTimeInterval(15)
        // 同集非seek重启（播放点越前沿/轮询续拉）
        // 不重置爬坡计时：拉速跟不上时重启清零
        // 恒回2MB/s起步，越重启越跟不上。seek/
        // 换集才慢速起步。
        if !(serialPullStage == .formalPrecache
             && serialPullStageKey == key
             && !forceRestart) {
            serialPullStageStartedAt = Date()
        }
        serialPullStage = .formalPrecache
        serialPullStageKey = key
        serialRampTierLogged = ""
        let startMode = throttleModeLocked()
        let startConcurrency = Self.desiredConcurrency(
            cap: prefetchConcurrencyCap(
                upstream: URL(string: ctx.upstream)),
            limit: prefetchConcurrencyLimit,
            playing: playing, mode: startMode,
            rateMBps: serialRampRateMBpsLocked())
        // 旧锚点在途块取消：fetchBlock 是非结构化 Task，
        // 取消 prefetchTask 停不掉已在拉的旧块，旧块与
        // 引擎 seek 新流、新锚点预缓存三路抢 spider 单
        // 连接。只取消远离新锚点的块（引擎已离开旧位置，
        // 等待者吃 cancelled 静默收尾）；锚点附近 ±3 块
        // 可能是引擎新位置正在等的，保留单飞共享。
        var staleFlights: [Task<BlockFetchOutcome, Never>] = []
        if let total = loadMeta(key)?.total, total > 0 {
            let anchorBlock = Int64(fraction * Double(total))
                / Self.blockSize
            for (flightKey, flight) in inflightBlocks {
                let parts = flightKey.split(separator: "|")
                guard parts.count == 2, String(parts[0]) == key,
                      let index = Int64(parts[1]),
                      flight.externalWaiters == 0,
                      abs(index - anchorBlock) > 3 else { continue }
                staleFlights.append(flight.task)
                inflightBlocks.removeValue(forKey: flightKey)
            }
        }
        lock.unlock()
        staleFlights.forEach { $0.cancel() }
        beginBackgroundTaskIfNeeded()
        // 日志记实际期望并发与档位（旧版记硬顶 2 路，
        // 爬坡实际 1 路也被看成 2 路全速，误判来源）。
        let rangeNote = range == 0...1 ? ""
            : " 范围\(Int(range.lowerBound * 100))-\(Int(range.upperBound * 100))%"
        log("连续预缓存启动 \(ctx.isHLS ? "HLS" : "直链") 起点\(Int(fraction * 100))%\(rangeNote) \(playing ? "播放" : "暂停") 档位\(startMode) 正式lead\(playbackBufferAheadSeconds.map { String(format: "%.1f", $0) } ?? "未知")s 内部并发\(startConcurrency) 上限\(ctx.limitBytes / 1024 / 1024)MB")
        let task = Task { [weak self] in
            guard let self else { return }
            if ctx.isHLS {
                await self.prefetchHLS(ctx: ctx,
                                       positionFraction: fraction,
                                       range: range)
            } else {
                await self.prefetchDirect(ctx: ctx,
                                          positionFraction: fraction,
                                          range: range)
            }
            self.finishPrefetch(key: key, generation: generation)
        }
        // prefetchTask 赋值须持锁+代次复查：cancel/
        // finish 在锁内读写它，旧版锁外赋值与 5 秒
        // 轮询重启/收尾并发写同一引用，引用计数
        // 竞态可 abort（2026-12-22 延后期崩审计）。
        // 代次已变（期间被取消/重启）新任务直接取消，
        // 不覆盖新一轮引用。
        lock.lock()
        if prefetchGeneration == generation, prefetchKey == key {
            prefetchTask = task
            lock.unlock()
        } else {
            lock.unlock()
            task.cancel()
        }
    }

    func cancelPrefetch(reason: String, keepSuspended: Bool = false,
                        formalPlaybackEnded: Bool = false) {
        lock.lock()
        if formalPlaybackEnded {
            // 退出播放器：正式播放状态一并清掉。旧版
            // 只停预缓存，prefetchPlaying/领先残留，
            // 退出后详情预载被当播放期预载压到最低档
            // 0.75MB/s（2026-12-21 16:15/16:39 诊断，
            // 无正式播放本该不限速）。卡顿让路等播放
            // 中停预缓存不传此参，状态保留继续让路。
            prefetchPlaying = false
            lastReportedPlaying = false
            playbackBufferAheadSeconds = nil
            playbackStruggling = false
            promotedPreloadKey = nil
        }
        let had = prefetchTask != nil
        prefetchGeneration += 1
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchKey = nil
        if !keepSuspended { suspendedPrefetch = nil }
        if had { prefetchState = "已停（\(reason)）" }
        prefetchCompletedKey = nil
        if serialPullStage == .formalPrecache {
            serialPullStage = .idle
            serialPullStageStartedAt = Date()
            serialPullStageKey = nil
        }
        lock.unlock()
        // 退出播放器洞填同停，不与详情预载抢上游。
        if formalPlaybackEnded { cancelHoleFill() }
        // 真停在途预缓存块（无正式播放等待者才取消），
        // 不让 4MB 块在停后继续抢上游。
        let cancelledFlights = cancelPrefetchOwnedFlights()
        endBackgroundTaskIfNeeded()
        if had {
            log("连续预缓存停止 \(reason) 取消在途预缓存块\(cancelledFlights)")
        }
    }

    private func finishPrefetch(key: String, generation: Int) {
        // 无洞扫描做文件检查，不能持非递归lock调用。
        lock.lock()
        let shouldScan = prefetchGeneration == generation
            && prefetchKey == key
            && continuousFrontier
                >= (prefetchRanges[key]?.upperBound ?? 1) - 0.001
        lock.unlock()
        let noHoles = shouldScan
            && prefetchTargetHasNoHoles(key: key)
        lock.lock()
        // seek 重启后旧任务迟到收尾不得清新任务引用。
        guard prefetchGeneration == generation else {
            lock.unlock()
            return
        }
        if serialPullStage == .formalPrecache,
           serialPullStageKey == key {
            serialPullStage = .idle
            serialPullStageStartedAt = Date()
            serialPullStageKey = nil
        }
        if prefetchKey == key {
            prefetchTask = nil
            prefetchKey = nil
            if prefetchState == "连续预缓存中" {
                // 只有前沿真到范围终点（片尾开始）才算
                // 完成。单片失败留洞/窗口停住时前沿未到
                // 终点，旧版一律标完成，轮询守卫挡住续
                // 拉，HLS 只缓存一部分、不按上限拉满。
                let upper = prefetchRanges[key]?.upperBound ?? 1
                if continuousFrontier >= upper - 0.001,
                   noHoles {
                    prefetchState = "连续预缓存完成"
                    prefetchCompletedKey = key
                    incompletePrefetchKey = nil
                    if prefetchFailedRoundKey == key {
                        prefetchFailedRoundKey = nil
                    }
                } else if continuousFrontier >= upper - 0.001,
                          !noHoles {
                    prefetchState = "连续预缓存未拉满（目标范围有洞）"
                    prefetchFailedRoundKey = key
                    incompletePrefetchKey = key
                    incompletePrefetchAt = Date()
                } else if prefetchFailedRoundKey == key {
                    // 真失败（上游中断/留洞）才走 60 秒
                    // 守卫防轮询空转撞坏片；取消/让路
                    // 收尾不记，5 秒轮询直接续拉。
                    prefetchState = "连续预缓存未拉满（待续拉）"
                    incompletePrefetchKey = key
                    incompletePrefetchAt = Date()
                } else {
                    prefetchState = "连续预缓存未拉满（待续拉）"
                    if incompletePrefetchKey == key {
                        incompletePrefetchKey = nil
                    }
                }
            } else if prefetchFailedRoundKey == key,
                      !prefetchState.contains("完成") {
                // 上游失败中断收尾（状态已是中断/不可用）：
                // 真失败记 incomplete，60 秒守卫防轮询
                // 空转；状态文案保留中断口径供诊断定性。
                incompletePrefetchKey = key
                incompletePrefetchAt = Date()
            } else if prefetchState.contains("完成") {
                prefetchCompletedKey = key
            }
        }
        lock.unlock()
        endBackgroundTaskIfNeeded()
        lock.lock()
        let fetched = prefetchFetchedBytes
        let elapsed = prefetchStartedAt.map {
            max(Date().timeIntervalSince($0), 0.1)
        } ?? 0.1
        let frontier = continuousFrontier
        lock.unlock()
        lock.lock()
        let unavailable = prefetchUnavailableKey == key
        lock.unlock()
        if unavailable, fetched == 0 {
            log("连续预缓存不可用 本轮拉取0MB 退避中 现有缓存\(totalCachedBytes() / 1024 / 1024)MB")
        } else {
            log("连续预缓存结束 已连续到\(Int(frontier * 100))% 本轮拉取\(fetched / 1024 / 1024)MB 全速均速\(String(format: "%.1f", Double(fetched) / 1048576 / elapsed))MB/s 完成耗时\(String(format: "%.1f", elapsed))s 现有缓存\(totalCachedBytes() / 1024 / 1024)MB")
        }
    }

    /// 播放器上报播放健康度：缓冲领先（墙钟秒，已按倍速
    /// 折算）与卡顿/重缓冲状态。模式变化记诊断，防刷屏
    /// 只在全速↔让路切换时记一行。
    func updatePlaybackHealth(bufferAheadSeconds: Double?,
                              struggling: Bool,
                              rate: Double = 1) {
        lock.lock()
        playbackBufferAheadSeconds = bufferAheadSeconds
        playbackStruggling = struggling
        playbackRate = rate.isFinite ? max(rate, 0.5) : 1
        let mode = throttleModeLocked()
        let changed = mode != lastThrottleMode
        if changed { lastThrottleMode = mode }
        let running = prefetchTask != nil
        // 前台优先：正式播放真卡顿（非 seek 宽限内
        // 假报）立即停预缓存并武装健康门。旧版只降
        // 到 256KB/s 档且在途块停不掉，预缓存与正式
        // 播放继续抢同一上游，领先 0.1 秒反复横跳。
        // 保持期自最后一次卡顿起算 10 秒，恢复还要
        // 过领先阈值（见 shouldHoldPrefetchResume）。
        var holdAction = false
        let pastSeekGrace = Date() >= seekGraceUntil
        if struggling, prefetchPlaying, pastSeekGrace {
            let alreadyHeld = prefetchHealthGateArmed
                && prefetchTask == nil
            prefetchHealthGateArmed = true
            prefetchHealthHoldUntil = .distantPast
            if suspendedPrefetch == nil {
                suspendedPrefetch = lastPrefetchRequest
            }
            holdAction = !alreadyHeld
        }
        let recovered = !struggling && prefetchHealthGateArmed
            && suspendedPrefetch != nil && prefetchTask == nil
        lock.unlock()
        if recovered { schedulePrefetchResumeRetry() }
        if holdAction {
            let ahead = bufferAheadSeconds.map {
                String(format: "%.1f", $0)
            } ?? "未知"
            log("正式播放卡顿 预缓存暂停至恢复首帧 缓冲领先\(ahead)s")
            cancelPrefetch(reason: "正式播放卡顿让路",
                           keepSuspended: true)
            // 预载在途块同真停：只停本集预缓存时下一集
            // 全速续拉仍占同一上游，正式恢复被拖住。
            let stopped = cancelPreloadOwnedFlights()
            if stopped > 0 {
                logYieldThrottled(
                    signature: "strugglingPreloadStop",
                    message: "正式播放卡顿 预载在途块真停 \(stopped)块")
            }
            schedulePrefetchResumeRetry()
            return
        }
        // 领先见底（<4 墙钟秒）未等 phase 报卡顿先真停
        // 预载在途块：phase 卡顿上报滞后于领先耗尽，
        // 等上报时正式已饿死数秒（f066a1b 卡约 10 秒）。
        // 卡顿同走此路且不认 alreadyHeld 去重（E11：
        // 拉满后 gateArmed 不清，第二次起 rebuffer
        // 旧版不再真停 200MB 在途块）。
        if Self.shouldStopPreloadFlightsOnHealthReport(
            struggling: struggling,
            prefetchPlaying: prefetchPlaying,
            pastSeekGrace: pastSeekGrace,
            aheadSeconds: bufferAheadSeconds) {
            let stopped = cancelPreloadOwnedFlights()
            if stopped > 0 {
                let ahead = bufferAheadSeconds.map {
                    String(format: "%.1f", $0)
                } ?? "未知"
                logYieldThrottled(
                    signature: struggling
                        ? "strugglingPreloadStop"
                        : "lowAheadPreloadStop",
                    message: struggling
                        ? "正式播放卡顿 预载在途块真停 \(stopped)块 领先\(ahead)s"
                        : "正式领先见底 预载在途块真停 \(stopped)块 领先\(ahead)s")
            }
        }
        if changed, running {
            let ahead = bufferAheadSeconds.map {
                String(format: "%.1f", $0)
            } ?? "未知"
            log("连续预缓存\(mode) 缓冲领先\(ahead)s 卡顿=\(struggling)")
        }
    }

    /// 正式预缓存统一串行爬坡：阶段开始慢速2→4→8→16，
    /// 满15秒且正式lead健康全速；lead低/卡顿/正式未
    /// 命中立即收回。删除seek宽限全速、frontier豁免、
    /// 接管/恢复独立爬坡等叠门。暂停领先满15分钟后
    /// 保留省电渐降；低电量播放最低档。
    private func throttleModeLocked() -> String {
        if !prefetchPlaying,
           prefetchDurationSeconds > 0,
           let anchor = prefetchKey.flatMap({
               continuousAnchor[$0] }) {
            let lead = max(continuousFrontier - anchor, 0)
                * prefetchDurationSeconds
            if Self.pausedPrefetchRateMBps(
                leadSeconds: lead) != nil {
                return "暂停减速"
            }
        }
        if prefetchPlaying,
           ProcessInfo.processInfo.isLowPowerModeEnabled {
            return "低电量限速"
        }
        let rate = serialRampRateMBpsLocked()
        return rate == nil
            ? "全速"
            : "串行爬坡\(Self.serialRampTierName(rateMBps: rate))"
    }

    private func throttleRateLocked() -> Double? {
        switch throttleModeLocked() {
        case "低电量限速":
            return 256.0 * 1024
        case "暂停减速":
            if let anchor = prefetchKey.flatMap({
                continuousAnchor[$0] }),
               prefetchDurationSeconds > 0 {
                let lead = max(continuousFrontier - anchor, 0)
                    * prefetchDurationSeconds
                if let mbps = Self.pausedPrefetchRateMBps(
                    leadSeconds: lead) {
                    return mbps * 1024 * 1024
                }
            }
            return Self.pausedFloorRateMBps * 1024 * 1024
        case "全速":
            return nil
        default:
            return serialRampRateMBpsLocked().map {
                $0 * 1024 * 1024
            }
        }
    }

    /// 内部并发硬顶只是实现手段，全速期才用满。
    func prefetchConcurrencyCap(upstream: URL?) -> Int {
        4
    }

    /// 403/429 降级纯函数：有效并发减半、最低 1 路。
    static func degradedConcurrency(current: Int, cap: Int) -> Int {
        max(1, min(current, cap) / 2)
    }

    /// 期望并发：爬坡/让路单路保证聚合速率等于档位，
    /// 全速放开内部并发，暂停减速2路。聚合速率由
    /// 派发节拍虚拟时间轴封顶，路数只是并行度：
    /// 码率下限档（>=4MB/s）单连接常达不到档位
    /// （网盘单连接限速），放 2 路、>=8 放 3 路，
    /// 聚合仍不超档位（2026-12-23 21:36 下限
    /// 5.2MB/s 单路拉不满等于没下限）。
    static func desiredConcurrency(cap: Int, limit: Int,
                                   playing: Bool,
                                   mode: String,
                                   rateMBps: Double? = nil) -> Int {
        let effective = max(1, min(cap, limit))
        switch mode {
        case "全速":
            return effective
        case "暂停减速":
            return min(effective, 2)
        default:
            guard mode.hasPrefix("串行爬坡"),
                  let rateMBps else { return 1 }
            // 网盘单连接常只有1-2MB/s：2MB/s档单路
            // 拉不满档位、2倍速必掉lead。聚合仍由
            // 派发节拍封顶，路数只补单连接短板。
            if rateMBps >= 8 { return min(effective, 4) }
            if rateMBps >= 4 { return min(effective, 3) }
            if rateMBps >= 2 { return min(effective, 2) }
            return 1
        }
    }

    private func desiredPrefetchConcurrency(upstream: URL?) -> Int {
        lock.lock(); defer { lock.unlock() }
        return Self.desiredConcurrency(
            cap: prefetchConcurrencyCap(upstream: upstream),
            limit: prefetchConcurrencyLimit,
            playing: prefetchPlaying,
            mode: throttleModeLocked(),
            rateMBps: serialRampRateMBpsLocked())
    }

    /// 上游拒绝（403/429，HLS 经代理表现为 502）：
    /// 并发减半 + 冷却 60 秒，成功 streak 清零。
    /// 只降预缓存，正式播放连接不受影响。
    private func notePrefetchUpstreamRejection(status: Int,
                                               cap: Int) {
        lock.lock()
        let old = min(prefetchConcurrencyLimit, cap)
        let new = Self.degradedConcurrency(
            current: prefetchConcurrencyLimit, cap: cap)
        prefetchConcurrencyLimit = new
        prefetchSuccessStreak = 0
        prefetchConcurrencyCooldownUntil =
            Date().addingTimeInterval(60)
        lock.unlock()
        if new < old {
            log("连续预缓存上游拒绝\(status) 并发\(old)→\(new)路 冷却60s")
        }
    }

    /// 成功恢复：连续成功 32 块/片且冷却过后并发 +1，
    /// 直到硬顶。降级后单路成功不立刻弹回满档，
    /// 防 403 源在满档/降档间反复撞墙耗电。
    private func notePrefetchSuccess(cap: Int) {
        lock.lock()
        prefetchSuccessStreak += 1
        var restored: Int?
        if prefetchSuccessStreak >= 32,
           Date() >= prefetchConcurrencyCooldownUntil,
           prefetchConcurrencyLimit < cap {
            prefetchConcurrencyLimit += 1
            prefetchSuccessStreak = 0
            restored = prefetchConcurrencyLimit
        }
        lock.unlock()
        if let restored {
            log("连续预缓存并发恢复→\(restored)路")
        }
    }

    /// 直链派发前节拍：限速档按字节在虚拟时间轴上
    /// 排派发时刻，聚合派发速率=档位速率。旧版只在
    /// 整块拉完后补睡，首块 4MB 恒全速突发、缓存条
    /// 要等整块落盘才动，恢复同刻正好把正式播放拖
    /// 卡。派发节拍 + 健康门后首块在领先充足时拉，
    /// 后续块严格按档位间隔派发（爬坡真限速）。卡顿/预载优先/取消时放弃派发。
    private func pacePrefetchDispatch(bytes: Int64) async -> Bool {
        guard bytes > 0 else { return true }
        lock.lock()
        guard let rate = throttleRateLocked() else {
            throttleVirtualFinish = .distantPast
            lock.unlock()
            return true
        }
        var slot = max(Date(), throttleVirtualFinish)
        throttleVirtualFinish = slot.addingTimeInterval(
            Double(bytes) / rate)
        var appliedRate = rate
        lock.unlock()
        while !Task.isCancelled {
            let remaining = slot.timeIntervalSinceNow
            guard remaining > 0 else { return true }
            try? await Task.sleep(nanoseconds: UInt64(
                min(remaining, 0.25) * 1_000_000_000))
            lock.lock()
            // 独占窗口不中止派发：派发时刻已被节拍排到
            // 窗口后，等满再按让路档派发。旧版窗口内直
            // 接 abort，调度器把整轮停掉（stopped），
            // 轮询重启再 abort，前沿冻结、未命中刷新窗
            // 口自锁（2026-12-20 23:24 诊断每轮 0MB）。
            let abort = prefetchPlaying && playbackStruggling
                && Date() >= seekGraceUntil
            let newRate = throttleRateLocked()
            // 变档缩放剩余等待（2026-12-23）：独占窗
            // 256KB/s 排出的 slot 在窗后还要等一整块
            // 16 秒，窗口已过、档位已回爬坡/让路时旧
            // 版只认全速才提前，派发被旧 slot 锁死、
            // 前沿冻结又刷新未命中。速率变大按比例缩
            // 短，变小不拉长（已排队不追罚）。
            if let newRate, newRate > appliedRate {
                slot = Date().addingTimeInterval(
                    max(slot.timeIntervalSinceNow, 0)
                        * appliedRate / newRate)
                appliedRate = newRate
            }
            lock.unlock()
            if abort { return false }
            if newRate == nil { return true }
        }
        return false
    }

    private func isPreloadPriorityActiveLocked() -> Bool {
        preloadPriorityCount > 0
    }

    /// 全速策略：缓冲健康（全速档）不睡、并发网速拉满，
    /// 缓存完即停；缓冲不足/卡顿/低电量才让路。让路
    /// 补睡走全局虚拟时间轴：每块字节在同一时间轴
    /// 排队，聚合速率=档位速率，并发不放大。拉取
    /// 本身慢（耗时已超字节/速率）不额外睡。
    private func throttleIfPlaying(fetchedBytes: Int64,
                                   startedAt: Date) async {
        guard fetchedBytes > 0 else { return }
        lock.lock()
        guard let rate = throttleRateLocked() else {
            throttleVirtualFinish = .distantPast
            lock.unlock()
            return
        }
        // 基准取拉取开始与虚拟队尾较晚者：并行拉的
        // 几块在时间轴上依次排开，补睡错峰结束、
        // 补位派发聚合不超档位速率。
        let base = max(startedAt, throttleVirtualFinish)
        var deadline = base.addingTimeInterval(
            Double(fetchedBytes) / rate)
        throttleVirtualFinish = deadline
        var appliedRate = rate
        lock.unlock()
        // 分片补睡并复查档位：档位变全速立即结束补睡
        // （不被旧让路档拖住缓存条）；变档按新速率
        // 缩放剩余等待。
        while !Task.isCancelled {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(
                min(remaining, 0.25) * 1_000_000_000))
            lock.lock()
            guard let newRate = throttleRateLocked() else {
                throttleVirtualFinish = .distantPast
                lock.unlock()
                return
            }
            if newRate != appliedRate {
                let scaled = max(
                    deadline.timeIntervalSinceNow, 0)
                    * appliedRate / newRate
                deadline = Date().addingTimeInterval(scaled)
                if throttleVirtualFinish < deadline {
                    throttleVirtualFinish = deadline
                }
                appliedRate = newRate
            }
            lock.unlock()
        }
    }

    /// 已拉字节记账（耗电诊断均速口径），与前沿分离：
    /// 并发乱序完成先记字节，前沿只推进连续段。
    private func notePrefetchFetched(bytes: Int64) {
        guard bytes > 0 else { return }
        lock.lock()
        prefetchFetchedBytes += bytes
        cumulativeContinuousFetchedBytes += bytes
        lock.unlock()
    }

    /// 任务内复查最新范围终点：中途设片尾/时长后到
    /// 时旧任务派发不得越过新片尾（轮询重启前的窗口
    /// 也截停）。播放点已进片尾同样停派发。
    private func prefetchDispatchUpper(key: String,
                                       fallback: Double) -> Double {
        lock.lock(); defer { lock.unlock() }
        return prefetchRanges[key]?.upperBound ?? fallback
    }

    private func noteContinuousFrontier(_ frontier: Double) {
        lock.lock()
        continuousFrontier = max(continuousFrontier, frontier)
        lock.unlock()
    }

    /// 派发前预留缓存空间：占用+在途预留+待写块
    /// 不超上限才派发，达上限先滚动淘汰（最旧集/
    /// 散文件/当前集播放点后方最早块分片）腾位；
    /// 播放中仍腾不出静默等播放推进、周期复查，
    /// 任务不退出空转重启。暂停达上限退出并记
    /// capStopped，恢复播放再续拉。返回 false=
    /// 本轮应停（暂停达上限/取消/预载优先）。
    /// 预留由在途子任务写盘后释放（见
    /// releasePrefetchReservation），调度器等预留时
    /// 子任务仍能完成释放，不死锁。
    private func reservePrefetchRoom(ctx: Context,
                                     neededBytes: Int64) async -> Bool {
        if ctx.limitBytes > 0 { _ = totalCachedBytes() }
        var loggedWaiting = false
        while !Task.isCancelled {
            if tryReservePrefetchRoom(ctx: ctx,
                                      neededBytes: neededBytes) {
                return true
            }
            lock.lock()
            let reserved = prefetchReservedBytes
            let approx = approxTotalBytes
            lock.unlock()
            let target = max(
                ctx.limitBytes - reserved - neededBytes, 0)
            // 占用本身未超腾位目标、只是被在途预留挡住
            // 时不扫盘淘汰（在途写完预留转占用，总量
            // 不变，扫了也腾不出），等播放推进再复查，
            // 防缓存满时每 5 秒全目录扫描耗电。
            if approx > target {
                evict(limitBytes: ctx.limitBytes,
                      protecting: ctx.key, targetBytes: target)
            }
            if tryReservePrefetchRoom(ctx: ctx,
                                      neededBytes: neededBytes) {
                return true
            }
            lock.lock()
            let playing = prefetchPlaying
            lock.unlock()
            if !playing {
                lock.lock()
                prefetchState = "连续预缓存达上限（滚动淘汰待播放推进）"
                capStoppedKey = ctx.key
                capStoppedFraction = lastReportedFraction[ctx.key]
                    ?? continuousAnchor[ctx.key] ?? 0
                lock.unlock()
                return false
            }
            if !loggedWaiting {
                loggedWaiting = true
                log("预缓存达上限 滚动淘汰等待播放推进删最早块 上限\(ctx.limitBytes / 1024 / 1024)MB")
            }
            // 在途预留未释放时短轮询：在途块写完预留
            // 转占用即可补位派发，睡满 5 秒会让缓存满
            // 时并发塌陷成每 5 秒一路。无在途预留才是
            // 真等播放推进，5 秒复查淘汰即可。
            try? await Task.sleep(nanoseconds: reserved > 0
                ? 250_000_000 : 5_000_000_000)
        }
        return false
    }

    private func tryReservePrefetchRoom(ctx: Context,
                                        neededBytes: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if ctx.limitBytes <= 0 {
            prefetchReservedBytes += neededBytes
            return true
        }
        guard approxTotalBytes >= 0,
              approxTotalBytes + prefetchReservedBytes
                + neededBytes <= ctx.limitBytes else {
            return false
        }
        prefetchReservedBytes += neededBytes
        return true
    }

    private func releasePrefetchReservation(bytes: Int64) {
        lock.lock()
        prefetchReservedBytes = max(
            prefetchReservedBytes - bytes, 0)
        lock.unlock()
    }

    /// 直链滑动窗口并发：最近块优先派发，远程 4 路 /
    /// spider 回环 2 路，全速档不让路；让路档收 1 路
    /// + 全局限速。乱序完成只推进连续前沿（缓存条
    /// 不画假连续），派发前预留空间防并发超上限。
    /// 403/429 降并发退避重试一次，仍拒绝才停本轮。
    private func prefetchDirect(ctx: Context,
                                positionFraction: Double,
                                range: ClosedRange<Double>) async {
        guard let upstream = URL(string: ctx.upstream),
              let validated = await validate(
                key: ctx.key, upstream: upstream,
                headers: ctx.headers) else {
            markPrefetchUnavailable(
                key: ctx.key,
                state: "连续预缓存不可用（上游不支持Range）")
            return
        }
        clearPrefetchUnavailable(key: ctx.key)
        let total = validated.total
        // 起点回退 3%（封顶 64 块）：时间%≠字节%（VBR），
        // seek 到 82% 时间点 demand 字节在 79.8%，锚点
        // 后方洞永不补、播放等上游卡几秒（2026-12-20
        // 诊断前沿 85% 内未命中）。回退段多为已落盘，
        // hasBlock 扫描跳过，代价小。
        let marginBlocks = min(Int64(64), max(Int64(16),
            Int64(Double(total) * 0.03) / Self.blockSize))
        let startBlock = max(
            Int64(positionFraction * Double(total)) / Self.blockSize
                - marginBlocks, 0)
        // 终点片尾开始处：其后块不预缓存（拖到片尾段
        // 播放按需拉取不受影响）。
        let blockCount = Self.prefetchEndBlock(
            total: total, upperFraction: range.upperBound)
        let cap = prefetchConcurrencyCap(upstream: upstream)
        var nextIndex = startBlock
        var frontierIndex = startBlock
        var completed: Set<Int64> = []
        var retryQueue: [Int64] = []
        var attempts: [Int64: Int] = [:]
        var stopped = false

        func expectedBytes(_ index: Int64) -> Int64 {
            min(Self.blockSize, total - index * Self.blockSize)
        }
        func markCompleted(_ index: Int64) {
            completed.insert(index)
            while completed.contains(frontierIndex) {
                completed.remove(frontierIndex)
                frontierIndex += 1
                let end = min(frontierIndex * Self.blockSize, total)
                noteContinuousFrontier(min(
                    Double(end) / Double(total), range.upperBound))
            }
        }

        await withTaskGroup(
            of: (index: Int64, expected: Int64, status: Int?,
                 byteCount: Int64, cancelled: Bool,
                 attempt: Int).self
        ) { group in
            var inFlight = 0
            while true {
                while !stopped, !Task.isCancelled,
                      inFlight < desiredPrefetchConcurrency(
                        upstream: upstream) {
                    var candidate: Int64?
                    if !retryQueue.isEmpty {
                        candidate = retryQueue.removeFirst()
                    } else {
                        // 派发窗口只领先连续前沿 64 块：
                        // 前沿块慢时不无限扫已缓存区/派远块，
                        // 保证播放点前方连续性优先。
                        let liveUpper = self.prefetchDispatchUpper(
                            key: ctx.key,
                            fallback: range.upperBound)
                        let liveBlockCount = min(
                            blockCount,
                            Self.prefetchEndBlock(
                                total: total,
                                upperFraction: liveUpper))
                        while nextIndex < liveBlockCount,
                              nextIndex < frontierIndex + 64 {
                            let index = nextIndex
                            nextIndex += 1
                            if hasBlock(
                                key: ctx.key, index: index,
                                expected: expectedBytes(index)) {
                                markCompleted(index)
                                continue
                            }
                            candidate = index
                            break
                        }
                    }
                    guard let index = candidate else { break }
                    let expected = expectedBytes(index)
                    guard await reservePrefetchRoom(
                        ctx: ctx, neededBytes: expected)
                    else {
                        stopped = true
                        break
                    }
                    if Task.isCancelled {
                        releasePrefetchReservation(bytes: expected)
                        stopped = true
                        break
                    }
                    // 派发前节拍限速（替代拉完补睡）：
                    // 爬坡/让路档聚合派发=档位速率，不再
                    // 每块先全速突发 4MB 再睡。
                    guard await pacePrefetchDispatch(
                        bytes: expected) else {
                        releasePrefetchReservation(bytes: expected)
                        stopped = true
                        break
                    }
                    if Task.isCancelled {
                        releasePrefetchReservation(bytes: expected)
                        stopped = true
                        break
                    }
                    let attempt = (attempts[index] ?? 0) + 1
                    attempts[index] = attempt
                    inFlight += 1
                    group.addTask { [weak self] in
                        guard let self else {
                            return (index, expected, nil, 0, true,
                                    attempt)
                        }
                        // 单飞拉取：与引擎正式播放同块合并，
                        // 不互相断流；写盘在 fetchBlock 内。
                        // prefetchOwned 供卡顿真停取消在途块。
                        let (outcome, _) = await self.fetchBlock(
                            key: ctx.key, index: index,
                            expected: expected, upstream: upstream,
                            headers: ctx.headers,
                            prefetchOwned: true)
                        self.releasePrefetchReservation(
                            bytes: expected)
                        return (index, expected,
                                outcome.http?.statusCode,
                                Int64(outcome.data.count),
                                outcome.cancelled, attempt)
                    }
                }
                guard inFlight > 0,
                      let result = await group.next() else { break }
                inFlight -= 1
                if Task.isCancelled {
                    stopped = true
                    continue
                }
                let index = result.index
                let success = result.byteCount == result.expected
                    && (result.status == nil || result.status == 206)
                if success {
                    attempts.removeValue(forKey: index)
                    // status nil = 落盘命中（引擎抢先拉过），
                    // 不计网络字节，均速口径不虚高。
                    notePrefetchFetched(
                        bytes: result.status == nil
                            ? 0 : result.expected)
                    notePrefetchSuccess(cap: cap)
                    markCompleted(index)
                    continue
                }
                if result.cancelled {
                    // 调度任务本身未取消（上面已处理）时，
                    // 在途块被取消只可能是洞内未命中独占
                    // 远停：块重新排队不停整轮，派发节拍
                    // 已排到独占窗后、窗口内 1 路让路档，
                    // 窗口过后自行补位。旧版整轮停+60 秒
                    // 守卫，每次洞内未命中代价一分钟空档
                    // （2026-12-21 1+2）。seek/切集/卡顿
                    // 真停走调度任务取消，不进这里。
                    if result.attempt > 1 {
                        attempts[index] = result.attempt - 1
                    } else {
                        attempts.removeValue(forKey: index)
                    }
                    if !retryQueue.contains(index) {
                        retryQueue.append(index)
                    }
                    continue
                }
                if result.status == 403 || result.status == 429 {
                    notePrefetchUpstreamRejection(
                        status: result.status!, cap: cap)
                    if result.attempt < 2, !stopped {
                        // 降并发后退避重试一次：其余在途块
                        // 先排空，期望并发已减半，重试近
                        // 单路验证上游是否还拒绝。
                        retryQueue.append(index)
                        try? await Task.sleep(
                            nanoseconds: 500_000_000)
                        continue
                    }
                }
                attempts.removeValue(forKey: index)
                if !stopped {
                    lock.lock()
                    prefetchState = "连续预缓存中断（上游失败）"
                    prefetchFailedRoundKey = ctx.key
                    lock.unlock()
                }
                stopped = true
            }
        }
        if frontierIndex >= blockCount {
            touchMeta(ctx.key)
        }
    }

    /// HLS 滑动窗口并发：分片经代理 /seg 落盘（单飞
    /// 去重），远程 4 路 / 回环上游 2 路，全速档不
    /// 让路；乱序完成只推进连续前沿。失败重试一次，
    /// 403/429/502（代理转上游拒绝）降并发，连续
    /// 3 片最终失败停本轮。
    private func prefetchHLS(ctx: Context,
                             positionFraction: Double,
                             range: ClosedRange<Double>) async {
        guard let playlist = ctx.playlistProxyURL else {
            // 无 playlist 代理地址（代理改写失败/绕代理
            // 直连登记的上下文）：静默 return 会让
            // finishPrefetch 把起点前沿当本轮结果，
            // 0MB 假结束、5 秒轮询反复重启空转，起点
            // 恰在片尾时还假完成放行预载（2026-12-21
            // spider 回环 HLS 套不上代理轮轮 0MB）。
            // 记不可用退避，seek 换锚点清退避重试。
            markPrefetchUnavailable(
                key: ctx.key,
                state: "连续预缓存不可用（无playlist代理地址）")
            return
        }
        // 优先用引擎拉 playlist 时代理已登记的分片清单：
        // 采集站 getM3u8 类地址常带时效/一次性签名，引擎
        // 首拉成功后预缓存再拉同一 playlist 上游回 HTML/
        // 空体，代理回 502，分片清单为空整轮退避（2026-12-19
        // 《云初令》线路二：播放/备机正常，连续预缓存每轮
        // playlist为空、落盘 0MB）。清单在手就不再重拉
        // playlist，按上游地址拼回 /seg 代理地址落盘。
        var segmentURLs: [String] = []
        var segmentDurations: [Double] = []
        lock.lock()
        let notedSegments = hlsSegments[ctx.key] ?? []
        let notedDurations = hlsDurations[ctx.key] ?? []
        lock.unlock()
        if !notedSegments.isEmpty {
            segmentURLs = notedSegments.compactMap {
                Self.proxySegmentURL(
                    playlistProxyURL: playlist, upstream: $0,
                    key: ctx.key)
            }
            if segmentURLs.count == notedSegments.count {
                segmentDurations = notedDurations
            } else {
                segmentURLs = []
            }
        }
        var playlistFailure = ""
        if segmentURLs.isEmpty {
            // 拉代理 playlist（分片已改写为 /seg，GET 即落盘）。
            let fetched = await fetchPlaylistSegments(playlist)
            segmentURLs = fetched.urls
            segmentDurations = fetched.durations
            playlistFailure = fetched.failure
            // 主 playlist 多变体时行全是变体 playlist：
            // 跟随第一个变体（旧版只跟单变体，多变体把
            // 变体当分片拉、清单与时长全错位）。
            if !segmentURLs.isEmpty,
               segmentURLs.allSatisfy({
                   $0.contains("/playlist.m3u8")
               }) {
                let variant = await fetchPlaylistSegments(
                    segmentURLs[0])
                segmentURLs = variant.urls
                segmentDurations = variant.durations
                playlistFailure = variant.failure
            }
        }
        guard !segmentURLs.isEmpty else {
            markPrefetchUnavailable(
                key: ctx.key,
                state: "连续预缓存不可用（playlist为空"
                    + (playlistFailure.isEmpty
                        ? "" : " \(playlistFailure)") + "）")
            return
        }
        clearPrefetchUnavailable(key: ctx.key)
        // 分片时长累计映射分数（无 EXTINF 退化等分）：
        // 起点=播放点所在片，终点=片尾开始处所在片
        // （含该片，其后不预缓存）。
        let weights = segmentDurations.count == segmentURLs.count
            && segmentDurations.reduce(0, +) > 0
            ? segmentDurations
            : [Double](repeating: 1, count: segmentURLs.count)
        let totalWeight = weights.reduce(0, +)
        var cumulative: [Double] = [0]
        for weight in weights {
            cumulative.append(cumulative.last! + weight / totalWeight)
        }
        func segmentIndex(at fraction: Double) -> Int {
            var index = 0
            while index < segmentURLs.count - 1,
                  cumulative[index + 1] <= fraction {
                index += 1
            }
            return index
        }
        let start = segmentIndex(at: positionFraction)
        let endIndex = range.upperBound >= 1
            ? segmentURLs.count
            : segmentIndex(at: range.upperBound) + 1
        var representativeUpstream: URL?
        for segment in segmentURLs[start...] {
            if let upstream = Self.upstreamFromProxySegment(segment),
               let url = URL(string: upstream) {
                representativeUpstream = url
                break
            }
        }
        let cap = prefetchConcurrencyCap(
            upstream: representativeUpstream)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.httpMaximumConnectionsPerHost = 6
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var nextIndex = start
        var frontierIndex = start
        var completed: Set<Int> = []
        var retryQueue: [Int] = []
        var attempts: [Int: Int] = [:]
        var consecutiveFailures = 0
        var stopped = false
        var holeIndices: Set<Int> = []
        var holeRetryPassDone = false

        func markCompleted(_ index: Int) {
            completed.insert(index)
            while completed.contains(frontierIndex) {
                completed.remove(frontierIndex)
                frontierIndex += 1
                noteContinuousFrontier(min(
                    cumulative[frontierIndex], range.upperBound))
            }
        }
        func alreadyCached(_ index: Int) -> Bool {
            Self.upstreamFromProxySegment(segmentURLs[index])
                .map {
                    FileManager.default.fileExists(
                        atPath: PrebufferCacheService
                            .segmentsDirectory
                            .appendingPathComponent(
                                PrebufferCacheService
                                    .cacheKey(for: $0) + ".seg")
                            .path)
                } ?? false
        }

        await withTaskGroup(
            of: (index: Int, fetched: Int64, status: Int?,
                 success: Bool, attempt: Int).self
        ) { group in
            var inFlight = 0
            // 分片均字节（派发节拍名义字节）：首片按
            // 4MB 估，之后按本轮实拉均值校正。
            var fetchedSegBytes: Int64 = 0
            var fetchedSegCount = 0
            while true {
                while !stopped, !Task.isCancelled,
                      inFlight < desiredPrefetchConcurrency(
                        upstream: representativeUpstream) {
                    var candidate: Int?
                    if !retryQueue.isEmpty {
                        candidate = retryQueue.removeFirst()
                    } else {
                        // 单片失败留洞时窗口不再被前沿+64
                        // 堵死：顺序派发继续向后拉到上限/
                        // 片尾，洞片最后补一轮。旧版一洞
                        // 停在约 64 片处只缓存一部分。
                        let liveUpper = self.prefetchDispatchUpper(
                            key: ctx.key,
                            fallback: range.upperBound)
                        let liveEnd = liveUpper >= 1
                            ? segmentURLs.count
                            : min(endIndex,
                                  segmentIndex(at: liveUpper) + 1)
                        while nextIndex < liveEnd,
                              nextIndex < frontierIndex + 64
                                || holeIndices.contains(
                                    frontierIndex) {
                            let index = nextIndex
                            nextIndex += 1
                            if alreadyCached(index) {
                                markCompleted(index)
                                continue
                            }
                            if URL(string: segmentURLs[index])
                                == nil {
                                markCompleted(index)
                                continue
                            }
                            candidate = index
                            break
                        }
                    }
                    guard let index = candidate,
                          let url = URL(
                            string: segmentURLs[index])
                    else { break }
                    // 分片大小未知，按 8MB 预留腾位；
                    // 已落盘分片上面已跳过，不占新空间。
                    guard await reservePrefetchRoom(
                        ctx: ctx, neededBytes: 8 * 1024 * 1024)
                    else {
                        stopped = true
                        break
                    }
                    if Task.isCancelled {
                        releasePrefetchReservation(
                            bytes: 8 * 1024 * 1024)
                        stopped = true
                        break
                    }
                    // HLS正式预缓存同串行爬坡派发节拍：
                    // 名义字节=本轮分片均值（首片4MB估）。
                    // 只派发节拍一处限速：旧版拉完再
                    // throttleIfPlaying 在同一虚拟时间轴
                    // 二次排队，实际速率只有档位一半
                    // （分片2MB时更低），2倍速跟不上。
                    let paceBytes = fetchedSegCount > 0
                        ? max(fetchedSegBytes
                            / Int64(fetchedSegCount), 1)
                        : 4 * 1024 * 1024
                    guard await pacePrefetchDispatch(
                        bytes: paceBytes) else {
                        releasePrefetchReservation(
                            bytes: 8 * 1024 * 1024)
                        stopped = true
                        break
                    }
                    if Task.isCancelled {
                        releasePrefetchReservation(
                            bytes: 8 * 1024 * 1024)
                        stopped = true
                        break
                    }
                    let attempt = (attempts[index] ?? 0) + 1
                    attempts[index] = attempt
                    inFlight += 1
                    group.addTask { [weak self] in
                        let result = try? await session.data(
                            from: url)
                        self?.releasePrefetchReservation(
                            bytes: 8 * 1024 * 1024)
                        guard let self, let (data, response)
                                = result,
                              let http = response
                                as? HTTPURLResponse else {
                            return (index, 0, nil, false, attempt)
                        }
                        let success = (200..<300)
                            .contains(http.statusCode)
                            && !data.isEmpty
                        let fetched = success
                            ? Int64(data.count) : 0
                        return (index, fetched, http.statusCode,
                                success, attempt)
                    }
                }
                if inFlight == 0, !stopped, !Task.isCancelled,
                   !holeRetryPassDone, !holeIndices.isEmpty,
                   nextIndex >= endIndex {
                    // 补洞一轮：坏片可能是瞬时拒绝，拉满
                    // 其余分片后重试一次再判定未拉满。
                    holeRetryPassDone = true
                    retryQueue.append(contentsOf: holeIndices.sorted())
                    holeIndices.removeAll()
                    for index in retryQueue { attempts[index] = 0 }
                    consecutiveFailures = 0
                    continue
                }
                guard inFlight > 0,
                      let result = await group.next() else { break }
                inFlight -= 1
                if Task.isCancelled {
                    stopped = true
                    continue
                }
                if result.success {
                    holeIndices.remove(result.index)
                    attempts.removeValue(forKey: result.index)
                    consecutiveFailures = 0
                    // 占用记账由代理 /seg 写盘时
                    // noteExternalWrite 做，调度器不再
                    // 重复记（旧版双记，占用虚高提前
                    // 触发淘汰）。这里只记拉取均速口径。
                    notePrefetchFetched(bytes: result.fetched)
                    fetchedSegBytes += result.fetched
                    fetchedSegCount += 1
                    notePrefetchSuccess(cap: cap)
                    markCompleted(result.index)
                    continue
                }
                let rejected = result.status == 403
                    || result.status == 429
                    || result.status == 502
                if rejected, let status = result.status {
                    notePrefetchUpstreamRejection(
                        status: status, cap: cap)
                }
                if result.attempt < 2, !stopped {
                    retryQueue.append(result.index)
                    if rejected {
                        try? await Task.sleep(
                            nanoseconds: 500_000_000)
                    }
                    continue
                }
                attempts.removeValue(forKey: result.index)
                holeIndices.insert(result.index)
                consecutiveFailures += 1
                // 失败片不标完成：旧版跳过保前沿推进，
                // 分片全 400 时前沿假涨到 94%、缓存条
                // 假连续（2026-12-20 夸克极速 HLS）。
                // 单片失败留洞，播放到该片引擎现拉；
                // 连续 3 片失败判定源不可用并起退避，
                // 旧版只改状态不退避，播放器 5 秒轮询
                // 每轮重启、并发重置 4 路空转撞 502。
                if consecutiveFailures >= 3 {
                    markPrefetchUnavailable(
                        key: ctx.key,
                        state: "连续预缓存不可用（分片拉取失败）")
                    stopped = true
                }
            }
        }
        if !holeIndices.isEmpty, !Task.isCancelled {
            // 补洞一轮后仍留洞：真失败，finish 走
            // 60 秒守卫防轮询反复扫已缓存片撞坏片。
            lock.lock()
            prefetchFailedRoundKey = ctx.key
            lock.unlock()
        }
    }

    private func fetchPlaylistSegments(_ playlistURL: String)
        async -> (urls: [String], durations: [Double],
                  failure: String) {
        guard let url = URL(string: playlistURL) else {
            return ([], [], "地址无效")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch {
            return ([], [], "错误码\((error as NSError).code)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1),
              PrebufferCacheService.isPlaylistText(text) else {
            return ([], [], "HTTP\(status) 非清单\(data.count)B")
        }
        let parsed = Self.parsePlaylistLines(text, base: url)
        // 空清单带 HTTP 状态/字节数定性：502=代理转上游
        // 拒绝（签名过期/防盗链），200 有字节无分片行=
        // 主 playlist 变体形态或解析口径问题。
        let failure = parsed.urls.isEmpty
            ? "HTTP\(status) \(data.count)B无分片行" : ""
        return (parsed.urls, parsed.durations, failure)
    }

    /// playlist 文本分片行解析（CRLF 兼容）：分片行可能
    /// 是相对地址，必须按 playlist 地址解析成绝对 URL。
    /// 旧版原样返回，URLSession 拉相对地址全失败，连续
    /// 预缓存拉 0MB 就报到 100%（用户 2026-12-15）；
    /// 只 trim .whitespaces 不去 \r，CRLF playlist 的
    /// 分片行带尾 \r 解析成坏 URL 同样全空。
    static func parsePlaylistLines(_ text: String, base: URL)
        -> (urls: [String], durations: [Double]) {
        var urls: [String] = []
        var durations: [Double] = []
        var pendingDuration = 0.0
        // \r 单独换行同样切行；分片只在 URI 属性里
        // （LL-HLS EXT-X-PART / fMP4 EXT-X-MAP / I-frame
        // 变体）时旧版清单为空、整轮 playlist为空退避
        // （2026-12-20 HTTP200 59271B无分片行）。
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for line in normalized.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#EXTINF:") {
                pendingDuration = Double(
                    trimmed.dropFirst(8)
                        .split(separator: ",").first ?? "") ?? 0
                continue
            }
            if trimmed.hasPrefix("#EXT-X-PART:")
                || trimmed.hasPrefix("#EXT-X-MAP:")
                || trimmed.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                if let uri = Self.playlistURIAttribute(trimmed) {
                    urls.append(URL(
                        string: PrebufferProxyServer
                            .encodedSegmentURI(uri),
                        relativeTo: base)?.absoluteString ?? uri)
                    durations.append(
                        Self.playlistDurationAttribute(trimmed))
                }
                continue
            }
            // HTML 错误页行（<pre> 等）不是分片地址，
            // 混入清单会成假分片全 400（2026-12-24
            // 热播预载 0KB）；真分片行不以 < 开头。
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  !trimmed.hasPrefix("<")
            else { continue }
            urls.append(URL(
                string: PrebufferProxyServer
                    .encodedSegmentURI(trimmed),
                relativeTo: base)?.absoluteString ?? trimmed)
            durations.append(pendingDuration)
            pendingDuration = 0
        }
        return (urls, durations)
    }

    static func playlistURIAttribute(_ line: String) -> String? {
        guard let range = line.range(of: "URI=\""),
              let end = line[range.upperBound...]
                .firstIndex(of: "\"") else { return nil }
        let uri = String(line[range.upperBound..<end])
        return uri.isEmpty ? nil : uri
    }

    static func playlistDurationAttribute(_ line: String) -> Double {
        guard let range = line.range(of: "DURATION=") else {
            return 0
        }
        let rest = line[range.upperBound...]
        let value = rest.split(separator: ",").first ?? ""
        return Double(value) ?? 0
    }

    /// 由 playlist 代理地址拼分片 /seg 代理地址（沿用
    /// 同会话 token 头）：引擎首拉登记的分片上游清单
    /// 转回代理形态，预缓存不重拉 playlist 也能落盘。
    static func proxySegmentURL(playlistProxyURL: String,
                                upstream: String,
                                key: String) -> String? {
        guard var components = URLComponents(
            string: playlistProxyURL),
              components.host != nil, components.port != nil
        else { return nil }
        let token = components.queryItems?
            .first { $0.name == "t" }?.value
        components.path = "/seg"
        components.queryItems = [
            URLQueryItem(
                name: "u",
                value: PrebufferProxyServer.base64URL(
                    Data(upstream.utf8))),
            URLQueryItem(name: "t", value: token ?? ""),
            URLQueryItem(name: "k", value: key)
        ]
        return components.string
    }

    static func upstreamFromProxySegment(_ urlString: String) -> String? {
        guard let components = URLComponents(string: urlString),
              let encoded = components.queryItems?
                .first(where: { $0.name == "u" })?.value,
              let data = PrebufferProxyServer.base64URLDecode(encoded)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - 后台任务（暂停切后台续拉有限时间）

    private func beginBackgroundTaskIfNeeded() {
        #if os(iOS)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.backgroundTaskID == .invalid else { return }
            // Rex 口径：暂停切后台停预缓存，不再为连续
            // 预缓存申请后台保活续拉；播放中（息屏）
            // 才申请。预载保活走 beginPreloadPriority。
            self.lock.lock()
            let playing = self.lastReportedPlaying
                ?? self.prefetchPlaying
            self.lock.unlock()
            guard playing else { return }
            // 预载/连续预缓存进行中切后台：静音保活补位
            // beginBackgroundTask 的有限时间（按需开关，
            // 与下方 end 成对，回前台/预拉结束即停）。
            BackgroundKeepAlive.shared.begin(.preload)
            self.backgroundTaskID = UIApplication.shared
                .beginBackgroundTask(withName: "ymbox-cache-prefetch") {
                    [weak self] in
                    // 系统回收：停预拉，回前台播放器续拉。
                    self?.cancelPrefetch(reason: "后台时间到期")
                }
        }
        #endif
    }

    private func endBackgroundTaskIfNeeded() {
        #if os(iOS)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.backgroundTaskID != .invalid else { return }
            BackgroundKeepAlive.shared.end(.preload)
            UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
            self.backgroundTaskID = .invalid
        }
        #endif
    }

    // MARK: - 本地缓存抽帧（拖动预览优先落盘）

    private func previewFileURL(_ key: String,
                                upstream: String = "") -> URL {
        // 扩展名跟上游：.bin 时 AVAsset 判不出容器，
        // MP4 物化抽帧也恒失败。MKV 仍走 FrameExtractor。
        let ext = URL(string: upstream)?.pathExtension
            .lowercased() ?? ""
        let known = ["mp4", "mov", "m4v", "mkv", "ts"]
        return FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "ymbox-cache-preview-\(key)."
                + (known.contains(ext) ? ext : "bin"))
    }

    /// 目标位置是否落在已落盘区间（预览/秒播判定）。
    func isCached(proxyURL: String?, fraction: Double) -> Bool {
        allCachedFractions(proxyURL: proxyURL)
            .contains { $0.contains(min(max(fraction, 0), 1)) }
    }

    /// 分片预览定位：目标分片上游/落盘文件/片内偏移。
    private func segmentPreviewTarget(proxyURL: String?,
                                      fraction: Double)
        -> (upstream: String, file: URL, index: Int,
            offsetSeconds: Double, durationSeconds: Double)? {
        // 绕代理直连无 k 时按上游原址找回集键（与
        // 预缓存/缓存条同口径），登记清单还在就能预览。
        guard let key = resolvedKey(forPlaybackURL: proxyURL),
              let ctx = context(forKey: key), ctx.isHLS else {
            return nil
        }
        lock.lock()
        let segments = hlsSegments[key] ?? []
        let durations = hlsDurations[key] ?? []
        lock.unlock()
        guard !segments.isEmpty,
              durations.count == segments.count,
              durations.reduce(0, +) > 0 else { return nil }
        let total = durations.reduce(0, +)
        let target = min(max(fraction, 0), 1) * total
        var cursor = 0.0
        for (index, duration) in durations.enumerated() {
            if target < cursor + duration
                || index == durations.count - 1 {
                let file = PrebufferCacheService.segmentsDirectory
                    .appendingPathComponent(
                        PrebufferCacheService.cacheKey(
                            for: segments[index]) + ".seg")
                return (segments[index], file, index,
                        max(target - cursor, 0), duration)
            }
            cursor += duration
        }
        return nil
    }

    /// 分片文件改名链接供 AVAsset 判容器：落盘名 .seg
    /// 无类型信息，AVURLAsset 直接打开报 resource
    /// unavailable（采集源拖动预览无画面一因）；按上游
    /// 扩展名硬链接到临时 .ts/.m4s，失败回退原文件。
    private func previewLinkedSegmentFile(
        _ file: URL, upstream: String) -> URL {
        let ext = URL(string: upstream)?.pathExtension
            .lowercased() ?? ""
        let known = ["ts", "m2ts", "m4s", "mp4", "aac"]
        let linkExt = known.contains(ext) ? ext : "ts"
        let link = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "ymbox-seg-preview-"
                + file.deletingPathExtension().lastPathComponent
                + "." + linkExt)
        let fm = FileManager.default
        if fm.fileExists(atPath: link.path) {
            // 同名旧链接可能指向已删分片，校验大小一致。
            let a = (try? fm.attributesOfItem(
                atPath: link.path))?[.size] as? Int64
            let b = (try? fm.attributesOfItem(
                atPath: file.path))?[.size] as? Int64
            if a != nil, a == b { return link }
            try? fm.removeItem(at: link)
        }
        do {
            try fm.linkItem(at: file, to: link)
            return link
        } catch {
            return file
        }
    }

    /// 单分片预览计划：目标片上游/序号/片内偏移/
    /// 片时长/生效 KEY·MAP 头行/会话头/是否已落盘。
    /// 调用方拼单分片 playlist 经自家代理 serve，
    /// 分片 URI 改写到 /seg（落盘命中读盘、未落盘
    /// 单飞拉一片落盘复用），AVPlayer 取帧——
    /// AVAssetImageGenerator 对非 I-frame HLS 恒
    /// 失败（2026-12-21 采集预览无画面定性），
    /// AVPlayer 播 HLS 不受此限。
    func hlsSegmentPreviewPlan(proxyURL: String?,
                               fraction: Double)
        -> (upstream: String, index: Int,
            offsetSeconds: Double, durationSeconds: Double,
            headerLines: [String],
            headers: [String: String], landed: Bool)? {
        guard let target = segmentPreviewTarget(
                proxyURL: proxyURL, fraction: fraction),
              let key = resolvedKey(forPlaybackURL: proxyURL),
              let ctx = context(forKey: key) else { return nil }
        lock.lock()
        let headerLines = hlsPreviewHeaderLines[key]
            .flatMap { $0.indices.contains(target.index)
                ? $0[target.index] : nil } ?? []
        lock.unlock()
        return (target.upstream, target.index,
                target.offsetSeconds, target.durationSeconds,
                headerLines, ctx.headers,
                FileManager.default.fileExists(
                    atPath: target.file.path))
    }

    /// 单分片预览 playlist 文本（纯函数供单测）：
    /// MEDIA-SEQUENCE 用原片序号——AES-128 无显式
    /// IV 时 IV 由序号派生，写 0 会解出乱码；KEY/MAP
    /// 头行原样带（URI 已绝对化，代理 serve 时改写
    /// 到 /seg）。fMP4（MAP）需 VERSION 7。
    static func singleSegmentPreviewPlaylist(
        upstream: String, index: Int, durationSeconds: Double,
        headerLines: [String]) -> String {
        let duration = max(durationSeconds, 1)
        let version = headerLines.contains {
            $0.hasPrefix("#EXT-X-MAP:")
        } ? 7 : 3
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:\(version)",
            "#EXT-X-TARGETDURATION:\(Int(duration.rounded(.up)))",
            "#EXT-X-MEDIA-SEQUENCE:\(max(index, 0))",
        ]
        lines += headerLines
        lines.append(
            "#EXTINF:\(String(format: "%.3f", duration)),")
        lines.append(upstream)
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    /// HLS 已落盘分片预览：返回分片文件与片内偏移秒，
    /// 调用方本地抽帧（无第二连接）。分片未落盘/时长
    /// 未知返回 nil，走引擎抽帧/AVAsset playlist 兜底。
    func cachedSegmentPreviewFile(proxyURL: String?,
                                  fraction: Double)
        -> (file: URL, offsetSeconds: Double)? {
        guard let target = segmentPreviewTarget(
                proxyURL: proxyURL, fraction: fraction),
              FileManager.default.fileExists(
                atPath: target.file.path) else { return nil }
        return (previewLinkedSegmentFile(
                    target.file, upstream: target.upstream),
                target.offsetSeconds)
    }

    /// HLS 分片预览（按需拉一片）：目标分片未落盘时经
    /// 自家 /seg 代理拉这一片（单飞+落盘复用，带会话
    /// 头），再本地抽帧。采集源 playlist 预缓存曾整段
    /// 不可用、远段分片永不落盘，只等落盘预览恒无
    /// 画面；AVAsset 直开 playlist 代理又 resource
    /// unavailable。拉一片约数 MB，拖动落点才触发。
    func segmentPreviewFile(proxyURL: String?,
                            fraction: Double) async
        -> (file: URL, offsetSeconds: Double)? {
        if let cached = cachedSegmentPreviewFile(
            proxyURL: proxyURL, fraction: fraction) {
            return cached
        }
        guard let target = segmentPreviewTarget(
                proxyURL: proxyURL, fraction: fraction),
              let proxyURL,
              var components = URLComponents(string: proxyURL),
              components.host != nil else { return nil }
        let token = components.queryItems?
            .first { $0.name == "t" }?.value ?? ""
        components.path = "/seg"
        components.queryItems = [
            URLQueryItem(
                name: "u",
                value: PrebufferProxyServer.base64URL(
                    Data(target.upstream.utf8))),
            URLQueryItem(name: "t", value: token),
        ]
        guard let segURL = components.url else { return nil }
        var request = URLRequest(url: segURL)
        request.timeoutInterval = 4
        guard let (data, response) = try? await URLSession
                .shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              !data.isEmpty else { return nil }
        // /seg 处理器已异步落盘；这里同步写同一文件保证
        // 抽帧时文件完整（原子写与异步写同内容无冲突）。
        try? FileManager.default.createDirectory(
            at: PrebufferCacheService.segmentsDirectory,
            withIntermediateDirectories: true)
        let existed = FileManager.default.fileExists(
            atPath: target.file.path)
        try? data.write(to: target.file, options: .atomic)
        if !existed {
            noteExternalWrite(bytes: Int64(data.count))
        }
        guard FileManager.default.fileExists(
            atPath: target.file.path) else { return nil }
        return (previewLinkedSegmentFile(
                    target.file, upstream: target.upstream),
                target.offsetSeconds)
    }

    /// 物化稀疏预览文件：临时文件截断到总长（空洞不占盘），
    /// 只写入头部块/目标块±1/尾块供本地 demuxer 抽帧，
    /// 无第二连接、不抢带宽。目标块或头部块未缓存返回 nil，
    /// 调用方走 spider 抽帧兜底。已物化块不重复写。
    func materializedPreviewFile(proxyURL: String?,
                                 fraction: Double) -> URL? {
        guard let key = resolvedKey(forPlaybackURL: proxyURL),
              let ctx = context(forKey: key), !ctx.isHLS,
              let meta = loadMeta(key), meta.total > 0 else { return nil }
        let targetByte = Int64(min(max(fraction, 0), 1)
            * Double(meta.total))
        let targetBlock = targetByte / Self.blockSize
        let lastBlock = (meta.total - 1) / Self.blockSize
        let needed: [Int64] = [0, targetBlock - 1, targetBlock,
                               targetBlock + 1, lastBlock]
            .filter { $0 >= 0 && $0 <= lastBlock }
        func expected(_ index: Int64) -> Int64 {
            min(Self.blockSize, meta.total - index * Self.blockSize)
        }
        guard hasBlock(key: key, index: 0, expected: expected(0)),
              hasBlock(key: key, index: targetBlock,
                       expected: expected(targetBlock)) else { return nil }
        let url = previewFileURL(key, upstream: ctx.upstream)
        let fm = FileManager.default
        lock.lock()
        var done = materializedBlocks[key] ?? []
        if !fm.fileExists(atPath: url.path) { done = [] }
        lock.unlock()
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url)
        else { return nil }
        defer { try? handle.close() }
        do {
            try handle.truncate(atOffset: UInt64(meta.total))
            for index in needed where !done.contains(index) {
                guard hasBlock(key: key, index: index,
                               expected: expected(index)),
                      let data = try? Data(
                        contentsOf: blockURL(key, index)) else { continue }
                try handle.seek(toOffset: UInt64(index * Self.blockSize))
                try handle.write(contentsOf: data)
                done.insert(index)
            }
        } catch {
            return nil
        }
        lock.lock()
        materializedBlocks[key] = done
        lock.unlock()
        return url
    }

    // MARK: - 诊断

    /// 连续预缓存累计拉取字节（耗电诊断会话差值用）。
    /// 旧版返回 missBytes（正式播放+备机+预缓存经代理的
    /// 全部 miss），均速记出 2.5-8MB/s 与连续流口径
    /// 对不上；现只计连续流自己拉的字节。
    func fetchedBytesSnapshot() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return cumulativeContinuousFetchedBytes
    }

    /// 缓存真实数据（用户 2026-12-19 要求）：落盘实扫与
    /// 账面对账、每登记集总长/落盘块/区间/锚点/前沿、
    /// 上游累计与近 3/10 秒真实到达速率、探活/守卫/闸门/
    /// 退避/在途块。导出时实扫目录，不信账面单口径
    /// （heads 兜底 22MB 曾账面落盘 0MB）。
    func diagnosticSummary() -> String {
        lock.lock()
        let hit = hitBytes
        let miss = missBytes
        let state = prefetchState
        let failures = blockFailureCount
        let cancels = blockCancelCount
        let retries = blockRetryCount
        let frontier = continuousFrontier
        let fetched = prefetchFetchedBytes
        let continuousTotal = cumulativeContinuousFetchedBytes
        let upstreamTotal = upstreamReceivedBytes
        let rate3 = upstreamRateMBpsLocked(window: 3)
        let rate10 = upstreamRateMBpsLocked(window: 10)
        let elapsed = prefetchStartedAt.map {
            max(Date().timeIntervalSince($0), 0.1)
        } ?? 0.1
        let anchor = prefetchKey.flatMap { continuousAnchor[$0] }
        let anchors = continuousAnchor
        let ranges = prefetchRanges
        let ctxs = contextOrder.compactMap { contexts[$0] }
        let curKey = currentKey
        let preKey = prefetchKey
        let probeNote = lastProbeNote
        let guardNote = lastPrefetchGuardNote
        let gateCount = preloadPriorityCount
        let suspended = suspendedPrefetch != nil
        let unavailableLeft = prefetchUnavailableKey.map { _ in
            max(Int(prefetchUnavailableUntil.timeIntervalSinceNow), 0)
        } ?? 0
        let inflight = inflightBlocks.count
        let concurrency = prefetchConcurrencyLimit
        let headStates = headPrefetchStates
        let anchorEstimates = preloadAnchorEstimates
        let anchorCalibrated = preloadAnchorCalibrated
        let lastHeadKey = lastHeadPrefetchKey
        let deleteSnapshot = lastDeleteSnapshot
        let suppressed = blockFailureSuppressed
        lock.unlock()
        let total = hit + miss
        let rate = total > 0 ? Int(Double(hit) * 100 / Double(total)) : 0
        let scanned = Self.directorySize(
            PrebufferCacheService.cacheDirectory)
        var lines: [String] = []
        lines.append(
            "真实数据 落盘实扫\(scanned / 1024 / 1024)MB"
            + " 账面\(totalCachedBytes() / 1024 / 1024)MB"
            + " 命中率\(rate)%（命中\(hit / 1024 / 1024)MB"
            + "/拉取\(miss / 1024 / 1024)MB）"
            + " 块失败\(failures) 取消\(cancels) 重试\(retries)")
        lines.append(
            "上游累计\(upstreamTotal / 1024 / 1024)MB"
            + " 近3s\(String(format: "%.2f", rate3))MB/s"
            + " 近10s\(String(format: "%.2f", rate10))MB/s"
            + " 连续预缓存累计\(continuousTotal / 1024 / 1024)MB"
            + " 本轮\(fetched / 1024 / 1024)MB"
            + " 本轮均速\(String(format: "%.1f", Double(fetched) / 1048576 / elapsed))MB/s")
        lines.append(
            "连续预缓存：\(state)"
            + (anchor.map {
                " 起点\(Int($0 * 100))%→已连续\(Int(frontier * 100))%"
            } ?? "")
            + " 并发上限\(concurrency) 在途块\(inflight)"
            + " 预载闸门\(gateCount) 挂起\(suspended)"
            + " 不可用退避剩余\(unavailableLeft)s")
        if !deleteSnapshot.isEmpty {
            lines.append(deleteSnapshot
                + "（导出时实扫/登记集为删后口径）")
        }
        if suppressed > 0 {
            lines.append("块失败熔断/日志节流抑制\(suppressed)次")
        }
        lines.append("守卫 \(guardNote)")
        lines.append("探活 \(probeNote)")
        lines.append(
            "开关\(AppSettings.prebufferToFile ? "开" : "关")"
            + " 退出删除\(AppSettings.prebufferClearOnClose ? "开" : "关")"
            + " 登记集\(ctxs.count)")
        for ctx in ctxs {
            let meta = loadMeta(ctx.key)
            let dir = episodeDirectory(ctx.key)
            let items = (try? FileManager.default
                .contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.fileSizeKey])) ?? []
            var blockCount = 0
            var blockBytes: Int64 = 0
            for item in items
            where item.lastPathComponent.hasPrefix("block-") {
                blockCount += 1
                blockBytes += Int64((try? item.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
            let fractions = allCachedFractions(
                proxyURL: "http://127.0.0.1/direct?k=\(ctx.key)")
            let fractionText = fractions.isEmpty ? "无"
                : fractions.map {
                    "\(Int($0.lowerBound * 100))-\(Int($0.upperBound * 100))%"
                }.joined(separator: ",")
            let role = ctx.key == curKey ? "当前"
                : (ctx.key == preKey ? "预缓存" : "登记")
            let anchorText = anchors[ctx.key].map {
                "\(Int($0 * 100))%"
            } ?? "无"
            let rangeText = ranges[ctx.key].map {
                "\(Int($0.lowerBound * 100))-\(Int($0.upperBound * 100))%"
            } ?? "整集"
            lines.append(
                "\(role)集 \(String(ctx.key.prefix(8)))"
                + " \(ctx.isHLS ? "HLS" : "直链")"
                + " 总长\(meta.map { "\($0.total / 1024 / 1024)MB" } ?? "未知")"
                + " 落盘块\(blockCount)个/\(blockBytes / 1024 / 1024)MB"
                + " 区间[\(fractionText)] 锚点\(anchorText)"
                + " 范围\(rangeText)"
                + " 上限\(ctx.limitBytes / 1024 / 1024)MB"
                + " 上游\(AppDiagnosticStore.maskedURL(ctx.upstream))")
            if let head = headStates[ctx.key] {
                lines.append(
                    " 片头预拉 目标\(head.targetBytes / 1024 / 1024)MB"
                    + " 已备\(head.preparedBytes / 1024)KB"
                    + " 总长\(head.totalBytes / 1024 / 1024)MB"
                    + " 状态\(head.state)"
                    + " 更新\(Int(Date().timeIntervalSince(head.updatedAt)))s前")
            }
            if let estimated = anchorEstimates[ctx.key] {
                lines.append(
                    " 锚点落点 估块\(estimated)"
                    + (anchorCalibrated[ctx.key].map {
                        " 校准块\($0) 估偏\($0 - estimated)块"
                    } ?? " 未校准")
                    + " 退8起拉")
            }
        }
        if ctxs.isEmpty, let lastHeadKey,
           let head = headStates[lastHeadKey] {
            lines.append(
                "片头预拉 集键\(String(lastHeadKey.prefix(8)))"
                + " 目标\(head.targetBytes / 1024 / 1024)MB"
                + " 已备\(head.preparedBytes / 1024)KB"
                + " 状态\(head.state)")
        }
        return lines.joined(separator: "\n")
    }

    func log(_ line: String) {
        Task { @MainActor in
            AppDiagnosticStore.shared.appendCacheNote(line)
        }
    }
}

// MARK: - Range 块拉取（限量、边收边转发）

/// 单块 Range 拉取：delegate 收块，cap 封顶防忽略 Range
/// 的上游把整文件灌进内存；onChunk 同步转发（调用方以
/// 发送完成信号做背压）。重定向保留头与 Range，自家代理
/// 环不跟随，spider 回环放行。
final class RangeBlockFetcher: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    private var data = Data()
    private var http: HTTPURLResponse?
    private var continuation: CheckedContinuation<
        (http: HTTPURLResponse?, data: Data, errorCode: Int?), Never>?
    private let cap: Int
    private let require206: Bool
    /// 续拉期望 Content-Range 起点：上游忽略续拉
    /// 偏移从块头给数据时响应头阶段取消，正文
    /// 不喂出防拼错位。无此头时信任 206。
    private let expectedRangeStart: Int64?
    private let onChunk: ((Data) -> Void)?
    /// 块内真限速速率复评（字节/秒，nil=不限速）：
    /// 预载块专用，正式/预缓存不传。
    private let paceRate: (() -> Double?)?
    /// 经自家代理拉分片时代理侧已计上游流量，
    /// 本地回环字节不再重复计（网速显示翻倍）。
    private let countUpstream: Bool
    /// 原请求头（含 Range/UA/Cookie）：重定向时
    /// 显式重新带上。spider 回环代理常 302 到
    /// 百度 CDN，URLSession 跨域重定向可能丢手工
    /// 头/Range，落点无头拒答或回 200 整文件被
    /// require206 取消，表现即代理 Range 无响应；
    /// DirectProxyStream 一直显式重带，本拉取器
    /// 此前只靠系统保留、与类注释口径不符（项3
    /// 代码层核查）。
    let requestHeaders: [String: String]
    private var paceStartedAt: Date?
    private var paceSuspended = false
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private let lock = NSLock()
    private var finished = false
    private var cancelRequested = false
    private var errorCode: Int?
    /// 本 fetcher 回调串行队列：共享 session 的
    /// delegate 队列是并发的（12 路），Apple 要求
    /// delegateQueue 串行以保证回调顺序；并发下
    /// 同一 task 的 didReceive(data) 与
    /// didComplete 可乱序/并行，finish 快照 data
    /// 与 append 并发写同一 Data 堆损坏 abort
    /// （2026-12-22 预载首段 100% 后 SIGABRT
    /// 三次复现，限速挂起/恢复后尾片与完成回调
    /// 同到最易撞）。路由层把每个 fetcher 的回调
    /// 收进各自串行队列恢复单 task 顺序，不同
    /// task 仍并行，sendBlocking 背压只堵本块。
    private let callbackQueue = DispatchQueue(
        label: "com.tvbox.range-fetcher.callback")

    func serialized(_ work: () -> Void) {
        callbackQueue.sync(execute: work)
    }

    private init(cap: Int, require206: Bool,
                 expectedRangeStart: Int64? = nil,
                 onChunk: ((Data) -> Void)?,
                 paceRate: (() -> Double?)? = nil,
                 countUpstream: Bool = true,
                 requestHeaders: [String: String] = [:]) {
        self.cap = cap
        self.require206 = require206
        self.expectedRangeStart = expectedRangeStart
        self.onChunk = onChunk
        self.paceRate = paceRate
        self.countUpstream = countUpstream
        self.requestHeaders = requestHeaders
    }

    /// 重定向请求构造（纯函数）：落自家代理不跟
    /// 随（防环）返回 nil；其余把原请求头含
    /// Range 显式重带到落点，与 DirectProxyStream
    /// 同口径。spider 回环落点正常放行。
    static func redirectRequest(
        _ request: URLRequest,
        headers: [String: String]) -> URLRequest? {
        guard !(request.url.map {
            PrebufferCacheService.isOwnProxyURL($0.absoluteString)
        } ?? false) else { return nil }
        var redirected = request
        for (name, value) in headers {
            redirected.setValue(value, forHTTPHeaderField: name)
        }
        return redirected
    }

    static func fetch(request: URLRequest, cap: Int,
                      require206: Bool = false,
                      onChunk: ((Data) -> Void)?,
                      paceRate: (() -> Double?)? = nil,
                      countUpstream: Bool = true) async
        -> (HTTPURLResponse, Data)? {
        let result = await fetchDetailed(
            request: request, cap: cap, require206: require206,
            onChunk: onChunk, paceRate: paceRate,
            countUpstream: countUpstream)
        guard let http = result.http else { return nil }
        return (http, result.data)
    }

    /// 带错误码版：区分取消（-999，引擎断开/切集，不记
    /// 失败）与真断流/超时（重试后汇总计数）。
    /// 共享 session：旧版每 4MB 块新建 URLSession+队列，
    /// 播放期每几秒建拆一次连接池/队列纯耗电。共享
    /// session 按 task 路由到各 fetcher，连接复用。
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        // 连接池 6 路：预缓存最多占 4 路（回环 2 路），
        // 给引擎正式播放 miss 留 2 路不排队。delegate
        // 队列扩到 8：4 路预缓存回调 + 播放边收边喂
        // 的 sendBlocking 背压互不堵队列。
        config.httpMaximumConnectionsPerHost = 10
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 12
        return URLSession(configuration: config,
                          delegate: RangeBlockRouter.shared,
                          delegateQueue: queue)
    }()

    static func fetchDetailed(request: URLRequest, cap: Int,
                              require206: Bool = false,
                              expectedRangeStart: Int64? = nil,
                              onChunk: ((Data) -> Void)?,
                              paceRate: (() -> Double?)? = nil,
                              countUpstream: Bool = true) async
        -> (http: HTTPURLResponse?, data: Data, errorCode: Int?) {
        let fetcher = RangeBlockFetcher(
            cap: cap, require206: require206,
            expectedRangeStart: expectedRangeStart,
            onChunk: onChunk,
            paceRate: paceRate,
            countUpstream: countUpstream,
            requestHeaders: request.allHTTPHeaderFields ?? [:])
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = sharedSession.dataTask(with: request)
                // continuation/task 赋值持锁：cancelFromOutside
                // 持锁读 task，旧版锁外赋值取消先到时
                // 取消丢失、拉取照跑且引用并发写
                // （2026-12-22 延后期崩审计）。
                fetcher.lock.lock()
                fetcher.continuation = continuation
                fetcher.task = task
                let cancelAlready = fetcher.cancelRequested
                fetcher.lock.unlock()
                RangeBlockRouter.shared.register(fetcher, for: task)
                task.resume()
                if cancelAlready { fetcher.cancelFromOutside() }
            }
        } onCancel: {
            // 限速挂起中取消：先恢复再取消，确保完成
            // 回调能送达不挂死续体；与 pace 挂起同锁
            // 配平，防 resume 先于 suspend 执行后任务
            // 被挂起且 flag 已清、永不恢复。
            fetcher.cancelFromOutside()
        }
    }

    private func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        // 快照与 didReceive 的 append 同锁：并发
        // delegate 队列下完成回调可能与尾片回调
        // 并行，无锁读 data/http 是堆损坏源。
        let snapshot = (http: http, data: data,
                        errorCode: errorCode)
        lock.unlock()
        resumeIfPaceSuspended()
        if let task { RangeBlockRouter.shared.unregister(task) }
        continuation?.resume(returning: snapshot)
    }

    private func resumeIfPaceSuspended() {
        lock.lock()
        if paceSuspended {
            paceSuspended = false
            // resume 与 pace 的 suspend 同锁执行，
            // 保证挂起/恢复严格配平不交错。
            task?.resume()
        }
        lock.unlock()
    }

    func cancelFromOutside() {
        lock.lock()
        cancelRequested = true
        if paceSuspended {
            paceSuspended = false
            task?.resume()
        }
        lock.unlock()
        task?.cancel()
    }

    /// 块内真限速：已收字节跑在速率前面就挂起连接，
    /// 到点恢复；单次挂起封顶 0.5 秒复评速率（领先
    /// 升档/切集提升/正式等待解除不被长挂起拖住，
    /// 恢复后新数据再触发下一次判定）。挂起停收
    /// 数据、接收窗关闭，上游随之慢下来，不再整块
    /// 全速突发后睡摊平均。
    private func paceIfNeeded() {
        guard let paceRate else { return }
        lock.lock()
        guard !finished, data.count < cap else {
            lock.unlock()
            return
        }
        if paceStartedAt == nil { paceStartedAt = Date() }
        let startedAt = paceStartedAt!
        let alreadySuspended = paceSuspended
        let received = data.count
        lock.unlock()
        guard !alreadySuspended, let rate = paceRate() else {
            return
        }
        let delay = SparseMediaCache.paceSuspendDelay(
            receivedBytes: Int64(received),
            elapsed: Date().timeIntervalSince(startedAt),
            rateBytesPerSecond: rate)
        guard delay > 0.02 else { return }
        lock.lock()
        guard !finished, !cancelRequested, !paceSuspended else {
            lock.unlock()
            return
        }
        paceSuspended = true
        // suspend 与 cancel/resume 同锁配平。
        task?.suspend()
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + min(delay, 0.5)) { [weak self] in
            self?.resumeIfPaceSuspended()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler:
                        @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        http = response as? HTTPURLResponse
        lock.unlock()
        // 块拉取要求 206：上游忽略 Range 回 200 整文件时
        // 在响应头阶段就取消，绝不把文件头字节当区间数据
        // 喂给引擎/落盘。
        if require206, http?.statusCode != 206 {
            completionHandler(.cancel)
            finish()
            return
        }
        if let expectedRangeStart,
           let rangeStart = SparseMediaCache.contentRangeStart(
               http?.value(forHTTPHeaderField: "Content-Range")),
           rangeStart != expectedRangeStart {
            completionHandler(.cancel)
            finish()
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        // append 与 finish 快照同锁；已 finish 的
        // 迟到尾片直接丢弃，不再写已交付的 data
        // （并发 delegate 队列乱序时完成回调可能
        // 先于尾片执行）。
        lock.lock()
        guard !finished else { lock.unlock(); return }
        let room = cap - self.data.count
        guard room > 0 else {
            lock.unlock()
            task?.cancel()
            finish()
            return
        }
        // 零拷贝转发：整块未截断时直接把 URLSession 的
        // Data 交给下游（append 保留一份落盘用），不再
        // Data(slice) 多拷一遍；截断时才切。
        let forwarded: Data
        if data.count <= room {
            self.data.append(data)
            forwarded = data
        } else {
            let slice = data.prefix(room)
            self.data.append(slice)
            forwarded = Data(slice)
        }
        let totalReceived = self.data.count
        lock.unlock()
        if countUpstream {
            SparseMediaCache.shared
                .noteUpstreamReceived(
                    bytes: Int64(forwarded.count))
        }
        onChunk?(forwarded)
        if totalReceived >= cap, data.count > room {
            // 上游给的比 cap 多（忽略 Range 整文件）：截断
            // 取消，调用方按状态码/字节数判不可缓存。
            task?.cancel()
            finish()
            return
        }
        paceIfNeeded()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error {
            lock.lock()
            errorCode = (error as NSError).code
            lock.unlock()
        }
        finish()
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler:
                        @escaping (URLSession.AuthChallengeDisposition,
                                   URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod
            == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.redirectRequest(
            request, headers: requestHeaders))
    }
}


/// 共享 session 的 delegate 路由：按 task 分发到 fetcher。
final class RangeBlockRouter: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    static let shared = RangeBlockRouter()
    private let lock = NSLock()
    private var fetchers: [Int: RangeBlockFetcher] = [:]

    func register(_ fetcher: RangeBlockFetcher, for task: URLSessionTask) {
        lock.lock(); fetchers[task.taskIdentifier] = fetcher; lock.unlock()
    }
    func unregister(_ task: URLSessionTask) {
        lock.lock(); fetchers.removeValue(forKey: task.taskIdentifier); lock.unlock()
    }
    private func fetcher(for task: URLSessionTask) -> RangeBlockFetcher? {
        lock.lock(); defer { lock.unlock() }
        return fetchers[task.taskIdentifier]
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let f = fetcher(for: dataTask) else { completionHandler(.cancel); return }
        // 回调收进各 fetcher 串行队列：共享 session
        // delegate 队列并发 12 路，Apple 要求串行
        // 保顺序；单 task 回调乱序/并行会让 finish
        // 快照与尾片 append 并发写同一 Data。
        f.serialized {
            f.urlSession(session, dataTask: dataTask, didReceive: response,
                         completionHandler: completionHandler)
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        guard let f = fetcher(for: dataTask) else { return }
        f.serialized {
            f.urlSession(session, dataTask: dataTask, didReceive: data)
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let f = fetcher(for: task) else { return }
        f.serialized {
            f.urlSession(session, task: task, didCompleteWithError: error)
        }
    }
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod
            == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 共享 session 的实际重定向回调在此：按
        // task 找回 fetcher 原请求头重带（含
        // Range），spider 302 到百度落点不丢头。
        let headers = fetcher(for: task)?.requestHeaders ?? [:]
        completionHandler(RangeBlockFetcher.redirectRequest(
            request, headers: headers))
    }
}

// MARK: - 直链缓存应答流

/// 引擎 Range 请求 → 稀疏缓存应答：校验总长/ETag 后按块
/// 喂数据，命中读盘、未命中上游 Range 拉块边喂边落盘。
/// 不可缓存（不支持 Range/探活失败）时 fail-open 走原
/// DirectProxyStream 转发；已发响应头后上游失败只能断流，
/// 引擎按失败走既有换线/重解析，不拼假数据。
final class CachedDirectStream: @unchecked Sendable {
    private let connection: NWConnection
    private let upstream: URL
    private let headers: [String: String]
    private let range: String?
    private let headOnly: Bool
    private let key: String
    /// 客户端请求保活且响应长度已知时，喂完不关
    /// 连接、交回代理收下一条 Range 请求（旧版每
    /// 请求 Connection: close，seek 探索每条小读
    /// 都新建 TCP+HTTP 解析）。onFinish(true)=连接
    /// 可复用，false=已关/须关。
    private let keepAlive: Bool
    private let onFinish: (Bool) -> Void
    private var task: Task<Void, Never>?
    private var fallbackStream: DirectProxyStream?

    init(connection: NWConnection, upstream: URL,
         headers: [String: String], range: String?,
         headOnly: Bool, key: String, keepAlive: Bool = false,
         onFinish: @escaping (Bool) -> Void) {
        self.connection = connection
        self.upstream = upstream
        self.headers = headers
        self.range = range
        self.headOnly = headOnly
        self.key = key
        self.keepAlive = keepAlive
        self.onFinish = onFinish
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.task?.cancel()
            default:
                break
            }
        }
        task = Task { [weak self] in
            guard let self else { return }
            self.onFinish(await self.run())
        }
    }

    /// 返回连接是否可复用收下一条请求。
    private func run() async -> Bool {
        let cache = SparseMediaCache.shared
        guard let validated = await cache.validate(
            key: key, upstream: upstream, headers: headers) else {
            // fail-open：原转发（含预载片头喂缓存逻辑）。
            let reusable = await withCheckedContinuation {
                (continuation: CheckedContinuation<Bool, Never>) in
                let once = OnceResumeBox()
                let fallback = DirectProxyStream(
                    connection: connection, upstream: upstream,
                    headers: headers, range: range,
                    headOnly: headOnly, keepAlive: keepAlive) {
                    reusable in
                    if once.claim() {
                        continuation.resume(returning: reusable)
                    }
                }
                self.fallbackStream = fallback
                fallback.start()
            }
            fallbackStream = nil
            return reusable
        }
        let total = validated.total
        var start: Int64 = 0
        var end: Int64 = total - 1
        var isRange = false
        if let range, range.hasPrefix("bytes=") {
            let parts = range.dropFirst(6).split(
                separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 {
                if let value = Int64(parts[0]) {
                    start = value
                    if let value = Int64(parts[1]) {
                        end = min(value, total - 1)
                    }
                    isRange = true
                } else if let suffix = Int64(parts[1]), suffix > 0 {
                    // bytes=-N 后缀范围（尾部探测）。
                    start = max(total - suffix, 0)
                    isRange = true
                }
            }
        }
        guard start >= 0, start < total, end >= start else {
            await send(Self.head(status: 416, contentType: "text/plain",
                                 length: 0, range: nil, total: total,
                                 keepAlive: keepAlive))
            return await finishConnection(reusable: keepAlive)
        }
        let length = end - start + 1
        await send(Self.head(
            status: isRange ? 206 : 200,
            contentType: validated.contentType, length: length,
            range: isRange ? (start, end) : nil, total: total,
            keepAlive: keepAlive))
        if headOnly {
            return await finishConnection(reusable: keepAlive)
        }
        var position = start
        while position <= end, !Task.isCancelled {
            let index = position / SparseMediaCache.blockSize
            let blockStart = index * SparseMediaCache.blockSize
            let blockExpected = min(SparseMediaCache.blockSize,
                                    total - blockStart)
            let offset = position - blockStart
            let want = min(blockExpected - offset, end - position + 1)
            if cache.hasBlock(key: key, index: index,
                              expected: blockExpected),
               let handle = cache.openBlock(key: key, index: index) {
                // 命中分片 pread 直发：256KB 一片边读
                // 边发，首字节不等整块 4MB 读完；句柄
                // 打开后淘汰 unlink 不断流。首片读不到
                // （索引与磁盘不一致）摘索引回落未命中
                // 现拉；已发部分后读失败只能断流明示。
                var sent: Int64 = 0
                var readFailed = false
                do {
                    try handle.seek(toOffset: UInt64(offset))
                    while sent < want, !Task.isCancelled {
                        let chunkLength = SparseMediaCache
                            .feedChunkLength(remaining: want - sent)
                        let chunk = try handle.read(
                            upToCount: Int(chunkLength))
                        guard let chunk,
                              Int64(chunk.count) == chunkLength
                        else { readFailed = true; break }
                        cache.noteHit(bytes: chunkLength)
                        await send(chunk)
                        sent += chunkLength
                    }
                } catch {
                    readFailed = true
                }
                try? handle.close()
                if Task.isCancelled {
                    return await finishConnection(reusable: false)
                }
                if !readFailed, sent == want {
                    position += want
                    continue
                }
                cache.noteBlockMissing(key: key, index: index)
                if sent > 0 {
                    return await finishConnection(reusable: false)
                }
                // 首片未发：落到下面未命中现拉补齐。
            }
            // 未命中：块级单飞拉取。首拉者与同块等待者
            // 都边收边喂（等待者先回放已收前缀），不重复
            // 拉上游、不互相断流。收满整块落盘，未满存部分块续拉。
            cache.noteDemandMiss(key: key, index: index, total: total)
            await cache.waitExplorationMissForPreload(
                key: key, index: index, total: total)
            var sentUpTo = offset
            let (outcome, streamed) = await cache.fetchBlock(
                key: key, index: index, expected: blockExpected,
                upstream: upstream, headers: headers) { chunk, chunkStart in
                // chunk 带块内偏移：只转发落在
                // [offset, offset+want) 的部分，发送完成
                // 信号做背压，防内存堆积。
                let from = max(offset - chunkStart, 0)
                let to = min(offset + want - chunkStart,
                             Int64(chunk.count))
                guard to > from else { return }
                sentUpTo = max(sentUpTo, chunkStart + to)
                // 整 chunk 落在所需区间内零拷贝直发。
                if from == 0, to == Int64(chunk.count) {
                    self.sendBlocking(chunk)
                } else {
                    self.sendBlocking(chunk.subdata(
                        in: Int(from)..<Int(to)))
                }
            }
            if Task.isCancelled || outcome.cancelled {
                // 引擎已断开/切集：静默收尾，不记失败刷屏。
                return await finishConnection(reusable: false)
            }
            guard Int64(outcome.data.count) == blockExpected else {
                // 失败定性面包屑（不带地址）：块号/状态码/
                // 错误码区分上游拒绝、Range 不支持与断流，
                // 备机 No response/正式 load 秒失败靠它定位。
                if let suppressed = cache.shouldLogBlockFailure() {
                    cache.log("缓存代理上游块失败 块\(index) "
                        + "status=\(outcome.http?.statusCode ?? 0) "
                        + "error=\(outcome.errorCode.map(String.init) ?? "无") "
                        + "已收\(outcome.data.count)/\(blockExpected)字节"
                        + (suppressed > 0
                            ? "（节流抑制\(suppressed)条/熔断拦截）" : ""))
                }
                // 已发头后上游真失败（已重试 1 次）：断流
                // 明示，引擎走换线/重解析；不写半块、不拼
                // 数据。诊断只在汇总计数，不逐块刷屏。
                return await finishConnection(reusable: false)
            }
            if !streamed || sentUpTo < offset + want {
                // 重试补齐/未边收边喂：从整块数据补发
                // 尚未喂出的部分（sentUpTo 为已喂连续终点）。
                let from = min(streamed ? sentUpTo : offset,
                               offset + want)
                var resendFrom = from
                while resendFrom < offset + want {
                    let chunkLength = SparseMediaCache
                        .feedChunkLength(
                            remaining: offset + want - resendFrom)
                    await send(outcome.data.subdata(
                        in: Int(resendFrom)..<Int(resendFrom + chunkLength)))
                    resendFrom += chunkLength
                }
            }
            cache.noteMiss(bytes: want)
            position += want
        }
        if Task.isCancelled {
            return await finishConnection(reusable: false)
        }
        return await finishConnection(reusable: keepAlive)
    }

    private func send(_ data: Data) async {
        await withCheckedContinuation { continuation in
            connection.send(content: data,
                            completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }

    private func sendBlocking(_ data: Data) {
        let semaphore = DispatchSemaphore(value: 0)
        connection.send(content: data,
                        completion: .contentProcessed { _ in
            semaphore.signal()
        })
        // 背压等待上限 30s：引擎不读（暂停/断开）不无限堵
        // fetcher 队列，超时继续收块落盘（预拉效果）。
        _ = semaphore.wait(timeout: .now() + 30)
    }

    /// reusable 时不发 finalMessage、不关连接，交回
    /// 代理在同一连接收下一条请求；否则半关+取消。
    private func finishConnection(reusable: Bool) async -> Bool {
        if reusable { return true }
        await withCheckedContinuation { continuation in
            connection.send(content: nil,
                            contentContext: .finalMessage,
                            isComplete: true,
                            completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
        connection.cancel()
        return false
    }

    private static func head(status: Int, contentType: String,
                             length: Int64,
                             range: (Int64, Int64)?,
                             total: Int64,
                             keepAlive: Bool) -> Data {
        var text = "HTTP/1.1 \(status) "
            + "\(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
        text += "Content-Type: \(contentType)\r\n"
        text += "Content-Length: \(length)\r\n"
        if let range {
            text += "Content-Range: bytes \(range.0)-\(range.1)/\(total)\r\n"
        }
        text += "Accept-Ranges: bytes\r\nConnection: "
            + (keepAlive ? "keep-alive" : "close") + "\r\n\r\n"
        return Data(text.utf8)
    }
}
