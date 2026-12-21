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
        var standbyStartPosition: Double = 0
        var localProxy = false
        var preparedAt = Date()
    }
    private var preparedPlaybacks: [String: PreparedPlayback] = [:]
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
    /// 百分比 100% 判定在途 key：已预备但百分比模型被清
    /// 时可重起 watch 恢复显示，不重复起多个轮询。
    private var preloadWatchKeys: Set<String> = []
    /// 推迟起备机的下一集预备 key（StandbyDeferPolicy）：
    /// 已解析+预拉登记、备机未起，进度 tick 到剩余
    /// 阈值再起；watch 期间不重试备机、不报缓存就绪
    /// 100%，切集消费/取消清掉。
    private var deferredStandbyKeys: Set<String> = []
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
                DetailInfoCache.store(key: cacheKey, info: info)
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
                SparseMediaCache.shared.deleteEpisode(
                    identity: identity,
                    reason: "切集删上一集 第\(previousIndex + 1)集")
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
    private func publishPlayUrl(_ url: String,
                                localProxy: Bool = false,
                                diagnostic: String? = nil,
                                bypassCacheProxy: Bool = false) {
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
        // 夸克极速同其它 HLS 走自家缓存代理落盘预缓存
        // （2026-12-21 用户定：直连无落盘/无缓存条，
        // 改回代理；分片上游拒绝时失败链绕代理直连档
        // 兜底、预载 0KB 回退直连备机，不卡死）。
        // 绕代理直连档必须真绕：旧版 bypass 只挡直链代理，
        // HLS 仍净化+套缓存代理，采集线代理层失败时
        // 直连档与上一档同路必再失败。
        let needsPurify = !bypassCacheProxy
            && M3u8Purifier.shouldPurify(url, flag: selectedFlag)
        let needsProxy = !bypassCacheProxy
            && AppSettings.prebufferToFile
            && PrebufferCacheService.isHLS(url)
        // 百度探活全拒的本地直链代理不可跳过：直连已被
        // 探活+真机双证被拒，跳过等于必失败。
        let needsDirectProxy = !bypassCacheProxy && localProxy
            && !PrebufferCacheService.isHLS(url)
        // 全资源落盘：预缓冲开时直链/网盘/远程直链统一走
        // 本机代理稀疏落盘缓存。
        let needsDirectCache = !bypassCacheProxy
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
            AppDiagnosticStore.shared.appendCacheNote(
                "地址发布 直连"
                + " 绕代理\(bypassCacheProxy)"
                + " 预缓冲\(AppSettings.prebufferToFile)"
                + " 本地代理要求\(localProxy)"
                + " HLS\(PrebufferCacheService.isHLS(url))"
                + " 头名=\(PrebufferCacheService.headerNamesNote(playbackHeaders))"
                + " 地址\(AppDiagnosticStore.maskedURL(url))")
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
            if needsProxy, PrebufferCacheService.isHLS(finalURL),
               let proxied = await PrebufferCacheService.shared
                   .proxiedPlaylistURL(for: finalURL, headers: headers,
                                       cacheIdentity: cacheIdentity) {
                finalURL = proxied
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
        // 备机已用同一代理地址 load 失败过：同地址缓存
        // 重试必重蹈，跳过直进直连档（2026-12-19 诊断
        // 备机 No response 后正式 load 46ms 同样失败）。
        if let current = playUrl,
           AetherPlayerSessionController.standbyFailed(for: current) {
            cacheRetryTried = true
        }
        if allowSameAddressRetry,
           retrySameAddressViaCache(
               progress: max(currentPlaybackSeconds(), 0)) {
            return true
        }
        // 中间档：绕过自家缓存代理、直连上游（spider
        // 回环代理/远程直链）一次。双层回环任一层对
        // Range/连接处理异常时本档可播；本档也失败则
        // 定性上游地址/线路问题，进重解析/换线。
        if !directRetryTried, let raw = rawPlayURL, !raw.isEmpty,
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
        if !rawRetryTried, let episode = info.currentEpisode {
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
        let orderedFlags = info.playFlags
        guard let currentPosition = orderedFlags.firstIndex(of: selectedFlag)
        else { return false }
        let progress = max(currentPlaybackSeconds(), 0)
        for flag in orderedFlags[(currentPosition + 1)...] {
            guard !autoSwitchTriedFlags.contains(flag),
                  let episodes = info.playUrlMap[flag],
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
        guard preparedPlaybacks[key] == nil else {
            AppDiagnosticStore.shared.appendPreloadNote(
                "详情预载跳过 第\(index + 1)集 已预备")
            return
        }
        guard detailPreloadArmedKey != key else { return }
        // 选集/线路已变（如缓存详情先按历史集触发、随后
        // 续播状态/刷新改到将要点播的集）：真取消旧集在途
        // 解析+片头拉取，不让无关集继续抢连接（旧版只取消
        // 外层 Task，prepareTasks 里的解析照跑 24 秒）。
        if let oldKey = detailPreloadArmedKey, oldKey != key {
            prepareTasks[oldKey]?.cancel()
            // 旧目标备机一并取消：换线后旧集备机还占引擎
            // 与上游连接，新目标备机起时才被换掉，期间
            // 双路抢 spider 代理（换线取消误杀/抢连接）。
            AetherPlayerSessionController.cancelStandby(
                reason: "详情预载换目标")
            AppDiagnosticStore.shared.appendPreloadNote(
                "详情预载取消旧集 改预载第\(index + 1)集")
        }
        detailPreloadTask?.cancel()
        detailPreloadArmedKey = key
        detailPreloadTask = Task { [weak self] in
            // 防抖：详情上屏后线路/集/续播状态常在数百毫秒
            // 内连变，等稳定后再触发，只预载将要点播的集。
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let self, !Task.isCancelled,
                  self.detailPreloadArmedKey == key,
                  !self.isPlaying,
                  self.selectedFlag == flag,
                  self.selectedEpisodeIndex == index else { return }
            AppDiagnosticStore.shared.appendPreloadNote(
                "详情预载触发 第\(index + 1)集 档位\(mode) 线路\(flag) 片头上限16MB")
            self.startWatchPreloadReady(
                key: key, index: index, source: "详情预载",
                requirePlayingPrevious: false)
            _ = await self.trackedPrepare(
                key: key, flag: flag, index: index,
                episodeID: episode.url,
                byteLimit: PreloadProgressMath.headTargetBytes,
                source: "详情预载",
                initialLimit: PreloadProgressMath.headTargetBytes)
            if self.detailPreloadArmedKey == key {
                self.detailPreloadArmedKey = nil
            }
        }
    }

    /// 本剧片尾秒数：站点剧名/清洗剧名/TMDB 名三候选
    /// 取最大值，换站后仍读得到片尾标记（与续拉终点、
    /// 备机起播点同口径）。
    private var skipOutroSecondsMax: Int {
        AppSettings.skipMarks(anyOf: [
            vodInfo?.name ?? "",
            TmdbService.cleanTitle(vodInfo?.name ?? ""),
            tmdbTitleForSkipMarks]).outro
    }

    /// 预缓存开关关时的预载触发阈值（距集尾剩余秒数）：
    /// 无预缓存可排队，仍等到片尾前 5 分钟再预载，
    /// 不在起播期与正式播放抢上游。有片尾设置从片尾
    /// 开始倒计时 5 分钟（300+片尾），没设置从集尾
    /// 倒计时 5 分钟（300）。
    static func nextPreloadTriggerRemaining(outroSeconds: Int) -> Double {
        300 + Double(max(outroSeconds, 0))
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

    /// 预载触发队列放行纯函数：预缓存真完成放行；
    /// 短集预缓存期间一并放行（同档闸门串行执行）；
    /// 预缓冲关无队列可等，剩余到片尾+300 秒放行。
    static func nextPreloadQueueReady(
        precacheFinished: Bool, prebufferEnabled: Bool,
        duration: Double, remaining: Double,
        outroSeconds: Int) -> Bool {
        if precacheFinished { return true }
        if prebufferEnabled,
           isShortEpisodeForPreload(duration: duration) {
            return true
        }
        return !prebufferEnabled
            && remaining <= nextPreloadTriggerRemaining(
                outroSeconds: outroSeconds)
    }

    /// 预载下一集（串行队列，2026-12-20 用户定）：
    /// 与本集预缓存放一起排队——普通集预缓存真拉
    /// 到片尾完成后再接着预载，短集（≤180 秒）预
    /// 缓存期间一并触发、同档闸门串行执行，都不
    /// 并行抢上游；普通集预缓存没完成（含不可用/
    /// 达上限/未拉满）就不预载，到片尾走自动切集
    /// 正式解析。百分比内部跟踪，剩余到片尾+300
    /// 秒（离片尾 5 分钟）才开始显示，100% 变绿。
    /// 预拉只拉首段 16MB 就停（2026-12-21 用户
    /// 定退回提示时代形态，不再续拉 50MB）。
    /// 预缓存开关关时无队列可等，按
    /// nextPreloadTriggerRemaining 阈值触发。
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
        // 短集预缓存期间一并触发（同档闸门串行执行，
        // 见 isShortEpisodeForPreload）；普通集等预
        // 缓存真完成；预缓冲关按剩余阈值。极速已改
        // 回走代理，同普通 HLS 串行口径。
        let shortEpisode = AppSettings.prebufferToFile
            && Self.isShortEpisodeForPreload(duration: duration)
        let queueReady = Self.nextPreloadQueueReady(
            precacheFinished: precacheFinished,
            prebufferEnabled: AppSettings.prebufferToFile,
            duration: duration, remaining: remaining,
            outroSeconds: outroSeconds)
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
        // 百分比显示窗：剩余到片尾+300 秒露出
        // （与备机起机同阈值）；在途/已预备都靠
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
        // 百分比、不解析、不起备机），到片尾正式解析。
        guard nextPreloadZeroKBGaveUpKey != key else { return }
        var reprepareDeadPrepared = false
        if let prepared = preparedPlaybacks[key] {
            let standbyReady =
                AetherPlayerSessionController.standbyReady(
                    for: prepared.playURL)
            let standbyInFlight =
                AetherPlayerSessionController.standbyInFlight(
                    for: prepared.playURL)
            // HLS 预拉 0KB 且备机已失败/被取消：删死
            // 预备重新解析新鲜地址，但限次+退避
            // （ZeroKBPreloadRetryPolicy）：旧版每 30 秒
            // 无限重备整集轮转抢上游（2026-12-20）。
            // 预算耗尽放弃本集预载，清百分比与死预备，
            // 到片尾自动切集正式解析。
            // 推迟起备机的预备不是死预备：备机没起
            // 是有意推迟，0KB 也不删重备，等 tick
            // 到阈值起备机后 watch 再判。
            if prepared.fetchedBytes == 0, !standbyReady,
               !standbyInFlight,
               !deferredStandbyKeys.contains(key) {
                if ZeroKBPreloadRetryPolicy.shouldGiveUp(
                    repreparesDone: nextPreloadZeroKBReprepares) {
                    preparedPlaybacks.removeValue(forKey: key)
                    PreloadProgressModel.shared.clear(key: key)
                    nextPreloadZeroKBGaveUpKey = key
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "预载下一集0KB放弃 第\(nextIndex + 1)集 已重备\(nextPreloadZeroKBReprepares)次仍0KB备机未就绪 本集不再预载 到片尾正式解析")
                    return
                }
                if !PreloadProgressModel.shared.isActive(key: key) {
                    PreloadProgressModel.shared.begin(
                        key: key,
                        targetBytes: PreloadProgressMath
                            .headTargetBytes,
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
                    "预载下一集死预备重备 第\(nextIndex + 1)集 预拉0KB备机未就绪 重新解析 第\(nextPreloadZeroKBReprepares)/\(ZeroKBPreloadRetryPolicy.maxReprepares)次")
            } else {
                // 已拉到数据/备机就绪：0KB 预算清零，
                // 后续偶发失败不背旧账。
                if prepared.fetchedBytes > 0 || standbyReady {
                    nextPreloadZeroKBReprepares = 0
                }
                // 已预备但进度模型被清（备机重试耗尽/
                // 详情预载先备好）：恢复内部进度跟踪并
                // 重起 100% 判定，不因 prepared 占位
                // 永久到不了 100% 露出。
                if !PreloadProgressModel.shared.isActive(key: key) {
                    let target = PreloadProgressMath.headTargetBytes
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
                        "预载下一集进度跟踪恢复 第\(nextIndex + 1)集 预拉\(prepared.fetchedBytes / 1024)KB 备机就绪\(standbyReady)")
                }
                // 推迟的备机到剩余阈值起机：先摘推迟
                // 标记防 tick 重复起，等正式健康（封顶
                // 30 秒）再 load，预备时刻刷新防 30
                // 分钟过期消费被拒（早触发+1 倍速时
                // 预备年龄可超 30 分钟，备机 load 即
                // 地址复验）。
                if deferredStandbyKeys.contains(key),
                   !StandbyDeferPolicy.shouldDefer(
                       remaining: remaining,
                       outroSeconds: outroSeconds),
                   !standbyReady, !standbyInFlight,
                   let url = URL(string: prepared.playURL) {
                    deferredStandbyKeys.remove(key)
                    preparedPlaybacks[key]?.preparedAt = Date()
                    let rawName = vodInfo?.name ?? ""
                    let headers = prepared.headers
                    let subtitles = prepared.subtitles
                    let startPosition =
                        prepared.standbyStartPosition
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "预载下一集推迟备机起机 第\(nextIndex + 1)集 剩余\(Int(remaining))s 预拉\(prepared.fetchedBytes / 1024)KB "
                        + SparseMediaCache.shared
                            .formalHealthNote)
                    startWatchPreloadReady(
                        key: key, index: nextIndex,
                        source: "预载下一集",
                        requirePlayingPrevious: true)
                    Task { [weak self] in
                        await SparseMediaCache.shared
                            .waitFormalHealthy(timeout: 30)
                        guard let self,
                              self.selectedEpisodeIndex
                                  == nextIndex - 1,
                              self.preparedPlaybacks[key] != nil
                        else { return }
                        AetherPlayerSessionController
                            .preloadStandby(
                                url: url, headers: headers,
                                subtitles: subtitles,
                                source: "预载下一集",
                                startPosition: startPosition,
                                showKeys: [
                                    rawName,
                                    TmdbService.cleanTitle(
                                        rawName),
                                    self.tmdbTitleForSkipMarks])
                    }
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
                        .headTargetBytes,
                    visible: !StandbyDeferPolicy.shouldDefer(
                        remaining: remaining,
                        outroSeconds: outroSeconds))
            }
            return
        }
        // 健康门：预缓存完成≠正式领先够（洞内 miss/
        // seek 恢复仍在吃上游）。领先<8s/卡顿/未知
        // 先不启动，进度 tick 重试，无临近兜底强起。
        // HLS 正式缓冲领先常未知（bufferedPosition=0）：
        // 串行队列已放行（预缓存真完成/开关关到阈值）
        // 时未知领先不无限挡预载；已知领先 <8s/卡顿
        // 仍延后。
        let currentIsHLS = playUrl.map {
            PrebufferCacheService.isHLSContent($0)
        } ?? false
        let hlsUnknownAheadAllowed = queueReady && currentIsHLS
            && SparseMediaCache.shared.formalBufferAheadUnknown
        // 不健康就不预载（旧临近片尾强起：领先 2.1s
        // 首段拉 93 秒、正式连续未命中，切集还要等
        // 在途预载占位，2026-12-20 20:01 诊断）；
        // 到片尾仍不健康走正式解析更快出画。
        if !hlsUnknownAheadAllowed,
           !SparseMediaCache.shared.canStartNextPreload() {
            if nextPreloadDeferLogAt.map({
                Date().timeIntervalSince($0) >= 30
            }) ?? true {
                nextPreloadDeferLogAt = Date()
                AppDiagnosticStore.shared.appendPreloadNote(
                    "预载下一集延后 正式未健康 "
                    + SparseMediaCache.shared.formalHealthNote)
            }
            return
        }
        nextPreloadArmedKey = key
        // 剩余还长只预拉不起备机（StandbyDeferPolicy）：
        // 备机第二引擎是预载卡的主竞争者，临近片尾
        // tick 再起，秒切不受影响、百分比晚到 100%。
        let deferStandby = StandbyDeferPolicy.shouldDefer(
            remaining: remaining, outroSeconds: outroSeconds)
        AppDiagnosticStore.shared.appendPreloadNote(
            "预载下一集触发 第\(nextIndex + 1)集 剩余\(Int(duration - seconds))s 片尾\(outroSeconds)s 线路\(selectedFlag) 预拉首段16MB 预缓存已完成=\(precacheFinished)\(shortEpisode && !precacheFinished ? " 短集同档一并预载" : "")\(deferStandby ? " 备机推迟临近片尾再起" : "") 串行队列 "
            + SparseMediaCache.shared.formalHealthNote)
        let flag = selectedFlag
        let byteLimit = PreloadProgressMath.headTargetBytes
        // 百分比内部从触发起跟踪，剩余到片尾+300
        // 秒才显示；prepare 内 begin 同 key 保留显隐。
        if !PreloadProgressModel.shared.isActive(key: key) {
            PreloadProgressModel.shared.begin(
                key: key, targetBytes: byteLimit,
                visible: !deferStandby)
        }
        // 百分比 100% 判定与预备并行等：首段 16MB 拉满
        // 且备机就绪才置 100% 变绿。
        startWatchPreloadReady(
            key: key, index: nextIndex, source: "预载下一集",
            requirePlayingPrevious: true)
        nextPreloadTask = Task { [weak self] in
            let ok = await self?.trackedPrepare(
                key: key, flag: flag, index: nextIndex,
                episodeID: episode.url, byteLimit: byteLimit,
                source: "预载下一集",
                initialLimit: byteLimit,
                // 串行队列：预载期间新一轮预缓存挂起
                // 排队，预载完再恢复，不并行抢上游。
                prioritizeOverPrefetch: true,
                deferStandby: deferStandby)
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

    /// 预载百分比 100% 判定：预拉满首段目标
    /// （16MB，短集按总长）且备机已待命可
    /// 接管才置 100%；推进中正常显示，
    /// 内部进度封顶 99.99%（只预拉满备机未就绪
    /// 切集仍缓冲，报满是误报）。例外：预拉 0KB
    /// 直连待命无落盘进度，备机就绪即 100%；
    /// 0KB 且备机失败：限次重试，下一集重试耗尽
    /// 保留内部跟踪并由调度节流重备。
    /// 与预备并行轮询，
    /// 至多等 600 秒（慢线首段可数分钟）；切集
    /// 消费/取消清模型后 isActive 失效即退出，不串集。
    /// 下一集额外要求仍在播上一集，详情要求仍停在
    /// 该集未点播（点播消费清模型同样退出）。
    private func watchPreloadReady(
        key: String, index: Int, source: String,
        requirePlayingPrevious: Bool) async {
        var deadline = Date().addingTimeInterval(600)
        var sawActive = false
        var standbyRetries = 0
        var lastStandbyRetryAt = Date.distantPast
        while Date() < deadline, !Task.isCancelled {
            if requirePlayingPrevious {
                // 暂停不退出：恢复播放后备机已就绪仍要
                // 置 100%（旧版暂停即退、prepared 已在
                // 不再重起 watch，百分比永不到 100%）。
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
            // 推迟起备机期间 watch 不超时退出：剩余
            // 2000+ 秒/1 倍速推迟可超 600 秒等待窗，
            // 备机起机后仍要有人置 100%。
            if deferredStandbyKeys.contains(key) {
                deadline = max(
                    deadline,
                    Date().addingTimeInterval(120))
            }
            if let prepared = preparedPlaybacks[key],
               PreloadProgressModel.shared.isActive(key: key) {
                let standbyReady =
                    AetherPlayerSessionController.standbyReady(
                        for: prepared.playURL)
                if PreloadProgressMath.isReady(
                    fraction: PreloadProgressModel.shared.fraction ?? 0,
                    fetchedBytes: prepared.fetchedBytes,
                    standbyReady: standbyReady) {
                    PreloadProgressModel.shared.finish(key: key)
                    if source == "预载下一集" {
                        nextPreloadZeroKBReprepares = 0
                        nextPreloadZeroKBGaveUpKey = nil
                    }
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "\(source)就绪100% 第\(index + 1)集 "
                        + "预拉\(prepared.fetchedBytes / 1024)KB "
                        + "备机就绪true")
                    return
                }
                // 预拉已满但备机瞬时失败（2026-12-20 第4集
                // 预拉56MB、备机 No response，百分比永卡
                // 99.99%）：续拉结束落盘块齐后限次重试备机，
                // 经代理命中已落盘块多半就绪置 100%；两次
                // 仍失败则缓存本身已满且可消费（>=16MB 消费
                // 门放行），按缓存就绪置 100% 不再挂 99.99%。
                let fraction = PreloadProgressModel.shared.fraction ?? 0
                // HLS 预拉 0KB（分片上游拒绝）同理重试
                // 备机；重试期间百分比保留，备机就绪
                // 才置 100% 变绿。备机被取消/
                // 从未起（既非失败也非在途）同样重试。
                // 0KB 同地址备机只重试 1 次：分片上游
                // 拒绝时同址重试多半同结果， fresh 地址
                // 靠调度限次重备；有数据 99.99% 保持 2 次。
                let standbyRetryLimit = prepared.fetchedBytes == 0 ? 1 : 2
                // 推迟起备机：不重试备机、不按缓存就绪
                // 报 100%，等 tick 起机后正常判定。
                let standbyDeferred =
                    deferredStandbyKeys.contains(key)
                if (fraction >= 0.999 || prepared.fetchedBytes == 0),
                   !standbyDeferred,
                   !standbyReady,
                   !AetherPlayerSessionController.standbyInFlight(
                       for: prepared.playURL) {
                    if standbyRetries < standbyRetryLimit,
                       Date().timeIntervalSince(lastStandbyRetryAt) >= 8,
                       // 预备先登记后 watch 可能抢在首轮
                       // 备机健康等待前看到预备：登记满
                       // 8 秒才重试，不绕过健康等待双起。
                       Date().timeIntervalSince(
                           prepared.preparedAt) >= 8,
                       let url = URL(string: prepared.playURL) {
                        standbyRetries += 1
                        lastStandbyRetryAt = Date()
                        let rawName = vodInfo?.name ?? ""
                        AppDiagnosticStore.shared.appendPreloadNote(
                            "\(source)备机失败重试\(standbyRetries) 第\(index + 1)集 预拉\(prepared.fetchedBytes / 1024)KB")
                        AetherPlayerSessionController.preloadStandby(
                            url: url, headers: prepared.headers,
                            subtitles: prepared.subtitles,
                            source: source,
                            startPosition: prepared.standbyStartPosition,
                            showKeys: [rawName,
                                       TmdbService.cleanTitle(rawName),
                                       tmdbTitleForSkipMarks])
                    } else if standbyRetries >= standbyRetryLimit,
                              prepared.fetchedBytes > 0 {
                        PreloadProgressModel.shared.finish(key: key)
                        AppDiagnosticStore.shared.appendPreloadNote(
                            "\(source)就绪100% 第\(index + 1)集 "
                            + "预拉\(prepared.fetchedBytes / 1024)KB "
                            + "备机重试失败缓存就绪")
                        return
                    }
                }
                // 0KB 备机重试耗尽：下一集保留百分比，
                // 记失败时刻供调度退避后限次删死预备
                // 重新解析（预算耗尽则放弃）；详情清掉。
                if prepared.fetchedBytes == 0, !standbyReady,
                   !standbyDeferred,
                   standbyRetries >= standbyRetryLimit,
                   !AetherPlayerSessionController.standbyInFlight(
                       for: prepared.playURL) {
                    if source == "预载下一集" {
                        nextPreloadLastFailAt = Date()
                        AppDiagnosticStore.shared.appendPreloadNote(
                            "\(source)进度保留 第\(index + 1)集 "
                            + "预拉0KB备机重试耗尽 待限次重备")
                    } else {
                        PreloadProgressModel.shared.clear(key: key)
                        AppDiagnosticStore.shared.appendPreloadNote(
                            "\(source)进度跟踪清除 第\(index + 1)集 "
                            + "预拉0KB备机未就绪")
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
                                prioritizeOverPrefetch: Bool = false,
                                deferStandby: Bool = false)
        async -> Bool {
        if let existing = prepareTasks[key] {
            return await existing.value
        }
        let task = Task { [weak self] in
            await self?.preparePlayback(
                flag: flag, index: index, episodeID: episodeID,
                byteLimit: byteLimit, source: source,
                initialLimit: initialLimit,
                prioritizeOverPrefetch: prioritizeOverPrefetch,
                deferStandby: deferStandby)
                ?? false
        }
        prepareTasks[key] = task
        let ok = await task.value
        if prepareTasks[key] == task {
            prepareTasks.removeValue(forKey: key)
        }
        return ok
    }

    /// 预备一集：与正式起播同一解析/净化/代理口径，片头
    /// 预拉落盘；失败静默（正式起播时重新解析报错）。
    @discardableResult
    private func preparePlayback(flag: String, index: Int,
                                 episodeID: String, byteLimit: Int,
                                 source: String = "预载",
                                 initialLimit: Int = 20 * 1024 * 1024,
                                 prioritizeOverPrefetch: Bool = false,
                                 deferStandby: Bool = false)
        async -> Bool {
        let startedAt = Date()
        let key = preparedKey(flag: flag, index: index, episodeID: episodeID)
        guard preparedPlaybacks[key] == nil else { return true }
        // 进度从预载触发起正常显示推进；解析失败/取消清除；预拉 0KB 直连
        // 待命保留，等备机就绪置 100%
        // （watchPreloadReady 判定）。
        PreloadProgressModel.shared.begin(key: key, targetBytes: byteLimit)
        var preloadSucceeded = false
        defer {
            // 下一集预备失败保留内部跟踪：调度 30 秒
            // 节流重试，成功到 100% 再露出；切集/退出
            // 由 cancelPreloads/消费统一清。详情预载失败清。
            if !preloadSucceeded, source != "预载下一集" {
                PreloadProgressModel.shared.clear(key: key)
            }
        }
        // 进度回调逐块上报（稀疏块 4MB/HLS 分片窗）；
        // 分母目标与总长取小，封顶 99.99% 等备机就绪。
        let reportProgress: @Sendable (Int, Int64) -> Void = {
            fetchedBytes, totalBytes in
            let fraction = PreloadProgressMath.fraction(
                fetchedBytes: fetchedBytes, targetBytes: byteLimit,
                totalBytes: totalBytes)
            Task { @MainActor in
                PreloadProgressModel.shared.update(
                    key: key, fraction: fraction,
                    fetchedBytes: fetchedBytes,
                    targetBytes: byteLimit,
                    totalBytes: totalBytes)
            }
        }
        // 串行队列闸门：下一集预载期间新一轮预缓存
        // 挂起排队（prioritizeOverPrefetch），不并行
        // 抢上游；备机 load 由其自身继续持有闸门。
        let gate = SparseMediaCache.shared.beginPreloadPriority(
            pauseCurrentPrefetch: prioritizeOverPrefetch)
        defer {
            SparseMediaCache.shared.endPreloadPriority(generation: gate)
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
        var finalURL = resolvedURL
        // 极速预备同正式口径走代理：净化（开关开时）+
        // 套缓存代理预拉分片落盘、百分比正常推进；
        // 预拉 0KB 证伪代理时下面回退直连备机兜底。
        if M3u8Purifier.shouldPurify(finalURL, flag: flag) {
            let result = await M3u8Purifier.purify(
                urlString: finalURL, headers: headers)
            finalURL = result.url
        }
        guard !Task.isCancelled else { return false }
        let preparedIdentity = AppSettings.prebufferToFile
            ? cacheIdentity(flag: flag, index: index,
                            episodeID: episodeID) : nil
        if PrebufferCacheService.isHLS(finalURL),
           let proxied = await PrebufferCacheService.shared
               .proxiedPlaylistURL(for: finalURL, headers: headers,
                                   force: true,
                                   cacheIdentity: preparedIdentity) {
            finalURL = proxied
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
        if !PrebufferCacheService.isHLS(finalURL),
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
        } else if localProxy, !PrebufferCacheService.isHLS(finalURL) {
            if let proxied = await PrebufferCacheService.shared
                .proxiedDirectURL(for: finalURL, headers: headers) {
                finalURL = proxied
                diagnostic = (diagnostic ?? "")
                    + "｜本地代理转发已启用（127.0.0.1）"
            } else {
                diagnostic = (diagnostic ?? "")
                    + "｜本地代理启动失败，回退直连"
            }
        }
        guard !Task.isCancelled else { return false }
        // 直链片头预拉先行、备机随后：旧版备机 load 与
        // 片头预拉并行抢同一 spider 上游（加当前集播放
        // 共三路），spider 代理串行化致探活/预拉双超时、
        // 预拉 0KB、备机 No response，切集命中死地址
        // 黑屏缓冲。串行后备机 load 经代理命中已落盘
        // 片头块，不再与预拉抢上游。
        // HLS 相反备机先行：采集源分片可并行、代理
        // /seg 单飞去重，备机 load 与并行分片预取同片
        // 只拉一次；旧版串行预拉 28-38 秒后才起备机，
        // 切集等备机花瓣。备机先 load 探 playlist/首片，
        // 预取随后补齐片头落盘。
        let isHLS = PrebufferCacheService.isHLSContent(finalURL)
        let prefetchTarget = isHLS ? finalURL : resolvedURL
        // 片头点：正式起播/连续预缓存/预载预拉/备机
        // 同起点。旧版 HLS 预拉+备机恒从 0，采集线
        // 片头前广告/失效片首窗全失败、备机缓冲恒 0
        // （2026-12-20 热播线路二，正式 147s 起播与
        // 预缓存都正常）；片头点分片由预拉同窗落盘、
        // /seg 单飞共享，不再是未预拉裸拉。
        let introSeconds = [vodInfo?.name ?? "",
                            TmdbService.cleanTitle(vodInfo?.name ?? ""),
                            tmdbTitleForSkipMarks]
            .map { AppSettings.skipMarks(show: $0).intro }
            .max() ?? 0
        // 推迟起备机时 HLS 首轮备机也跳过，只预拉
        // 分片落盘，tick 到阈值再起（StandbyDeferPolicy）。
        if isHLS, !deferStandby, let url = URL(string: finalURL) {
            let rawName = vodInfo?.name ?? ""
            if source == "预载下一集" {
                await SparseMediaCache.shared
                    .waitFormalHealthy(timeout: 30)
            }
            AetherPlayerSessionController.preloadStandby(
                url: url, headers: headers, subtitles: subtitles,
                source: source,
                startPosition: Double(introSeconds),
                showKeys: [rawName, TmdbService.cleanTitle(rawName),
                           tmdbTitleForSkipMarks])
        }
        // 只拉首段 16MB 就停（2026-12-21 用户定
        // 退回提示时代形态）：byteLimit=initialLimit，
        // 无续拉。旧 50MB 续拉持续几十秒+备机长
        // 待命正是预载一加速就卡的负荷；首段拉完
        // 登记可消费，百分比封顶等备机就绪 100%。
        let initialLimit = min(byteLimit, initialLimit)
        // 预拉终点不越片尾（HLS 按 EXTINF 精确截停；
        // 直链靠 16MB 上限，短集整集拉完含片尾
        // 属边界）。
        let outroSeconds = skipOutroSecondsMax
        var fetched = 0
        var usedSparseHead = false
        if let preparedIdentity,
           !PrebufferCacheService.isHLSContent(resolvedURL) {
            fetched = await SparseMediaCache.shared.prefetchHeadBlocks(
                identity: preparedIdentity, upstreamString: resolvedURL,
                headers: headers, byteLimit: initialLimit,
                // 首段也让路+块内真限速：旧版首段不限速
                // 串行拉与正式播放抢上游照样卡几秒。
                // 详情预载同开限速：无正式播放时速率
                // 为 nil 不限速，播放期残留才受限。
                yieldToFormalPlayback: true,
                paceContinuation: true,
                // 首段短让路：触发门领先>=8 与让路门
                // <15 之间触发即暂停 30 秒，短集下集
                // 整集没预载（2026-12-20 22:44）。
                initialSegment: true,
                onProgress: reportProgress)
            usedSparseHead = fetched > 0
        }
        if fetched == 0, !Task.isCancelled {
            fetched = await PrebufferCacheService.shared.prefetchHead(
                urlString: prefetchTarget, headers: headers,
                byteLimit: initialLimit, outroSeconds: outroSeconds,
                introSeconds: introSeconds,
                yieldToFormalPlayback: true,
                initialSegment: true,
                onProgress: { reportProgress($0, 0) })
        }
        guard !Task.isCancelled else { return false }
        // 预拉 0KB 且已套自家代理：代理上游探活/Range/
        // 分片不通，备机与正式 load 走代理必堵。回退
        // spider/原地址直连引擎备机（headers 原样透传，
        // headers 原样透传），切集备机接管不黑屏；本集
        // 不走落盘缓存，下一集重新判定。采集 HLS 不全量
        // 直连：代理正常时预缓存/缓存条/去广告/预载
        // 百分比全靠它，只在 0KB 证伪代理时切直连
        // （2026-12-20 评估，旧版 HLS 被排除在兜底外）。
        if fetched == 0,
           PrebufferCacheService.isOwnProxyURL(finalURL) {
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)预拉0KB回退直连备机 第\(index + 1)集 不经落盘代理 头名=\(PrebufferCacheService.headerNamesNote(headers))")
            finalURL = resolvedURL
        }
        let standbyStartPosition = Double(introSeconds)
        // 预备先登记再起备机：首段已落盘、地址已备，
        // 切集即可消费经代理命中缓存；旧版登记排在
        // 备机健康等待（封顶30秒）之后，短集预载
        // 完成下集却等不到登记、切集等待复用超时
        // 转正式解析（2026-12-20 22:44 第14集）。
        // 备机只是接管优化，不该门控可消费性。
        preparedPlaybacks[key] = PreparedPlayback(
            flag: flag, index: index, episodeID: episodeID,
            playURL: finalURL, headers: headers, subtitles: subtitles,
            notice: notice, spiderQualityOptions: spiderQuality,
            qualityBaseURL: resolvedURL, diagnostic: diagnostic,
            artworkURL: artworkURL, fetchedBytes: fetched,
            standbyStartPosition: standbyStartPosition,
            localProxy: localProxy)
        if preparedPlaybacks.count > 4 {
            preparedPlaybacks.removeValue(
                forKey: preparedPlaybacks.keys.sorted().first ?? key)
        }
        if deferStandby {
            // 只登记预备+记推迟标记，备机 tick 到
            // 剩余阈值再起；百分比隐藏到同阈值露出，
            // 百分比封顶 99.99% 等备机就绪置 100%。
            deferredStandbyKeys.insert(key)
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)备机推迟 第\(index + 1)集 已预拉\(fetched / 1024)KB 剩余到片尾+300秒再起备机")
        } else if let url = URL(string: finalURL) {
            let rawName = vodInfo?.name ?? ""
            // 备机 load+scrub 爬帧最重：正式领先不足
            // 推迟起备机（封顶 30 秒）。直链首段已
            // 落盘时备机经代理命中缓存、不吃上游，
            // 不再等健康；0KB/HLS 备机要裸拉上游
            // 才等（等待中切集提升即放行）。
            if source == "预载下一集", fetched == 0 {
                await SparseMediaCache.shared
                    .waitFormalHealthy(timeout: 30)
            }
            // HLS 首轮备机已失败且预拉 0KB：不再同址
            // 立刻二起备机（每轮重备双倍 load 抢上游），
            // 交 watch 限次重试/调度限次重备 fresh 地址。
            if !(fetched == 0
                 && PrebufferCacheService.isHLSContent(resolvedURL)
                 && AetherPlayerSessionController.standbyFailed(
                     for: finalURL)) {
            AetherPlayerSessionController.preloadStandby(
                url: url, headers: headers, subtitles: subtitles,
                source: source,
                startPosition: standbyStartPosition,
                showKeys: [rawName, TmdbService.cleanTitle(rawName),
                           tmdbTitleForSkipMarks])
            }
        }
        let kind = PrebufferCacheService.isHLSContent(resolvedURL)
            ? "HLS" : "直链"
        AppDiagnosticStore.shared.appendPreloadNote(
            "\(source)完成 第\(index + 1)集 \(kind) 预拉\(fetched / 1024)KB 总耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms\(fetched == 0 ? "（未拉到数据，备机直连待命）" : "")")
        AppDiagnosticStore.shared.preloadRealDataSection =
            "\(source) 第\(index + 1)集 \(kind)"
            + " 目标\(byteLimit / 1024 / 1024)MB"
            + " 首段目标\(initialLimit / 1024 / 1024)MB"
            + " 已拉\(fetched / 1024)KB"
            + " 路径\(usedSparseHead ? "稀疏块" : (isHLS ? "HLS分片" : "heads兜底"))"
            + " 地址形态\(PrebufferCacheService.isOwnProxyURL(finalURL) ? (SparseMediaCache.cacheKey(fromProxyURL: finalURL) != nil ? "自家缓存代理" : "自家纯转发代理无k") : "直连")"
            + " 续拉\(byteLimit > initialLimit ? "待续" : "无需")"
            + " @\(ISO8601DateFormatter().string(from: Date()))"
        // 续拉仅当 byteLimit>initialLimit（现两路均
        // 16MB=16MB 不续拉，保留路径供将来调目标）：
        // 已登记可消费、备机已起，续拉只补落盘块/分片。
        // 切集消费后继续拉即当前集片头预缓存；退出/
        // 换目标 cancelPreloads 取消本任务即停。直链
        // 非稀疏兜底（heads 文件）不续拉，见
        // PrebufferCacheService 兜底封顶。HLS 分片经
        // 代理缓存命中已拉段，只补新段。
        if byteLimit > initialLimit, fetched > 0,
           !Task.isCancelled {
            // 首段完成同刻备机 load 与续拉同起会与正式
            // demand 抢同一上游，只短错峰等备机 load
            // （封顶 5 秒，旧版 20 秒把百分比堵在首段
            // 后近 20 秒，2026-12-21 诊断）；直链首段
            // 已落盘、备机经代理命中缓存，5 秒后续拉
            // 并行推进，正式未命中仍真停预载在途块。
            if source == "预载下一集" {
                let standbyDeadline = Date()
                    .addingTimeInterval(
                        SparseMediaCache
                            .preloadContinuationStandbyWaitCap)
                var waitedStandby = false
                while AetherPlayerSessionController
                    .standbyInFlight(for: finalURL),
                    Date() < standbyDeadline,
                    !Task.isCancelled {
                    waitedStandby = true
                    try? await Task.sleep(
                        nanoseconds: 500_000_000)
                }
                if waitedStandby {
                    AppDiagnosticStore.shared
                        .appendPreloadNote(
                            "预载续拉等备机load结束再起 "
                            + SparseMediaCache.shared
                                .formalHealthNote)
                }
            }
            var full = fetched
            var continuationPath = "未续拉"
            if let preparedIdentity,
               !PrebufferCacheService.isHLSContent(resolvedURL) {
                // heads 兜底也尝试稀疏续拉：片头总长已落
                // headmeta，validate 免探活种子切块后可
                // 继续拉到 byteLimit（旧版 heads 兜底直接跳过
                // 续拉且无记录，百分比停 11%）。
                continuationPath = usedSparseHead
                    ? "稀疏续拉" : "heads转稀疏续拉"
                full = await SparseMediaCache.shared
                    .prefetchHeadBlocks(
                        identity: preparedIdentity,
                        upstreamString: resolvedURL,
                        headers: headers, byteLimit: byteLimit,
                        yieldToFormalPlayback: true,
                        paceContinuation: true,
                        onProgress: reportProgress)
            } else if isHLS {
                continuationPath = "HLS续拉"
                full = await PrebufferCacheService.shared
                    .prefetchHead(urlString: prefetchTarget,
                                  headers: headers,
                                  byteLimit: byteLimit,
                                  outroSeconds: outroSeconds,
                                  introSeconds: introSeconds,
                                  yieldToFormalPlayback: true,
                                  onProgress: {
                                      reportProgress($0, 0)
                                  })
            }
            // 续拉结果必记：旧版 full==fetched 不记，
            // 断块/跳过/取消在诊断里全无记录。
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)续拉结束 第\(index + 1)集 \(kind)"
                + " 路径\(continuationPath)"
                + " 预拉\(full / 1024)KB/目标\(byteLimit / 1024 / 1024)MB"
                + " 首段\(fetched / 1024)KB"
                + " 取消\(Task.isCancelled)"
                + " 总耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms")
            AppDiagnosticStore.shared.preloadRealDataSection =
                "\(source) 第\(index + 1)集 \(kind)"
                + " 目标\(byteLimit / 1024 / 1024)MB"
                + " 已拉\(max(full, fetched) / 1024)KB"
                + " 续拉路径\(continuationPath)"
                + " 取消\(Task.isCancelled)"
                + " @\(ISO8601DateFormatter().string(from: Date()))"
            if full > fetched {
                fetched = full
                preparedPlaybacks[key]?.fetchedBytes = full
            }
        } else {
            AppDiagnosticStore.shared.appendPreloadNote(
                "\(source)未续拉 第\(index + 1)集 \(kind)"
                + " 目标\(byteLimit / 1024 / 1024)MB"
                + " 首段目标\(initialLimit / 1024 / 1024)MB"
                + " 已拉\(fetched / 1024)KB 取消\(Task.isCancelled)")
        }
        // 预备已登记即留百分比等 100% 判定：0KB 直连
        // 待命备机常在登记后数秒才就绪（线路二预拉
        // 完成 02:45:04、备机就绪 02:45:05），旧版按
        // fetched>0 清模型，备机就绪也永不显示 100%。
        preloadSucceeded = true
        return true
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
    /// 再点播复用，并重触发详情预载（备机重新待命）。
    /// 30 分钟外不恢复（用户 2026-12-15 定），走正常预载/解析。
    func restorePreparedAfterExit() {
        if let last = lastConsumedPrepared,
           Date().timeIntervalSince(last.prepared.preparedAt) < 1800,
           preparedPlaybacks[last.key] == nil {
            preparedPlaybacks[last.key] = last.prepared
            AppDiagnosticStore.shared.appendPreloadNote(
                "退出恢复预备地址 备好\(Int(Date().timeIntervalSince(last.prepared.preparedAt)))s前 短时再点播免解析")
        }
        scheduleDetailPreload()
    }

    func cancelPreloads(clearPrepared: Bool = false) {
        PreloadProgressModel.shared.clear()
        // 备机一并取消：预载任务被取消时备机 load 还在跑，
        // 与正式 load 双引擎抢同一上游（AE 单引擎口径，
        // 切集直接闪退嫌疑）。已就绪备机同理，目标已变。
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
            deferredStandbyKeys = []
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

        CrashLogStore.breadcrumb(
            "起播解析 第\(selectedEpisodeIndex + 1)集 来源\(reason)")
        beginResolveTracking(reason: reason)
        let key = preparedKey(flag: flag, index: selectedEpisodeIndex,
                              episodeID: episodeID)
        if consumePreparedIfFresh(key: key, reason: reason) { return }

        // 在途预载复用：详情预载/预载下一集正在解析同一集
        // 时等待其结果消费，不取消、不重复解析（旧版点播
        // 取消在途预载再正式解析同一地址，白等一轮）。
        // fail-open 重解析不等待：它要的正是新鲜地址。
        if reason != "fail-open重解析",
           let inflight = prepareTasks[key] {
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
                let finished = await withTaskGroup(
                    of: Bool.self) { group in
                    group.addTask {
                        _ = await inflight.value
                        return true
                    }
                    group.addTask {
                        try? await Task.sleep(
                            nanoseconds: 8_000_000_000)
                        return false
                    }
                    let first = await group.next() ?? false
                    group.cancelAll()
                    return first
                }
                guard let self, !Task.isCancelled,
                      self.playbackResolveToken == token else { return }
                if finished,
                   self.consumePreparedIfFresh(key: key, reason: reason) {
                    return
                }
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
            "预载未命中 第\(selectedEpisodeIndex + 1)集 无预备结果 来源\(reason) 走正式解析")
        // 预载未命中：取消其他在途预载，否则它与正式解析
        // 在网关队列/带宽上重复竞争。已预备好的其他集保留。
        cancelPreloads()
        formalResolve(episodeID: episodeID, flag: flag, token: token)
    }

    /// 预载命中消费：地址已解析/净化/代理改写、片头已落盘，
    /// 直接起播不重复解析。过期（>30 分钟）不消费返回 false。
    private func consumePreparedIfFresh(key: String,
                                        reason: String) -> Bool {
        // 消费尝试即摘推迟标记：命中走正式 load、
        // 未备成走重新解析，都不再等 tick 起备机。
        deferredStandbyKeys.remove(key)
        if let prepared = preparedPlaybacks[key],
           Date().timeIntervalSince(prepared.preparedAt) >= 1800 {
            AppDiagnosticStore.shared.appendPreloadNote(
                "预载过期未消费 第\(selectedEpisodeIndex + 1)集 备好\(Int(Date().timeIntervalSince(prepared.preparedAt)))s前 来源\(reason) 重新解析")
            preparedPlaybacks.removeValue(forKey: key)
            return false
        }
        guard let prepared = preparedPlaybacks[key] else { return false }
        // 预拉 0KB 且备机未就绪：命中地址多半已死/被消费，
        // 消费必 load 失败 fail-open 黑屏缓冲。判未命中
        // 重新解析新鲜地址，尾帧保留不挂黑屏占位。
        // 备机已失败且预拉不足16MB（百度线首段仅4MB/
        // 20秒、续拉113秒只到16MB）：消费必 load 失败
        // （2026-12-20 第9集 sourceOpenFailed 52ms）。
        if (prepared.fetchedBytes == 0
            && !AetherPlayerSessionController.standbyReady(
                for: prepared.playURL))
            || (AetherPlayerSessionController.standbyFailed(
                    for: prepared.playURL)
                && prepared.fetchedBytes < 16 * 1024 * 1024) {
            AppDiagnosticStore.shared.appendPreloadNote(
                "预载未备成不消费 第\(selectedEpisodeIndex + 1)集 预拉\(prepared.fetchedBytes / 1024)KB备机未就绪 来源\(reason) 重新解析")
            preparedPlaybacks.removeValue(forKey: key)
            return false
        }
        AppDiagnosticStore.shared.appendPreloadNote(
            "预载命中消费 第\(selectedEpisodeIndex + 1)集 备好\(Int(Date().timeIntervalSince(prepared.preparedAt)))s前 解析0ms 来源\(reason)")
        preparedPlaybacks.removeValue(forKey: key)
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
                    "解析失败原因 \(String(error.localizedDescription.prefix(140)))")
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
