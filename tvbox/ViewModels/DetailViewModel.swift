import Foundation
import SwiftUI

struct PlaybackQualityOption: Identifiable, Hashable {
    /// “自动”选项固定标识。
    static let autoIdentifier = "auto"
    /// 选项唯一标识（这里直接使用播放地址或固定 auto id）。
    let id: String
    /// UI 展示名（如 1080p / 720p / 自动）。
    let name: String
    /// 对应播放地址。
    let url: String
    
    var isAuto: Bool {
        id == Self.autoIdentifier
    }
    
    static func auto(url: String) -> PlaybackQualityOption {
        PlaybackQualityOption(id: autoIdentifier, name: "自动", url: url)
    }
}

/// 详情页 ViewModel
@MainActor
class DetailViewModel: ObservableObject {
    /// 详情信息主体。
    @Published var vodInfo: VodInfo?
    /// 加载状态。
    @Published var isLoading = false
    /// 错误提示。
    @Published var errorMessage: String?
    @Published var playbackNotice: SpiderPlaybackNotice?
    /// M3U8 净化提示（已移除广告条数，详情页 Toast）。
    @Published var purifyNotice: String?
    /// 播放诊断（失败阶段+打码域名，截图定位用，不含完整地址）。
    @Published var playbackDiagnostic: String = ""
    /// 播放地址解析失败计数（自动换线触发信号）。
    @Published var playbackResolveFailedCount = 0
    /// 预载百分比走独立模型 PreloadProgressModel.shared
    /// （网速前显示、100% 绿色，取代「下一集已就绪」
    /// toast，用户 2026-12-18 对齐 Rex）；不挂本 VM 的
    /// @Published，避免进度更新让 DetailView 整页重算。
    /// 本集自动换线已试线路（每线只试一次防循环；
    /// 切集/手动换线/重新起播时重置）。
    private var autoSwitchTriedFlags: Set<String> = []
    /// 当前选中线路。
    @Published var selectedFlag: String = ""
    /// 当前选中剧集索引。
    @Published var selectedEpisodeIndex: Int = 0
    /// 是否处于播放态。
    @Published var isPlaying = false
    /// 当前实际播放地址（可能是原始地址，也可能是清晰度切换后的子流地址）。
    /// 切集解析期间保留上一集地址不置空：播放器不卸载、
    /// 尾帧保留，禁止黑屏解析占位闪现（用户 2026-12-14
    /// 自动切集黑屏花瓣「正在解析播放地址」约 3 秒）。
    /// 新地址发布时整体替换，播放器 onChange 接管/正式 load。
    @Published var playUrl: String?
    /// 同地址强制重载信号：同地址经缓存重试时 playUrl
    /// 字符串不变，SwiftUI 不会重载播放器，靠递增此
    /// token 通知宿主重建引擎 load（缓存块原地复用，
    /// 不重新解析）。新地址发布不递增（url 变化自带重载）。
    @Published var playReloadToken = 0
    /// 新集地址解析中（预载未命中等待在途/正式解析/净化代理）。
    /// 宿主据此在尾帧上叠加宽限后花瓣，不挂全屏占位。
    /// didSet 同步互斥门：解析期抑制播放器缓冲花瓣，
    /// 同一时刻只留一个花瓣（用户 2026-12-18 双花瓣）。
    @Published var isResolvingPlayback = false {
        didSet {
            PlaybackPetalGate.shared.resolveActive = isResolvingPlayback
        }
    }
    /// 本轮解析起点（宽限/诊断时长口径）。
    private(set) var resolveStartedAt: Date?
    /// TMDB 刮削名（详情页回填）：片头标记可能按此名保存，
    /// 备机按片头点预 load 时与资源名/清洗名一并试。
    var tmdbTitleForSkipMarks: String = ""
    /// TheOtherDB 身份按集下标登记（详情页回填当前集
    /// +下一集）：备机/预载取社区片头尾作起播点与
    /// 串行拉取锚点，与正式起播同身份同标记。
    var theOtherDBIdentitiesByIndex:
        [Int: TheOtherDBIdentity] = [:]

    /// 解析开始：记起点。预载命中同步消费时随即结束，
    /// 占位不显示（诊断记时长）。
    private func beginResolveTracking(reason: String) {
        isResolvingPlayback = true
        resolveStartedAt = Date()
        _ = reason
    }

    /// 解析结束（新地址发布/命中消费/失败）：诊断记
    /// 解析耗时与占位是否越过宽限显示。
    private func endResolveTracking(outcome: String) {
        guard isResolvingPlayback else { return }
        isResolvingPlayback = false
        let elapsed = resolveStartedAt.map {
            Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        resolveStartedAt = nil
        AppDiagnosticStore.shared.appendPreloadNote(
            "解析占位 \(outcome) 解析耗时\(elapsed)ms "
            + (elapsed > 1200 ? "越宽限尾帧叠加花瓣" : "宽限内未显示"))
    }
    /// Spider playerContent 返回的播放请求头，供播放器适配层使用。
    @Published var playbackHeaders: [String: String] = [:]
    @Published var sourceSubtitles: [SourceSubtitle] = []
    /// 当前集 playerContent artwork（当前歌封面）；无则 nil
    /// 回退详情海报。切集解析开始即清，防上一首残留。
    @Published var playbackArtworkURL: URL? = nil
    /// 续播起始位置（秒）。
    @Published var resumeSeconds: Double = 0
    /// 当前可选清晰度列表。
    @Published var qualityOptions: [PlaybackQualityOption] = []
    /// 当前选中的清晰度 id。
    @Published var selectedQualityId: String = PlaybackQualityOption.autoIdentifier
    /// 播放器高频回调进度，不直接绑定 UI，避免高频刷新引发性能问题。
    private var realtimeProgressSeconds: Double = 0
    /// 最近一次播放器回报的总时长（秒）；0 表示未知。
    /// 写入历史续播状态，供详情页「继续播放」按百分比填充。
    private(set) var lastKnownDurationSeconds: Double = 0
    private var verificationContext: SourceVerificationStore.Context?
    private var playbackEvidence = PlaybackProgressEvidence()

    
    /// 数据服务与网络服务。
    private let sourceService = SourceService.shared
    private let network = NetworkManager.shared
    /// 当前清晰度列表对应的基础剧集地址。
    private var qualityBaseEpisodeURL: String = ""
    /// 清晰度解析缓存，key 为原始剧集 URL。
    private var qualityOptionCache: [String: [PlaybackQualityOption]] = [:]
    /// 清晰度解析任务，用于取消旧请求。
    private var qualityResolveTask: Task<Void, Never>?
    /// Spider 播放地址解析任务。
    private var playbackResolveTask: Task<Void, Never>?
    private var playbackResolveToken = UUID()
    /// M3U8 净化任务/令牌（切集换线取消旧净化防串地址）。
    private var purifyTask: Task<Void, Never>?
    private var purifyToken = UUID()
    /// 未净化/未代理改写的原始播放地址（同地址缓存重试/
    /// fail-open 重解析用）：失败链为同地址经缓存代理
    /// 重载一次 → 重解析新鲜地址（仍经缓存代理，复用
    /// 已落盘块）→ 自动换线。旧版 fail-open 直连跳过
    /// 净化/代理/落盘缓存，缓存条再多也用不上、观感
    /// 即「明明有缓存还要重新解析重新缓冲」（用户
    /// 2026-12-17 两次），故重试全程保留缓存代理路径。
    private var rawPlayURL: String?
    /// 当前地址是否带本地直链代理要求（百度探活全拒）：
    /// 同地址重试重新发布时原样带回，不丢代理。
    private var lastLocalProxy = false
    /// 同地址经缓存重试已试（每集每线一次）。
    private var cacheRetryTried = false
    /// fail-open 重解析已试（每集每线一次）。
    private var rawRetryTried = false
    /// 绕过自家缓存代理直连上游已试（每集每线一次）：
    /// 双层回环（自家 direct 套 spider 代理）load 秒失败
    /// 时的中间档，判代理层还是上游层故障。
    private var directRetryTried = false
    /// fail-open 新鲜地址重试进行中：publishPlayUrl 不重置
    /// cacheRetryTried/rawRetryTried，防新地址与旧不同
    /// 导致无限重试。
    private var failOpenRetryInFlight = false
    /// 起播分段计时：beginPlayback 起点与解析段耗时，
    /// publishPlayUrl 补净化/代理段写入诊断（探活耗时在
    /// 解析诊断内，load/首帧段由播放器补）。
    private var resolveElapsedMs: Int?

    /// 地址诊断文案：阶段 + 打码域名（不泄露 token/路径）。
    static func diagnostic(stage: String, urlString: String) -> String {
        let host = URL(string: urlString)?.host ?? "本地文件"
        let masked: String
        if host == "127.0.0.1" || host == "localhost" {
            masked = "本机代理"
        } else if host.count > 4 {
            masked = String(host.prefix(2)) + "***" + String(host.suffix(2))
        } else {
            masked = host
        }
        return "\(stage) · \(masked)"
    }
    /// 预载预备结果（详情预加载/预载下一集）：地址已解析+
    /// 净化+缓存代理改写，片头分片已落盘，起播直接消费。
    private struct PreparedPlayback {
        var flag: String
        var index: Int
        var episodeID: String
        var playURL: String
        var headers: [String: String]
        var subtitles: [SourceSubtitle]
        var notice: SpiderPlaybackNotice?
        var spiderQualityOptions: [SpiderPlaybackQualityOption]
        var qualityBaseURL: String
        var diagnostic: String?
        var artworkURL: URL? = nil
        var fetchedBytes: Int = 0
        /// AE prewarm 已暖（播放中下一集）：0KB
        /// 落盘也可消费，正式 load 吃暖字节。
        var prewarmed = false
        var standbyStartPosition: Double = 0
        var localProxy = false
        var preparedAt = Date()
    }
    private var preparedPlaybacks: [String: PreparedPlayback] = [:]
    /// 首段/续拉进度暂存（key 同 preparedKey）：登记
    /// 被消费判定/过期等路径删掉时进度回写不丢，
    /// 登记重建/可消费判定取 max(登记, 暂存)。
    /// 旧版回写 guard 登记存在直接丢弃，轮询永不
    /// 可消费必等满 8 秒（见 consume 0KB 分支）。
    private var pendingPreparedFetchedBytes: [String: Int] = [:]
    /// 社区标记晚到守望任务（key 同 preparedKey）：
    /// 预备时片头尾未知（预热未落仓/身份未登记）
    /// 先按文件头备，标记到齐后修正备机起播点。
    private var markerWatchTasks: [String: Task<Void, Never>] = [:]
    private var detailPreloadTask: Task<Void, Never>?
    private var detailPreloadArmedKey: String?
    private var nextPreloadTask: Task<Void, Never>?
    private var nextPreloadArmedKey: String?
    private var nextPreloadLastFailAt: Date?
    /// HLS 0KB 死预备重备预算状态（key 口径同
    /// preparedKey）：已重备次数与放弃 key，防整集
    /// 每 30 秒重新解析循环抢上游。
    private var nextPreloadZeroKBKey: String?
    private var nextPreloadZeroKBReprepares = 0
    private var nextPreloadZeroKBGaveUpKey: String?
    private var nextPreloadDeferLogAt: Date?
    /// 极速下一集预载停拉面包屑已记 key（防进度
    /// 回调每 tick 刷屏）。
    private var quarkNextPreloadSkipLoggedKey: String?
    /// 百分比 100% 判定在途 key：已预备但百分比模型被清
    /// 时可重起 watch 恢复显示，不重复起多个轮询。
    private var preloadWatchKeys: Set<String> = []
    /// 在途预备任务（key 与 preparedPlaybacks 同口径）：
    /// 点播撞上在途预载时等待复用同一解析，不取消重解析。
    private var prepareTasks: [String: Task<Bool, Never>] = [:]
    /// 最近一次预载命中消费（key+时刻）：命中后 load 失败
    /// 触发 fail-open 重解析时诊断明说二次触发来源。
    private var lastPreloadHitKey: String?
    private var lastPreloadHitAt: Date?
    /// 最近消费的预备结果：退出播放后短时再点播复用
    /// 已解析地址，不重新走网盘解析（用户 2026-12-15：
    /// 退出不到 20 秒再点播放起播 10 多秒——预备结果
    /// 消费即删、退出删缓存、详情预载不重触发，三重
    /// 从零）。地址失效由 fail-open 重解析兜底。
    private var lastConsumedPrepared: (key: String,
                                       prepared: PreparedPlayback)?
    /// 解析令牌，防止异步结果回写到过期状态。
    private var qualityResolveToken = UUID()
    
    /// 加载视频详情
    func loadDetail(video: Movie.Video, initialInfo: VodInfo? = nil) async {
        verificationContext = nil
        playbackEvidence = PlaybackProgressEvidence()
        let config = ApiConfig.shared
        if config.isLoaded, !config.configUrl.isEmpty, let source = config.getSource(key: video.sourceKey) {
            let store = SourceVerificationStore.shared
            store.register(configURL: config.configUrl, sources: config.sourceBeanList)
            verificationContext = store.context(configURL: config.configUrl, source: source)
        }
        // 详情缓存秒开：命中先上屏，后台刷新换新（见下方）。
        // initialInfo（资源列表刚验过的详情）优先于缓存。
        let cacheKey = DetailInfoCache.key(
            configURL: config.configUrl,
            sourceKey: video.sourceKey, videoID: video.id)
        let cachedInfo = initialInfo == nil
            ? DetailInfoCache.cached(key: cacheKey) : nil
        isLoading = cachedInfo == nil
        errorMessage = nil
        playbackNotice = nil
        vodInfo = nil
        // 换源重载时清掉上一源的播放态，避免旧地址串到新详情。
        cancelPreloads(clearPrepared: true)
        isPlaying = false
        isResolvingPlayback = false
        resolveStartedAt = nil
        playUrl = nil
        playbackHeaders = [:]
        sourceSubtitles = []
        playbackArtworkURL = nil
        autoSwitchTriedFlags = []
        resumeSeconds = 0
        realtimeProgressSeconds = 0
        lastKnownDurationSeconds = 0
        resetQualityState()
        defer { isLoading = false }

        if let cachedInfo {
            applyDetail(cachedInfo)
            // 后台刷新：拉到新详情无感替换（保留当前线路/集，
            // 播放中只更新缓存不换列表防串集）；失败保留缓存
            // 不报错。刷新任务不绑页面生命周期，退出再进
            // 读到的已是新缓存。
            let sourceKey = video.sourceKey
            let videoID = video.id
            Task { [weak self] in
                guard let source = ApiConfig.shared.getSource(key: sourceKey),
                      let fresh = try? await SourceService.shared.getDetail(
                          sourceBean: source, vodId: videoID),
                      !fresh.playFlags.isEmpty
                else { return }
                DetailInfoCache.store(key: cacheKey, info: fresh)
                guard let self, !self.isPlaying,
                      self.vodInfo?.id == fresh.id,
                      self.vodInfo?.sourceKey == fresh.sourceKey
                else { return }
                let flag = self.selectedFlag
                let index = self.selectedEpisodeIndex
                var info = fresh
                if info.playFlags.contains(flag) {
                    info.playFlag = flag
                    let count = info.playUrlMap[flag]?.count ?? 0
                    info.playIndex = count > 0
                        ? min(max(index, 0), count - 1) : 0
                }
                let resume = self.resumeSeconds
                self.applyDetail(info)
                // 后台刷新不吞历史续播进度。
                self.resumeSeconds = resume
                self.realtimeProgressSeconds = resume
            }
            return
        }

        do {
            let detail: VodInfo?
            if let initialInfo {
                detail = initialInfo
            } else {
                guard let source = ApiConfig.shared.getSource(key: video.sourceKey) else {
                    errorMessage = "该来源已移除，请重新搜索并选择其他资源"
                    return
                }
                detail = try await sourceService.getDetail(sourceBean: source, vodId: video.id)
            }
            guard !Task.isCancelled else { return }
            if let info = detail {
                // 空集详情不入缓存：聚合站 detail 偶发
                // 回空（上游抖动/凭据未就绪），缓存住后
                // 再点恒无内容、后台刷新又只认有集结果。
                if !info.playFlags.isEmpty {
                    DetailInfoCache.store(key: cacheKey, info: info)
                }
                applyDetail(info)
                if info.currentEpisode == nil {
                    errorMessage = "该资源未返回剧集，请返回资源列表重试或选择其他来源"
                }
            } else {
                errorMessage = "未找到资源详情，请返回资源列表选择其他来源"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        
    }
    
    /// 详情上屏（缓存/新拉共用）：线路/集取 info 自带值，
    /// 历史续播由页面随后 applyPlaybackState 覆盖。
    private func applyDetail(_ info: VodInfo) {
        vodInfo = info
        selectedFlag = info.playFlag
        selectedEpisodeIndex = info.playIndex
        resumeSeconds = 0
        realtimeProgressSeconds = 0
        if let episode = info.currentEpisode {
            updateQualityOptions(for: episode.url, resetSelection: true)
        } else {
            resetQualityState()
        }
    }

    /// 选择线路（手动换线重置自动换线已试集；
    /// 自动换线走 autoSwitchLine 保留进度）。
    func selectFlag(_ flag: String, resumeSeconds newResume: Double = 0,
                    isAutoSwitch: Bool = false) {
        guard selectedFlag != flag else { return }
        CrashLogStore.breadcrumb(
            "换线 \(selectedFlag)->\(flag) 集数\(vodInfo?.playUrlMap[flag]?.count ?? 0) 播放中\(isPlaying)")
        let currentIndex = selectedEpisodeIndex
        if !isAutoSwitch {
            autoSwitchTriedFlags = []
        }
        // 换线（含自动换线）新线自带一轮缓存重试/重解析。
        cacheRetryTried = false
        rawRetryTried = false
        directRetryTried = false

        selectedFlag = flag
        vodInfo?.playFlag = flag
        resumeSeconds = max(newResume, 0)
        realtimeProgressSeconds = max(newResume, 0)
        
        let episodes = vodInfo?.playUrlMap[flag] ?? []
        guard !episodes.isEmpty else {
            selectedEpisodeIndex = 0
            vodInfo?.playIndex = 0
            resetQualityState()
            return
        }
        
        let targetIndex = min(max(currentIndex, 0), episodes.count - 1)
        selectedEpisodeIndex = targetIndex
        vodInfo?.playIndex = targetIndex
        let episodeURL = episodes[targetIndex].url
        updateQualityOptions(for: episodeURL, resetSelection: true)
        
        // 播放中切线路时，立即切换到新线路对应剧集
        if isPlaying {
            beginPlayback(episodeID: episodeURL, flag: flag,
                          reason: isAutoSwitch ? "自动换线" : "手动切线")
        }
    }
    
    /// 选择剧集并播放（手动选集/自动切集/上一集/下一集
    /// 共用）：切走后自动删上一集影视缓存，预载下一集的
    /// 缓存保留；切回上一集重新解析、重新缓存。
    func selectEpisode(index: Int) {
        // 选集抽屉/自动切集下标可能过期（换线集数变少）：
        // 越界直接忽略并记面包屑，不带病切集闪退。
        guard currentEpisodes.indices.contains(index) else {
            CrashLogStore.breadcrumb(
                "切集忽略 越界下标\(index) 集数\(currentEpisodes.count)")
            return
        }
        guard selectedEpisodeIndex != index || !isPlaying else { return }
        CrashLogStore.breadcrumb(
            "切集开始 \(selectedEpisodeIndex + 1)->\(index + 1) 线路\(selectedFlag) 播放中\(isPlaying)")
        // 切集前捕获上一集身份（当前清晰度档+自动档），
        // 起播新集后再删，避免引擎仍在读旧集缓存。
        let previousIndex = selectedEpisodeIndex
        let previousFlag = selectedFlag
        let previousIdentities: [String] =
            (isPlaying && index != previousIndex)
            ? [currentCacheIdentity,
               cacheIdentity(
                   flag: previousFlag, index: previousIndex,
                   episodeID: vodInfo?.currentEpisode?.url ?? "")]
            : []
        autoSwitchTriedFlags = []
        cacheRetryTried = false
        rawRetryTried = false
        directRetryTried = false
        selectedEpisodeIndex = index
        vodInfo?.playIndex = index
        resumeSeconds = 0
        realtimeProgressSeconds = 0
        lastKnownDurationSeconds = 0
        
        if let episode = vodInfo?.currentEpisode {
            // 仅当剧集 URL 变化时重置清晰度选择。
            let shouldResetQuality = qualityBaseEpisodeURL != episode.url
            updateQualityOptions(for: episode.url, resetSelection: shouldResetQuality)
            isPlaying = true
            beginPlayback(episodeID: episode.url, flag: selectedFlag,
                          reason: "选集/切集")
            CrashLogStore.breadcrumb(
                "切集起播已发起 第\(index + 1)集")
        }
        if !previousIdentities.isEmpty {
            // 上一集预备结果一并失效：切回时重新解析缓存，
            // 不消费指向已删缓存的旧预载地址。下一集预载
            // （不同集序号）不受影响。
            let prefix = "\(previousFlag)|\(previousIndex)|"
            for key in preparedPlaybacks.keys
            where key.hasPrefix(prefix) {
                preparedPlaybacks.removeValue(forKey: key)
            }
            for key in prepareTasks.keys where key.hasPrefix(prefix) {
                prepareTasks[key]?.cancel()
                prepareTasks.removeValue(forKey: key)
            }
            var seen = Set<String>()
            for identity in previousIdentities
            where seen.insert(identity).inserted
                && identity != currentCacheIdentity {
                // 删上集耗时/释放面包屑（只加日志）：
                // 自动切集闪退无栈，先看删集是否同步
                // 阻塞切集链/释放量异常。
                let deleteStartedAt = Date()
                let bytesBefore = SparseMediaCache.shared
                    .totalCachedBytes()
                SparseMediaCache.shared.deleteEpisode(
                    identity: identity,
                    reason: "切集删上一集 第\(previousIndex + 1)集")
                let bytesAfter = SparseMediaCache.shared
                    .totalCachedBytes()
                CrashLogStore.breadcrumb(
                    "删上一集缓存 第\(previousIndex + 1)集->第\(index + 1)集 耗时\(Int(Date().timeIntervalSince(deleteStartedAt) * 1000))ms 释放\(max(bytesBefore - bytesAfter, 0) / 1024 / 1024)MB 现有\(bytesAfter / 1024 / 1024)MB")
            }
        }
    }
    
    /// 应用历史续播状态：恢复线路/集/进度。
    /// 默认不自动播放（对齐 Android：进详情停在 Hero，点「继续播放」才播）；
    /// `autoPlay` 为 true 时恢复后立即起播。
    func applyPlaybackState(_ state: VodPlaybackState, autoPlay: Bool = false) {
        guard let info = vodInfo, !info.playFlags.isEmpty else { return }
        
        let fallbackFlag = info.playFlag.isEmpty ? info.playFlags[0] : info.playFlag
        let targetFlag = info.playFlags.contains(state.flag) ? state.flag : fallbackFlag
        
        selectedFlag = targetFlag
        vodInfo?.playFlag = targetFlag
        
        let episodes = vodInfo?.playUrlMap[targetFlag] ?? []
        guard !episodes.isEmpty else { return }
        
        let targetIndex = min(max(state.episodeIndex, 0), episodes.count - 1)
        selectedEpisodeIndex = targetIndex
        vodInfo?.playIndex = targetIndex
        
        let progress = max(0, state.progressSeconds)
        resumeSeconds = progress
        realtimeProgressSeconds = progress
        if let duration = state.durationSeconds, duration > 0 {
            lastKnownDurationSeconds = duration
        }
        let episodeURL = episodes[targetIndex].url
        updateQualityOptions(for: episodeURL, resetSelection: true)
        if autoPlay {
            isPlaying = true
            beginPlayback(episodeID: episodeURL, flag: targetFlag,
                          reason: "续播自动起播")
        }
    }

    /// 播放当前线路/集（历史恢复的集或第 1 集），保留续播进度不清零。
    /// 已在播放会话中时不重复起播，返回是否已有可播剧集。
    @discardableResult
    func playCurrent() -> Bool {
        guard let episode = vodInfo?.currentEpisode else { return false }
        guard !isPlaying else { return true }
        autoSwitchTriedFlags = []
        cacheRetryTried = false
        rawRetryTried = false
        directRetryTried = false
        isPlaying = true
        beginPlayback(episodeID: episode.url, flag: selectedFlag,
                      reason: "点播当前集")
        return true
    }
    
    /// 退出全屏播放：停在详情页不再小窗续播（用户 2026-12-12
    /// 本集落盘缓存身份：源+片+线路+集+集地址+清晰度，
    /// 地址过期重解析后同集复用已缓存块（校验总长/ETag
    /// 防串片，见 SparseMediaCache.validate）。
    var currentCacheIdentity: String {
        "\(vodInfo?.sourceKey ?? "")|\(vodInfo?.id ?? "")"
            + "|\(selectedFlag)|\(selectedEpisodeIndex)"
            + "|\(vodInfo?.currentEpisode?.url ?? "")"
            + "|\(selectedQualityId)"
    }

    private func cacheIdentity(flag: String, index: Int,
                               episodeID: String) -> String {
        "\(vodInfo?.sourceKey ?? "")|\(vodInfo?.id ?? "")"
            + "|\(flag)|\(index)|\(episodeID)"
            + "|\(PlaybackQualityOption.autoIdentifier)"
    }

    /// 退出播放器删除全部影视资源缓存（开关开时返回
    /// 退出调用；播放界面切后台不算退出、不调用）。
    /// TMDB/弹幕/图片/详情缓存保留。预备结果一并失效，
    /// 防再点播消费指向已删缓存的旧预载地址。
    func deleteAllMediaCacheOnExit() {
        guard AppSettings.prebufferClearOnClose else { return }
        cancelPreloads(clearPrepared: true)
        SparseMediaCache.shared.clearAll(reason: "返回退出播放器")
    }

    /// 发布地址到播放器：与当前地址相同（同地址缓存重试
    /// 改写回退原址/预备结果同址再消费）时递增重载
    /// token 强制引擎重 load，否则字符串不变播放器
    /// 不动、失败态无人再触发下一级重试而卡死。
    private func assignPlayUrl(_ url: String) {
        if playUrl == url {
            playReloadToken += 1
        }
        playUrl = url
    }

    /// 发布播放地址：m3u8 且去广告开时先净化（短超时，
    /// 失败回退原地址），其余直连零开销。净化期间 playUrl
    /// 保持 nil 全屏占位，净化每跳 1.5 秒封顶不阻塞更久。
    /// fail-open 重解析的新鲜地址也走本路径：净化/缓存
    /// 代理全保留，同集 cacheIdentity 不变，已落盘块
    /// 经总长/ETag 校验后复用，不再直连弃缓存。
    /// 当前源是否采集（CMS，type≠3）。
    private var isCollectionSource: Bool {
        guard let key = vodInfo?.sourceKey,
              let source = ApiConfig.shared.getSource(key: key)
        else { return false }
        return source.type != 3
    }

    /// 地址头后缀剥离+默认 okhttp UA：正式发布与
    /// 预载预备共用。@后缀全源解析；采集站或
    /// HLS 线（蜘蛛采集线同）无 UA 补 okhttp，
    /// 已有 UA 不覆盖；网盘直链不动。
    private func applyingHeaderSuffix(
        url: String, headers: [String: String],
        collection: Bool
    ) -> (url: String, headers: [String: String]) {
        PrebufferCacheService.playbackHeaders(
            url: url, headers: headers, collection: collection)
    }

    /// 正式解析地址登记为最近消费预备：退出几分钟
    /// 再点播免重解析（旧版只登记预载命中消费，
    /// 正式起播退出后无预备、详情预载再解析一轮，
    /// 续播等很久）。fetchedBytes 置 1 表已真实起播，
    /// 地址失效由 fail-open 兜底。
    private func recordFormalPrepared(finalURL: String,
                                      rawURL: String) {
        guard let episode = vodInfo?.currentEpisode else { return }
        let key = preparedKey(flag: selectedFlag,
                              index: selectedEpisodeIndex,
                              episodeID: episode.url)
        lastConsumedPrepared = (key, PreparedPlayback(
            flag: selectedFlag, index: selectedEpisodeIndex,
            episodeID: episode.url, playURL: finalURL,
            headers: playbackHeaders, subtitles: sourceSubtitles,
            notice: playbackNotice, spiderQualityOptions: [],
            qualityBaseURL: rawURL, diagnostic: nil,
            artworkURL: playbackArtworkURL, fetchedBytes: 1,
            prewarmed: true,
            standbyStartPosition: max(resumeSeconds,
                                      currentPlaybackSeconds()),
            localProxy: lastLocalProxy))
    }

    private func publishPlayUrl(_ url: String,
                                localProxy: Bool = false,
                                diagnostic: String? = nil,
                                bypassCacheProxy: Bool = false) {
        // 头后缀剥离须在一切发布前：rawPlayURL 存剥后
        // 地址，失败链重试不再带垃圾尾巴。
        let applied = applyingHeaderSuffix(
            url: url, headers: playbackHeaders,
            collection: isCollectionSource)
        let url = applied.url
        playbackHeaders = applied.headers
        if let diagnostic {
            AppDiagnosticStore.shared.resolveNote = diagnostic
        }
        if rawPlayURL != url, !failOpenRetryInFlight {
            cacheRetryTried = false
            rawRetryTried = false
            directRetryTried = false
        }
        failOpenRetryInFlight = false
        rawPlayURL = url
        lastLocalProxy = localProxy
        purifyTask?.cancel()
        let token = UUID()
        purifyToken = token
        // 夸克极速实验首拉直交 AE（见
        // shouldDirectHandoffQuarkHLS）：对齐头经
        // 自家代理仍 seg400（2026-12-24 22:02），
        // 新鲜地址不经代理/净化，AE 单拉判别
        // 代理拉取口径。2026-12-21 代理落盘定版
        // 实验期暂停，判读后定永久口径。
        // 绕代理直连档必须真绕：旧版 bypass 只挡直链代理，
        // HLS 仍净化+套缓存代理，采集线代理层失败时
        // 直连档与上一档同路必再失败。
        // 线路名判极速（地址形态不可靠，07:20 诊断
        // 门未触发）：判定后登记原址，播放器层按址
        // 查表开 nativeRemoteHLS/停预缓存。
        let quarkFast = PrebufferCacheService
            .isQuarkFastLine(
                url, flag: selectedFlag)
        if quarkFast {
            PrebufferCacheService
                .markQuarkFastURL(url)
        }
        // 极速旧链：强制自家 playlist 代理（不依赖
        // 预缓冲开关/地址后缀），净化关；绕代理
        // 直连档仍真绕（失败链中间档）。
        let needsPurify = !bypassCacheProxy && !quarkFast
            && M3u8Purifier.shouldPurify(url, flag: selectedFlag)
        let needsProxy = !bypassCacheProxy
            && (quarkFast
                || ((AppSettings.prebufferToFile
                    || PrebufferCacheService
                        .isQuarkSignedHLS(url))
                    && PrebufferCacheService.isHLS(url)))
        // 百度探活全拒的本地直链代理不可跳过：直连已被
        // 探活+真机双证被拒，跳过等于必失败。
        let needsDirectProxy = !bypassCacheProxy && !quarkFast
            && localProxy
            && !PrebufferCacheService.isHLS(url)
        // 全资源落盘：预缓冲开时直链/网盘/远程直链统一走
        // 本机代理稀疏落盘缓存。
        let needsDirectCache = !bypassCacheProxy && !quarkFast
            && AppSettings.prebufferToFile
            && !PrebufferCacheService.isHLS(url)
            && PrebufferCacheService.validatedHTTPURL(url) != nil
            && !PrebufferCacheService.isOwnProxyURL(url)
        let cacheIdentity = currentCacheIdentity
        guard needsPurify || needsProxy || needsDirectProxy
            || needsDirectCache else {
            playbackDiagnostic = Self.diagnostic(
                stage: "直连", urlString: url)
            AppDiagnosticStore.shared.startupTimingNote =
                "解析\(resolveElapsedMs.map { "\($0)ms" } ?? "—")"
                + " · 净化/代理0ms（直连）"
            if quarkFast {
                AppDiagnosticStore.shared.appendPreloadNote(
                    "极速旧链恢复 代理未套上回退原址 "
                    + "AE摄取native关")
            }
            AppDiagnosticStore.shared.appendCacheNote(
                "地址发布 直连"
                + " 绕代理\(bypassCacheProxy)"
                + " 预缓冲\(AppSettings.prebufferToFile)"
                + " 本地代理要求\(localProxy)"
                + " HLS\(PrebufferCacheService.isHLS(url))"
                + " 头名=\(PrebufferCacheService.headerNamesNote(playbackHeaders))"
                + " 地址\(AppDiagnosticStore.maskedURL(url))")
            recordFormalPrepared(finalURL: url, rawURL: url)
            assignPlayUrl(url)
            endResolveTracking(outcome: "地址发布")
            return
        }
        // 净化/代理改写期间保留上一集尾帧，不置空卸载播放器。
        let headers = playbackHeaders
        let flag = selectedFlag
        let rewriteStartedAt = Date()
        let resolveMs = resolveElapsedMs
        purifyTask = Task { [weak self] in
            var finalURL = url
            if needsPurify {
                let result = await M3u8Purifier.purify(
                    urlString: url, headers: headers)
                if result.removed > 0 {
                    await MainActor.run {
                        self?.purifyNotice = "已移除视频广告 \(result.removed) 条"
                    }
                }
                finalURL = result.url
            }
            // 预缓冲落盘：仅预缓冲开关开时才改走本地缓存代理
            //（旧版净化开/预缓冲关时也强行代理，开关形同虚设）。
            // 净化产物是本地 playlist 文件，同样改写分片进代理
            // 落盘，净化与预缓冲同时生效。代理起不来回退原地址。
            if needsProxy,
               PrebufferCacheService.isHLS(finalURL) || quarkFast,
               let proxied = await PrebufferCacheService.shared
                   .proxiedPlaylistURL(for: finalURL, headers: headers,
                                       force: quarkFast,
                                       forceHLS: quarkFast,
                                       cacheIdentity: cacheIdentity) {
                finalURL = proxied
                if quarkFast {
                    PrebufferCacheService
                        .markQuarkFastURL(finalURL)
                    await MainActor.run {
                        AppDiagnosticStore.shared
                            .appendPreloadNote(
                                "极速旧链恢复 自家代理原头单拉 "
                                + "playlist只拉一次会话共享 "
                                + "native关 探针2MiB/2s 真单拉预缓存停拉")
                    }
                }
            } else if needsProxy, finalURL.hasPrefix("file://"),
                      let proxied = await PrebufferCacheService.shared
                          .proxiedLocalPlaylistURL(
                            fileURLString: finalURL, headers: headers,
                            cacheIdentity: cacheIdentity) {
                finalURL = proxied
            }
            var directProxied = false
            if needsDirectProxy || needsDirectCache,
               !PrebufferCacheService.isHLS(finalURL) {
                if let proxied = await PrebufferCacheService.shared
                    .proxiedDirectURL(
                        for: finalURL, headers: headers,
                        cacheIdentity: needsDirectCache
                            ? cacheIdentity : nil) {
                    finalURL = proxied
                    directProxied = true
                }
                let proxyNote = directProxied
                    ? "｜本地代理转发已启用（127.0.0.1）"
                    : "｜本地代理启动失败，回退直连"
                await MainActor.run {
                    AppDiagnosticStore.shared.resolveNote += proxyNote
                }
            }
            _ = flag
            guard let self, !Task.isCancelled,
                  self.purifyToken == token else { return }
            let stage = directProxied
                ? (needsDirectCache ? "落盘缓存代理" : "本地直链代理")
                : (finalURL.contains("127.0.0.1")
                ? "预缓冲代理"
                : (finalURL.contains("://localhost") ? "引擎代理"
                   : (finalURL.hasPrefix("file://") ? "净化" : "直连")))
            self.playbackDiagnostic = Self.diagnostic(
                stage: stage, urlString: finalURL)
            AppDiagnosticStore.shared.startupTimingNote =
                "解析\(resolveMs.map { "\($0)ms" } ?? "—")"
                + " · 净化/代理\(Int(Date().timeIntervalSince(rewriteStartedAt) * 1000))ms（\(stage)）"
            AppDiagnosticStore.shared.appendCacheNote(
                "地址发布 \(stage)"
                + " k\(SparseMediaCache.cacheKey(fromProxyURL: finalURL) != nil)"
                + " 地址\(AppDiagnosticStore.maskedURL(finalURL))")
            self.recordFormalPrepared(finalURL: finalURL,
                                      rawURL: url)
            self.assignPlayUrl(finalURL)
            self.endResolveTracking(outcome: "地址发布")
            PrebufferCacheService.shared.evictIfNeeded()
        }
    }

    /// 停止播放（返回详情停播，播放只有全屏）。保留选集/线路/
    /// 续播进度，playUrl 保留供「继续播放」文案与进度填充；
    /// 再点播放走 playCurrent 重新解析地址（旧地址可能已过期）。
    func stopPlayback() {
        commitPlaybackProgressSnapshot()
        // 保留已预备结果：退回详情再点播/重进详情直接复用
        // （10 分钟过期守卫在消费侧），不重复触发预载解析。
        cancelPreloads(clearPrepared: false)
        purifyTask?.cancel()
        purifyToken = UUID()
        playbackResolveTask?.cancel()
        playbackResolveTask = nil
        playbackResolveToken = UUID()
        endResolveTracking(outcome: "停止播放取消")
        isPlaying = false
    }

    /// 同地址经缓存重试一次（失败链第一级）：不重新解析，
    /// 当前地址已是自家缓存代理则同址强制重载（已落盘
    /// 块本地应答，未缓存段才回源同地址）；当前是直连
    /// 且预缓冲开则把原始地址重新发布经缓存代理改写
    /// （同集 cacheIdentity 复用已落盘块）。无缓存路径
    /// （预缓冲关直连/本地文件）返回 false 直接进重解析。
    /// 地址真失效（签名过期）时本级再失败，由下一级
    /// 重解析新鲜地址兜底，不循环（每集每线只试一次）。
    private func retrySameAddressViaCache(progress: Double) -> Bool {
        guard !cacheRetryTried, !isResolvingPlayback,
              let current = playUrl, !current.isEmpty else {
            return false
        }
        if PrebufferCacheService.isOwnProxyURL(current) {
            cacheRetryTried = true
            resumeSeconds = progress
            realtimeProgressSeconds = progress
            isPlaying = true
            playbackDiagnostic = Self.diagnostic(
                stage: "缓存重试", urlString: current)
            AppDiagnosticStore.shared.appendPreloadNote(
                "同地址缓存重试 第\(selectedEpisodeIndex + 1)集 "
                + "经缓存代理同址重载不重解析 保进度\(Int(progress))s")
            playReloadToken += 1
            return true
        }
        guard AppSettings.prebufferToFile,
              let raw = rawPlayURL, !raw.isEmpty,
              PrebufferCacheService.isHLS(raw)
                || (PrebufferCacheService.validatedHTTPURL(raw) != nil
                    && !PrebufferCacheService.isOwnProxyURL(raw))
        else { return false }
        cacheRetryTried = true
        resumeSeconds = progress
        realtimeProgressSeconds = progress
        isPlaying = true
        AppDiagnosticStore.shared.appendPreloadNote(
            "同地址缓存重试 第\(selectedEpisodeIndex + 1)集 "
            + "直连改经缓存代理不重解析 保进度\(Int(progress))s")
        // 重新发布走净化/缓存代理改写；改写回退原址时
        // assignPlayUrl 递增重载 token，不卡失败态。
        publishPlayUrl(raw, localProxy: lastLocalProxy)
        return true
    }

    /// 自动换线（常开无开关，对齐 YMBox）：失败链依次为
    /// 同地址经缓存重试 → fail-open 重解析新鲜地址（保留
    /// 缓存代理路径）→ 按线路展示顺序换下一条未试线路，
    /// 全程同集保留进度；全部试完返回 false 显错误态。
    /// 每集每轮各线只试一次，不回绕。
    /// `allowSameAddressRetry`：解析失败触发时 playUrl 可能
    /// 是上一集尾帧地址，禁止同地址重试误重载旧集，
    /// 调用方传 false 直接进重解析/换线。
    @discardableResult
    func autoSwitchLine(allowSameAddressRetry: Bool = true) -> Bool {
        guard isPlaying || playUrl != nil || playbackResolveFailedCount > 0,
              let info = vodInfo else { return false }
        // 备机已消费/失败的地址正式不复用：同址与
        // 绕代理都是同一一次性上游，必再 404 空转
        // （用户须重试点播即此），直接进重解析
        // 新鲜地址（蜘蛛）/换线（采集）。
        if let current = playUrl,
           AetherPlayerSessionController.standbyFailed(for: current) {
            cacheRetryTried = true
            directRetryTried = true
            AppDiagnosticStore.shared.appendPreloadNote(
                "备机失败地址不复用 跳同址/绕代理 直接重解析或换线")
        }
        // 采集（CMS）失败链瘦身（ReelFlow 口径）：无解析
        // 环节，同址重试/绕代理/重解析拿回同一坏地址纯
        // 空转（诊断独家2 转一圈仍 Cannot Open），直接
        // 换线。猫源保留完整失败链。
        let collection = isCollectionSource
        // 夸克极速失败时同址/绕代理/重解析都是同一
        // 上游签名口径：代理 seg400（22:02 #01）、
        // 直交实验失败、mp3 形态 Cannot Open
        // （22:02 #02，参考壳同败）逐档空转数十秒
        // 才轮到换线。极速线一律跳三档直切下一线
        // （通用顺序，可能是原画，不必先试兄弟
        // 极速再空转一轮）。
        let quarkFastLine = !collection
            && (selectedFlag.contains("极速")
                || (rawPlayURL.map {
                    PrebufferCacheService.isQuarkSignedHLS($0)
                } ?? false))
        if quarkFastLine {
            cacheRetryTried = true
            directRetryTried = true
            rawRetryTried = true
            AppDiagnosticStore.shared.appendPreloadNote(
                "极速失败 跳同址/绕代理/重解析 直切下一线")
        }
        if !collection, allowSameAddressRetry,
           retrySameAddressViaCache(
               progress: max(currentPlaybackSeconds(), 0)) {
            return true
        }
        // 中间档：绕过自家缓存代理、直连上游（spider
        // 回环代理/远程直链）一次。双层回环任一层对
        // Range/连接处理异常时本档可播；本档也失败则
        // 定性上游地址/线路问题，进重解析/换线。
        if !collection, !directRetryTried, let raw = rawPlayURL, !raw.isEmpty,
           let current = playUrl,
           PrebufferCacheService.isOwnProxyURL(current),
           !PrebufferCacheService.isOwnProxyURL(raw) {
            directRetryTried = true
            let progress = max(currentPlaybackSeconds(), 0)
            resumeSeconds = progress
            realtimeProgressSeconds = progress
            isPlaying = true
            AppDiagnosticStore.shared.appendPreloadNote(
                "绕代理直连重试 第\(selectedEpisodeIndex + 1)集 "
                + "不经自家缓存代理 保进度\(Int(progress))s")
            publishPlayUrl(raw, bypassCacheProxy: true)
            return true
        }
        // fail-open 第二级：重新解析新鲜地址重试，跳过预载
        // 消费（预备地址可能已死），但净化/缓存代理全保留
        // （publishPlayUrl 正常改写，同集已落盘块复用）。
        if !collection, !rawRetryTried, let episode = info.currentEpisode {
            // fail-open 同集重载必须保当前进度：宿主起播点
            // 只读 resumeSeconds，实时进度在 realtime 里，
            // 不回写就会从旧续播点（多为 0/片头）重播
            // （真机播一段跳回开头）。与换线/切清晰度同口径。
            let progress = max(currentPlaybackSeconds(), 0)
            resumeSeconds = progress
            realtimeProgressSeconds = progress
            rawRetryTried = true
            failOpenRetryInFlight = true
            purifyTask?.cancel()
            purifyToken = UUID()
            preparedPlaybacks.removeValue(
                forKey: preparedKey(flag: selectedFlag,
                                    index: selectedEpisodeIndex,
                                    episodeID: episode.url))
            playbackDiagnostic = Self.diagnostic(
                stage: "重解析重试", urlString: rawPlayURL ?? episode.url)
            isPlaying = true
            // fail-open 重解析保留当前帧，不挂黑屏占位。
            // 二次触发定性：刚消费预载命中又失败走 fail-open，
            // 与手动/自动切集双触发区分（真机命中后 2 秒
            // 又正式解析即此路径，根源是命中地址 load 失败）。
            let hitKey = preparedKey(flag: selectedFlag,
                                     index: selectedEpisodeIndex,
                                     episodeID: episode.url)
            let sinceHit = lastPreloadHitKey == hitKey
                ? lastPreloadHitAt.map {
                    Int(Date().timeIntervalSince($0)) } : nil
            AppDiagnosticStore.shared.appendPreloadNote(
                "fail-open重解析 第\(selectedEpisodeIndex + 1)集 "
                + (sinceHit.map { "预载命中\($0)s后load失败触发" }
                   ?? "非预载命中失败触发")
                + " 保留缓存代理复用已落盘块 保进度\(Int(progress))s")
            beginPlayback(episodeID: episode.url, flag: selectedFlag,
                          reason: "fail-open重解析")
            return true
        }
        autoSwitchTriedFlags.insert(selectedFlag)
        let progress = max(currentPlaybackSeconds(), 0)
        // 环绕试全线：默认直连线不在首位时，其前
        // 线路也要能被自动换线用到。
        for flag in VodInfo.autoSwitchOrder(
            flags: info.playFlags, current: selectedFlag,
            tried: autoSwitchTriedFlags) {
            guard let episodes = info.playUrlMap[flag],
                  !episodes.isEmpty else { continue }
            autoSwitchTriedFlags.insert(flag)
            // 失败后 isPlaying 可能已被解析失败清掉，换线重新起播。
            isPlaying = true
            selectFlag(flag, resumeSeconds: progress, isAutoSwitch: true)
            return true
        }
        return false
    }

    /// 选择清晰度
    func selectQuality(_ option: PlaybackQualityOption) {
        guard qualityOptions.contains(option) else { return }
        selectedQualityId = option.id
        guard isPlaying else { return }
        
        // “自动”使用基础剧集地址；其他选项使用对应变体地址。
        let targetURL = option.url.isEmpty ? qualityBaseEpisodeURL : option.url
        guard !targetURL.isEmpty, playUrl != targetURL else { return }
        
        let progress = max(currentPlaybackSeconds(), 0)
        resumeSeconds = progress
        realtimeProgressSeconds = progress
        publishPlayUrl(targetURL)
    }
    
    /// 播放器时间回调
    func observePlaybackEvidence(seconds: Double, playing: Bool) {
        guard let context = verificationContext, let url = playUrl, !url.isEmpty else { return }
        let identity = "\(selectedFlag)|\(selectedEpisodeIndex)|\(url)"
        if playbackEvidence.observe(playbackID: identity, seconds: seconds, playing: playing) {
            SourceVerificationStore.shared.recordPlayback(context: context)
        }
    }

    func updatePlaybackProgress(seconds: Double, duration: Double? = nil) {
        // 解析新集期间保留旧集尾帧，旧集迟到进度一律不收，
        // 防新集起播点被旧集片尾进度污染。
        guard seconds.isFinite, playUrl != nil,
              !isResolvingPlayback else { return }
        realtimeProgressSeconds = max(seconds, 0)
        if let duration, duration.isFinite, duration > 0 {
            lastKnownDurationSeconds = duration
            scheduleNextPreloadIfNeeded(seconds: seconds, duration: duration)
        }
    }
    
    /// 当前实时进度（不触发 UI 高频刷新）
    func currentPlaybackSeconds() -> Double {
        max(realtimeProgressSeconds, resumeSeconds)
    }
    
    /// 仅在必要时同步快照到可观察状态
    func commitPlaybackProgressSnapshot() {
        let snapshot = max(realtimeProgressSeconds, 0)
        if abs(snapshot - resumeSeconds) >= 1 {
            resumeSeconds = snapshot
        }
    }
    
    /// 播放下一集
    func playNext() -> Bool {
        guard let info = vodInfo else { return false }
        let episodes = info.currentEpisodes
        if selectedEpisodeIndex + 1 < episodes.count {
            selectEpisode(index: selectedEpisodeIndex + 1)
            return true
        }
        return false
    }
    
    /// 播放上一集
    func playPrevious() -> Bool {
        if selectedEpisodeIndex > 0 {
            selectEpisode(index: selectedEpisodeIndex - 1)
            return true
        }
        return false
    }
    
    /// 当前剧集列表
    var currentEpisodes: [VodInfo.Episode] {
        vodInfo?.playUrlMap[selectedFlag] ?? []
    }
    
    /// 可选线路列表
    var flags: [String] {
        vodInfo?.playFlags ?? []
    }
    
    /// 是否存在可选清晰度
    var hasQualityChoices: Bool {
        qualityOptions.count > 1
    }
    
    private func selectedPlayableURL(fallback: String) -> String {
        // 若当前清晰度存在有效 URL，则优先使用；否则回退剧集原始地址。
        let selected = qualityOptions.first(where: { $0.id == selectedQualityId })?.url
        if let selected, !selected.isEmpty {
            return selected
        }
        return fallback
    }

    // MARK: - 预载（详情预加载 / 预载下一集，对齐 Rex）

    private func preparedKey(flag: String, index: Int, episodeID: String) -> String {
        "\(flag)|\(index)|\(episodeID)"
    }

    /// 进入详情后预加载：详情选定线路/集后调用（详情页在
    /// 加载完成与切线/选集变化时触发）。三档口径：始终开启/
    /// 仅 Wi-Fi/始终关闭；播放中不重复预载当前集。
    func scheduleDetailPreload() {
        // 三个 onChange（集数/线路/选集）同帧连发：同 key
        // 在途直接返回，不取消重来（旧版三连触发、两路
        // 解析被取消刷失败日志，还抢引擎队列）。
        let mode = AppSettings.detailPreloadMode
        guard !isPlaying, let episode = vodInfo?.currentEpisode else {
            AppDiagnosticStore.shared.appendPreloadNote(
                "详情预载跳过 档位\(mode) \(isPlaying ? "播放中" : "无当前集")")
            return
        }
        guard mode != 2 else {
            AppDiagnosticStore.shared.appendPreloadNote(
                "详情预载跳过 档位始终关闭")
            return
        }
        if mode == 1, PrebufferCacheService.shared.isCellular {
            AppDiagnosticStore.shared.appendPreloadNote(
                "详情预载跳过 仅Wi-Fi且当前蜂窝")
            return
        }
        let flag = selectedFlag
        let index = selectedEpisodeIndex
        let key = preparedKey(flag: flag, index: index, episodeID: episode.url)
        if let prepared = preparedPlaybacks[key] {
            // 续播点后到（详情先按片头预热、历史状态
            // 随后恢复续播）：备机起播点与续播点差
            // >2s 则作废重备按续播点 load，防接管补
            // seek 1.6s（起播101续播2284诊断）。
            let desiredStart = max(
                prepared.standbyStartPosition, resumeSeconds)
            guard resumeSeconds > 2,
                  !EpisodeStartPolicy.standbyMatchesStart(
                    standbyStart: prepared.standbyStartPosition,
                    startPosition: desiredStart)
            else {
                AppDiagnosticStore.shared.appendPreloadNote(
                    "详情预载跳过 第\(index + 1)集 已预备")
                return
            }
            if prepared.fetchedBytes > 0 || prepared.prewarmed {
                // 已落盘/已暖：不作废登记重解析，直接按
                // 续播点重挂备机（load 初始位置=续播点，
                // 同址错位重 load 见 preloadStandby），
                // 接管同点直切、不补 seek。旧版此路被
                // fetched/prewarmed 守卫挡住，备机停在
                // 片头点、接管 seek 到续播点黑闪。
                var updated = prepared
                updated.standbyStartPosition = desiredStart
                preparedPlaybacks[key] = updated
                if let standbyURL = URL(
                    string: prepared.playURL) {
                    AetherPlayerSessionController
                        .preloadStandby(
                            url: standbyURL,
                            headers: prepared.headers,
                            subtitles: prepared.subtitles,
                            source: "详情预载",
                            startPosition: desiredStart,
                            showKeys: showNameCandidates,
                            episodeIndex: index)
                }
                AppDiagnosticStore.shared.appendPreloadNote(
                    "详情预载续播点重挂备机 第\(index + 1)集 续播点\(Int(desiredStart))s 旧备机点\(Int(prepared.standbyStartPosition))s load初始定位不补seek")
                return
            }
            preparedPlaybacks.removeValue(forKey: key)
            AetherPlayerSessionController.cancelStandby(
                reason: "详情预载续播点变化重备")
            AppDiagnosticStore.shared.appendPreloadNote(
                "详情预载重备 第\(index + 1)集 续播点\(Int(resumeSeconds))s 旧备机点\(Int(prepared.standbyStartPosition))s 按续播点load")
        }
        guard detailPreloadArmedKey != key else { return }
        // 选集/线路已变（如缓存详情先按历史集触发、随后
        // 续播状态/刷新改到将要点播的集）：真取消旧集在途
        // 解析+片头拉取，不让无关集继续抢连接（旧版只取消
        // 外层 Task，prepareTasks 里的解析照跑 24 秒）。
        if let oldKey = detailPreloadArmedKey, oldKey != key {
            prepareTasks[oldKey]?.cancel()
            // 无备机后 cancelStandby 兜底清理旧残留。
            AetherPlayerSessionController.cancelStandby(
                reason: "详情预载换目标")
            AppDiagnosticStore.shared.appendPreloadNote(
                "详情预载取消旧集 改预载第\(index + 1)集")
        }
        detailPreloadTask?.cancel()
        detailPreloadArmedKey = key
        detailPreloadTask = Task { [weak self] in
            // 防抖 0.3 秒（原 0.7）：详情上屏后线路/集/
            // 续播状态常在数百毫秒内连变，等稳定后再
            // 触发，只预载将要点播的集；0.7 纯等无收益，
            // 换目标有 armedKey 守卫+旧任务取消兜底。
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled,
                  self.detailPreloadArmedKey == key,
                  !self.isPlaying,
                  self.selectedFlag == flag,
                  self.selectedEpisodeIndex == index else { return }
            AppDiagnosticStore.shared.appendPreloadNote(
                "详情预载触发 第\(index + 1)集 防抖0.3s 档位\(mode) 线路\(flag) 详情备机预热")
            self.startWatchPreloadReady(
                key: key, index: index, source: "详情预载",
                requirePlayingPrevious: false)
            _ = await self.trackedPrepare(
                key: key, flag: flag, index: index,
                episodeID: episode.url,
                byteLimit: PreloadProgressMath.targetBytes,
                source: "详情预载",
                initialLimit: PreloadProgressMath.headTargetBytes)
            if self.detailPreloadArmedKey == key {
                self.detailPreloadArmedKey = nil
            }
        }
    }

    /// 本集有效片尾秒数（预载触发窗用）：手动三候选
    /// 取最大优先，未设用当前集社区 credits 按本集
    /// 时长换算，与正式片尾自动切集同一终点，预载
    /// 不再等到集尾 600s 才触发、串行链来不及。
    private var skipOutroSecondsMax: Int {
        let manual = AppSettings.skipMarks(
            anyOf: showNameCandidates).outro
        if manual > 0 { return manual }
        guard let identity = theOtherDBIdentitiesByIndex[
            selectedEpisodeIndex] else { return 0 }
        let markers = TheOtherDBPrewarm.shared.knownMarkers(
            for: identity,
            durationHint: lastKnownDurationSeconds)
        return Int(TheOtherDBIntroPolicy
            .effectiveOutroSeconds(
                manualOutroSeconds: 0,
                creditsStart: markers.creditsStart,
                duration: lastKnownDurationSeconds))
    }

    /// 本剧剧名候选（站点名/清洗名/TMDB 名）：片头
    /// 片尾共用同一口径。
    private var showNameCandidates: [String] {
        [vodInfo?.name ?? "",
         TmdbService.cleanTitle(vodInfo?.name ?? ""),
         tmdbTitleForSkipMarks]
    }

    /// 下一集预载晚触发阈值（距集尾剩余秒数，
    /// 2026-12-21 用户定）：预缓存早完成也不提前
    /// 预载——只拉首段 16MB+块内真限速后早触发
    /// 仍卡（16:39 诊断剩余 2351 秒触发），
    /// 退回提示时代晚触发：等到片尾前 10 分钟才
    /// 解析+预拉首段+显示百分比，正式播放
    /// 前段完全不被预载挤。有片尾设置从片尾开始
    /// 倒计时 10 分钟（600+片尾），没设置从集尾
    /// 倒计时 10 分钟（600）。
    static func nextPreloadTriggerRemaining(outroSeconds: Int) -> Double {
        600 + Double(max(outroSeconds, 0))
    }

    /// 短集判定（2026-12-21 用户定）：整集 ≤180 秒
    /// （归墟环类约 60 秒/2 倍速整集 30 墙钟秒）等
    /// 本集预缓存拉满再串行预载来不及，改为预缓存
    /// 期间就一并触发预载。执行仍走同一档串行闸门
    /// （预载占档暂停本集预缓存、完后自动恢复），
    /// 不与预缓存并行抢上游；正式播放洞内未命中
    /// 独占真停预载、健康门/限速不变。
    static func isShortEpisodeForPreload(
        duration: Double) -> Bool {
        duration > 0 && duration <= 180
    }

    /// 串行链触发纯函数：正式预缓存真正拉完即放行
    /// 进入静默5秒→首段，不再等80%；慢线拉不完时
    /// 临近片尾兜底，短集过半兜底，预缓冲关沿用
    /// 80%/片尾+600窗。详见 SparseMediaCache
    /// shouldStartNextHead。
    static func nextPreloadQueueReady(
        precacheFinished: Bool, prebufferEnabled: Bool,
        duration: Double, remaining: Double,
        outroSeconds: Int,
        precacheUnavailableOrCapped: Bool = false) -> Bool {
        SparseMediaCache.shouldStartNextHead(
            precacheFinished: precacheFinished,
            prebufferEnabled: prebufferEnabled,
            precacheUnavailableOrCapped:
                precacheUnavailableOrCapped,
            duration: duration, remaining: remaining,
            outroSeconds: outroSeconds)
    }

    /// 预载下一集串行链（2026-12-23 用户重定）：
    /// 正式预缓存真正拉完→静默5秒→首段16MB→备机
    /// 挂载→静默5秒→下一集200MB。每阶段慢速爬坡、
    /// 正式lead健康后全速，正式demand永远最高。
    /// 慢线/短集/预缓冲关兜底见 nextPreloadQueueReady，
    /// 不让预载永远不触发；手动切集不等待串行链，
    /// 备机可接管即接管，否则正式load。
    private func scheduleNextPreloadIfNeeded(seconds: Double, duration: Double) {
        let outroSeconds = skipOutroSecondsMax
        let remaining = duration - seconds
        // 已进片尾段不再新起预载：自动切集马上正式
        // 解析，此时起预载只会与切集解析抢上游。
        guard remaining > Double(max(outroSeconds, 0))
        else { return }
        let precacheFinished = AppSettings.prebufferToFile
            && SparseMediaCache.shared
                .currentPrefetchFinishedForPreload()
        // 晚触发：剩余到片尾+600 秒窗内才放行
        // （nextPreloadQueueReady）；窗内短集预缓存
        // 期间一并触发（同档闸门串行执行，见
        // isShortEpisodeForPreload），普通集等预缓存
        // 真完成，预缓冲关直接放行。极速已改回走
        // 代理，同普通 HLS 串行口径。
        let shortEpisode = AppSettings.prebufferToFile
            && Self.isShortEpisodeForPreload(duration: duration)
        let queueReady = Self.nextPreloadQueueReady(
            precacheFinished: precacheFinished,
            prebufferEnabled: AppSettings.prebufferToFile,
            duration: duration, remaining: remaining,
            outroSeconds: outroSeconds,
            precacheUnavailableOrCapped:
                SparseMediaCache.shared
                    .currentPrefetchUnavailableOrCapped)
        guard AppSettings.preloadNextEpisode, isPlaying,
              duration > 0, seconds > 0,
              queueReady,
              let info = vodInfo else { return }
        let episodes = info.playUrlMap[selectedFlag] ?? []
        let nextIndex = selectedEpisodeIndex + 1
        guard episodes.indices.contains(nextIndex) else { return }
        let episode = episodes[nextIndex]
        let key = preparedKey(flag: selectedFlag, index: nextIndex,
                              episodeID: episode.url)
        // 百分比显示窗：剩余到片尾+600 秒露出；
        // 在途/已预备都靠
        // tick 露，不等预载完成。
        if !StandbyDeferPolicy.shouldDefer(
            remaining: remaining, outroSeconds: outroSeconds) {
            PreloadProgressModel.shared.reveal(key: key)
        }
        guard nextPreloadArmedKey != key else { return }
        // 换集/换线 key 变：0KB 重备预算重置。
        if nextPreloadZeroKBKey != key {
            nextPreloadZeroKBKey = key
            nextPreloadZeroKBReprepares = 0
            if nextPreloadZeroKBGaveUpKey != key {
                nextPreloadZeroKBGaveUpKey = nil
            }
        }
        // 0KB 重备预算耗尽：本集不再预载（不 begin
        // 百分比、不解析），到片尾正式解析。
        guard nextPreloadZeroKBGaveUpKey != key else { return }
        var reprepareDeadPrepared = false
        if let prepared = preparedPlaybacks[key] {
            // 播放中下一集慢速首段+宿主续拉：死
            // 预备判定认落盘字节/备机任一；
            // 0KB 且未暖无备机（预拉失败/地址已死）
            // 才删死预备重新解析，限次+退避
            // （ZeroKBPreloadRetryPolicy），预算耗尽
            // 放弃本集预载，到片尾正式解析。
            if prepared.fetchedBytes == 0,
               !prepared.prewarmed,
               !AetherPlayerSessionController.standbyReady(
                   for: prepared.playURL),
               !AetherPlayerSessionController.standbyAdoptable(
                   for: prepared.playURL),
               !AetherPlayerSessionController.standbyInFlight(
                   for: prepared.playURL) {
                if ZeroKBPreloadRetryPolicy.shouldGiveUp(
                    repreparesDone: nextPreloadZeroKBReprepares) {
                    preparedPlaybacks.removeValue(forKey: key)
                    PreloadProgressModel.shared.clear(key: key)
                    nextPreloadZeroKBGaveUpKey = key
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "预载下一集0KB放弃 第\(nextIndex + 1)集 已重备\(nextPreloadZeroKBReprepares)次仍0KB 本集不再预载 到片尾正式解析")
                    return
                }
                if !PreloadProgressModel.shared.isActive(key: key) {
                    PreloadProgressModel.shared.begin(
                        key: key,
                        targetBytes: PreloadProgressMath
                            .nextEpisodeTargetBytes,
                        visible: !StandbyDeferPolicy.shouldDefer(
                            remaining: remaining,
                            outroSeconds: outroSeconds))
                }
                let cooldown = ZeroKBPreloadRetryPolicy.cooldown(
                    repreparesDone: nextPreloadZeroKBReprepares) ?? 120
                if let failAt = nextPreloadLastFailAt,
                   Date().timeIntervalSince(failAt) < cooldown {
                    return
                }
                preparedPlaybacks.removeValue(forKey: key)
                nextPreloadZeroKBReprepares += 1
                reprepareDeadPrepared = true
                AppDiagnosticStore.shared.appendPreloadNote(
                    "预载下一集死预备重备 第\(nextIndex + 1)集 预拉0KB 重新解析 第\(nextPreloadZeroKBReprepares)/\(ZeroKBPreloadRetryPolicy.maxReprepares)次")
            } else {
                // 已拉到数据：0KB 预算清零，
                // 后续偶发失败不背旧账。
                if prepared.fetchedBytes > 0 {
                    nextPreloadZeroKBReprepares = 0
                }
                // 已预备但进度模型被清（详情预载先
                // 备好）：恢复内部进度跟踪并
                // 重起 100% 判定，不因 prepared 占位
                // 永久到不了 100% 露出。
                if !PreloadProgressModel.shared.isActive(key: key) {
                    let target = PreloadProgressMath.nextEpisodeTargetBytes
                    PreloadProgressModel.shared.begin(
                        key: key, targetBytes: target,
                        visible: !StandbyDeferPolicy.shouldDefer(
                            remaining: remaining,
                            outroSeconds: outroSeconds))
                    PreloadProgressModel.shared.update(
                        key: key,
                        fraction: PreloadProgressMath.fraction(
                            fetchedBytes: prepared.fetchedBytes,
                            targetBytes: target, totalBytes: 0),
                        fetchedBytes: prepared.fetchedBytes,
                        targetBytes: target)
                    startWatchPreloadReady(
                        key: key, index: nextIndex,
                        source: "预载下一集",
                        requirePlayingPrevious: true)
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "预载下一集进度跟踪恢复 第\(nextIndex + 1)集 慢速首段+宿主续拉")
                }
                return
            }
        }
        if !reprepareDeadPrepared,
           let failAt = nextPreloadLastFailAt,
           Date().timeIntervalSince(failAt) < 30 {
            // 失败重试节流期内保留内部进度跟踪，
            // 重试成功到 100% 再露出。
            if !PreloadProgressModel.shared.isActive(key: key) {
                PreloadProgressModel.shared.begin(
                    key: key,
                    targetBytes: PreloadProgressMath
                        .nextEpisodeTargetBytes,
                    visible: !StandbyDeferPolicy.shouldDefer(
                        remaining: remaining,
                        outroSeconds: outroSeconds))
            }
            return
        }
        // 不再叠健康门：串行阶段+爬坡+真让路已保证
        // 正式demand优先，lead低只收回速率/真停。
        nextPreloadArmedKey = key
        let inDisplayWindow = !StandbyDeferPolicy.shouldDefer(
            remaining: remaining, outroSeconds: outroSeconds)
        AppDiagnosticStore.shared.appendPreloadNote(
            "预载下一集串行触发 第\(nextIndex + 1)集 剩余\(Int(duration - seconds))s 片尾\(outroSeconds)s 线路\(selectedFlag) 预缓存真正拉完=\(precacheFinished)\(shortEpisode && !precacheFinished ? " 短集兜底" : !precacheFinished ? " 临近片尾兜底" : "") 静默5s→首段16MB→备机→静默5s→200MB "
            + SparseMediaCache.shared.formalHealthNote)
        let flag = selectedFlag
        let byteLimit = PreloadProgressMath.nextEpisodeTargetBytes
        // 晚触发即显示百分比（触发已在显示窗内）；
        // prepare 内 begin 同 key 保留显隐。
        if !PreloadProgressModel.shared.isActive(key: key) {
            PreloadProgressModel.shared.begin(
                key: key, targetBytes: byteLimit,
                visible: inDisplayWindow)
        }
        // 百分比 100% 判定与预备并行等：备机
        // 预load完成即置 100% 变绿。
        startWatchPreloadReady(
            key: key, index: nextIndex, source: "预载下一集",
            requirePlayingPrevious: true)
        // 残留续拉（本集详情预载续拉等）到此已无
        // 价值：预缓存已完成/短集同档，取消免与
        // 下一集预载抢上游（18:52 诊断第 12 集
        // 续拉拖到切第 13 集后还在跑）。
        cancelResidualPreloads(exceptKey: key, reason: "预载下一集触发")
        nextPreloadTask = Task { [weak self] in
            let ok = await self?.trackedPrepare(
                key: key, flag: flag, index: nextIndex,
                episodeID: episode.url, byteLimit: byteLimit,
                source: "预载下一集",
                initialLimit: PreloadProgressMath.headTargetBytes,
                // 串行队列：预载期间新一轮预缓存挂起
                // 排队，预载完再恢复，不并行抢上游。
                prioritizeOverPrefetch: true)
                ?? false
            // 失败清 armed 允许重试（30 秒节流）；旧版 armed
            // 永不清，一次失败整集不再预载且无日志。
            if self?.nextPreloadArmedKey == key {
                // 成功也清 armed：旧版成功不清，命中消费后
                // 二次 beginPlayback 误报「预载在途未备完」，
                // 且同集再预载被 armed 永久挡住。
                self?.nextPreloadArmedKey = nil
                if !ok { self?.nextPreloadLastFailAt = Date() }
            }
        }
    }

    private func startWatchPreloadReady(
        key: String, index: Int, source: String,
        requirePlayingPrevious: Bool) {
        guard !preloadWatchKeys.contains(key) else { return }
        preloadWatchKeys.insert(key)
        Task { [weak self] in
            await self?.watchPreloadReady(
                key: key, index: index, source: source,
                requirePlayingPrevious: requirePlayingPrevious)
            self?.preloadWatchKeys.remove(key)
        }
    }

    /// 预载百分比 100% 判定：详情备机预load
    /// 完成置 100%；播放中下一集慢速首段
    /// 拉满（或总长取小）/备机就绪即置 100%
    /// （UZN 闪电口径），备机之后持续拉预
    /// 缓存不再改百分比。失败不报满：
    /// 下一集保留内部跟踪并由调度限次重备，
    /// 详情清掉。与预备并行轮询，至多等
    /// 600 秒；切集消费/
    /// 取消清模型后 isActive 失效即退出，不串集。
    /// 下一集额外要求仍在播上一集，详情要求仍
    /// 停在该集未点播（点播消费清模型同样退出）。
    private func watchPreloadReady(
        key: String, index: Int, source: String,
        requirePlayingPrevious: Bool) async {
        let deadline = Date().addingTimeInterval(600)
        var sawActive = false
        while Date() < deadline, !Task.isCancelled {
            if requirePlayingPrevious {
                // 暂停不退出：恢复播放后首段已满仍要
                // 置 100%。
                guard selectedEpisodeIndex == index - 1 else { return }
            } else {
                guard selectedEpisodeIndex == index else { return }
            }
            // 预备尚未开始（详情防抖期）模型未 begin，
            // 继续等；begin 过后模型被清（失败/取消/
            // 消费）即退出，不空等到 deadline。
            if PreloadProgressModel.shared.isActive(key: key) {
                sawActive = true
            } else if sawActive {
                return
            }
            if let prepared = preparedPlaybacks[key],
               PreloadProgressModel.shared.isActive(key: key) {
                // 100% 变绿认领先门（2026-12-23）：备机
                // 可接管/在途但领先未满 30s 不置绿；
                // 备机失败/无备机时锚点段拉满才置绿
                // （正式 load 命中缓存口径）。
                // 详情预载只挂备机、无宿主拉取字节，
                // 百分比按备机领先/30s 门推进，不恒 0。
                if prepared.fetchedBytes == 0,
                   let lead = AetherPlayerSessionController
                       .standbyLeadSeconds(for: prepared.playURL),
                   lead > 0 {
                    PreloadProgressModel.shared.update(
                        key: key,
                        fraction: min(lead / 30, 0.9999))
                }
                let standbyPending = AetherPlayerSessionController
                    .standbyInFlight(for: prepared.playURL)
                    || AetherPlayerSessionController
                        .standbyAdoptable(for: prepared.playURL)
                if AetherPlayerSessionController.standbyReady(
                        for: prepared.playURL)
                    || (!standbyPending
                        && PreloadProgressMath.isReady(
                    fraction: PreloadProgressModel.shared.fraction ?? 0,
                    fetchedBytes: prepared.fetchedBytes)) {
                    CrashLogStore.breadcrumb(
                        "预载就绪100%置绿 第\(index + 1)集")
                    PreloadProgressModel.shared.finish(key: key)
                    if source == "预载下一集" {
                        nextPreloadZeroKBReprepares = 0
                        nextPreloadZeroKBGaveUpKey = nil
                    }
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "\(source)就绪100% 第\(index + 1)集 "
                        + "预拉\(prepared.fetchedBytes / 1024)KB "
                        + (source == "预载下一集"
                            ? "慢速首段就绪 备机秒切+宿主续拉预缓存"
                            : "备机预热就绪"))
                    return
                }
                // 0KB 且未暖无备机且预备任务已结束：
                // 失败不报满。下一集记失败时刻供调度
                // 退避后限次删死预备重新解析；详情清
                // 掉。限速预拉在途时不判死（慢线首块
                // 可能 >8 秒才落盘），登记满 8 秒才判。
                if prepared.fetchedBytes == 0,
                   !prepared.prewarmed,
                   prepareTasks[key] == nil,
                   !AetherPlayerSessionController.standbyReady(
                       for: prepared.playURL),
                   !AetherPlayerSessionController.standbyAdoptable(
                       for: prepared.playURL),
                   !AetherPlayerSessionController.standbyInFlight(
                       for: prepared.playURL),
                   Date().timeIntervalSince(
                       prepared.preparedAt) >= 8 {
                    if source == "预载下一集" {
                        nextPreloadLastFailAt = Date()
                        AppDiagnosticStore.shared.appendPreloadNote(
                            "\(source)进度保留 第\(index + 1)集 "
                            + "预拉0KB无备机 待限次重备")
                    } else {
                        PreloadProgressModel.shared.clear(key: key)
                        AppDiagnosticStore.shared.appendPreloadNote(
                            "\(source)进度跟踪清除 第\(index + 1)集 "
                            + "预拉0KB无备机")
                    }
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if PreloadProgressModel.shared.isActive(key: key),
           let prepared = preparedPlaybacks[key] {
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)未到100% 第\(index + 1)集 "
                + "预拉\(prepared.fetchedBytes / 1024)KB"
                + "百分比\(PreloadProgressMath.text(fraction: PreloadProgressModel.shared.fraction ?? 0))")
        }
    }

    /// 在途预备登记：同 key 已有在途任务直接复用等待，
    /// 详情预载/预载下一集/点播等待共用一份解析。
    private func trackedPrepare(key: String, flag: String, index: Int,
                                episodeID: String, byteLimit: Int,
                                source: String,
                                initialLimit: Int = 20 * 1024 * 1024,
                                prioritizeOverPrefetch: Bool = false)
        async -> Bool {
        if let existing = prepareTasks[key] {
            return await existing.value
        }
        let task = Task { [weak self] in
            await self?.preparePlayback(
                flag: flag, index: index, episodeID: episodeID,
                byteLimit: byteLimit, source: source,
                initialLimit: initialLimit,
                prioritizeOverPrefetch: prioritizeOverPrefetch)
                ?? false
        }
        prepareTasks[key] = task
        let ok = await task.value
        if prepareTasks[key] == task {
            prepareTasks.removeValue(forKey: key)
        }
        return ok
    }

    /// 预备一集：与正式起播同一解析/净化/代理口径。
    /// 详情预载起备机引擎预热秒切（无正式播放竞争）；
    /// 播放中下一集对齐 UZN（2026-12-22 用户定）：
    /// 80% 晚触发、预缓存串行拉完才接入，先单路
    /// 慢速拉首段落盘，首段就绪挂备机（secondary
    /// 不写显示准则/不抢 Now Playing），备机
    /// 宿主续拉预缓存（200MB 封顶），切集
    /// 备机接管秒切。AE prewarm 停用（预载期
    /// SIGABRT 两次复现嫌疑）。失败静默。
    @discardableResult
    private func preparePlayback(flag: String, index: Int,
                                 episodeID: String, byteLimit: Int,
                                 source: String = "预载",
                                 initialLimit: Int = 20 * 1024 * 1024,
                                 prioritizeOverPrefetch: Bool = false)
        async -> Bool {
        let startedAt = Date()
        let key = preparedKey(flag: flag, index: index, episodeID: episodeID)
        guard preparedPlaybacks[key] == nil else { return true }
        // 新一轮预备清旧进度暂存，防旧字节冒充本轮。
        pendingPreparedFetchedBytes.removeValue(forKey: key)
        // 百分比模型：详情备机完成置 100%；下一集
        // 限速预拉字节推进、拉满置 100% 变绿；
        // 解析失败/取消清除。
        PreloadProgressModel.shared.begin(key: key, targetBytes: byteLimit)
        var preloadSucceeded = false
        defer {
            // 下一集预备失败保留内部跟踪：调度 30 秒
            // 节流重试，成功到 100% 再露出；切集/退出
            // 由 cancelPreloads/消费统一清。详情预载失败清。
            if !preloadSucceeded, source != "预载下一集" {
                PreloadProgressModel.shared.clear(key: key)
            }
            // 提前登记的 0KB 预备失败/取消要清掉，
            // 否则下轮 prepare 被同键登记挡住不重试。
            if !preloadSucceeded,
               preparedPlaybacks[key]?.fetchedBytes == 0,
               preparedPlaybacks[key]?.prewarmed != true {
                preparedPlaybacks.removeValue(forKey: key)
                pendingPreparedFetchedBytes.removeValue(forKey: key)
            }
        }
        // 串行队列闸门：解析期间新一轮预缓存挂起
        // 排队（prioritizeOverPrefetch）。下一集
        // 地址登记后即释放闸门不长期停本集预缓存
        // （短集防 frontier 被 playhead 追上），
        // 慢速首段靠限速+让路共存，备机挂上后
        // 宿主续拉（晚触发预缓存已完）。
        let gate = SparseMediaCache.shared.beginPreloadPriority(
            pauseCurrentPrefetch: prioritizeOverPrefetch)
        var gateReleased = false
        defer {
            if !gateReleased {
                SparseMediaCache.shared
                    .endPreloadPriority(generation: gate)
            }
        }
        var resolvedURL = episodeID
        var headers: [String: String] = [:]
        if let key = vodInfo?.sourceKey,
           let siteHeader = ApiConfig.shared.getSource(key: key)?.header {
            headers = siteHeader
        }
        var subtitles: [SourceSubtitle] = []
        var notice: SpiderPlaybackNotice?
        var spiderQuality: [SpiderPlaybackQualityOption] = []
        var diagnostic: String?
        var artworkURL: URL? = nil
        var localProxy = false
        if let sourceKey = vodInfo?.sourceKey,
           let bean = ApiConfig.shared.getSource(key: sourceKey),
           bean.type == 3 {
            guard let result = try? await resolveSpiderPlayback(
                source: bean, flag: flag, episodeID: episodeID),
                  !Task.isCancelled else {
                AppDiagnosticStore.shared.appendPreloadNote(
                    "\(source)失败 第\(index + 1)集 解析失败/取消 耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms")
                return false
            }
            resolvedURL = result.url
            headers = result.headers
            subtitles = result.subtitles
            notice = result.notice
            spiderQuality = result.qualityOptions
            diagnostic = result.diagnostic
            artworkURL = result.artworkURL
            localProxy = result.localProxy
        }
        // 预载同正式口径：头后缀剥离+采集 okhttp UA，
        // 预载/正式同头同址 playlist 缓存才共享只拉一次。
        let appliedPreload = applyingHeaderSuffix(
            url: resolvedURL, headers: headers,
            collection: isCollectionSource)
        resolvedURL = appliedPreload.url
        headers = appliedPreload.headers
        var finalURL = resolvedURL
        // 极速旧链恢复：预备只备
        // 原址，不净化、不套缓存代理（正式发布层
        // 同口径 bypass），下面停拉门统一收口。
        let quarkFast = PrebufferCacheService
            .isQuarkFastLine(
                resolvedURL, flag: flag)
        if quarkFast {
            PrebufferCacheService
                .markQuarkFastURL(resolvedURL)
        }
        if !quarkFast,
           M3u8Purifier.shouldPurify(finalURL, flag: flag) {
            let result = await M3u8Purifier.purify(
                urlString: finalURL, headers: headers)
            finalURL = result.url
        }
        guard !Task.isCancelled else { return false }
        let preparedIdentity = AppSettings.prebufferToFile
            ? cacheIdentity(flag: flag, index: index,
                            episodeID: episodeID) : nil
        if quarkFast
            || PrebufferCacheService.isHLS(finalURL),
           let proxied = await PrebufferCacheService.shared
               .proxiedPlaylistURL(for: finalURL, headers: headers,
                                   force: true,
                                   forceHLS: quarkFast,
                                   cacheIdentity: preparedIdentity) {
            finalURL = proxied
            if quarkFast {
                PrebufferCacheService
                    .markQuarkFastURL(finalURL)
            }
        } else if finalURL.hasPrefix("file://"),
                  let proxied = await PrebufferCacheService.shared
                      .proxiedLocalPlaylistURL(
                        fileURLString: finalURL, headers: headers,
                        cacheIdentity: preparedIdentity) {
            finalURL = proxied
        }
        // 直链预载也走本机 direct 代理：片头/片尾缓存由
        // 代理喂引擎，load 不等网盘。代理起不来回退直连
        // （只备地址，诊断明说）。
        // 极速不套直链代理：旧门只挡 HLS 代理，
        // 非 HLS 形态极速仍被 direct 代理改写、备机
        // 照挂（07:20 诊断）。
        if !quarkFast,
           !PrebufferCacheService.isHLS(finalURL),
           PrebufferCacheService.validatedHTTPURL(finalURL) != nil,
           !PrebufferCacheService.isOwnProxyURL(finalURL) {
            if let proxied = await PrebufferCacheService.shared
                .proxiedDirectURL(for: finalURL, headers: headers,
                                  cacheIdentity: preparedIdentity) {
                finalURL = proxied
            } else {
                AppDiagnosticStore.shared.appendPreloadNote(
                    "\(source)直链代理启动失败 第\(index + 1)集 回退直连只备地址")
            }
        }
        guard !Task.isCancelled else { return false }
        let manualIntroSeconds = [vodInfo?.name ?? "",
                            TmdbService.cleanTitle(vodInfo?.name ?? ""),
                            tmdbTitleForSkipMarks]
            .map { AppSettings.skipMarks(show: $0).intro }
            .max() ?? 0
        // 社区标记（手动未设时）：有界等详情预热落仓
        // 再定起播点/锚点，备机 load 起点带片头尾与
        // 正式一致，串行首段/200MB 同锚点起拉，不拉
        // 片头段、不接管补 seek。时长提示用本集时长
        // （下一集同剧接近/详情历史时长），与正式
        // childStartPosition 同一提示同一选版。超时
        // 不挡预备，正式选版晚到 seek 兜底。
        let manualOutroSeconds = AppSettings.skipMarks(
            anyOf: showNameCandidates).outro
        var communityMarkers:
            (introEnd: Double?, creditsStart: Double?)
            = (nil, nil)
        // 自动片头片尾关：不查不用社区标记，备机
        // 起播点只认手动片头/续播点（markersAwaiting-
        // Prewarm 内亦有同门，双保险防等待）。
        if AppSettings.theOtherDBMarkers,
           manualIntroSeconds == 0 || manualOutroSeconds == 0,
           let identity = theOtherDBIdentitiesByIndex[index] {
            communityMarkers = await TheOtherDBPrewarm
                .shared.markersAwaitingPrewarm(
                    for: identity,
                    durationHint: lastKnownDurationSeconds,
                    timeoutSeconds:
                        source == "预载下一集" ? 8 : 2)
            guard !Task.isCancelled else { return false }
        }
        let effectiveIntroSeconds = TheOtherDBIntroPolicy
            .effectiveIntroSeconds(
                manualIntroSeconds: manualIntroSeconds,
                communityIntroEnd: communityMarkers.introEnd)
        // 串行拉取锚点秒数（Int 口径）：有效片头截断，
        // 起始片/落点块含片头尾所在片/块。
        let introSeconds = Int(effectiveIntroSeconds)
        let effectiveOutroSeconds = Int(
            TheOtherDBIntroPolicy.effectiveOutroSeconds(
                manualOutroSeconds: manualOutroSeconds,
                creditsStart: communityMarkers.creditsStart,
                duration: lastKnownDurationSeconds))
        _ = initialLimit
        // 详情预热按续播点 load（2026-12-23 项5）：
        // 有续播进度时起播点=续播点（与正式起播
        // max(续播,有效片头) 同口径），备机不再片头点
        // load、接管补 seek 远跳（起播101续播2284
        // 补seek1643ms）。下一集预载无续播、有效片头点
        // （手动优先，未设社区片头尾）。
        let standbyStart = source == "预载下一集"
            ? effectiveIntroSeconds
            : max(effectiveIntroSeconds,
                  (flag == selectedFlag
                   && index == selectedEpisodeIndex)
                    ? resumeSeconds : 0)
        AppDiagnosticStore.shared.appendPreloadNote(
            "\(source)起播点口径 第\(index + 1)集 手动片头\(manualIntroSeconds)s 社区片头尾\(communityMarkers.introEnd.map { String(Int($0)) } ?? "无") 有效片头\(Int(effectiveIntroSeconds))s 备机点\(Int(standbyStart))s 有效片尾\(effectiveOutroSeconds)s")
        preparedPlaybacks[key] = PreparedPlayback(
            flag: flag, index: index, episodeID: episodeID,
            playURL: finalURL, headers: headers, subtitles: subtitles,
            notice: notice, spiderQualityOptions: spiderQuality,
            qualityBaseURL: resolvedURL, diagnostic: diagnostic,
            artworkURL: artworkURL,
            fetchedBytes: pendingPreparedFetchedBytes[key] ?? 0,
            standbyStartPosition: standbyStart,
            localProxy: localProxy)
        if preparedPlaybacks.count > 4 {
            preparedPlaybacks.removeValue(
                forKey: preparedPlaybacks.keys.sorted().first ?? key)
        }
        guard let standbyURL = URL(string: finalURL) else {
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)预热失败 第\(index + 1)集 地址无效")
            return false
        }
        // 极速旧链恢复：详情/下一集
        // 预备都只登记原址，不挂备机、不串行拉
        // 首段/200MB、不拉 playlist/分片，正式点播
        // 首拉判读干净；代价极速无秒切/缓存条。
        if quarkFast {
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)极速旧链恢复 只备代理地址不挂备机不拉分片 第\(index + 1)集 正式点播首拉")
            PreloadProgressModel.shared.clear(key: key)
            preloadSucceeded = true
            return true
        }
        // 登记后 warm 后台跑、不挡登记/串行链：地址
        // 最新鲜时上游拉 playlist 入代理缓存（不拉
        // 分片），静默 5 秒后首段/备机命中；旧版
        // await 暖完才登记，慢上游最长挡 15 秒，
        // 点播轮询连登记都看不见。后台暖与备机/
        // 首段同拉 playlist 由代理单飞合并只拉
        // 一次上游（见 respond playlistInFlight）。
        // 夸克极速不暖：多拉一次签名 playlist 可能
        // 消费签名（1df 无暖能播，见 isQuarkSignedHLS）。
        if PrebufferCacheService.isOwnProxyURL(finalURL),
           PrebufferCacheService.isHLSContent(finalURL),
           !quarkFast,
           !PrebufferCacheService.isQuarkSignedHLS(resolvedURL) {
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)warm后台启动 第\(index + 1)集 已登记不挡串行链 超时5s")
            let warmURL = finalURL
            Task {
                _ = await PrebufferCacheService.shared
                    .warmPlaylist(proxyURLString: warmURL)
            }
        }
        // 备机挂载前定性面包屑：极速线路却走到
        // 这里挂备机（2026-12-26 第11集极速备机
        // load Invalid data）时，flag/判定/地址
        // 形态一眼分漏判原因（flag 不含极速/
        // .mp3 查询排除/解析回直链）。
        if flag.contains("极速") {
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)极速线路仍挂备机 第\(index + 1)集 flag含极速 quarkFast判定\(quarkFast) 地址HLS\(PrebufferCacheService.isHLSContent(resolvedURL)) 后缀.\(URL(string: resolvedURL)?.pathExtension.lowercased() ?? "")")
        }
        // 备机回退直连地址（两挂载点+标记晚到重挂
        // 共用）：经代理预热失败回退原始直连预热
        // （采集直链代理 load No response、直连
        // 可播）；HLS 代理失败直连会丢净化/分片
        // 代理口径，不回退。
        let standbyFallbackURLString =
            PrebufferCacheService.isOwnProxyURL(finalURL)
            && !PrebufferCacheService.isHLS(resolvedURL)
            && PrebufferCacheService
                .validatedHTTPURL(resolvedURL) != nil
            ? resolvedURL : nil
        // 社区片头尾晚到守望：预备时未知（有界等
        // 预热超时/身份未登记/多版待选）先按文件头
        // 备，标记到齐后把备机起播点修正到片头尾
        // （已挂载同址重 load、未挂载改登记供串行
        // 链挂载读），切集不再文件头起播 1 秒再
        // 社区 seek。手动片头已设/自动标记关不守望。
        // 串行拉取锚点停在文件头是片头尾的超集
        // （含片头段），不重启拉取浪费已拉字节。
        if manualIntroSeconds == 0,
           communityMarkers.introEnd == nil,
           AppSettings.theOtherDBMarkers {
            watchLateCommunityMarker(
                key: key, index: index, source: source,
                fallbackURLString: standbyFallbackURLString)
        }
        let kind = PrebufferCacheService.isHLSContent(resolvedURL)
            ? "HLS" : "直链"
        if source == "预载下一集" {
            // 串行链：解析完成不释放预载闸门，正式预缓存
            // 保持暂停/已完成，依次静默5秒→首段16MB→
            // 备机挂载→静默5秒；释放闸门后才进下一集
            // 200MB阶段。若正式预缓存是兜底未拉完，释放
            // 后它先恢复，200MB阶段真让路等它真正拉完。
            let isHLS = PrebufferCacheService
                .isHLSContent(resolvedURL)
                || PrebufferCacheService.isHLSContent(finalURL)
            let sparseIdentity = (!isHLS
                && SparseMediaCache.cacheKey(
                    fromProxyURL: finalURL) != nil)
                ? preparedIdentity : nil
            // 百分比母=首段目标（byteLimit 已是
            // 首段 16MB）；无稀疏落盘直链走 heads
            // 兜底（封顶 32MB，续拉同样受限并在
            // 诊断明说），其余宿主续拉到 200MB。
            let effectiveTarget = byteLimit
            // 串行拉取终点认本集有效片尾（手动优先/
            // 社区 credits），与正式预缓存范围同终点。
            let outroSeconds = effectiveOutroSeconds
            // 下一集时长估算：同剧集时长接近，用本集
            // 时长估片头落点字节/片尾终点比例。
            let estimatedDurationSeconds =
                lastKnownDurationSeconds
            let reportProgress: @Sendable (Int, Int64) -> Void = {
                [weak self] bytes, total in
                Task { @MainActor in
                    guard let self else { return }
                    // 登记不在也暂存进度：旧版 guard 登记
                    // 存在直接丢弃，登记被删后首段进度
                    // 永不回写、轮询必等满 8 秒。
                    if bytes > (self.pendingPreparedFetchedBytes[key]
                        ?? 0) {
                        self.pendingPreparedFetchedBytes[key] = bytes
                    }
                    if var prepared = self.preparedPlaybacks[key],
                       bytes > prepared.fetchedBytes {
                        prepared.fetchedBytes = bytes
                        self.preparedPlaybacks[key] = prepared
                    }
                    PreloadProgressModel.shared.update(
                        key: key,
                        fraction: PreloadProgressMath.fraction(
                            fetchedBytes: bytes,
                            targetBytes: effectiveTarget,
                            totalBytes: total),
                        fetchedBytes: bytes,
                        targetBytes: effectiveTarget,
                        totalBytes: total)
                }
            }
            let continuationTarget =
                PreloadProgressMath
                    .nextEpisodeStandbyBufferByteLimit
            let reportContinuation: @Sendable (Int, Int64) -> Void = {
                [weak self] bytes, total in
                Task { @MainActor in
                    guard let self else { return }
                    if bytes > (self.pendingPreparedFetchedBytes[key]
                        ?? 0) {
                        self.pendingPreparedFetchedBytes[key] = bytes
                    }
                    if var prepared = self.preparedPlaybacks[key],
                       bytes > prepared.fetchedBytes {
                        prepared.fetchedBytes = bytes
                        self.preparedPlaybacks[key] = prepared
                    }
                    _ = total
                }
            }
            // 首段与200MB同一拉取器、同一锚点、同一爬坡、
            // 同一让路/超时，只是目标量不同：先拉到16MB
            // 检查点挂备机，静默5秒后同一函数续拉到
            // 200MB。取消旧首段15秒超时/固定2MB/s/单路
            // 特殊档；网盘直链不分provider，极速只是HLS
            // 形态差异。检查点保留是为挂备机时宿主停拉，
            // 不是另一套拉取逻辑。
            func serialPull(
                limit: Int,
                report: @escaping @Sendable (Int, Int64) -> Void
            ) async -> Int {
                if isHLS {
                    return await PrebufferCacheService.shared
                        .prefetchHead(
                            urlString: finalURL,
                            headers: headers,
                            byteLimit: limit,
                            outroSeconds: outroSeconds,
                            introSeconds: introSeconds,
                            yieldToFormalPlayback: true,
                            stopAtCacheLimit: true,
                            onProgress: { bytes in
                                report(bytes, 0)
                            })
                }
                if let sparseIdentity {
                    let duration = estimatedDurationSeconds
                    let endFraction = duration > Double(outroSeconds) + 10
                        ? (duration - Double(outroSeconds))
                            / duration
                        : 1
                    return await SparseMediaCache.shared
                        .prefetchHeadBlocks(
                            identity: sparseIdentity,
                            upstreamString: resolvedURL,
                            headers: headers,
                            byteLimit: limit,
                            yieldToFormalPlayback: true,
                            endFraction: endFraction,
                            stopAtCacheLimit: true,
                            introSeconds: introSeconds,
                            estimatedDurationSeconds:
                                estimatedDurationSeconds,
                            onProgress: report)
                }
                return await PrebufferCacheService.shared
                    .prefetchHead(
                        urlString: resolvedURL,
                        headers: headers,
                        byteLimit: limit,
                        outroSeconds: outroSeconds,
                        introSeconds: introSeconds,
                        yieldToFormalPlayback: true,
                        stopAtCacheLimit: true,
                        onProgress: { bytes in
                            report(bytes, 0)
                        })
            }
            let serialKey = preparedIdentity.map {
                PrebufferCacheService.cacheKey(for: $0)
            }
            guard await SparseMediaCache.shared.waitSerialQuiet(
                stage: .quietAfterPrecache, key: serialKey)
            else { return false }
            SparseMediaCache.shared.beginSerialPullStage(
                .nextHead, key: serialKey,
                reason: "第\(index + 1)集首段16MB爬坡")
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)串行首段启动 第\(index + 1)集 \(kind) 起播点\(introSeconds)s 首段目标\(effectiveTarget / 1024 / 1024)MB 爬坡2→4→8→16→全速 解析耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms "
                + SparseMediaCache.shared.serialPullStageNote)
            CrashLogStore.breadcrumb(
                "预载下一集串行首段开始 第\(index + 1)集")
            let fetched = await serialPull(
                limit: effectiveTarget, report: reportProgress)
            guard !Task.isCancelled else { return false }
            CrashLogStore.breadcrumb(
                "预载下一集串行首段完成 第\(index + 1)集 "
                + "已拉\(fetched / 1024)KB")
            // 延后面包屑紧跟首段完成：此前它排在
            // 登记更新/诊断字符串之后，三次崩溃都
            // 没等到它，分不清崩在同步段还是并发
            // 线程；前移后末条即定性。
            CrashLogStore.breadcrumb(
                "首段完成进入备机挂载阶段 第\(index + 1)集")
            // 先拷贝出登记改完写回：可选链赋值
            // `dict[key]?.prop = max(dict[key]?.prop…)` 在
            // modify 访问持有期间求值 RHS 并读同一字典，
            // Swift exclusivity 运行时 abort（swift_beginAccess，
            // 2026-12-22 15:00 诊断信号栈定性：首段完成
            // 延后窗内、挂备机前必崩，与并发无关）。
            pendingPreparedFetchedBytes[key] = max(
                pendingPreparedFetchedBytes[key] ?? 0, fetched)
            if var prepared = preparedPlaybacks[key] {
                prepared.prewarmed = false
                prepared.fetchedBytes =
                    max(prepared.fetchedBytes, fetched)
                preparedPlaybacks[key] = prepared
            }
            reportProgress(fetched, 0)
            AppDiagnosticStore.shared.preloadRealDataSection =
                "\(source) 第\(index + 1)集 \(kind)"
                + " 串行首段\(fetched / 1024)KB/目标\(effectiveTarget / 1024 / 1024)MB 爬坡 下一集200MB封顶"
                + " 地址形态\(PrebufferCacheService.isOwnProxyURL(finalURL) ? (SparseMediaCache.cacheKey(fromProxyURL: finalURL) != nil ? "自家缓存代理" : "自家纯转发代理无k") : "直连")"
                + " @\(ISO8601DateFormatter().string(from: Date()))"
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)串行首段\(fetched > 0 ? "完成就绪" : "0KB") 第\(index + 1)集 首段\(fetched / 1024)KB 总耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms "
                + SparseMediaCache.shared.serialPullStageNote)
            // 首段拉完立即挂备机：删除旧5秒隔离、挂载
            // 健康复查20秒与续拉错峰15秒叠门。备机字幕
            // advance=0，挂载后静默5秒再进200MB阶段。
            SparseMediaCache.shared.beginSerialPullStage(
                .standbyMount, key: serialKey,
                reason: "第\(index + 1)集备机挂载")
            CrashLogStore.breadcrumb(
                "首段完成挂备机调用 第\(index + 1)集 "
                + SparseMediaCache.shared.formalHealthNote)
            // 挂载起播点读登记最新值：社区标记在
            // 首段拉取期间晚到时守望已修正登记，
            // 不用预备时捕获的文件头旧点挂机。
            let mountStart = preparedPlaybacks[key]?
                .standbyStartPosition ?? standbyStart
            AetherPlayerSessionController.preloadStandby(
                url: standbyURL, headers: headers,
                subtitles: subtitles, source: source,
                startPosition: mountStart,
                showKeys: showNameCandidates,
                fallbackURLString: standbyFallbackURLString,
                episodeIndex: index)
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)备机挂上秒切 第\(index + 1)集 \(kind) 起播点\(Int(mountStart))s 首段\(fetched / 1024)KB secondary 领先门30s")
            CrashLogStore.breadcrumb(
                "预载下一集备机挂上 第\(index + 1)集")
            // 备机只管秒切，200MB 预缓存宿主续拉：
            // 在本预备任务内 await，切集消费/退出
            // 取消 prepareTasks 即停续拉，正式
            // 预缓存从已落盘前沿接管；续拉期间
            // 登记已可消费，点播不等续拉完成。
            preloadSucceeded = true
            guard await SparseMediaCache.shared.waitSerialQuiet(
                stage: .quietAfterStandby, key: serialKey)
            else { return true }
            gateReleased = true
            SparseMediaCache.shared
                .endPreloadPriority(generation: gate)
            SparseMediaCache.shared.beginSerialPullStage(
                .nextPrecache, key: serialKey,
                reason: "第\(index + 1)集200MB爬坡")
            let continuationStartedAt = Date()
            let cacheAtStart =
                SparseMediaCache.shared.totalCachedBytes()
            let cacheLimit =
                PrebufferCacheService.shared.currentLimitBytes
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)串行下一集200MB预缓存开始 第\(index + 1)集 \(kind) 目标\(continuationTarget / 1024 / 1024)MB封顶 爬坡2→4→8→16→全速 现有缓存\(cacheAtStart / 1024 / 1024)MB/上限\(cacheLimit / 1024 / 1024)MB\(isHLS || sparseIdentity != nil ? "" : " heads兜底封顶32MB") "
                + SparseMediaCache.shared.serialPullStageNote)
            CrashLogStore.breadcrumb(
                "预载下一集串行200MB开始 第\(index + 1)集")
            // 续拉单独持保活租约：首段/备机闸门已
            // 释放，正式暂停切后台时续拉不被系统挂起。
            BackgroundKeepAlive.shared.begin(.preload)
            // 备机回退直连后恢复宿主续拉（项3）：
            // 旧防双拉监测到回退即取消续拉，百度
            // ep6 只备 16MB 首段，接管超时正式绕
            // 代理不吃已拉缓存卡顿。备机直连只缓冲
            // 起播点附近就 pause、不拉满 200MB，
            // 防双拉是误判——改监测到回退取消不限
            // 速轮、重启单路限速 2MB/s 轮继续落盘
            // （已落盘块复用计数不重拉），让路门与
            // 备机 demand 真停同集续拉压竞争。只
            // 重启一次；外层取消（切集消费/退出）
            // 不重启；已达目标不重启。
            // 备机回退直连不重启/不改档：200MB阶段统一
            // 串行爬坡，正式demand独占/卡顿/lead见底
            // 真让路，备机demand与宿主拉取同块单飞。
            let continued = await serialPull(
                limit: continuationTarget,
                report: reportContinuation)
            BackgroundKeepAlive.shared.end(.preload)
            pendingPreparedFetchedBytes[key] = max(
                pendingPreparedFetchedBytes[key] ?? 0, continued)
            if var prepared = preparedPlaybacks[key] {
                prepared.fetchedBytes =
                    max(prepared.fetchedBytes, continued)
                preparedPlaybacks[key] = prepared
            }
            AppDiagnosticStore.shared.preloadRealDataSection =
                "\(source) 第\(index + 1)集 \(kind)"
                + " 宿主续拉已备\(continued / 1024)KB/目标\(continuationTarget / 1024 / 1024)MB封顶"
                + " 地址形态\(PrebufferCacheService.isOwnProxyURL(finalURL) ? (SparseMediaCache.cacheKey(fromProxyURL: finalURL) != nil ? "自家缓存代理" : "自家纯转发代理无k") : "直连")"
                + " @\(ISO8601DateFormatter().string(from: Date()))"
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)串行下一集200MB预缓存\(Task.isCancelled ? "取消" : "结束") 第\(index + 1)集 已备\(continued / 1024)KB/目标\(continuationTarget / 1024 / 1024)MB封顶 现有缓存\(SparseMediaCache.shared.totalCachedBytes() / 1024 / 1024)MB/上限\(cacheLimit / 1024 / 1024)MB\(AetherPlayerSessionController.standbyDirectFallback(for: finalURL) ? " 备机直连限速续拉" : "") 耗时\(Int(Date().timeIntervalSince(continuationStartedAt) * 1000))ms")
            CrashLogStore.breadcrumb(
                "预载下一集串行200MB\(Task.isCancelled ? "取消" : "结束") 第\(index + 1)集 已备\(continued / 1024)KB")
            SparseMediaCache.shared.endSerialPullStage(
                .nextPrecache, key: serialKey)
            return true
        }
        SparseMediaCache.shared.beginSerialPullStage(
            .detailStandby,
            key: preparedIdentity.map {
                PrebufferCacheService.cacheKey(for: $0)
            },
            reason: "第\(index + 1)集详情备机 无正式播放竞争")
        AetherPlayerSessionController.preloadStandby(
            url: standbyURL, headers: headers,
            subtitles: subtitles, source: source,
            startPosition: preparedPlaybacks[key]?
                .standbyStartPosition ?? standbyStart,
            showKeys: showNameCandidates,
            fallbackURLString: standbyFallbackURLString,
            episodeIndex: index)
        AppDiagnosticStore.shared.appendPreloadNote(
            "\(source)备机引擎预热启动 第\(index + 1)集 \(kind) 起播点\(Int(standbyStart))s\(standbyStart > effectiveIntroSeconds ? "(续播点)" : manualIntroSeconds > 0 ? "(手动片头点)" : communityMarkers.introEnd != nil ? "(社区片头尾)" : "(文件头)") 详情无正式播放备机秒切 领先门30s 总耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms")
        AppDiagnosticStore.shared.preloadRealDataSection =
            "\(source) 第\(index + 1)集 \(kind)"
            + " 详情备机预热"
            + " 地址形态\(PrebufferCacheService.isOwnProxyURL(finalURL) ? (SparseMediaCache.cacheKey(fromProxyURL: finalURL) != nil ? "自家缓存代理" : "自家纯转发代理无k") : "直连")"
            + " @\(ISO8601DateFormatter().string(from: Date()))"
        // 预热已启动即预备成功：百分比等备机完成
        // 置 100%（watchPreloadReady），备机失败由
        // watch 判死后调度限次重备/切集正式解析。
        preloadSucceeded = true
        return true
    }

    /// 社区片头尾晚到守望：预备登记后每 2 秒窥
    /// 预热仓（身份可能晚登记、预热可能晚落仓），
    /// 片头尾到齐即把备机起播点从文件头修正到
    /// 片头尾，与正式起播同点。已挂载备机同址
    /// 起播点变化重 load（load 初始定位，不接管
    /// 补 seek）；未挂载只改登记，串行链挂载读
    /// 新点。登记被消费/作废、本集已正式播放、
    /// 自动标记被关、手动片头后设即停；最长守
    /// 240 秒（下一集预载到切集窗内），多版选版
    /// 仍歧义时不修正、正式晚到 seek 兜底。
    private func watchLateCommunityMarker(
        key: String, index: Int, source: String,
        fallbackURLString: String?
    ) {
        markerWatchTasks[key]?.cancel()
        markerWatchTasks[key] = Task { [weak self] in
            for _ in 0..<120 {
                try? await Task.sleep(
                    nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled,
                      AppSettings.theOtherDBMarkers,
                      AppSettings.skipMarks(
                        anyOf: self.showNameCandidates)
                        .intro == 0,
                      var prepared =
                        self.preparedPlaybacks[key],
                      prepared.index == index,
                      !(self.isPlaying
                        && self.selectedEpisodeIndex
                            == index)
                else { return }
                guard let identity = self
                    .theOtherDBIdentitiesByIndex[index]
                else { continue }
                let markers = TheOtherDBPrewarm.shared
                    .knownMarkers(
                        for: identity,
                        durationHint:
                            self.lastKnownDurationSeconds)
                guard let introEnd = TheOtherDBIntroPolicy
                    .validated(markers.introEnd)
                else { continue }
                let desired = max(
                    prepared.standbyStartPosition, introEnd)
                guard desired
                    - prepared.standbyStartPosition > 2
                else { return }
                let oldStart = prepared.standbyStartPosition
                prepared.standbyStartPosition = desired
                self.preparedPlaybacks[key] = prepared
                let mounted = AetherPlayerSessionController
                    .standbyMounted(for: prepared.playURL)
                if mounted,
                   let standbyURL = URL(
                    string: prepared.playURL) {
                    AetherPlayerSessionController
                        .preloadStandby(
                            url: standbyURL,
                            headers: prepared.headers,
                            subtitles: prepared.subtitles,
                            source: source,
                            startPosition: desired,
                            showKeys:
                                self.showNameCandidates,
                            fallbackURLString:
                                fallbackURLString,
                            episodeIndex: index)
                }
                AppDiagnosticStore.shared.appendPreloadNote(
                    "\(source)社区片头尾晚到修正 第\(index + 1)集 备机点\(Int(oldStart))s→\(Int(desired))s \(mounted ? "已挂载同址重load" : "未挂载改登记挂载读新点") 与正式起播同点")
                return
            }
        }
    }

    /// Spider 地址解析（35 秒超时），正式起播与预载共用。
    private func resolveSpiderPlayback(
        source: SourceBean, flag: String, episodeID: String
    ) async throws -> SpiderPlaybackResult {
        try await withThrowingTaskGroup(of: SpiderPlaybackResult.self) { group in
            group.addTask {
                try await self.sourceService.resolvePlayback(
                    sourceBean: source, flag: flag, episodeID: episodeID)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 35_000_000_000)
                throw NSError(
                    domain: "YMBoxPlaybackResolve", code: -1001,
                    userInfo: [NSLocalizedDescriptionKey: "解析播放地址超时，请重试或换源"])
            }
            guard let first = try await group.next() else {
                throw NSError(
                    domain: "YMBoxPlaybackResolve", code: -1002,
                    userInfo: [NSLocalizedDescriptionKey: "解析播放地址失败，请重试或换源"])
            }
            group.cancelAll()
            return first
        }
    }

    /// 退出播放回详情：恢复最近消费的预备地址供短时
    /// 再点播复用，并重触发详情预载。
    /// 30 分钟外不恢复（用户 2026-12-15 定），走正常预载/解析。
    func restorePreparedAfterExit() {
        if let last = lastConsumedPrepared,
           Date().timeIntervalSince(last.prepared.preparedAt) < 1800,
           preparedPlaybacks[last.key] == nil {
            var restored = last.prepared
            // 备机点对齐退出进度：旧版保留旧备机点，
            // 详情预载见续播点差>2s 作废恢复的预备
            // 重新解析，续播白等一轮。
            restored.standbyStartPosition = max(
                resumeSeconds, currentPlaybackSeconds(),
                restored.standbyStartPosition)
            preparedPlaybacks[last.key] = restored
            AppDiagnosticStore.shared.appendPreloadNote(
                "退出恢复预备地址 备好\(Int(Date().timeIntervalSince(last.prepared.preparedAt)))s前 短时再点播免解析")
        }
        scheduleDetailPreload()
    }

    /// 残留预载取消（2026-12-21 18:52 诊断）：
    /// 上一集详情预载续拉在切到下一集后仍跑
    /// （第 12 集续拉总耗时 253 秒、切第 13 集
    /// 后还在拉，被领先见底反复真停又重拉，
    /// 与正式起播抢同一上游，首帧等 25 秒）。
    /// 消费/等待某一集时取消其他集在途预备，
    /// 本集续拉保留（即当前集片头预缓存）。
    private func cancelResidualPreloads(
        exceptKey: String, reason: String) {
        var cancelled = 0
        for (key, task) in prepareTasks where key != exceptKey {
            task.cancel()
            prepareTasks.removeValue(forKey: key)
            cancelled += 1
        }
        if let armed = detailPreloadArmedKey, armed != exceptKey {
            detailPreloadTask?.cancel()
            detailPreloadTask = nil
            detailPreloadArmedKey = nil
            cancelled += 1
        }
        if let armed = nextPreloadArmedKey, armed != exceptKey {
            nextPreloadTask?.cancel()
            nextPreloadTask = nil
            nextPreloadArmedKey = nil
            cancelled += 1
        }
        if cancelled > 0 {
            AppDiagnosticStore.shared.appendPreloadNote(
                "残留预载取消 \(cancelled)个 来源\(reason)")
        }
    }

    func cancelPreloads(clearPrepared: Bool = false) {
        PreloadProgressModel.shared.clear()
        // 无备机后 cancelStandby 为兜底清理
        // （旧会话残留备机），正常恒无备机可取消。
        AetherPlayerSessionController.cancelStandby(
            reason: "取消预载")
        for task in prepareTasks.values { task.cancel() }
        prepareTasks = [:]
        detailPreloadTask?.cancel()
        detailPreloadTask = nil
        detailPreloadArmedKey = nil
        nextPreloadTask?.cancel()
        nextPreloadTask = nil
        nextPreloadArmedKey = nil
        if clearPrepared {
            preparedPlaybacks = [:]
            pendingPreparedFetchedBytes = [:]
            nextPreloadZeroKBKey = nil
            nextPreloadZeroKBReprepares = 0
            nextPreloadZeroKBGaveUpKey = nil
            nextPreloadLastFailAt = nil
        }
    }

    /// 把 Spider 的剧集 id 解析为真实媒体地址；普通源保持原有直连行为。
    private func beginPlayback(episodeID: String, flag: String,
                               reason: String = "未知") {
        playbackResolveTask?.cancel()
        let token = UUID()
        playbackResolveToken = token
        sourceSubtitles = []
        playbackArtworkURL = nil
        errorMessage = nil
        playbackNotice = nil
        AppDiagnosticStore.shared.resolveNote = ""
        AppDiagnosticStore.shared.startupTimingNote = ""
        resolveElapsedMs = nil

        AetherPlayerSessionController.noteEpisodeIndex(
            selectedEpisodeIndex)
        CrashLogStore.breadcrumb(
            "起播解析 第\(selectedEpisodeIndex + 1)集 来源\(reason)")
        beginResolveTracking(reason: reason)
        let key = preparedKey(flag: flag, index: selectedEpisodeIndex,
                              episodeID: episodeID)
        if consumePreparedIfFresh(key: key, reason: reason) { return }
        // 键不匹配兜底：自动切集时线路已被自动换线改名/
        // 集 id 刷新变化，预备键 flag|index|episodeID 对
        // 不上但同集预备已就绪（备机可接管/已落盘），
        // 按集号消费，不白白重解析丢备机。
        if let fallback = preparedPlaybacks.first(where: {
            $0.value.index == selectedEpisodeIndex
                && $0.key != key
                && ($0.value.fetchedBytes > 0 || $0.value.prewarmed
                    || AetherPlayerSessionController.standbyReady(
                        for: $0.value.playURL)
                    || AetherPlayerSessionController.standbyAdoptable(
                        for: $0.value.playURL))
        }), consumePreparedIfFresh(key: fallback.key, reason: reason) {
            AppDiagnosticStore.shared.appendPreloadNote(
                "预载键不匹配按集号消费 第\(selectedEpisodeIndex + 1)集 预备线路\(fallback.value.flag) 当前线路\(flag)")
            return
        }

        // 在途预载复用：详情预载/预载下一集正在解析同一集
        // 时等待其结果消费，不取消、不重复解析（旧版点播
        // 取消在途预载再正式解析同一地址，白等一轮）。
        // fail-open 重解析不等待：它要的正是新鲜地址。
        if reason != "fail-open重解析",
           let inflight = prepareTasks[key] {
            cancelResidualPreloads(exceptKey: key, reason: reason)
            AppDiagnosticStore.shared.appendPreloadNote(
                "等待在途预载复用 第\(selectedEpisodeIndex + 1)集 来源\(reason)")
            // 切集即提升：该集已是正式目标，预载不再
            // 按下一集口径让路/被卡顿真停（14:17 切
            // 第6集时首段正被让路+断块拖住）。
            SparseMediaCache.shared.promotePreloadToFormal(
                identity: cacheIdentity(
                    flag: flag, index: selectedEpisodeIndex,
                    episodeID: episodeID))
            // 等待在途期间保留上一集尾帧，不卸载播放器挂占位。
            // 等待封顶 8 秒：旧版无上限等整份首段拉完，
            // 慢源/断块时解析占位 20 秒+不出画；正式
            // 解析本身约 0.4 秒，超时取消在途预载转
            // 正式解析，已落盘块经代理命中不浪费。
            playbackResolveTask = Task { [weak self] in
                // 等待期间轮询预备登记：首段落盘登记
                // 即可消费，旧版只等在途任务整份结束
                // 才复查，等满 8 秒超时、又正式解析
                // 10.7 秒（2026-12-21 16:15 诊断）。
                // 就绪判定无副作用：0KB 时不消费、
                // 不清登记，继续等首段；登记可消费
                // 即刻消费，不等任务收尾。
                let deadline = Date().addingTimeInterval(8)
                var finished = false
                while Date() < deadline {
                    guard let self, !Task.isCancelled,
                          self.playbackResolveToken == token
                    else { return }
                    if self.preparedIsConsumable(key: key) {
                        AppDiagnosticStore.shared
                            .appendPreloadNote(
                                "等待中预备就绪即消费 第\(self.selectedEpisodeIndex + 1)集 来源\(reason)")
                        if self.consumePreparedIfFresh(
                            key: key, reason: reason) {
                            return
                        }
                        finished = true
                        break
                    }
                    if self.prepareTasks[key] == nil {
                        finished = true
                        break
                    }
                    try? await Task.sleep(
                        nanoseconds: 200_000_000)
                }
                guard let self, !Task.isCancelled,
                      self.playbackResolveToken == token else { return }
                // 轮询收尾强制删死登记：等满/在途结束仍
                // 0KB 不再保留，否则残留登记挡后续重备。
                if self.consumePreparedIfFresh(
                    key: key, reason: reason,
                    keepRegistrationIfInflight: false) {
                    return
                }
                _ = inflight
                if !finished {
                    self.prepareTasks[key]?.cancel()
                    self.prepareTasks.removeValue(forKey: key)
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "等待在途预载超时8s 第\(self.selectedEpisodeIndex + 1)集 来源\(reason) 转正式解析")
                } else {
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "在途预载未备成 第\(self.selectedEpisodeIndex + 1)集 来源\(reason) 转正式解析")
                }
                self.formalResolve(episodeID: episodeID, flag: flag,
                                   token: token)
            }
            return
        }

        AppDiagnosticStore.shared.appendPreloadNote(
            "预载未命中 第\(selectedEpisodeIndex + 1)集 无预备结果 来源\(reason) 走正式解析"
            + " 已备集[\(preparedPlaybacks.values.map { String($0.index + 1) }.sorted().joined(separator: ","))]"
            + " 在途\(prepareTasks.count)个")
        // 预载未命中：取消其他在途预载，否则它与正式解析
        // 在网关队列/带宽上重复竞争。已预备好的其他集保留。
        cancelPreloads()
        formalResolve(episodeID: episodeID, flag: flag, token: token)
    }

    /// 预备登记可消费判定（纯函数、无副作用）：等待
    /// 在途预载期间轮询用，不得像消费那样清登记。
    /// 无备机：首段已落盘（>0）即可消费正式 load
    /// 命中缓存；0KB 不消费（地址多半已死/代理
    /// 不通）；备好超过 30 分钟过期不消费。
    static func preparedIsConsumable(
        fetchedBytes: Int, ageSeconds: TimeInterval
    ) -> Bool {
        if ageSeconds >= 1800 { return false }
        return fetchedBytes > 0
    }

    private func preparedIsConsumable(key: String) -> Bool {
        guard let prepared = preparedPlaybacks[key]
        else { return false }
        // 备机就绪/在途可消费接管；慢速首段落盘
        // >0 同样可消费正式 load 命中缓存兜底。
        if (AetherPlayerSessionController.standbyReady(
                for: prepared.playURL)
            || AetherPlayerSessionController.standbyAdoptable(
                for: prepared.playURL)
            || AetherPlayerSessionController.standbyInFlight(
                for: prepared.playURL)),
           Date().timeIntervalSince(prepared.preparedAt) < 1800 {
            return true
        }
        return Self.preparedIsConsumable(
            fetchedBytes: max(
                prepared.fetchedBytes,
                pendingPreparedFetchedBytes[key] ?? 0),
            ageSeconds: Date().timeIntervalSince(
                prepared.preparedAt))
    }

    /// 预载命中消费：地址已解析/净化/代理改写、片头已落盘，
    /// 直接起播不重复解析。过期（>30 分钟）不消费返回 false。
    private func consumePreparedIfFresh(
        key: String, reason: String,
        keepRegistrationIfInflight: Bool = true) -> Bool {
        if let prepared = preparedPlaybacks[key],
           Date().timeIntervalSince(prepared.preparedAt) >= 1800 {
            AppDiagnosticStore.shared.appendPreloadNote(
                "预载过期未消费 第\(selectedEpisodeIndex + 1)集 备好\(Int(Date().timeIntervalSince(prepared.preparedAt)))s前 来源\(reason) 重新解析")
            preparedPlaybacks.removeValue(forKey: key)
            return false
        }
        guard var prepared = preparedPlaybacks[key] else { return false }
        // 有效已拉量取登记与进度暂存 max：登记曾被
        // 删/进度回写迟到时不误判 0KB。
        prepared.fetchedBytes = max(
            prepared.fetchedBytes,
            pendingPreparedFetchedBytes[key] ?? 0)
        // 备机已失败的预备地址不消费：一次性地址
        // 已被备机消费，正式同址 load 必 404，
        // 判未命中直接重新解析（重试点播才播的根）。
        if AetherPlayerSessionController.standbyFailed(
            for: prepared.playURL) {
            AppDiagnosticStore.shared.appendPreloadNote(
                "预载备机失败不消费 第\(selectedEpisodeIndex + 1)集 重新解析新鲜地址 来源\(reason)")
            preparedPlaybacks.removeValue(forKey: key)
            return false
        }
        // 预拉 0KB：命中地址多半已死/代理不通，
        // 无备机兜底，消费必 load 失败 fail-open
        // 黑屏缓冲。判未命中重新解析新鲜地址，
        // 尾帧保留不挂黑屏占位。
        if prepared.fetchedBytes == 0,
           !prepared.prewarmed,
           !AetherPlayerSessionController.standbyReady(
               for: prepared.playURL),
           !AetherPlayerSessionController.standbyAdoptable(
               for: prepared.playURL),
           !AetherPlayerSessionController.standbyInFlight(
               for: prepared.playURL) {
            // 在途预备不删登记：旧版此处删登记，随后
            // 在途轮询查不到登记、首段进度回写被
            // guard 丢弃，永不可消费必等满 8 秒再
            // 正式解析。保留登记等首段落盘即消费；
            // 无在途任务才是死预备，删登记重解析。
            if keepRegistrationIfInflight,
               prepareTasks[key] != nil {
                AppDiagnosticStore.shared.appendPreloadNote(
                    "预载0KB登记保留在途轮询 第\(selectedEpisodeIndex + 1)集 来源\(reason) 首段落盘即消费")
                return false
            }
            AppDiagnosticStore.shared.appendPreloadNote(
                "预载未备成不消费 第\(selectedEpisodeIndex + 1)集 预拉0KB无备机 来源\(reason) 重新解析")
            preparedPlaybacks.removeValue(forKey: key)
            pendingPreparedFetchedBytes.removeValue(forKey: key)
            return false
        }
        AppDiagnosticStore.shared.appendPreloadNote(
            "预载命中消费 第\(selectedEpisodeIndex + 1)集 备好\(Int(Date().timeIntervalSince(prepared.preparedAt)))s前 解析0ms 来源\(reason)")
        cancelResidualPreloads(exceptKey: key, reason: reason)
        // 消费后备机接管转主机持续拉转正式预
        // 缓存口径，已落盘量保留在缓存条。
        prepareTasks[key]?.cancel()
        prepareTasks.removeValue(forKey: key)
        preparedPlaybacks.removeValue(forKey: key)
        pendingPreparedFetchedBytes.removeValue(forKey: key)
        PreloadProgressModel.shared.clear(key: key)
        lastConsumedPrepared = (key, prepared)
        lastPreloadHitKey = key
        lastPreloadHitAt = Date()
        playbackHeaders = prepared.headers
        sourceSubtitles = prepared.subtitles
        playbackArtworkURL = prepared.artworkURL
        playbackNotice = prepared.notice
        if prepared.spiderQualityOptions.count > 1 {
            applySpiderQualityOptions(prepared.spiderQualityOptions,
                                      automaticURL: prepared.qualityBaseURL)
        } else {
            updateQualityOptions(for: prepared.qualityBaseURL,
                                 resetSelection: true)
        }
        purifyTask?.cancel()
        purifyToken = UUID()
        if rawPlayURL != prepared.qualityBaseURL {
            cacheRetryTried = false
            rawRetryTried = false
            directRetryTried = false
        }
        rawPlayURL = prepared.qualityBaseURL
        lastLocalProxy = prepared.localProxy
        AppDiagnosticStore.shared.resolveNote =
            prepared.diagnostic ?? ""
        playbackDiagnostic = Self.diagnostic(
            stage: "预载", urlString: prepared.playURL)
        AppDiagnosticStore.shared.startupTimingNote =
            "预载命中 解析0ms · 净化/代理0ms（预载期完成）"
        AppDiagnosticStore.shared.appendCacheNote(
            "地址发布 预载命中 已拉\(prepared.fetchedBytes / 1024)KB"
            + " k\(SparseMediaCache.cacheKey(fromProxyURL: prepared.playURL) != nil)"
            + " 地址\(AppDiagnosticStore.maskedURL(prepared.playURL))")
        // 预载命中降探测标记：正式 load 同地址走
        // 2MiB/2s（文件头+落点已落盘），冷起播不变。
        AetherPlayerSessionController.notePreloadHit(
            urlString: prepared.playURL)
        assignPlayUrl(prepared.playURL)
        endResolveTracking(outcome: "预载命中不挂占位")
        return true
    }

    /// 正式解析起播（预载未命中/在途未备成/fail-open 共用）。
    private func formalResolve(episodeID: String, flag: String,
                               token: UUID) {
        guard let sourceKey = vodInfo?.sourceKey,
              let source = ApiConfig.shared.getSource(key: sourceKey) else {
            playbackHeaders = [:]
            resolveElapsedMs = 0
            publishPlayUrl(selectedPlayableURL(fallback: episodeID))
            return
        }

        if source.type != 3 {
            resolveElapsedMs = 0
            // 采集站（CMS）此前请求头恒空：配置站点 header
            // 不透传，防盗链 CDN 无 UA/Referer 直接拒（网盘
            // 走引擎带头可播、采集直连双引擎失败即此差异）。
            playbackHeaders = source.header
            publishPlayUrl(selectedPlayableURL(fallback: episodeID))
            return
        }

        // 正式解析保留上一集尾帧（首次点播 playUrl 本就为空，
        // 宿主走占位但花瓣/文案同样宽限后才显）。
        let resolveStartedAt = Date()
        playbackResolveTask = Task { [source, episodeID, flag] in
            do {
                // 解析超时兜底：引擎队列塞满/源无响应时 35 秒报错可见，
                // 不让全屏占位无限转圈（表现为点播放没用）。
                let result = try await self.resolveSpiderPlayback(
                    source: source, flag: flag, episodeID: episodeID)
                guard !Task.isCancelled, playbackResolveToken == token else { return }
                resolveElapsedMs = Int(
                    Date().timeIntervalSince(resolveStartedAt) * 1000)
                playbackHeaders = result.headers
                sourceSubtitles = result.subtitles
                playbackArtworkURL = result.artworkURL
                playbackNotice = result.notice
                if result.qualityOptions.count > 1 {
                    applySpiderQualityOptions(result.qualityOptions, automaticURL: result.url)
                } else {
                    updateQualityOptions(for: result.url, resetSelection: true)
                }
                publishPlayUrl(result.url,
                               localProxy: result.localProxy,
                               diagnostic: result.diagnostic)
            } catch {
                guard !Task.isCancelled, playbackResolveToken == token else { return }
                playbackHeaders = [:]
                AppDiagnosticStore.shared.appendPreloadNote(
                    "解析失败原因 \(String(error.localizedDescription.prefix(1000)))")
                endResolveTracking(outcome: "解析失败")
                isPlaying = false
                errorMessage = error.localizedDescription
                playbackResolveFailedCount += 1
            }
        }
    }

    private func applySpiderQualityOptions(
        _ options: [SpiderPlaybackQualityOption],
        automaticURL: String
    ) {
        qualityResolveTask?.cancel()
        qualityResolveTask = nil
        qualityResolveToken = UUID()
        qualityBaseEpisodeURL = automaticURL
        selectedQualityId = PlaybackQualityOption.autoIdentifier

        var merged = [PlaybackQualityOption.auto(url: automaticURL)]
        merged.append(contentsOf: options.enumerated().map { index, option in
            PlaybackQualityOption(
                id: "spider-quality-\(index)-\(option.url)",
                name: option.name,
                url: option.url
            )
        })
        qualityOptions = merged
    }
    
    /// 重置清晰度解析与选择状态。
    private func resetQualityState() {
        qualityResolveTask?.cancel()
        qualityResolveTask = nil
        qualityBaseEpisodeURL = ""
        qualityOptions = []
        selectedQualityId = PlaybackQualityOption.autoIdentifier
        qualityResolveToken = UUID()
    }
    
    private func updateQualityOptions(for episodeURL: String, resetSelection: Bool) {
        let trimmedEpisodeURL = episodeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEpisodeURL.isEmpty else {
            resetQualityState()
            return
        }
        
        // 切换剧集时先取消旧任务，避免异步回写错位。
        qualityResolveTask?.cancel()
        qualityResolveTask = nil
        
        let autoOption = PlaybackQualityOption.auto(url: trimmedEpisodeURL)
        let previousSelected = selectedQualityId
        
        qualityBaseEpisodeURL = trimmedEpisodeURL
        if resetSelection {
            selectedQualityId = PlaybackQualityOption.autoIdentifier
        }
        
        qualityOptions = [autoOption]

        // 夸克极速签名 playlist 不做清晰度二拉：
        // media.m3u8 是单码率清单，起播 3 秒后裸拉
        // 一遍（无头）只可能消费/轮换签名、与分片
        // 拉取竞态，对清晰度菜单无收益（2026-12-25
        // 整链回退后仍 seg400，解析链多拉排查项）。
        if selectedFlag.contains("极速")
            || PrebufferCacheService.isQuarkSignedHLS(
                trimmedEpisodeURL) {
            return
        }

        if let cached = qualityOptionCache[trimmedEpisodeURL] {
            // 缓存命中时直接复用，避免重复网络解析。
            qualityOptions = cached
            if resetSelection || !cached.contains(where: { $0.id == selectedQualityId }) {
                selectedQualityId = PlaybackQualityOption.autoIdentifier
            } else if previousSelected != selectedQualityId && cached.contains(where: { $0.id == previousSelected }) {
                selectedQualityId = previousSelected
            }
            return
        }
        
        let token = UUID()
        qualityResolveToken = token
        qualityResolveTask = Task { [trimmedEpisodeURL, resetSelection, previousSelected] in
            // 清晰度菜单不急：延迟 3s 再抓 master playlist，
            // 不与起播首帧抢同一地址的带宽/连接（旧版起播
            // 同时重复下载 playlist）。切集取消旧任务。
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            let resolved = await resolveQualityOptions(for: trimmedEpisodeURL)
            guard !Task.isCancelled else { return }
            guard qualityResolveToken == token, qualityBaseEpisodeURL == trimmedEpisodeURL else { return }
            guard !resolved.isEmpty else { return }
            
            qualityOptionCache[trimmedEpisodeURL] = resolved
            qualityOptions = resolved
            
            if resetSelection {
                selectedQualityId = PlaybackQualityOption.autoIdentifier
            } else if resolved.contains(where: { $0.id == selectedQualityId }) {
                // 当前选择仍有效，保持不变
            } else if resolved.contains(where: { $0.id == previousSelected }) {
                selectedQualityId = previousSelected
            } else {
                selectedQualityId = PlaybackQualityOption.autoIdentifier
            }
        }
    }
    
    /// 尝试从 HLS 主播放列表解析多清晰度选项。
    private func resolveQualityOptions(for episodeURL: String) async -> [PlaybackQualityOption] {
        guard let url = URL(string: episodeURL), Self.looksLikeHLSURL(url) else { return [] }
        guard let playlist = try? await network.getString(from: episodeURL) else { return [] }
        return Self.parseMasterPlaylist(playlist, masterURL: url)
    }
    
    /// HLS 变体流中间模型。
    private struct HLSVariant {
        let url: String
        let name: String?
        let height: Int?
        let bandwidth: Int?
    }
    
    /// 轻量判断 URL 是否可能是 HLS 播放列表。
    private static func looksLikeHLSURL(_ url: URL) -> Bool {
        let lowercased = url.absoluteString.lowercased()
        if lowercased.contains(".m3u8") { return true }
        let ext = url.pathExtension.lowercased()
        return ext == "m3u8" || ext == "m3u"
    }
    
    /// 解析 HLS 主播放列表并生成清晰度选项。
    /// 仅当解析出 2 个及以上有效变体时才返回（否则不显示清晰度切换）。
    private static func parseMasterPlaylist(_ content: String, masterURL: URL) -> [PlaybackQualityOption] {
        guard content.localizedCaseInsensitiveContains("#EXT-X-STREAM-INF") else { return [] }
        
        let lines = content.components(separatedBy: .newlines)
        var variants: [HLSVariant] = []
        var index = 0
        
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("#EXT-X-STREAM-INF:") else {
                index += 1
                continue
            }
            
            let attributeString = String(line.dropFirst("#EXT-X-STREAM-INF:".count))
            let attributes = parseAttributeMap(attributeString)
            
            var uri: String?
            var nextIndex = index + 1
            while nextIndex < lines.count {
                let candidate = lines[nextIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.isEmpty {
                    nextIndex += 1
                    continue
                }
                if candidate.hasPrefix("#") {
                    nextIndex += 1
                    continue
                }
                uri = candidate
                break
            }
            
            if let uri, !uri.isEmpty {
                let resolvedURL = URL(string: uri, relativeTo: masterURL)?.absoluteURL.absoluteString ?? uri
                let name = attributes["NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let bandwidth = attributes["BANDWIDTH"].flatMap(Int.init)
                let height: Int?
                if let resolution = attributes["RESOLUTION"] {
                    let parts = resolution.split(separator: "x")
                    if parts.count == 2 {
                        height = Int(parts[1])
                    } else {
                        height = nil
                    }
                } else {
                    height = nil
                }
                
                variants.append(HLSVariant(
                    url: resolvedURL,
                    name: name?.isEmpty == true ? nil : name,
                    height: height,
                    bandwidth: bandwidth
                ))
            }
            
            index = nextIndex + 1
        }
        
        guard !variants.isEmpty else { return [] }
        
        var seenURLs = Set<String>()
        let deduped = variants.filter { variant in
            let inserted = seenURLs.insert(variant.url).inserted
            return inserted
        }
        
        let sorted = deduped.sorted { lhs, rhs in
            let lhsHeight = lhs.height ?? -1
            let rhsHeight = rhs.height ?? -1
            if lhsHeight != rhsHeight {
                return lhsHeight > rhsHeight
            }
            let lhsBandwidth = lhs.bandwidth ?? -1
            let rhsBandwidth = rhs.bandwidth ?? -1
            if lhsBandwidth != rhsBandwidth {
                return lhsBandwidth > rhsBandwidth
            }
            return lhs.url < rhs.url
        }
        
        let masterURLString = masterURL.absoluteString
        var displayNameCount: [String: Int] = [:]
        let options = sorted.enumerated().map { offset, variant -> PlaybackQualityOption in
            let baseName: String
            if let name = variant.name, !name.isEmpty {
                baseName = name
            } else if let height = variant.height {
                baseName = "\(height)p"
            } else if let bandwidth = variant.bandwidth, bandwidth > 0 {
                baseName = "\(bandwidth / 1000)K"
            } else {
                baseName = "清晰度\(offset + 1)"
            }
            
            let newCount = (displayNameCount[baseName] ?? 0) + 1
            displayNameCount[baseName] = newCount
            let finalName = newCount > 1 ? "\(baseName) \(newCount)" : baseName
            
            return PlaybackQualityOption(id: variant.url, name: finalName, url: variant.url)
        }.filter { !$0.url.isEmpty && $0.url != masterURLString }
        
        guard options.count >= 2 else { return [] }
        
        var merged = [PlaybackQualityOption.auto(url: masterURLString)]
        merged.append(contentsOf: options)
        return merged
    }
    
    /// 解析 `EXT-X-STREAM-INF` 的属性串为键值字典。
    private static func parseAttributeMap(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        let pairs = splitAttributes(raw)
        for pair in pairs {
            let components = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard components.count == 2 else { continue }
            let key = String(components[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            var value = String(components[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value.removeFirst()
                value.removeLast()
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }
    
    /// 按逗号分隔属性，但保留引号内逗号。
    private static func splitAttributes(_ raw: String) -> [String] {
        var parts: [String] = []
        var buffer = ""
        var inQuotes = false
        
        for char in raw {
            if char == "\"" {
                inQuotes.toggle()
                buffer.append(char)
                continue
            }
            
            if char == "," && !inQuotes {
                let item = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !item.isEmpty {
                    parts.append(item)
                }
                buffer.removeAll(keepingCapacity: true)
                continue
            }
            
            buffer.append(char)
        }
        
        let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            parts.append(tail)
        }
        return parts
    }
}
