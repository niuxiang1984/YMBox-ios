import SwiftUI
import Combine
import UniformTypeIdentifiers
import AVFoundation
import CoreImage
#if canImport(AetherEngine)
import AetherEngine
#endif
#if os(iOS)
import UIKit
import AVKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - AetherEngine 内核（ae-trial 分支，替换 KSPlayer 2.3.4）
//
// AetherEngine 7.86.0：全 app 单例引擎（官方口径 one engine per
// app），内联/全屏/直播/下载共用同一引擎，控制器以 ownership
// 区分当前会话。失败口径：单发直连，不照搬 KS 三级重试梯队/
// 8 秒看门狗（重复消费一次性地址）；失败明确报错 + 诊断
// （state/errorInfo.kind/videoRoute），自动换线回调保留。
// 倍速上限 2x（AE 视频 maxSupportedRate，长按倍速同钳）。
// 7.86 适配（2026-12-26 查 changelog+两 tag 公开 API diff）：
// 公开面只增不删（PictureInPictureSession/prewarm
// startPosition/upscalerHoldsSoftwarePath 等新增），我们用
// 的 LoadOptions 字段（prepare/shares/nativeRemoteHLS/
// sessionCache/forwardBufferSegments）与 prewarm/isPrewarmed
// 签名未变，无代码适配。PiP 新语义：自有控制器宿主 load
// 不再清 pictureInPictureActive、留到 stop()，关窗宿主须
// 自清——我们 didStop/failed/teardown 均清、激活期不重建
// 控制器，相容且切集保窗受益；PictureInPictureSession
// 暂不接（现链真机已验，换窗管理另行拍板）。

#if canImport(AetherEngine)

@MainActor
final class AetherPlayerSessionController: ObservableObject {
    static let supportedPlaybackRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    static let maxRate: Float = 2.0

    @Published var isPlaying = false
    @Published var isPreparing = true
    @Published var currentTimeSeconds: Double = 0
    @Published var durationSeconds: Double = 0
    @Published var bufferedSeconds: Double?
    /// 连续已缓存区间（0...1，从播放点起整条连起画：
    /// 2G 缓存 5GB 文件约 40% 长，散段不画）。
    @Published var cachedFractions: [ClosedRange<Double>] = []
    @Published var playbackRate: Float = 1.0
    /// 长按临时倍速（弹幕恒速换算要用实际倍速，只传设定档
    /// 长按时弹幕仍按设定档换算、跟随视频变速）。
    @Published private(set) var transientRate: Float?
    var effectivePlaybackRate: Float { transientRate ?? playbackRate }
    @Published var playbackError: String?
    @Published var audioTracks: [PlayerTrackChoice] = []
    @Published var selectedAudioTrackID: Int?
    @Published var subtitleTracks: [PlayerTrackChoice] = []
    @Published var selectedSubtitleTrackID: Int?
    @Published private(set) var subtitleCues: [SubtitleCue] = []
    /// 字幕渲染时钟：source PTS 轴（cue 原始时间轴），
    /// 与 currentTimeSeconds 的 presentation 轴不同。
    @Published private(set) var subtitleSourceTime: Double = 0
    @Published var isAudioOnly = false
    /// 当前 load 已出首帧的地址（详情页据此确认播放成功才写继续观看）。
    @Published private(set) var firstFrameURLString: String?
    @Published var videoSize: CGSize = .zero
    @Published var netSpeedText = "0B/s"
    @Published var badgeRuntimeSources: [String] = []
    /// 直播 DVR 窗口（学 Arcane 本地 DVR）：edge 为已生产
    /// 到的直播边缘、start 为可回拖的最早点（edge-窗口）。
    /// 直播页轮询读，不逐 tick 驱动整页。
    @Published private(set) var liveWindowStartSeconds: Double = 0
    @Published private(set) var liveEdgeSeconds: Double = 0
    static let liveDvrWindowSeconds: Double = 1800
    @Published private(set) var surfaceRevision = 0
    /// 切集盖层（黑闪交棒）：接管时旧引擎 surface
    /// 整层盖在新 surface 之上保尾帧，新集首帧
    /// 已呈现后直撤（去 crossfade，同退场快照
    /// 终帧直换口径）；正式 load 同机换源无旧
    /// surface 可盖，用切集前异步抓的尾帧图盖。
    /// 盖层只保帧不吃触摸，reveal 时机见
    /// scheduleSwitchCoverReveal。
    @Published private(set) var switchCoverEngine: AetherEngine?
    @Published private(set) var switchCoverImage: PlatformImage?
    private var switchCoverTask: Task<Void, Never>?
    private var switchCoverCaptureTask: Task<Void, Never>?
    private var switchCoverGeneration = 0
    /// 盖层图晚于 startLoad 到达时的待 reveal 登记：
    /// schedule 时无盖先记下，图落盖即按此排撤，
    /// 防尾帧图盖住已起播新集不撤。
    private var switchCoverPendingReveal:
        (generation: Int, minimumHold: TimeInterval,
         timeout: TimeInterval)?
    /// 画中画可用（原生路线有 nativePlayerLayer 或软件
    /// 路线有 softwarePiPSource）：顶栏按钮据此渲染，
    /// 不可用不放假按钮。
    @Published private(set) var pictureInPictureAvailable = false
    #if os(iOS)
    private var pictureInPictureController: AVPictureInPictureController?
    private var pictureInPictureDelegate: AetherPiPDelegate?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var pipPendingStart = false
    /// 现存控制器绑的原生 layer 身份：同 layer 不重建。
    /// 旧版每次点按/进后台都 rebuild 丢弃已 possible 的
    /// 长命控制器、换刚建的（possible 初值常 false），
    /// KVO 等满 5 秒静默放弃=点按无反应（假设，待日志证）。
    private var pipLayerID: ObjectIdentifier?
    #endif

    var isActuallyPlaying: Bool { isPlaying }

    private(set) var engine: AetherEngine?
    private var engineCreateError: String?
    private static weak var activeController: AetherPlayerSessionController?
    private var isOwner: Bool { Self.activeController === self }

    private var cancellables: Set<AnyCancellable> = []
    private var currentURLString: String?
    private var currentHeaders: [String: String] = [:]
    private var currentSubtitles: [SourceSubtitle] = []
    /// 字幕按剧记忆键（视图层起播前写入，与画面比例同口径）。
    var subtitleShowKey = ""
    /// 本集有效片头/片尾秒数（视图层多候选手动优先、
    /// 未设社区补位后起播前写入，选版晚到 onChange
    /// 同步）：自动切集钳制与连续预缓存范围认有效
    /// 片头尾，不再社区起播点 94s 被单键手动 0 钳回
    /// 文件头、锚点从 0 拉片头段。播放中手动改标记
    /// 写单键存档，控制器现读手动优先于下传旧值。
    var passedEffectiveIntroSeconds: Double = 0
    var passedEffectiveOutroSeconds: Double = 0
    private var effectiveIntroSeconds: Double {
        let manual = AppSettings.skipMarks(
            show: subtitleShowKey).intro
        return manual > 0 ? Double(manual)
            : max(passedEffectiveIntroSeconds, 0)
    }
    private var effectiveOutroSeconds: Double {
        let manual = AppSettings.skipMarks(
            show: subtitleShowKey).outro
        return manual > 0 ? Double(manual)
            : max(passedEffectiveOutroSeconds, 0)
    }
    /// 本剧字幕是否要开：未选过（nil）默认关，不自动开
    /// 内嵌/在线字幕；手动开过才在切集时自动选轨。
    private var subtitleWanted: Bool {
        AppSettings.subtitleEnabled(show: subtitleShowKey) == true
    }
    /// 自动选轨触发记录（字幕诊断）：偏好语言是否下发、
    /// 容器默认选轨是否被拦截、手动选择。
    private var subtitleAutoNote = "自动选轨 未起播"
    /// 字幕诊断补层（2026-12-22）：轨首次发布时间（相对
    /// 本集 load 起点）、选轨结果。native 轨数/字体附件数
    /// 在 updateSubtitleDiagnostic 现读引擎。AE 7.85
    /// 文档已暴露 $isLoadingSubtitles/$isSubtitleActive，
    /// loading 现读引擎，active 仍由当前轨推导（与
    /// 拦截清除口径一致）。
    private var subtitleTracksPublishedAt: Date?
    private var subtitleSelectNote = "选轨结果 未选"
    /// native 轨/字体附件计数：sink 传值存下再写诊断。
    /// @Published willSet 发射时回读引擎是旧值，诊断会
    /// 恒滞后一拍、最后一次发布可能永显 0。
    private var nativeSubtitleTrackCount = 0
    private var fontAttachmentCount = 0

    /// 字幕 load 参数策略（正式/备机共用，纯函数可测）。
    /// 2026-12-22 对照 UZN/ReelFlow：两家 prepareNative-
    /// Subtitles 均开（ReelFlow 构造实证 true、native
    /// 偏好传空），迫使引擎 load 期枚举文本轨；我们备机
    /// 此前提前量 0+恒跳附件+偏好条件发，会话在错参数
    /// 下出生、接管后改回未必重新发布轨，轨恒 0 嫌疑。
    /// 提前量 active 15（过滤正修后降下限，见
    /// activeSubtitleCues），不学 UZN 恒
    /// 默认 60：第二 demuxer 领先减半，用户担心备机
    /// 卡顿，接入时机/续拉/让路一概不动。native 偏好
    /// 仅开字幕/有外挂时下发：它决定 DEFAULT=YES
    /// rendition，未开字幕也下发可能被 AVKit 自动渲染
    /// 破默认关、与宿主 overlay 双字幕；未开时传空学
    /// ReelFlow；prepare 后全关止血见下回归定性。eager
    /// 恒 false 学 ReelFlow，rendition 首次选中才填充，
    /// load 期不预拉全部字幕 reader。
    /// AE 7.85 适配（2026-12-23 查官方 changelog/API）：
    /// maximumSubtitleOffsetSeconds 与
    /// skipsContainerAttachments 均未改名/移除，前者
    /// 仍是引擎属性（同时设 delay/advance 两向、每边
    /// 至少 15s，故未开档设 10 实际下限 15），15/10
    /// 语义原样保留；后者仍是 LoadOptions 字段。
    /// sharesSourceBytes（7.85 新增，默认关）正式+备机
    /// VOD 恒开：字幕前向预取/native reader/附件读/
    /// I-frame/重开与播放 reader 共享已拉字节，同一
    /// 区间只过一次上游（官方 18Mbit/s 字幕+seek
    /// 实测 290MB→210MB、卡顿 27.0s→9.2s）。内存
    /// 上限 sourceByteStoreMemoryBytes 不设走默认
    /// 64MiB/会话（iOS），淘汰块落 session 缓存目录
    /// 占其预算、段优先；正式+备机并存最坏两份上限
    /// 128MiB 常驻（备机暂停待命实际只占片头附近，
    /// 后台 teardown 清空），真机盯内存峰值。直播
    /// 文档明示忽略该选项，不下发免会话身份字段
    /// 无谓变化（shares 是 load 身份字段，reload
    /// 改它会被拒，两条 load 路径必须同口径）。
    /// 字幕开/有外挂时 sourceTailPrefetchBytes 给
    /// 512KiB（7.83 新增，默认尾读 64KB、上限
    /// 4MB；官方口径 512KiB 覆盖 3 小时 1 关键帧/秒
    /// 的 MKV Cues 索引），尾部索引与头并行拉，
    /// 字幕 reader seek/预取少一次串行尾读；代价
    /// 每次 open 多拉至多 512KiB 与头抢慢链路，
    /// 故仅字幕 active 时开，未开走默认 64KB。
    /// prepare 全关止血（2026-12-23 回归定性）：
    /// e16ee37 字幕批正式+备机同开 prepareNative-
    /// Subtitles 后备机全灭（详情/下一集/短剧/百度
    /// 全 No response，正式经代理亦失败、绕代理
    /// 直连 149ms）。prepare 把 AE 切 master 路由、
    /// load 期并发 reader 变多，自家缓存代理探活
    /// 无单飞/单飞锁/整块现拉不承受并发 demand；
    /// UZN 同开 prepare 但备机直连引擎、无自家
    /// 代理这一跳故不触发。关 prepare 只丢 native
    /// rendition（PiP/AirPlay native 字幕暂缺，
    /// 回 39a850e 现状），overlay 轨列表靠探针+
    /// 提前量+偏好语言保留。代理并发修好前勿重开。
    /// inactive 附件评估：native 偏好空
    /// 时无 DEFAULT rendition、overlay 自动选轨被
    /// sink 拦截，附件本身不触发渲染，不跳附件
    /// 不破默认关；但官方明示跳附件只空
    /// fontAttachments/封面，轨/索引/包不变，不跳
    /// 无轨发现收益，只为中途开字幕预拉数十 MB
    /// 字体（第二 reader 与播放抢链路）。故
    /// inactive 保持跳附件省流量/电量，active
    /// 不跳保 ASS 字体。
    struct SubtitleLoadPolicy: Equatable {
        var isActive: Bool
        var advanceSeconds: Double
        var skipsContainerAttachments: Bool
        var preferredLanguages: [String]
        var nativePreferredLanguages: [String]
        var prepareNativeSubtitles: Bool
        var eagerNativeSubtitleReaders: Bool
        var sharesSourceBytes: Bool
        var sourceTailPrefetchBytes: Int?
    }

    nonisolated static func subtitleLoadPolicy(
        wanted: Bool, hasExternal: Bool, isLive: Bool,
        isStandby: Bool = false
    ) -> SubtitleLoadPolicy {
        let active = wanted || hasExternal
        let languages = ["zh-Hans", "zh", "chi", "en"]
        return SubtitleLoadPolicy(
            isActive: active,
            // 串行减法：正式active才15；inactive旧10会被
            // AE钳到15仍开第二reader，只有0真关。备机
            // 待命期恒0，接管finishAdoptedStandby恢复正式档。
            advanceSeconds: active && !isStandby ? 15 : 0,
            skipsContainerAttachments: !active,
            preferredLanguages: languages,
            nativePreferredLanguages: active ? languages : [],
            prepareNativeSubtitles: false,
            eagerNativeSubtitleReaders: false,
            sharesSourceBytes: !isLive,
            sourceTailPrefetchBytes:
                active && !isLive ? 512 * 1024 : nil)
    }

    /// overlay 按时间过滤（2026-12-23 正修）：AE
    /// subtitleCues 是含提前窗口的列表（cue 原始
    /// source PTS），宿主必须按 sourceTime 过滤
    /// start<=sourceTime+偏移<end 再渲染。旧版显
    /// cues.last+7s 到期，显示的是窗口末端未来句
    /// 或滞留旧句，用户实证与声音完全不对。内容
    /// 身份去重防 seek 回放重发同句堆叠（同刻不同
    /// 文本的双说话人保留）；bitmap 同口径，图片
    /// 以 cgImage 身份判重。过滤正确后提前量只
    /// 影响偏移可调范围，active 档降 15 下限省
    /// 第二 reader 带宽。
    nonisolated static func activeSubtitleCues(
        _ cues: [SubtitleCue], sourceTime: Double,
        offset: Double) -> [SubtitleCue] {
        let keys = cues.map { cue -> String in
            switch cue.body {
            case .text, .richText:
                return cue.text ?? ""
            case .image(let image):
                return "img\(ObjectIdentifier(image.cgImage))"
            }
        }
        return activeCueIndices(
            starts: cues.map(\.startTime),
            ends: cues.map(\.endTime), bodyKeys: keys,
            sourceTime: sourceTime, offset: offset)
            .map { cues[$0] }
    }

    /// 过滤纯核（可测）：窗口内、按 start 排序、
    /// 内容身份（start|end|body）去重保首个。
    nonisolated static func activeCueIndices(
        starts: [Double], ends: [Double], bodyKeys: [String],
        sourceTime: Double, offset: Double) -> [Int] {
        let t = sourceTime + offset
        var seen = Set<String>()
        return starts.indices
            .filter { starts[$0] <= t && t < ends[$0] }
            .sorted { starts[$0] < starts[$1] }
            .filter {
                seen.insert(
                    "\(starts[$0])|\(ends[$0])|\(bodyKeys[$0])")
                    .inserted
            }
    }

    /// load 参数快照（诊断面包屑）：prepare/advance/
    /// preferred/地址形态，No response 时判层用，
    /// 不记地址本身防 token 入日志。
    nonisolated static func loadParameterSnapshot(
        policy: SubtitleLoadPolicy, url: URL) -> String {
        "prepare\(policy.prepareNativeSubtitles)"
            + " advance\(Int(policy.advanceSeconds))s"
            + " preferred\(policy.preferredLanguages.count)语"
            + " nativePref\(policy.nativePreferredLanguages.count)语"
            + " shares\(policy.sharesSourceBytes)"
            + " 形态\(addressForm(url.absoluteString))"
    }

    nonisolated static func addressForm(
        _ urlString: String) -> String {
        if PrebufferCacheService.isOwnProxyURL(urlString) {
            return SparseMediaCache.cacheKey(
                fromProxyURL: urlString) != nil
                ? "自家缓存代理" : "自家纯转发代理无k"
        }
        return PrebufferCacheService.isLoopbackHost(
            URL(string: urlString)?.host)
            ? "spider回环直连" : "远程直连"
    }

    /// load 失败行 errorInfo 判层：kind + 抛出错误
    /// domain/code（underlyingCode），No response
    /// 分 AE loopback 与上游。
    @MainActor static func loadFailureDetail(
        engine: AetherEngine?, error: Error) -> String {
        let ns = error as NSError
        let kind = engine?.errorInfo.map { "\($0.kind)" } ?? "无"
        return "kind=\(kind) underlyingCode=\(ns.domain):\(ns.code)"
    }

    /// 字幕诊断段汇总：按剧记忆/当前轨/来源/语言/偏移/
    /// 自动选轨。轨名来自引擎（语言多在轨名内），外挂
    /// 声明带来源与语言；当前轨名与外挂标题对上判外挂，
    /// 否则内嵌/容器轨。
    func updateSubtitleDiagnostic() {
        let memory = AppSettings.subtitleEnabled(show: subtitleShowKey)
        let memoryText = memory == nil ? "未选过(默认关)"
            : (memory == true ? "手动开" : "手动关")
        let current = subtitleTracks.first {
            $0.id == selectedSubtitleTrackID
        }
        let externalText = currentSubtitles.isEmpty ? "无"
            : currentSubtitles.map {
                "\($0.origin)[\($0.title.isEmpty ? "无题" : $0.title)"
                + "/\($0.language ?? "语言未知")]"
            }.joined(separator: ",")
        let originText: String
        if let current {
            if let hit = currentSubtitles.first(where: {
                !$0.title.isEmpty && current.name.contains($0.title)
            }) {
                originText = hit.origin
            } else {
                originText = "内嵌/容器"
            }
        } else {
            originText = "无当前轨"
        }
        let tracksText = subtitleTracks.isEmpty ? "无"
            : subtitleTracks.map { "#\($0.id) \($0.name)" }
                .joined(separator: " | ")
        AppDiagnosticStore.shared.subtitleSection =
            "开关按剧记忆 \(memoryText) 剧键[\(subtitleShowKey.isEmpty ? "空" : subtitleShowKey)]"
            + " 当前轨 \(current.map { "#\($0.id) \($0.name)" } ?? "关闭")"
            + " 来源 \(originText)"
            + " 引擎轨\(subtitleTracks.count)条 [\(tracksText)]"
            + " 外挂声明 \(externalText)"
            + " 偏好语言 zh-Hans>zh>chi>en"
            + " 主字幕偏移\(String(format: "%+.1f", UserDefaults.standard.double(forKey: HawkConfig.SUBTITLE_MAIN_DELAY)))s(提前量\(subtitleWanted || !currentSubtitles.isEmpty ? 15 : 10)s)"
            + " 当前cue \(subtitleCues.count)条"
            + subtitleTimingDiagnosticText()
            + " \(subtitleAutoNote)"
            + " native轨\(nativeSubtitleTrackCount)条"
            + " 字体附件\(fontAttachmentCount)个"
            + " 轨发布\(subtitleTracksPublishedText())"
            + " \(subtitleSelectNote)"
            + " active\(selectedSubtitleTrackID != nil)"
            + " loading\(engine?.isLoadingSubtitles == true)"
    }

    /// 字幕时序判读：sourceTime/active cue 起止/
    /// lead（窗口末端 cue 距播放头），一眼分提前
    /// 窗口未过滤与真错位。
    private func subtitleTimingDiagnosticText() -> String {
        let offset = UserDefaults.standard.double(
            forKey: HawkConfig.SUBTITLE_MAIN_DELAY)
        let active = Self.activeSubtitleCues(
            subtitleCues, sourceTime: subtitleSourceTime,
            offset: offset)
        let activeText = active.isEmpty ? "无"
            : active.map {
                String(format: "%.1f-%.1f", $0.startTime, $0.endTime)
            }.joined(separator: ",")
        let lead = subtitleCues.map(\.startTime).max()
            .map { $0 - subtitleSourceTime }
        return " sourceTime\(String(format: "%.1f", subtitleSourceTime))s"
            + " activeCue[\(activeText)]"
            + " lead\(lead.map { String(format: "%.1f", $0) } ?? "无")s"
    }

    /// 轨首次发布相对本集 load 起点的耗时；未发布记未发布，
    /// 与 native 轨数/字体附件合看分「没发布/发布未选中/
    /// 选中无 cue」三层。
    private func subtitleTracksPublishedText() -> String {
        guard let publishedAt = subtitleTracksPublishedAt else {
            return "未发布"
        }
        guard let loadStartedAt else { return "已发布(起点未知)" }
        if switchPath == "备机接管" || switchPath == "等备机接管" {
            return "接管时已发布"
        }
        let delta = publishedAt.timeIntervalSince(loadStartedAt)
        return delta >= 0
            ? "load后\(String(format: "%.1f", delta))s"
            : "load前已发布(备机)"
    }
    private var currentIsLive = false
    private var wantsPlay = false
    /// 拖动预览 5 秒桶缓存（AE 缓存帧命中后复用，拖回秒出）。
    private var scrubPreviewCache: [Int: PlatformImage] = [:]
    private var collectionPreviewPrewarmInFlight = false
    /// AE FrameExtractor（任意时间点关键帧抽帧，第二 demuxer）：
    /// 缓存帧未覆盖的未播段兜底。只对回环 spider/自家代理/
    /// 本地文件启用——这类地址可复用多连接；远程直链可能
    /// 一次性 token，不开第二连接消费。按地址保留一份。
    private var frameExtractor: FrameExtractor?
    private var frameExtractorURLString: String?
    /// 抽帧单飞：在途抽帧任务与代次。新桶/新偏移
    /// 先取消上一份再起新的——旧版换桶只取消视图
    /// scrubTask，抽帧子任务是孤儿继续跑，快速拖动
    /// 数十桶并发压同一抽帧器，AE 饥饿让路/忙碌
    /// 全回 nil，停住的最后一桶也被孤儿饿死
    /// （2026-12-21 采集 HLS 预缓存已完成、领先
    /// 108 秒拖动仍恒未命中）。
    private var frameExtractTask: Task<CGImage?, Never>?
    private var frameExtractGeneration = 0
    /// 预览诊断去重：同结果只记首次，状态变化才再记，
    /// 防拖动逐桶刷屏把诊断段挤爆。
    private var lastScrubLogState: String?
    /// 长按倍速临时档生效中：期间各处倍速重申不得覆盖
    /// 临时档，松开 restorePlaybackRate 清除并恢复设定档。
    private var isTransientRateActive = false
    private var didReportFailure = false
    private var didReportEnded = false
    /// ended 上报被宿主拒绝时的重试节流时刻。
    private var lastEndedReportAt = Date.distantPast
    private var loadGeneration = 0
    private var loadTask: Task<Void, Never>?
    /// 切集计时诊断：play 入口时刻与走的路径（备机接管/
    /// 等备机接管/正式 load），真播放时记切集→出画耗时。
    private var switchStartedAt: Date?
    private var switchPath = ""
    private var firstFrameWatchdogTask: Task<Void, Never>?
    /// 首帧后迟到 error 宽限观察（首播闪黑屏攒修）：
    /// 首帧已出且进度刚在推进时 error 迟到，先观察
    /// 数秒不拆 surface/不上报宿主；时钟持续推进或
    /// phase 回 playing 吞瞬时 error，进度冻结/phase
    /// 持续 error/领先耗尽才进原失败链延迟重试。
    /// 代次绑定防串集，重复 error 只计数不重起观察。
    private var lateErrorGraceTask: Task<Void, Never>?
    private var lateErrorGraceGeneration = -1
    private var lateErrorGraceStartedAt: Date?
    private var lateErrorGraceBaselinePosition: Double = 0
    private var lateErrorGraceSuppressedCount = 0
    /// 宽限吞后复查：时钟靠缓冲领先滑行数秒后冻结
    /// 的真死亡，观察窗内看似持续推进会被吞，吞后
    /// 8 秒复查一次，冻结且 phase 未回 playing 则
    /// 带原 message 进失败链，不留卡死无重试。
    private var lateErrorRecheckTask: Task<Void, Never>?
    private var lateErrorRecheckGeneration = -1
    private var lateErrorRecheckBaselinePosition: Double = 0
    /// 进度推进戳：时钟每推进 0.25 媒体秒刷新时刻，
    /// 宽限门认「最近 3 秒内真推进过」，不认 isPlaying
    /// 标志（error sink 先清它）。seek/新代次重置，
    /// 防旧集/跳跃位置冒充推进；首帧时刻种子一戳，
    /// 只开观察门，吞不吞仍看观察期持续推进。
    private var progressAdvanceBaselinePosition: Double?
    private var lastProgressAdvanceAt: Date?
    /// 切集后自动播放看门狗：接管/正式 load 后 wantsPlay
    /// 为真却仍暂停时重申 play，防卡 00:00 等用户点。
    private var switchPlayWatchdogTask: Task<Void, Never>?
    private var seekTask: Task<Void, Never>?
    /// 长后台暂停恢复：进后台时刻、待恢复进度、引擎是否
    /// 已明显死亡（idle/error/无时长）、探活看门狗。
    private var backgroundedAt: Date?
    private var pendingForegroundRecoveryPosition: Double?
    private var pendingForegroundEngineDead = false
    private var foregroundRecoveryTask: Task<Void, Never>?
    /// 本次回前台的后台时长与恢复起播时刻：诊断记
    /// 「后台 Xs → 点播放/自动续播 → 真正播放耗时」，
    /// 验证缓冲是否还随后台时长增长。
    private var foregroundBackgroundSeconds: Double = 0
    private var foregroundRecoveryStartedAt: Date?
    private var loadStartedAt: Date?
    private var loadReturnedAt: Date?
    /// -1=尚无首帧：旧初值 0 与 loadGeneration 初值
    /// 同为 0，详情备机接管 subscribe 回放 duration/
    /// 首帧 sink 时误判首帧已记，提前启动预缓存/徽章
    /// 重算与接管 seek/play 叠加（2026-12-22 接管后
    /// SIGABRT 嫌疑之一）。
    private var firstFrameRecordedGeneration = -1
    /// 首帧时刻（闪断窗面包屑锚点）：起播数秒后画面
    /// 闪一下像重新解析（2026-12-26 用户视频，一直
    /// 有），首帧后 10s 内所有 load/surface 重建/
    /// route/尺寸/格式/PiP 重建/seek 事件带 +ms 记
    /// 面包屑，下份诊断定位唯一触发者。
    private var firstFrameAt: Date?
    private var lastNotedVideoRoute: String?
    /// 接管后正式预缓存待重启代次：接管时时长未知
    /// 先记下，duration sink/recordFirstFrame 补
    /// 立即重启，不等 5 秒轮询（28s 空窗）。
    private var pendingTakeoverPrefetchGeneration = -1
    /// 正式预缓存启动面包屑已记代次（防轮询刷屏）。
    private var prefetchStartBreadcrumbGeneration = -1
    /// 大领先卡顿诊断节流时刻。
    private var lastStallDiagnosticAt = Date.distantPast
    private var lastBadgeFactsRefreshAt: Date?
    /// 文件头探针结果（补 AE 不暴露的编码/位深/帧率/轨语言）。
    private var badgeProbe: BadgeMediaProbe.Result?
    private var badgeProbeURL: String?
    private var lastNetSpeedUpdateAt: Date?
    private var netSpeedMeter = NetSpeedMeter()
    private var lastUpstreamBytes: Int64 = -1
    private var lastProgressCallbackAt: Date?
    private var startupProfileNote = ""
    /// 当前 load 是否走了 nativeRemoteHLS（AVPlayer 直交，
    /// remoteBypass）：真机 nativeItemFailed 首帧未到时自动
    /// 回退摄取/demux 路径重试一次。采集 m3u8 地址可重试
    /// （非一次性网盘直链，网盘原画不走 native 不受影响）。
    private var currentNativeRemoteHLS = false
    private var didNativeFallback = false
    private var didCertProxyFallback = false
    private var nativeFallbackNote = ""
    private var currentStartPosition: Double = 0
    private var liveResetCount = 0
    private var onProgressChanged: ((Double, Double?) -> Void)?
    private var onPlaybackEnded: (() -> Bool)?
    private var onPlaybackFailed: (() -> Void)?

    static let browserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
        + "Version/17.0 Mobile/15E148 Safari/604.1"

    private static var sharedEngine: AetherEngine?
    private static var sharedEngineError: String?

    /// 暂停切后台保活（AE 官方 Background behaviour）：
    /// 默认暂停视频进后台只保留 15 秒宽限
    /// （backgroundTeardownGraceSeconds），超时引擎主动
    /// 释放视频管线（wedge-safe teardown），回前台点播放
    /// 要重建 producer+重探针+重新拉流缓冲，后台越久
    /// 连接/令牌越凉、缓冲越久（用户真机）。开
    /// retainsVideoPipelineWhenBackgrounded 让暂停管线
    /// 穿过后台挂起保留（须在进后台前设置，故引擎创建
    /// 即设）；宽限同步拉到 1 小时兜底。代价：系统可能
    /// 已失效解码会话，回前台 play 无进展时由恢复看门狗
    /// reloadAtCurrentPosition 兜底（见 beginForegroundRecovery）。
    private static func configureBackgroundRetention(
        _ engine: AetherEngine
    ) {
        engine.retainsVideoPipelineWhenBackgrounded = true
        engine.backgroundTeardownGraceSeconds = 3600
        // 字幕提前量默认先关零省电，正式 load 前按本集
        // 是否开字幕/有外挂恢复（见 startLoad）：恒关零
        // 时真机内嵌 ass/srt 引擎轨恒 0 条、菜单无轨可选
        // （2026-12-21 诊断，文件头探针明明有轨）。
        engine.maximumSubtitleOffsetSeconds = 0
    }

    private static func makeEngine() -> (AetherEngine?, String?) {
        if let sharedEngine { return (sharedEngine, nil) }
        if let sharedEngineError { return (nil, sharedEngineError) }
        do {
            let created = try AetherEngine()
            configureBackgroundRetention(created)
            sharedEngine = created
            return (created, nil)
        } catch {
            sharedEngineError = error.localizedDescription
            return (nil, sharedEngineError)
        }
    }

    // MARK: - 备机引擎预 load（预载秒切）
    // 第二引擎后台 load 下一集并暂停待命，切集时接管为
    // 主引擎只切换播放。AE 官方口径 one engine per app，
    // 备机与主机并存是试验：预 load 失败静默回退原路径
    // （预拉缓存喂 load），诊断 [预载] 记备机结果。
    private static var standbyEngine: AetherEngine?
    private static var standbyURLString: String?
    /// 就绪（2026-12-23 领先门）：缓冲到起播点+30s
    /// 才标就绪（百分比 100% 变绿/自动切集接管认
    /// 它）。旧版起播点+2s 即就绪，百度原画备机
    /// 缓冲 235s 领先 1s 接管即卡。
    private static var standbyReady = false
    /// 可接管：load 完成且缓冲≥起播点+2s（或首帧）。
    /// 手动切集/点播不拦、立即接管；自动切集等
    /// 就绪（领先 30s）或超时走正式 load。
    private static var standbyAdoptable = false
    /// 备机集号（面包屑带集号；-1 未知）。
    private static var standbyEpisodeIndex = -1
    /// 当前正式集号（DetailViewModel 起播时登记，
    /// 接管后 play/首帧/预缓存/看门狗面包屑用）。
    private static var breadcrumbEpisodeIndex = -1
    private static var standbyTask: Task<Void, Never>?

    /// 接管就绪领先门秒数（起播点后须缓冲满）。
    static let standbyLeadGateSeconds: Double = 30
    /// 自动切集等领先门超时：到期未达标取消备机
    /// 走正式 load（正式预缓存播放点锚立即重启，
    /// 不再领先 1s 接管卡死）。
    static let standbyLeadWaitTimeoutSeconds: Double = 12

    static func noteEpisodeIndex(_ index: Int) {
        breadcrumbEpisodeIndex = index
    }

    static var breadcrumbEpisodeText: String {
        breadcrumbEpisodeIndex >= 0
            ? "第\(breadcrumbEpisodeIndex + 1)集" : "集号未知"
    }
    /// 备机 load 的起播点（手动片头/社区片头尾/
    /// 续播点，load 初始位置）：切集起播点与之
    /// 同点（±2s）才接管零 seek；错位不接管补
    /// seek，走正式 load 初始定位（补 seek +
    /// surface 重建即黑闪半秒再续播片头）。
    private static var standbyStartPosition: Double = 0
    /// 备机 load 在途（切集时可短等接管，见 play）。
    private static var standbyInFlight = false
    /// 备机 load 启动时刻：手动等备机无缓冲早
    /// 放弃判定（自启动计时，不自点播计时，
    /// 详情页已预热数秒的死备机点播即放弃）。
    private static var standbyStartedAt: Date?
    /// 最近备机 load 失败的地址：正式 load 同地址时
    /// 跳过同地址缓存重试、直进绕代理直连档。
    private static var standbyFailedURLString: String?
    /// 备机已回退直连的身份地址：直连绕过稀疏缓存，
    /// 宿主续拉再拉同一文件即双路上游且不共享落盘，
    /// 续拉监测到此标记即停（见 DetailViewModel）。
    private static var standbyDirectFallbackURLString: String?
    private static var standbyGeneration = 0
    private static var standbyWatchdog: Task<Void, Never>?
    /// 自动切集标记：ended 上报被宿主接受时置位，
    /// 下一次 play 消费（30 秒内有效）。片尾跳过
    /// 走 PlayerView onPlaybackEnded 不经此处，靠
    /// play 入口旧集剩余≤片尾窗的启发式兜底（见
    /// play 内判定注释）。手动下一集/选集不置位，
    /// 领先门不拦手动接管。
    private static var nextPlayAutoSwitchAt: Date?

    /// 诊断秒数安全转换：bufferedPosition/起播点为 NaN
    /// 或无穷时 Int() 直接 SIGTRAP（切集闪退嫌疑），
    /// 钳到有限非负再转。
    static func safeSeconds(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(max(value, 0), 86_400))
    }

    /// 取消备机（等备机超时转正式 load / 备机 load 超时）：
    /// 停引擎断流量，不与正式 load 双拉耗电耗流量。
    static func cancelStandby(reason: String) {
        guard standbyInFlight || standbyAdoptable
            || standbyEngine != nil else { return }
        CrashLogStore.breadcrumb(
            "备机取消 第\(standbyEpisodeIndex + 1)集 standbyGen=\(standbyGeneration) 原因\(reason) 就绪\(standbyReady) 可接管\(standbyAdoptable) 缓冲到\(standbyEngine.map { safeSeconds($0.clock.bufferedPosition) } ?? 0)s")
        standbyGeneration += 1
        standbyWatchdog?.cancel()
        standbyWatchdog = nil
        standbyTask?.cancel()
        standbyTask = nil
        standbyEngine?.stop()
        standbyEngine = nil
        standbyURLString = nil
        standbyReady = false
        standbyAdoptable = false
        standbyEpisodeIndex = -1
        standbyInFlight = false
        standbyStartedAt = nil
        standbyDirectFallbackURLString = nil
        standbyStartPosition = 0
        AppDiagnosticStore.shared.appendPreloadNote(
            "备机取消 \(reason)")
    }

    /// 备机是否已就绪待命该地址（预载命中消费判定：
    /// 预拉 0KB 且备机未就绪的命中是死地址，不消费）。
    static func standbyReady(for urlString: String) -> Bool {
        standbyReady && standbyURLString == urlString
    }

    /// 备机是否已挂载该地址（在途/可接管/就绪）：
    /// 社区标记晚到修正只重挂已挂载备机，未挂载
    /// 只更新预备登记、串行链挂载时读新起播点，
    /// 不提前挂机挤串行首段。
    static func standbyMounted(for urlString: String) -> Bool {
        standbyURLString == urlString
            && (standbyInFlight || standbyAdoptable
                || standbyReady)
    }

    /// 备机可接管（领先未满 30s 也可手动接管）：
    /// 百分比 100% 判定用——可接管但未就绪时不
    /// 置绿，等领先门达标。
    static func standbyAdoptable(for urlString: String) -> Bool {
        standbyAdoptable && standbyURLString == urlString
    }

    /// 备机当前缓冲领先秒数（缓冲尾-起播点），
    /// 无备机返回 nil。诊断/领先门判读用。
    static func standbyLeadSeconds(
        for urlString: String) -> Double? {
        guard standbyURLString == urlString,
              let engine = standbyEngine else { return nil }
        let buffered = engine.clock.bufferedPosition
        guard buffered.isFinite else { return nil }
        return max(buffered - standbyStartPosition, 0)
    }

    static func standbyFailed(for urlString: String) -> Bool {
        standbyFailedURLString == urlString
    }

    /// 备机是否已回退直连该身份地址（宿主续拉停拉
    /// 判定：直连备机与续拉双拉同一上游）。
    static func standbyDirectFallback(
        for urlString: String) -> Bool {
        standbyDirectFallbackURLString == urlString
    }

    /// 备机是否仍在 load 该地址（预载百分比判定用：
    /// 预拉 0KB 时备机既未就绪也不在途即已失败/超时
    /// 取消，百分比应清除不挂 0.00%）。
    static func standbyInFlight(for urlString: String) -> Bool {
        standbyInFlight && standbyURLString == urlString
    }

    /// AE 官方 prewarm（播放中下一集，2026-12-22
    /// 用户定）：只拉开头字节进内存，无引擎实例/
    /// 无音频会话/无 layer、不碰解码器，正式
    /// load 同 URL+同 headers 时吃暖字节。播放中
    /// 不再开第二台备机引擎（loopback 管线接入
    /// 卡画面）；详情页无正式播放仍走备机秒切。
    /// headers 须与正式 load 的 effectiveHeaders
    /// 完全一致，否则暖字节不被采纳。
    @discardableResult
    static func prewarmNextEpisode(
        url: URL, headers: [String: String],
        source: String
    ) async -> Bool {
        let startedAt = Date()
        CrashLogStore.breadcrumb("AEprewarm开始 \(source)")
        let report = await AetherEngine.prewarm(
            url: url,
            httpHeaders: effectiveHeaders(headers, url: url))
        let warm = report.isWarm
            && AetherEngine.isPrewarmed(url: url)
        AppDiagnosticStore.shared.appendPreloadNote(
            "AEprewarm \(source) "
            + (warm
                ? "已暖 retained=\(report.retainedBytes / 1024)KB"
                : "未暖 declined=\(report.declined) retained=\(report.retainedBytes / 1024)KB")
            + " 耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms")
        CrashLogStore.breadcrumb(
            "AEprewarm结束 \(source) 已暖\(warm)")
        return warm
    }

    static func isPrewarmedNextEpisode(urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return AetherEngine.isPrewarmed(url: url)
    }

    /// 预载命中一次性标记：详情消费预备结果时登记地址，
    /// 正式 load 同地址时降探测（文件头+落点已落盘，
    /// 探针读本地缓存，8MiB/5s 纯等量；降 2MiB/2s
    /// 压切集首帧，2026-12-21 用户选）。标记只认
    /// 精确地址、60 秒过期、消费即清，冷起播/正式
    /// 解析地址不命中保持 8MiB/5s。风险：多轨 MKV
    /// 晚解析音轨/字幕轨可能漏，真机验轨列表。
    private static var preloadHitURLString: String?
    private static var preloadHitAt = Date.distantPast

    static func notePreloadHit(urlString: String) {
        preloadHitURLString = urlString
        preloadHitAt = Date()
    }

    private static func consumePreloadHit(url: URL) -> Bool {
        guard preloadHitURLString == url.absoluteString,
              Date().timeIntervalSince(preloadHitAt) < 60
        else { return false }
        preloadHitURLString = nil
        return true
    }

    /// 备机真实数据诊断：就绪/在途/失败/起播点/缓冲到/
    /// 地址形态。No response 时与探活/片头状态对账。
    static var standbyDiagnosticLine: String {
        let form = standbyURLString.map {
            addressForm($0)
        } ?? "无"
        return "备机 就绪\(standbyReady) 可接管\(standbyAdoptable) 在途\(standbyInFlight)"
            + " 失败地址\(standbyFailedURLString != nil)"
            + " 起播点\(safeSeconds(standbyStartPosition))s"
            + " 缓冲到\(standbyEngine.map { safeSeconds($0.clock.bufferedPosition) } ?? 0)s"
            + " 领先\(standbyEngine.map { safeSeconds($0.clock.bufferedPosition - standbyStartPosition) } ?? 0)s/门\(Int(standbyLeadGateSeconds))s"
            + " 形态\(form)"
            + " 地址\(standbyURLString.map { AppDiagnosticStore.maskedURL($0) } ?? "无")"
    }

    /// 释放备机引擎：退出播放后备机（含已 load 的缓冲段与
    /// 保活管线）不释放会与主引擎双份常驻，后台内存压力
    /// 下易被系统杀进程。退出播放即释放，下次预载重建。
    static func releaseStandby() {
        cancelStandby(reason: "退出播放释放备机")
    }

    static func preloadStandby(url: URL, headers: [String: String],
                               subtitles: [SourceSubtitle],
                               source: String,
                               startPosition: Double = 0,
                               showKeys: [String] = [],
                               identityURLString: String? = nil,
                               fallbackURLString: String? = nil,
                               episodeIndex: Int = -1) {
        // 备机身份地址=预备登记地址（自家代理），
        // 实际 load 地址可为回退直连：接管/就绪判定
        // 认身份地址，引擎读直连不影响消费命中。
        let identity = identityURLString ?? url.absoluteString
        // 同地址同起播点已就绪/在途不重启：重复触发
        // 曾取消重 load，备机永远差几秒就绪、切集
        // 只能等超时转正式 load。同址起播点变了
        // （手动片头后设/续播点后到/社区标记后知）
        // 必须按新点重 load：旧版无条件复用，备机
        // 停在文件头/旧片头点，接管再 seek 到设置
        // 片头/续播点，surface 重建黑闪半秒。
        if standbyURLString == identity,
           standbyReady || standbyAdoptable
            || standbyInFlight {
            if EpisodeStartPolicy.standbyMatchesStart(
                standbyStart: standbyStartPosition,
                startPosition: startPosition) {
                return
            }
            AppDiagnosticStore.shared.appendPreloadNote(
                "备机同址起播点变化重load \(source) 第\(episodeIndex + 1)集 旧点\(safeSeconds(standbyStartPosition))s 新点\(safeSeconds(startPosition))s load初始定位不接管补seek")
            CrashLogStore.breadcrumb(
                "备机同址起播点变化重load 第\(episodeIndex + 1)集 旧点\(safeSeconds(standbyStartPosition))s 新点\(safeSeconds(startPosition))s")
        }
        cancelStandby(reason: "换备机目标")
        standbyFailedURLString = nil
        standbyDirectFallbackURLString = nil
        standbyGeneration += 1
        let generation = standbyGeneration
        standbyReady = false
        standbyAdoptable = false
        standbyEpisodeIndex = episodeIndex
        standbyInFlight = true
        standbyStartedAt = Date()
        standbyStartPosition = startPosition.isFinite ? max(startPosition, 0) : 0
        standbyURLString = identity
        // 起始也记一条：只有完成/失败记录时，备机 load
        // 挂住与没启动在诊断里分不开（采集 HLS 备机
        // 17 秒未就绪无任何记录，2026-12-15 诊断）。
        AppDiagnosticStore.shared.appendPreloadNote(
            "备机预load开始 \(source) 第\(episodeIndex + 1)集 起播点\(safeSeconds(standbyStartPosition))s 领先门\(Int(standbyLeadGateSeconds))s")
        CrashLogStore.breadcrumb(
            "备机预load开始 \(source) 第\(episodeIndex + 1)集 standbyGen=\(generation) 起播点\(safeSeconds(standbyStartPosition))s")
        // 备机 load 期间缓存预拉让路（闸门租约，load 结束
        // 释放并恢复被挂起的预拉），防抢连接拖慢备机。
        let gate = SparseMediaCache.shared.beginPreloadPriority()
        // 备机不拆继续缓冲：watchdog 只兜 load 本身
        // 挂死+继续缓冲窗（150 秒），不再 20 秒拆机
        // 把已攒缓冲清零。优先闸门另有 20/180 秒
        // 封顶强制释放，备机久等不堵预缓存恢复。
        standbyWatchdog = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(
                StandbyBufferPolicy.watchdogSeconds * 1_000_000_000))
            guard !Task.isCancelled,
                  standbyGeneration == generation else { return }
            // 看门狗判定面包屑（只加日志）：可接管
            // 备机不拆（领先未满 30s 保留手动接管/
            // 自动切等达标），未可接管才判死拆机。
            CrashLogStore.breadcrumb(
                "备机看门狗判定 \(source) 第\(standbyEpisodeIndex + 1)集 standbyGen=\(generation) 在途\(standbyInFlight) 就绪\(standbyReady) 可接管\(standbyAdoptable) 缓冲到\(standbyEngine.map { safeSeconds($0.clock.bufferedPosition) } ?? 0)s 判定\(standbyInFlight && !standbyReady && !standbyAdoptable ? "拆机" : "保留")")
            guard standbyInFlight, !standbyReady,
                  !standbyAdoptable else { return }
            cancelStandby(reason: "\(source)预load超\(Int(StandbyBufferPolicy.watchdogSeconds))秒")
        }
        standbyTask = Task { @MainActor in
            // 经自家代理预热失败回退直连预热一次：
            // 采集直链（头条系 mp4）代理块拉正常、
            // 引擎经代理 load 报 No response，正式
            // 绕代理直连可播（2026-12-21 23:22
            // 诊断云初令三集备机全灭）。只预热无
            // 落盘兜底后不回退即整集无预热。身份
            // 地址保持代理登记地址，接管照常命中。
            @MainActor func retryDirectFallback(reason: String) -> Bool {
                guard let fallbackURLString,
                      fallbackURLString != url.absoluteString,
                      let fallback = URL(string: fallbackURLString),
                      fallback.scheme == "http"
                        || fallback.scheme == "https"
                else { return false }
                AppDiagnosticStore.shared.appendPreloadNote(
                    "备机预load失败 \(source) \(reason) 回退直连预热")
                Self.preloadStandby(
                    url: fallback, headers: headers,
                    subtitles: subtitles, source: source,
                    startPosition: startPosition,
                    showKeys: showKeys,
                    identityURLString: identity,
                    fallbackURLString: nil,
                    episodeIndex: episodeIndex)
                // 递归调用内 cancelStandby 会清标记，
                // 返回后（同主线程、无交错）再置位。
                Self.standbyDirectFallbackURLString = identity
                return true
            }
            var gateReleased = false
            defer {
                if !gateReleased {
                    SparseMediaCache.shared.endPreloadPriority(
                        generation: gate)
                }
            }
            do {
                // 挂载冲击诊断（2026-12-23）：引擎创建
                // 在 MainActor 上同步执行，耗时与正式
                // 健康同记，卡顿对账分 CPU/主线程 vs
                // 上游竞争。
                let engineInitStartedAt = Date()
                let engine = try AetherEngine()
                CrashLogStore.breadcrumb(
                    "备机引擎创建 \(source) 第\(episodeIndex + 1)集 耗时\(Int(Date().timeIntervalSince(engineInitStartedAt) * 1000))ms "
                    + SparseMediaCache.shared.formalHealthNote)
                configureBackgroundRetention(engine)
                standbyEngine = engine
                var options = LoadOptions()
                options.httpHeaders = effectiveHeaders(headers, url: url)
                options.externalSubtitles = subtitles.map { subtitle in
                    ExternalSubtitleTrack(
                        url: subtitle.url,
                        name: subtitle.title.isEmpty ? nil : subtitle.title,
                        language: subtitle.language,
                        httpHeaders: subtitle.headers.isEmpty
                            ? nil : subtitle.headers)
                }
                // 字幕参数与正式 load 对齐（见
                // subtitleLoadPolicy）：备机此前提前量恒 0
                // （configureBackgroundRetention）、恒跳容器
                // 附件、偏好语言条件发，会话在错参数下出生，
                // 接管后恢复未必重新发布轨（轨恒 0 嫌疑，
                // 2026-12-22 对照 UZN/ReelFlow）。偏好恒
                // 下发只为出轨列表，未开字幕的剧自动选上
                // 由 activeSubtitleTrackIndex sink 拦截清除，
                // 默认关不变。只改 load 参数，不动备机接入
                // 时机/续拉/让路；但提前量 >0 会开字幕前向
                // 预取第二 reader（远程容器按字节读、集群
                // 含视频数据），备机期与正式播放+续拉并发
                // 是新增一份读，真机盯 petal/续拉速率；
                // 备机提前量恒0，待命期不开字幕前向reader。
                let subtitlePolicy = Self.subtitleLoadPolicy(
                    wanted: AppSettings.subtitleEnabled(
                        anyOf: showKeys) == true,
                    hasExternal: !subtitles.isEmpty,
                    isLive: false, isStandby: true)
                engine.maximumSubtitleOffsetSeconds =
                    subtitlePolicy.advanceSeconds
                options.preferredSubtitleLanguages =
                    subtitlePolicy.preferredLanguages
                options.prepareNativeSubtitles =
                    subtitlePolicy.prepareNativeSubtitles
                options.nativeSubtitlePreferredLanguages =
                    subtitlePolicy.nativePreferredLanguages
                options.eagerNativeSubtitleReaders =
                    subtitlePolicy.eagerNativeSubtitleReaders
                // AE 7.85 sharesSourceBytes 备机同开（见
                // subtitleLoadPolicy）：接管即成正式会话，
                // 身份字段 load 时定死、reload 改不了，
                // 备机不开接管后整集无共享。尾预取同理
                // 字幕 active 才给；赋值用整数表达式
                // 推断字段类型（同 sessionCacheByteBudget
                // 口径，本机无 swiftc 不赌 Int/Int64）。
                options.sharesSourceBytes =
                    subtitlePolicy.sharesSourceBytes
                options.sourceTailPrefetchBytes =
                    subtitlePolicy.sourceTailPrefetchBytes == nil
                    ? nil : 512 * 1024
                // 备机探针与正式同档：此前不传
                // subtitlesWanted，字幕开时备机仍
                // 8MiB/5s 出生、接管后轨发现已定格。
                let profile = startupProfile(
                    url: url, isLive: false,
                    subtitlesWanted: subtitlePolicy.isActive)
                if let probesize = profile.probesize {
                    options.probesize = probesize
                }
                if let maxAnalyze = profile.maxAnalyzeDurationMicroseconds {
                    options.maxAnalyzeDuration = maxAnalyze
                }
                options.progressiveSegmentDelivery = true
                options.nativeRemoteHLS = false
                // UZN 口径（2026-12-22 用户定）：
                // 下一集备机 80% 晚触发、预缓存已
                // 串行拉完上游空闲才接入，提前缓冲
                // 上限 200MB（2026-12-23 用户定，
                // 不再对齐 UZN 的500MB）：前向
                // 窗给600段（对齐UZN备机）+
                // sessionCacheByteBudget与hard limit
                // 同为200MB，预算不是软目标。
                // 注意预算/大窗只是上限不是拉取
                // 目标：备机 load 后 pause，producer
                // 只缓冲到起播点附近就停，不会自己
                // 拉满 500MB（2026-12-22 18:57 真机：
                // 缓冲到 101s、切过去卡缓冲）。
                // 200MB 预缓存由宿主续拉落盘
                // （DetailViewModel continuationPull），
                // 备机只管秒切；预算保留作接管后
                // session 保留上限。详情备机 4 段够点播
                // 秒切、不设预算。下一集备机
                // secondary：不写显示准则、不抢
                // Now Playing、跳过 play gate 准则
                // 等待（AE 多引擎契约），接入不抖
                // 正式画面；接管后整集仍 secondary，
                // 同剧 HDR 格式一致时准则沿用主机
                // 已写值。logTag 按契约 load 前设置。
                // 预算赋值用整数表达式推断字段类型，
                // 数值与 PreloadProgressMath
                // .nextEpisodeStandbyBufferByteLimit
                // 保持一致（200MB）。
                // 详情备机窗 4→32 段（2026-12-23 领先
                // 门）：4 段缓冲领先够不到起播+30s，
                // 就绪永不标、百分比永不变绿；32 段
                // 盖住 30s 门（段时长未知留余量），
                // 详情无正式播放竞争。接管后整集保留
                // 32 段窗（正式 6/10），producer 更靠
                // 前，真机盯耗电/内存。
                options.forwardBufferSegments =
                    source == "预载下一集" ? 600 : 32
                if source == "预载下一集" {
                    options.sessionCacheByteBudget =
                        200 * 1024 * 1024
                    options.sessionCacheHardLimitBytes =
                        200 * 1024 * 1024
                    options.sharedOutputRole = .secondary
                    engine.logTag = "standby-next"
                }
                // 备机后台 scrub 预生成跟拖动预览开关：
                // 备机接管即成主机，LoadOptions 随引擎保留，
                // 恒关会让接管后整集无 AE 预生成帧、拖动
                // 预览只剩 on-demand 兜底链（真机无画面）。
                // 开关开时待命期就开始爬关键帧，接管后
                // 已缓存段直接有帧；关时不生成也不显小窗。
                // 下一集备机待命期不爬 scrub：爬帧 demand
                // 非 preloadOwned、卡顿真停取消不到，与
                // 续拉+正式 miss 三路抢上游（10% 起卡约
                // 10 秒）。接管后拖动预览走 on-demand
                // FrameExtractor（MKV 已真机出图）；详情
                // 预载无正式播放竞争，保持开关口径。
                options.generatesBackgroundScrubPreviews =
                    AppSettings.seekPreviewThumbnail
                    && source != "预载下一集"
                options.skipsContainerAttachments =
                    subtitlePolicy.skipsContainerAttachments
                let startedAt = Date()
                CrashLogStore.breadcrumb(
                    "备机load调用 \(source) 窗\(options.forwardBufferSegments) secondary\(source == "预载下一集") \(Self.loadParameterSnapshot(policy: subtitlePolicy, url: url))")
                _ = try await engine.load(
                    url: url,
                    startPosition: standbyStartPosition > 0
                        ? standbyStartPosition : nil,
                    options: options)
                guard !Task.isCancelled,
                      standbyGeneration == generation,
                      standbyURLString == identity else {
                    engine.stop()
                    return
                }
                engine.pause()
                CrashLogStore.breadcrumb(
                    "备机load返回 \(source) 第\(episodeIndex + 1)集 耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms 缓冲到\(safeSeconds(engine.clock.bufferedPosition))s "
                    + SparseMediaCache.shared.formalHealthNote)
                // load 返回只代表 playlist/容器探通，不代表
                // 分片拉得到（2026-12-20《心诉》第4集）。
                // 两档（2026-12-23 领先门）：缓冲≥起播+2s
                // 或首帧=可接管（手动不拦）；缓冲≥起播
                // +30s=就绪（百分比变绿/自动切接管）。
                // 短集/续播近尾领先目标钳到时长-1。
                // 同一引擎继续缓冲到 120 秒不拆；可接管
                // 即释放优先闸门，宿主续拉锚点段继续喂
                // 领先，不被闸门堵住。120 秒仍未满门但
                // 可接管：保留备机不判失败，自动切时
                // play 内再等达标/超时正式 load。
                let loadReturnedAt = Date()
                let initialCheckAt = loadReturnedAt.addingTimeInterval(
                    StandbyBufferPolicy.initialCheckSeconds)
                let bufferDeadline = loadReturnedAt.addingTimeInterval(
                    StandbyBufferPolicy.keepBufferingSeconds)
                @MainActor func leadTarget() -> Double {
                    var target = standbyStartPosition
                        + Self.standbyLeadGateSeconds
                    let duration = engine.duration
                    if duration.isFinite, duration > 0 {
                        target = min(
                            target,
                            max(duration - 1,
                                standbyStartPosition + 2))
                    }
                    return target
                }
                var loggedKeepBuffering = false
                var loggedAdoptable = false
                while Date() < bufferDeadline,
                      !Task.isCancelled,
                      standbyGeneration == generation,
                      standbyURLString == identity,
                      engine.clock.bufferedPosition < leadTarget() {
                    let adoptableNow = engine.clock
                        .bufferedPosition
                        >= standbyStartPosition + 2
                        || engine.hasFirstFrameReadyForDisplay
                    if adoptableNow, !standbyAdoptable {
                        standbyAdoptable = true
                        if !gateReleased {
                            gateReleased = true
                            SparseMediaCache.shared
                                .endPreloadPriority(
                                    generation: gate)
                        }
                    }
                    if adoptableNow, !loggedAdoptable {
                        loggedAdoptable = true
                        CrashLogStore.breadcrumb(
                            "备机可接管 \(source) 第\(episodeIndex + 1)集 standbyGen=\(generation) 缓冲到\(Self.safeSeconds(engine.clock.bufferedPosition))s 领先\(Self.safeSeconds(engine.clock.bufferedPosition - standbyStartPosition))s/门\(Int(Self.standbyLeadGateSeconds))s 继续缓冲等就绪")
                        AppDiagnosticStore.shared
                            .appendPreloadNote(
                            "备机可接管 \(source) 第\(episodeIndex + 1)集 缓冲到\(Self.safeSeconds(engine.clock.bufferedPosition))s 领先\(Self.safeSeconds(engine.clock.bufferedPosition - standbyStartPosition))s 未满\(Int(Self.standbyLeadGateSeconds))s门 手动可接管自动切等达标")
                    }
                    if !loggedKeepBuffering, Date() >= initialCheckAt,
                       !adoptableNow {
                        loggedKeepBuffering = true
                        if !gateReleased {
                            gateReleased = true
                            SparseMediaCache.shared
                                .endPreloadPriority(generation: gate)
                        }
                        AppDiagnosticStore.shared.appendPreloadNote(
                            "备机不拆继续缓冲 \(source) load返回\(Int(StandbyBufferPolicy.initialCheckSeconds))秒仍无缓冲 同引擎继续等到\(Int(StandbyBufferPolicy.keepBufferingSeconds))秒")
                    }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                guard !Task.isCancelled,
                      standbyGeneration == generation,
                      standbyURLString == identity else {
                    engine.stop()
                    return
                }
                let adoptableFinal = engine.clock
                    .bufferedPosition
                    >= standbyStartPosition + 2
                    || engine.hasFirstFrameReadyForDisplay
                guard adoptableFinal else {
                    if retryDirectFallback(
                        reason: "继续缓冲仍无缓冲") { return }
                    standbyReady = false
                    standbyAdoptable = false
                    standbyInFlight = false
                    standbyFailedURLString = identity
                    standbyWatchdog?.cancel()
                    standbyWatchdog = nil
                    standbyEngine = nil
                    standbyURLString = nil
                    engine.stop()
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "备机预load失败 \(source) 不拆继续缓冲\(Int(StandbyBufferPolicy.keepBufferingSeconds))秒仍缓冲0s无首帧 分片上游不可达 回退重新解析")
                    return
                }
                standbyAdoptable = true
                standbyFailedURLString = nil
                if engine.clock.bufferedPosition >= leadTarget() {
                    standbyReady = true
                    standbyInFlight = false
                    standbyWatchdog?.cancel()
                    standbyWatchdog = nil
                    CrashLogStore.breadcrumb(
                        "备机就绪领先达标 \(source) 第\(episodeIndex + 1)集 standbyGen=\(generation) 缓冲到\(Self.safeSeconds(engine.clock.bufferedPosition))s 领先\(Self.safeSeconds(engine.clock.bufferedPosition - standbyStartPosition))s")
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "备机预load完成就绪 \(source) 第\(episodeIndex + 1)集 耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms 起播点\(Self.safeSeconds(standbyStartPosition))s 缓冲到\(Self.safeSeconds(engine.clock.bufferedPosition))s 领先\(Self.safeSeconds(engine.clock.bufferedPosition - standbyStartPosition))s 切集只切换")
                } else {
                    // 120 秒领先未满门：保留可接管备机，
                    // 在途清掉（watch 不判死、调度不重
                    // 备），producer 暂停待命仍可能继续
                    // 缓冲；自动切 play 内等达标/超时。
                    standbyReady = false
                    standbyInFlight = false
                    standbyWatchdog?.cancel()
                    standbyWatchdog = nil
                    CrashLogStore.breadcrumb(
                        "备机领先未满门保留 \(source) 第\(episodeIndex + 1)集 standbyGen=\(generation) 缓冲到\(Self.safeSeconds(engine.clock.bufferedPosition))s 领先\(Self.safeSeconds(engine.clock.bufferedPosition - standbyStartPosition))s/门\(Int(Self.standbyLeadGateSeconds))s")
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "备机领先未满门保留 \(source) 第\(episodeIndex + 1)集 缓冲到\(Self.safeSeconds(engine.clock.bufferedPosition))s 领先\(Self.safeSeconds(engine.clock.bufferedPosition - standbyStartPosition))s/门\(Int(Self.standbyLeadGateSeconds))s 手动可接管 自动切等达标或超时正式load")
                }
            } catch {
                guard standbyGeneration == generation else { return }
                let detail = Self.loadFailureDetail(
                    engine: standbyEngine, error: error)
                if retryDirectFallback(
                    reason: "\(error.localizedDescription) \(detail)") { return }
                standbyReady = false
                standbyAdoptable = false
                standbyInFlight = false
                standbyFailedURLString = identity
                standbyWatchdog?.cancel()
                standbyWatchdog = nil
                AppDiagnosticStore.shared.appendPreloadNote(
                    "备机预load失败 \(source) \(error.localizedDescription) \(detail) 回退预拉缓存路径")
            }
        }
    }

    /// 接管备机：URL 命中、已 load 完成且备机 load
    /// 点与正式起播点同点（±2s）时换引擎。错位
    /// 不接管补 seek（load 后 seek + surface 重建
    /// 黑闪半秒再从设置片头续播，用户 2026-12-26
    /// 定性，自动标记关同路）：play 入口先取消
    /// 错位备机走正式 load，起播点作 load 初始
    /// 位置首帧前定位，吃已落盘缓存。
    private func adoptStandbyIfReady(url: URL,
                                     startPosition: Double,
                                     requireLeadGate: Bool = false)
        -> Bool {
        // 手动接管认可接管档（领先未满 30s 不拦）；
        // 自动切集认就绪档（领先门达标）。
        guard Self.standbyAdoptable,
              !requireLeadGate || Self.standbyReady,
              Self.standbyURLString == url.absoluteString,
              EpisodeStartPolicy.standbyMatchesStart(
                standbyStart: Self.standbyStartPosition,
                startPosition: startPosition),
              let standby = Self.standbyEngine else { return false }
        let standbyStart = Self.standbyStartPosition
        let standbyEpisode = Self.standbyEpisodeIndex
        CrashLogStore.breadcrumb(
            "备机接管开始 第\(standbyEpisode + 1)集 gen=\(loadGeneration) standbyGen=\(Self.standbyGeneration) 领先门要求\(requireLeadGate) 就绪\(Self.standbyReady) 缓冲到\(Self.safeSeconds(standby.clock.bufferedPosition))s 领先\(Self.safeSeconds(standby.clock.bufferedPosition - standbyStart))s 停旧引擎")
        // 先断旧引擎订阅再处置旧机：stop 期间的
        // state/clock 回调写已切集状态是竞态闪退嫌疑。
        // 旧机有尾帧时先暂停作切集盖层保帧（surface
        // 整层盖新 surface），stop 推迟到盖层 reveal
        // 直撤时（clearSwitchCover）；无首帧无帧可保
        // 照旧立即 stop。
        cancellables.removeAll()
        if let oldEngine = engine,
           oldEngine !== standby,
           oldEngine.hasFirstFrameReadyForDisplay {
            oldEngine.pause()
            // 连切：上一盖层引擎未 reveal 先停，不泄漏。
            if let previousCover = switchCoverEngine,
               previousCover !== oldEngine,
               previousCover !== standby {
                previousCover.stop()
            }
            switchCoverTask?.cancel()
            switchCoverTask = nil
            switchCoverPendingReveal = nil
            switchCoverGeneration += 1
            switchCoverEngine = oldEngine
            switchCoverImage = nil
            CrashLogStore.breadcrumb(
                "备机接管 旧引擎作盖层保尾帧 第\(standbyEpisode + 1)集 gen=\(loadGeneration) 新surface下挂载首帧呈现后直撤")
        } else {
            let stopStartedAt = Date()
            engine?.stop()
            CrashLogStore.breadcrumb(
                "备机接管 旧引擎已停 第\(standbyEpisode + 1)集 gen=\(loadGeneration) stop耗时\(Int(Date().timeIntervalSince(stopStartedAt) * 1000))ms")
        }
        Self.standbyGeneration += 1
        Self.standbyWatchdog?.cancel()
        Self.standbyWatchdog = nil
        Self.standbyTask = nil
        Self.standbyEngine = nil
        Self.standbyURLString = nil
        Self.standbyReady = false
        Self.standbyAdoptable = false
        Self.standbyEpisodeIndex = -1
        Self.standbyInFlight = false
        Self.standbyDirectFallbackURLString = nil
        Self.standbyStartPosition = 0
        engine = standby
        Self.sharedEngine = standby
        // 时长/播放点先落 controller 再 subscribe：
        // 旧版 durationSeconds 在 play 入口清 0、
        // 靠 sink 回放补，recordFirstFrame 时时长
        // 可能仍 0，正式预缓存启动被守卫挡住拖到
        // 轮询（接管后 28s 空窗嫌疑之一）。
        if standby.duration.isFinite, standby.duration > 0 {
            durationSeconds = standby.duration
        }
        let standbyClock = standby.clock.currentTime
        currentTimeSeconds = standbyClock.isFinite
            && standbyClock > 0 ? standbyClock : startPosition
        subscribe(standby)
        CrashLogStore.breadcrumb(
            "备机接管完成 第\(standbyEpisode + 1)集 gen=\(loadGeneration) 已订阅备机 时长\(Self.safeSeconds(durationSeconds))s 播放点\(Self.safeSeconds(currentTimeSeconds))s")
        AppDiagnosticStore.shared.appendPreloadNote(
            "备机接管切集 只切换播放 起播点\(Self.safeSeconds(startPosition))s 备机点\(Self.safeSeconds(standbyStart))s 缓冲到\(Self.safeSeconds(standby.clock.bufferedPosition))s")
        return true
    }

    init() {
        let (created, error) = Self.makeEngine()
        engine = created
        engineCreateError = error
        if let engine { subscribe(engine) }
    }

    func play(
        url: URL,
        startPosition: Double,
        headers: [String: String] = [:],
        sourceSubtitles: [SourceSubtitle] = [],
        isLive: Bool = false,
        onProgressChanged: ((Double, Double?) -> Void)?,
        onPlaybackEnded: (() -> Bool)?,
        onPlaybackFailed: (() -> Void)?
    ) {
        PlayerAudioSession.activate()
        self.onProgressChanged = onProgressChanged
        self.onPlaybackEnded = onPlaybackEnded
        self.onPlaybackFailed = onPlaybackFailed
        wantsPlay = true
        let startPosition = startPosition.isFinite
            ? max(startPosition, 0) : 0
        notePostFirstFrameEvent("play调用起播点\(Self.safeSeconds(startPosition))s")
        CrashLogStore.breadcrumb(
            "播放器play 起播点\(Self.safeSeconds(startPosition))s 直播\(isLive)")
        // 耗电诊断会话（切集同会话不重开，stop 时结算）。
        PowerDiagnosticMonitor.shared.contextProvider = { [weak self] in
            var ctx = PowerDiagnosticMonitor.Context()
            guard let self else { return ctx }
            ctx.isPlaying = self.isPlaying
            ctx.format = self.engine.map { "\($0.videoFormat)" } ?? "无"
            ctx.size = "\(Int(self.videoSize.width))x\(Int(self.videoSize.height))"
            ctx.rate = self.effectivePlaybackRate
            ctx.route = self.engine.map { $0.videoRoute.rawValue } ?? "无"
            ctx.danmakuActive = DanmakuEngine.lastActiveCount
            // 全屏播放期详情雾效已暂停（DetailView mistPaused
            // 含 showFullScreen），采样如实标注。
            ctx.mistPaused = true
            ctx.standby = Self.standbyReady || Self.standbyInFlight
            ctx.cacheFetchedBytes =
                SparseMediaCache.shared.fetchedBytesSnapshot()
            return ctx
        }
        PowerDiagnosticMonitor.shared.sessionStarted()
        // 连续预缓存：首帧后立即从播放点顺序全速向前拉
        // （recordFirstFrame 启动；时长后到则由
        // refreshCachedFractions 补启动，锚点取真实
        // 播放位置而非 0；缓冲不足自动让路降速）。
        guard let engine else {
            playbackError = "AetherEngine 初始化失败：\(engineCreateError ?? "未知错误")"
            isPreparing = false
            onPlaybackFailed?()
            return
        }
        let wasOwner = isOwner
        Self.activeController = self
        // 已播完（ended）同地址再 play 必须重载：复用 ended
        // 会话只 play() 不出画，自动切集同址/回放黑屏 0x0。
        let engineEnded: Bool = {
            if case .ended = engine.state { return true }
            return false
        }()
        // 同址重复 play（onAppear/onChange url/headers
        // 迟到连发）只复用：旧版复用也 surfaceRevision
        // 重建 surface，起播几秒闪黑；头迟到变化更走
        // 全量 startLoad 从片头/续播点重播。已起播/
        // load 在途时头只更新存档不重 load（新头下次
        // load 生效），surface 不重建，一次落点起播。
        if wasOwner, !engineEnded,
           currentURLString == url.absoluteString,
           currentIsLive == isLive,
           playbackError == nil {
            if currentHeaders != headers {
                CrashLogStore.breadcrumb(
                    "同址play头迟到变化不重load \(Self.breadcrumbEpisodeText) 进度\(Self.safeSeconds(currentTimeSeconds))s 首帧\(engine.hasFirstFrameReadyForDisplay)")
                currentHeaders = headers
            } else {
                CrashLogStore.breadcrumb(
                    "同址play复用不重建surface \(Self.breadcrumbEpisodeText) 进度\(Self.safeSeconds(currentTimeSeconds))s 首帧\(engine.hasFirstFrameReadyForDisplay)")
            }
            engine.play()
            applyPlaybackRate()
            return
        }
        // 新 play（非同址复用）：旧集宽限观察作废，
        // 防观察任务跨集吞/报新集失败。
        cancelLateErrorGrace(reason: "新play")
        // 自动切集判定（领先门只拦自动）：ended 标记
        // 优先；片尾跳过走 PlayerView onPlaybackEnded
        // 不经 ended 标记，靠旧集剩余进片尾窗启发式
        // （片尾段内手动切集会被判自动等门，面包屑
        // 记判定来源供真机判读；手动下一集在片尾段
        // 外不拦）。
        let previousRemaining = durationSeconds > 0
            ? durationSeconds - currentTimeSeconds : -1
        // 片尾窗启发式认有效片尾（手动优先/社区
        // credits）：社区片尾自动切集不经 ended 标记
        // 时同样判自动等备机领先门，不误判手动。
        let outroSeconds = effectiveOutroSeconds
        let autoFlagFresh = Self.nextPlayAutoSwitchAt.map {
            Date().timeIntervalSince($0) < 30 } ?? false
        Self.nextPlayAutoSwitchAt = nil
        let isAutoSwitch = !isLive
            && currentURLString != url.absoluteString
            && (autoFlagFresh || engineEnded
                || (previousRemaining >= 0
                    && previousRemaining <= 2)
                || (outroSeconds > 0 && previousRemaining >= 0
                    && previousRemaining
                        <= outroSeconds + 5))
        // 自动切集起播钳到有效片头点（手动优先，
        // 未设用社区片头尾）：旧集位置漏进
        // startPosition 时接管补 seek 会把新集 seek
        // 进片尾窗、再自动切一集（真机 ep11 只播
        // 1 秒被跳）；社区已知时起播点本就是片头尾，
        // 钳制不回文件头。手动选集/续播不钳。
        let introSeconds = effectiveIntroSeconds
        let effectiveStartPosition = EpisodeStartPolicy
            .autoSwitchStart(
                startPosition: startPosition,
                introSeconds: introSeconds,
                isAutoSwitch: isAutoSwitch)
        if effectiveStartPosition != startPosition {
            CrashLogStore.breadcrumb(
                "自动切集起播钳制 \(Self.breadcrumbEpisodeText) 原起播点\(Self.safeSeconds(startPosition))s 钳到片头\(Self.safeSeconds(introSeconds))s")
        }
        if currentURLString != url.absoluteString {
            continuousCacheURL = nil
        }
        currentURLString = url.absoluteString
        currentHeaders = headers
        currentSubtitles = sourceSubtitles
        currentIsLive = isLive
        switchStartedAt = Date()
        durationSeconds = 0
        CrashLogStore.breadcrumb(
            "播放器play判定 \(Self.breadcrumbEpisodeText) gen=\(loadGeneration) 自动切集\(isAutoSwitch) ended标记\(autoFlagFresh) 引擎ended\(engineEnded) 旧集剩余\(Self.safeSeconds(previousRemaining))s 片尾\(outroSeconds)s 备机就绪\(Self.standbyReady) 可接管\(Self.standbyAdoptable) 在途\(Self.standbyInFlight)")
        // 错位备机先取消：备机 load 点与正式起播点
        // （手动片头/社区片头尾/续播点）差 >2s 时
        // 不接管、不等领先门，正式 load 以起播点作
        // 初始位置首帧前定位。旧路接管后补 seek +
        // surface 重建，黑闪半秒再续播设置片头。
        if !isLive,
           Self.standbyURLString == url.absoluteString,
           Self.standbyInFlight || Self.standbyAdoptable,
           !EpisodeStartPolicy.standbyMatchesStart(
            standbyStart: Self.standbyStartPosition,
            startPosition: effectiveStartPosition) {
            AppDiagnosticStore.shared.appendPreloadNote(
                "备机起播点错位不接管 \(Self.breadcrumbEpisodeText) 备机点\(Self.safeSeconds(Self.standbyStartPosition))s 起播点\(Self.safeSeconds(effectiveStartPosition))s 取消备机正式load初始定位")
            CrashLogStore.breadcrumb(
                "备机起播点错位不接管 \(Self.breadcrumbEpisodeText) 备机点\(Self.safeSeconds(Self.standbyStartPosition))s 起播点\(Self.safeSeconds(effectiveStartPosition))s 正式load")
            Self.cancelStandby(
                reason: "起播点错位正式load初始定位")
        }
        if !isLive,
           adoptStandbyIfReady(
            url: url, startPosition: effectiveStartPosition,
            requireLeadGate: isAutoSwitch) {
            switchPath = "备机接管"
            finishAdoptedStandby()
            return
        }
        // 等备机：手动等可接管至多 5 秒（采集 HLS
        // load 慢，等备机比重启正式 load 先出画）；
        // 自动切等领先门达标至多 12 秒，超时取消
        // 备机走正式 load（不再领先 1s 接管卡）。
        // 备机已保留可接管但未就绪（120 秒未满门）
        // 时自动切同样进等待，producer 待命期仍
        // 可能继续缓冲达标。
        if !isLive,
           Self.standbyURLString == url.absoluteString,
           Self.standbyInFlight || Self.standbyAdoptable {
            switchPath = isAutoSwitch
                ? "等备机领先门" : "等备机接管"
            isPreparing = true
            loadGeneration += 1
            let generation = loadGeneration
            loadTask?.cancel()
            let waitSeconds = isAutoSwitch
                ? Self.standbyLeadWaitTimeoutSeconds
                : StandbyBufferPolicy.manualWaitSeconds
            AppDiagnosticStore.shared.appendPreloadNote(
                "等备机\(isAutoSwitch ? "领先门" : "可接管") \(Self.breadcrumbEpisodeText) gen=\(generation) 等至多\(Int(waitSeconds))s 当前领先\(Self.standbyLeadSeconds(for: url.absoluteString).map { String(Int($0)) } ?? "未知")s/门\(Int(Self.standbyLeadGateSeconds))s")
            loadTask = Task { @MainActor [weak self] in
                let deadline = Date().addingTimeInterval(
                    waitSeconds)
                while Date() < deadline, !Task.isCancelled {
                    if isAutoSwitch {
                        if Self.standbyReady { break }
                        // 保留备机 producer 待命续缓冲：
                        // 领先达标即标就绪接管，不等
                        // 备机任务（已收尾）回写。
                        if let lead = Self.standbyLeadSeconds(
                            for: url.absoluteString),
                           lead >= Self.standbyLeadGateSeconds {
                            Self.standbyReady = true
                            break
                        }
                        if !Self.standbyInFlight,
                           !Self.standbyAdoptable { break }
                        // 备机失败/久无缓冲早放弃不等满
                        // 12 秒（短剧备机 No response
                        // 每集等满才转正式）。
                        let elapsed = Self.standbyStartedAt.map {
                            Date().timeIntervalSince($0) } ?? 0
                        let lead = Self.standbyLeadSeconds(
                            for: url.absoluteString) ?? 0
                        if StandbyBufferPolicy
                            .shouldAbandonManualWait(
                                standbyElapsed: elapsed,
                                leadSeconds: lead,
                                adoptable: Self.standbyAdoptable,
                                failed: Self.standbyFailed(
                                    for: url.absoluteString)) {
                            break
                        }
                    } else {
                        if Self.standbyAdoptable { break }
                        if !Self.standbyInFlight { break }
                        // 无缓冲早放弃：备机启动已久仍
                        // 领先 0 不等满 5 秒，立即走
                        // 失败处置（重解析/换线）。
                        let elapsed = Self.standbyStartedAt.map {
                            Date().timeIntervalSince($0) } ?? 0
                        let lead = Self.standbyLeadSeconds(
                            for: url.absoluteString) ?? 0
                        if StandbyBufferPolicy
                            .shouldAbandonManualWait(
                                standbyElapsed: elapsed,
                                leadSeconds: lead,
                                adoptable: Self.standbyAdoptable,
                                failed: Self.standbyFailed(
                                    for: url.absoluteString)) {
                            break
                        }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard let self, !Task.isCancelled,
                      self.loadGeneration == generation,
                      self.currentURLString == url.absoluteString,
                      self.isOwner else { return }
                CrashLogStore.breadcrumb(
                    "等备机判定 \(Self.breadcrumbEpisodeText) gen=\(generation) 自动\(isAutoSwitch) 就绪\(Self.standbyReady) 可接管\(Self.standbyAdoptable) 在途\(Self.standbyInFlight) 领先\(Self.standbyLeadSeconds(for: url.absoluteString).map { String(Int($0)) } ?? "未知")s")
                if self.adoptStandbyIfReady(
                    url: url, startPosition: effectiveStartPosition,
                    requireLeadGate: isAutoSwitch) {
                    self.finishAdoptedStandby()
                    return
                }
                // 超时立即取消备机：正式 load 后备机
                // 还在拉会双 load 抢流量耗电。
                let standbyWasInFlight = Self.standbyInFlight
                    || Self.standbyAdoptable
                if standbyWasInFlight {
                    // HLS 备机无缓冲超时=地址已被备机
                    // 消费/上游已拒，标记失败地址，
                    // 正式不复用同址（必 404 空转、
                    // 须重试点播），直接报失败走宿主
                    // 重解析/换线。直链备机超时仍正式
                    // 同址 load（缓存代理可命中）。
                    if PrebufferCacheService.isHLSContent(
                        url.absoluteString) {
                        Self.standbyFailedURLString =
                            url.absoluteString
                    }
                    Self.cancelStandby(
                        reason: isAutoSwitch
                            ? "等领先门超时转正式load"
                            : "等备机超时/无缓冲早放弃")
                }
                if PrebufferCacheService.isHLSContent(
                    url.absoluteString),
                   Self.standbyFailed(for: url.absoluteString) {
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "等备机超时/失败 HLS备机地址不复用 直接重解析或换线 \(Self.breadcrumbEpisodeText) gen=\(generation)")
                    self.switchPath = "备机失败重解析"
                    self.isPreparing = false
                    self.onPlaybackFailed?()
                    return
                }
                AppDiagnosticStore.shared.appendPreloadNote(
                    "等备机\(isAutoSwitch ? "领先门" : "")超时/失败 转正式load \(Self.breadcrumbEpisodeText) gen=\(generation)")
                self.switchPath = "等备机超时正式load"
                self.liveResetCount = 0
                self.didNativeFallback = false
                self.didCertProxyFallback = false
                self.nativeFallbackNote = ""
                self.startLoad(url: url, startPosition: effectiveStartPosition)
            }
            return
        }
        switchPath = "正式load"
        liveResetCount = 0
        didNativeFallback = false
        didCertProxyFallback = false
        nativeFallbackNote = ""
        startLoad(url: url, startPosition: effectiveStartPosition)
    }

    /// 备机接管后起播：播的是接管后的 self.engine。
    /// 旧版 play() 局部 engine 常量仍指向已被 stop 的
    /// 旧引擎，engine.play() 播旧机、备机白预 load，
    /// 切集仍缓冲约 3 秒带花瓣即此。
    /// 接管后正式预缓存立即以播放点锚重启（项3）：
    /// 不等首帧/5 秒轮询/健康保持，消 28s 空窗。
    /// 时长未知记 pending，duration 到达即补。
    private func restartPrefetchAfterTakeoverNow() {
        guard !currentIsLive, currentURLString != nil else { return }
        guard durationSeconds > 0 else {
            pendingTakeoverPrefetchGeneration = loadGeneration
            CrashLogStore.breadcrumb(
                "接管后正式预缓存待时长 \(Self.breadcrumbEpisodeText) gen=\(loadGeneration) 时长未知 pending")
            return
        }
        pendingTakeoverPrefetchGeneration = -1
        reportCachePlaybackHealth()
        continuousCacheURL = currentURLString
        CrashLogStore.breadcrumb(
            "接管后正式预缓存启动 \(Self.breadcrumbEpisodeText) gen=\(loadGeneration) 播放点\(Self.safeSeconds(currentTimeSeconds))s/时长\(Self.safeSeconds(durationSeconds))s")
        SparseMediaCache.shared.restartPrefetchAfterTakeover(
            proxyURL: currentURLString,
            positionFraction: currentTimeSeconds / durationSeconds,
            playing: wantsPlay, range: cachePrefetchRange,
            durationSeconds: durationSeconds)
        refreshCachedFractions(force: true)
    }

    private func finishAdoptedStandby() {
        CrashLogStore.breadcrumb(
            "备机接管收尾开始 \(Self.breadcrumbEpisodeText) gen=\(loadGeneration + 1)")
        // 备机待命期提前量0；接管后按正式口径恢复
        // active15/inactive0，防备机期记忆不一致。
        engine?.maximumSubtitleOffsetSeconds =
            Self.subtitleLoadPolicy(
                wanted: subtitleWanted,
                hasExternal: !currentSubtitles.isEmpty,
                isLive: false).advanceSeconds
        subtitleTracksPublishedAt = nil
        // 选轨结论不覆盖：adopt 时 subscribe 回放 active
        // sink 已写好选轨/拦截结论，这里冲成待确认后
        // active 不再变化就永不更新。未开字幕清 cues：
        // 备机待命期自动选轨 drain 的 cues 回放可能灌进
        // controller，overlay 无条件渲染会闪一帧字幕。
        if !subtitleWanted { subtitleCues = [] }
        loadGeneration += 1
        didReportFailure = false
        didReportEnded = false
        lastEndedReportAt = .distantPast
        cancelLateErrorGrace(reason: "备机接管新代次")
        progressAdvanceBaselinePosition = nil
        lastProgressAdvanceAt = nil
        playbackError = nil
        isPreparing = false
        bufferedSeconds = nil
        scrubPreviewCache.removeAll()
        // 首帧计时/徽章代次对齐本集：旧版 loadStartedAt
        // 还是上一集的，load→首帧记出 244698ms；备机
        // hasFirstFrame 在 subscribe 时已为真、sink 在
        // 代次递增前触发被守卫吞掉，徽章事实永不补算
        // （只命中标题类 3 枚）。
        loadStartedAt = switchStartedAt ?? Date()
        loadReturnedAt = Date()
        lastBadgeFactsRefreshAt = nil
        badgeRuntimeSources = []
        // 新 surface 在旧尾帧盖层下重建挂载：盖层
        // 不撤、新集首帧呈现后直撤交棒（去
        // crossfade），重建黑窗被盖层挡住。接管只
        // 认同点备机，无补 seek 分支。
        surfaceRevision += 1
        notePostFirstFrameEvent("surface重建接管盖层下")
        let generation = loadGeneration
        engine?.play()
        scheduleSwitchCoverReveal(
            generation: generation, minimumHold: 0.12,
            timeout: 2.5)
        CrashLogStore.breadcrumb(
            "接管后play返回 \(Self.breadcrumbEpisodeText) gen=\(generation) 状态\(String(describing: engine?.state)) 首帧\(engine?.hasFirstFrameReadyForDisplay ?? false) 缓冲到\(engine.map { Self.safeSeconds($0.clock.bufferedPosition) } ?? 0)s")
        applyPlaybackRate()
        if engine?.hasFirstFrameReadyForDisplay == true {
            recordFirstFrame()
        }
        restartPrefetchAfterTakeoverNow()
        refreshTracksAndFacts()
        ensurePlayingAfterSwitch(generation: loadGeneration)
        CrashLogStore.breadcrumb(
            "备机接管收尾完成 \(Self.breadcrumbEpisodeText) gen=\(generation) 已play")
    }

    /// 切集盖层 reveal：新集首帧已记（呈现信号）
    /// + 最小保持（新 surface 挂载呈现窗）后直撤
    /// 盖层交棒，去 crossfade（双段淡出明暗呼吸
    /// 是残留轻闪来源，同退场快照直换口径）。
    /// 超时硬撤：接管 2.5s/正式 load 4s 首帧未到
    /// 露出黑底+花瓣如实显加载，不冻结尾帧装死。
    private func scheduleSwitchCoverReveal(
        generation: Int, minimumHold: TimeInterval,
        timeout: TimeInterval
    ) {
        switchCoverPendingReveal = (
            generation, minimumHold, timeout)
        guard switchCoverEngine != nil
            || switchCoverImage != nil else { return }
        switchCoverTask?.cancel()
        let coverGeneration = switchCoverGeneration
        let startedAt = Date()
        switchCoverTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self,
                      self.switchCoverGeneration
                        == coverGeneration else { return }
                let elapsed = Date()
                    .timeIntervalSince(startedAt)
                let firstFrameRecorded =
                    self.firstFrameRecordedGeneration
                    == generation
                if firstFrameRecorded,
                   elapsed >= minimumHold {
                    self.clearSwitchCover(
                        reason: "新集首帧呈现直撤交棒")
                    return
                }
                if elapsed >= timeout {
                    self.clearSwitchCover(
                        reason: "盖层超时硬撤露加载态")
                    return
                }
                try? await Task.sleep(
                    nanoseconds: 30_000_000)
            }
        }
    }

    /// 直撤盖层（无动画事务，防宿主 withAnimation
    /// 把撤层做成 crossfade）：盖层旧引擎此时才
    /// stop，尾帧保到交棒最后一刻。
    private func clearSwitchCover(reason: String) {
        guard switchCoverEngine != nil
            || switchCoverImage != nil else { return }
        switchCoverTask?.cancel()
        switchCoverTask = nil
        switchCoverPendingReveal = nil
        switchCoverGeneration += 1
        let coverEngine = switchCoverEngine
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            switchCoverEngine = nil
            switchCoverImage = nil
        }
        if let coverEngine, coverEngine !== engine {
            coverEngine.stop()
        }
        CrashLogStore.breadcrumb(
            "切集盖层撤除 \(Self.breadcrumbEpisodeText) \(reason) 去crossfade直换")
    }

    /// 切集前抓尾帧图（正式 load 同机换源盖层用）：
    /// AE 缓存帧异步抓当前点，不挡切集；接管路有
    /// 旧 surface 盖层时图作废。抓不到静默无盖
    /// （正式 load 黑底+花瓣原口径）。
    private func captureSwitchCoverImage() {
        guard let engine,
              engine.hasFirstFrameReadyForDisplay,
              engine.supportsCacheBackedStills,
              currentTimeSeconds > 0 else { return }
        switchCoverGeneration += 1
        switchCoverPendingReveal = nil
        let coverGeneration = switchCoverGeneration
        let seconds = currentTimeSeconds
        switchCoverCaptureTask?.cancel()
        switchCoverCaptureTask = Task { @MainActor [weak self] in
            guard let frame = await engine.scrubThumbnail(
                atSeconds: seconds),
                  let self, !Task.isCancelled,
                  self.switchCoverGeneration == coverGeneration,
                  self.switchCoverEngine == nil
            else { return }
            // 新集已起播才抓到图：盖上去会冻住画面，
            // 直接作废。
            guard !self.isPlaying else { return }
            self.switchCoverImage = UIImage(cgImage: frame)
            if let pending = self.switchCoverPendingReveal {
                self.scheduleSwitchCoverReveal(
                    generation: pending.generation,
                    minimumHold: pending.minimumHold,
                    timeout: pending.timeout)
            }
            CrashLogStore.breadcrumb(
                "切集尾帧图盖层就绪 \(Self.breadcrumbEpisodeText) \(Self.safeSeconds(seconds))s")
        }
    }

    /// 切集后自动播放保证（无论设没设片头片尾）：ended
    /// 切集先 pauseForEpisodeSwitch 保帧，备机又是暂停
    /// 待命，surface 重建前那次 play 可能被引擎吞掉，
    /// 卡在 00:00 暂停界面等用户点（真机）。surface
    /// 落地后 0.8s/2s 两次核对：wantsPlay 为真且未
    /// 播放就重申 play；仍不动且无首帧则同地址重载。
    private func ensurePlayingAfterSwitch(generation: Int) {
        switchPlayWatchdogTask?.cancel()
        AppDiagnosticStore.shared.appendPreloadNote(
            "切集后播放意图 wantsPlay=\(wantsPlay) 路径\(switchPath) 状态\(String(describing: engine?.state)) isPlaying=\(isPlaying) 首帧=\(engine?.hasFirstFrameReadyForDisplay ?? false)")
        switchPlayWatchdogTask = Task { @MainActor [weak self] in
            for delay in [800_000_000, 1_200_000_000] as [UInt64] {
                try? await Task.sleep(nanoseconds: delay)
                guard let self, !Task.isCancelled,
                      self.loadGeneration == generation,
                      self.isOwner, self.wantsPlay else { return }
                CrashLogStore.breadcrumb(
                    "切集看门狗判定 \(Self.breadcrumbEpisodeText) gen=\(generation) isPlaying\(self.isPlaying) 状态\(String(describing: self.engine?.state)) 进度\(Self.safeSeconds(self.currentTimeSeconds))s 首帧\(self.engine?.hasFirstFrameReadyForDisplay ?? false) 判定\(self.isPlaying ? "已播停查" : "重申play")")
                if self.isPlaying { return }
                AppDiagnosticStore.shared.appendPreloadNote(
                    "切集后未自动播放 重申play 状态\(String(describing: self.engine?.state)) 进度\(Int(self.currentTimeSeconds))s 首帧=\(self.engine?.hasFirstFrameReadyForDisplay ?? false)")
                self.engine?.play()
                self.applyPlaybackRate()
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled,
                  self.loadGeneration == generation,
                  self.isOwner, self.wantsPlay,
                  !self.isPlaying,
                  // 只兜暂停态卡死；缓冲中不重载抢连接。
                  self.engine.map({ if case .paused = $0.state {
                      return true
                  }; return false }) == true,
                  self.engine?.hasFirstFrameReadyForDisplay != true,
                  let urlString = self.currentURLString,
                  let url = URL(string: urlString) else { return }
            CrashLogStore.breadcrumb(
                "切集看门狗判定 \(Self.breadcrumbEpisodeText) gen=\(generation) 重申play仍无首帧 判定同地址正式load兜底")
            AppDiagnosticStore.shared.appendPreloadNote(
                "切集后重申play仍无首帧 同地址正式load兜底")
            self.switchPath = "接管失败正式load"
            self.startLoad(url: url,
                           startPosition: max(self.currentTimeSeconds,
                                              self.currentStartPosition))
        }
    }

    private func startLoad(url: URL, startPosition: Double,
                           forceIngest: Bool = false) {
        notePostFirstFrameEvent("startLoad起播点\(Self.safeSeconds(startPosition))s")
        currentStartPosition = startPosition
        guard let engine else { return }
        loadGeneration += 1
        let generation = loadGeneration
        firstFrameURLString = nil
        didReportFailure = false
        didReportEnded = false
        lastEndedReportAt = .distantPast
        cancelLateErrorGrace(reason: "正式load新代次")
        progressAdvanceBaselinePosition = nil
        lastProgressAdvanceAt = nil
        playbackError = nil
        isPreparing = true
        isPlaying = false
        liveWindowStartSeconds = 0
        liveEdgeSeconds = 0
        currentTimeSeconds = max(startPosition, 0)
        durationSeconds = 0
        bufferedSeconds = nil
        audioTracks = []
        selectedAudioTrackID = nil
        subtitleTracks = []
        selectedSubtitleTrackID = nil
        subtitleCues = []
        subtitleTracksPublishedAt = nil
        subtitleSelectNote = "选轨结果 未选"
        nativeSubtitleTrackCount = 0
        fontAttachmentCount = 0
        isAudioOnly = false
        videoSize = .zero
        netSpeedText = "0B/s"
        badgeRuntimeSources = []
        scrubPreviewCache.removeAll()
        surfaceRevision += 1
        notePostFirstFrameEvent("surface重建正式load")
        // 尾帧图盖层（切集前预抓）盖住重建黑窗，
        // 新集首帧呈现后直撤；无图无盖原口径。
        scheduleSwitchCoverReveal(
            generation: generation, minimumHold: 0.05,
            timeout: 4)

        var options = LoadOptions()
        options.httpHeaders = Self.effectiveHeaders(
            currentHeaders, url: URL(string: currentURLString ?? ""))
        options.isLive = currentIsLive
        // 直播本地 DVR 窗口 30 分钟（学 Arcane，用户
        // 2026-12-16 要求）：暂停可回拖、落后可回直播。
        // 此前 3600s 疑似吃内存进直播异常退出，减半
        // 到 1800s，真机观察内存/进直播稳定性。
        if currentIsLive {
            options.dvrWindowSeconds = 1800
        }
        options.externalSubtitles = currentSubtitles.map { subtitle in
            ExternalSubtitleTrack(
                url: subtitle.url,
                name: subtitle.title.isEmpty ? nil : subtitle.title,
                language: subtitle.language,
                httpHeaders: subtitle.headers.isEmpty ? nil : subtitle.headers)
        }
        // 字幕参数走共用策略（见 subtitleLoadPolicy）：
        // 偏好语言恒下发只为出轨列表，未开字幕的剧引擎
        // 自动选上后由 activeSubtitleTrackIndex sink
        // 立即 clear 拦截，默认关不变。prepareNative-
        // Subtitles 全关止血（见 subtitleLoadPolicy
        // 回归定性：prepare×自家缓存代理致备机全灭）；
        // native 偏好仅开字幕/
        // 有外挂时下发，防 DEFAULT rendition 自动渲染
        // 破默认关/与 overlay 双字幕（PiP 时 DEFAULT
        // rendition 供 AVKit 渲染，宿主 overlay 不进
        // PiP；prepare 关后 PiP 无 native 字幕暂缺，
        // 内联 overlay 不受影响）。
        // 提前量正式active15、inactive0真关第二reader；
        // 轨发现靠探针+偏好语言，真机盯轨数。
        let subtitlePolicy = Self.subtitleLoadPolicy(
            wanted: subtitleWanted,
            hasExternal: !currentSubtitles.isEmpty,
            isLive: currentIsLive)
        // 极速旧链恢复
        // （2026-12-26 00:15 诊断 6df912f）：网关
        // Node 拉分片上游仍 400，拉取执行者证伪。
        // 单变量只开 nativeRemoteHLS：原址+原头
        // 直交 AE/AVPlayer，不经自家代理（发布层
        // bypass）、不预缓存、不挂备机；探针/
        // forwardBuffer/prepare/shares/advance 等
        // 参数保持现行口径，不再整套对齐 UZN。
        // 出画 = native 为永久口径；仍 unavailable
        // = 解析链签名/AE 版本差异。
        let quarkFast = PrebufferCacheService
            .isQuarkFastURL(url.absoluteString)
        options.preferredSubtitleLanguages =
            subtitlePolicy.preferredLanguages
        options.prepareNativeSubtitles =
            subtitlePolicy.prepareNativeSubtitles
        options.nativeSubtitlePreferredLanguages =
            subtitlePolicy.nativePreferredLanguages
        options.eagerNativeSubtitleReaders =
            subtitlePolicy.eagerNativeSubtitleReaders
        // AE 7.85 sharesSourceBytes 正式 VOD 开（见
        // subtitleLoadPolicy 内存评估）：字幕/附件/
        // I-frame 等侧 reader 不再二次下载同一区间；
        // 直播策略为关（文档忽略直播）。尾预取仅
        // 字幕 active 给 512KiB，赋值整数表达式
        // 推断类型同备机口径。
        options.sharesSourceBytes =
            subtitlePolicy.sharesSourceBytes
        // 极速真单拉：字幕侧 reader 不开第二读
        // （提前量 0 真关、尾预取关；偏好语言仍
        // 下发保轨列表，sharesSourceBytes 保留）。
        options.sourceTailPrefetchBytes =
            quarkFast
            || subtitlePolicy.sourceTailPrefetchBytes == nil
            ? nil : 512 * 1024
        engine.maximumSubtitleOffsetSeconds =
            quarkFast ? 0 : subtitlePolicy.advanceSeconds
        subtitleAutoNote = subtitleWanted
            ? "自动选轨 已触发(按剧记忆开,下发偏好语言)"
            : "自动选轨 未开(偏好已下发只为出轨列表,自动选上即拦截)"
        updateSubtitleDiagnostic()
        // 秒播口径（对照 ReelFlow 桥接显式传参形态，数值按
        // AE 7.85 文档默认值收紧，非 ReelFlow 数值）：
        // AE 默认探针预算 VOD 50MiB/60s、直播 50MiB/15s，
        // 稀疏远程大文件首帧要等探针读满才出画。探针
        // fail-open：预算内只要有流解析就起播，太紧只会
        // 丢晚解析的音轨/字幕轨，故分档保守收紧：
        // - 网盘原画/直链大文件：8MiB/5s（FFmpeg 常规量级，
        //   多音轨 MKV 头部+首包足够解析主轨）；字幕
        //   开/有外挂放宽 30MiB/15s 保晚解析字幕轨
        //   （见 startupProfile，备机同档）；
        // - m3u8（采集远程/本地净化/预缓冲代理）：2MiB/2s，
        //   摄取/demux 优先，不走 nativeRemoteHLS。AE 刚换
        //   时摄取路径起播快；后加的 native 直交 AVPlayer
        //   真机 nativeItemFailed 且能播资源普遍起播变慢
        //   （AVPlayer 自有缓冲判定 + 失败后回退摄取双倍
        //   等待），回退摄取优先，native 回退代码保留待
        //   将来有对照数据再开；
        // - 纯音频：2MiB/2s；直播保持默认（50MiB/15s +
        //   fps 探针上限，TS 中途入流需余量）。
        // progressiveSegmentDelivery 文档默认 true（边写边
        // 供段，慢链路省一整段下载），显式写死防版本漂移；
        // forwardBufferSegments 6（默认 10 段约 40s，起播期
        // 生产者抢带宽）；拖动预览开关开时后台预生成预览帧、跳过 MKV
        // 附件读取，首帧优先。
        let preloadHit = !currentIsLive
            && Self.consumePreloadHit(url: url)
        let profile = Self.startupProfile(
            url: url, isLive: currentIsLive,
            preloadHit: preloadHit,
            subtitlesWanted: subtitleWanted
                || !currentSubtitles.isEmpty)
        if let probesize = profile.probesize {
            options.probesize = probesize
        }
        if let maxAnalyze = profile.maxAnalyzeDurationMicroseconds {
            options.maxAnalyzeDuration = maxAnalyze
        }
        options.progressiveSegmentDelivery = true
        // 极速 nativeRemoteHLS 直交：AVPlayer
        // 直拉原址 playlist/分片，AE 只转交；
        // 失败不回退摄取同址（见 reportFailureNow
        // 极速门），直切下一线。
        if quarkFast {
            options.probesize = 2 * 1024 * 1024
            options.maxAnalyzeDuration = 2_000_000
        }
        options.nativeRemoteHLS =
            profile.nativeRemoteHLS && !quarkFast
            && !forceIngest
        currentNativeRemoteHLS = options.nativeRemoteHLS
        // 前向缓冲固定 6 段：连续性由自家稀疏缓存+连续
        // 预缓存保证，AE 生产者不再按 2G 上限跑到 12-16 段
        // 提前转封装写段（耗电深查：Rex 同开缓存 5-7%/h，
        // 差在管线效率不在功能；段数越大 remux/写盘越靠前）。
        // 高倍速例外 10 段：2x 时 6 段只够约 12 墙钟秒，
        // 生产者稍被预缓存突发拖慢视频段就断供、音频时钟
        // 继续走成音画不同步（2026-12-16 诊断）；10 段
        // 恢复约 20 墙钟秒余量，段落盘不常驻内存。
        options.forwardBufferSegments =
            playbackRate >= 1.5 ? 10 : 6
        // 后台 scrub 预生成跟拖动预览开关（直播无预览）：
        // 开时恢复预生成，AE 缓存帧才是已缓存段出图主
        // 路径；关时不生成、也不显预览小窗。
        options.generatesBackgroundScrubPreviews =
            AppSettings.seekPreviewThumbnail && !currentIsLive
            && !quarkFast
        // 开字幕/有外挂时不跳容器附件：ASS 字体在附件里，
        // 跳过可能连字幕轨一起不发布；未开保持跳过省首帧。
        options.skipsContainerAttachments =
            subtitlePolicy.skipsContainerAttachments
        if profile.audioOnly { options.audioOnly = true }
        startupProfileNote = profile.note
            + (quarkFast
                ? " · 极速旧链恢复 自家代理摄取native关 探针2MiB/2s"
                : "")
            + (forceIngest ? " · 回退摄取nativeRemoteHLS=关" : "")
        loadStartedAt = Date()
        CrashLogStore.breadcrumb(
            "起播load gen=\(generation) \(Self.loadParameterSnapshot(policy: subtitlePolicy, url: url))")
        loadReturnedAt = nil
        lastBadgeFactsRefreshAt = nil
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            do {
                _ = try await engine.load(
                    url: url,
                    startPosition: startPosition > 0 ? startPosition : nil,
                    options: options)
                guard let self, self.loadGeneration == generation,
                      self.isOwner else {
                    // 过期 load 在 stop 后才完成会把引擎带回
                    // 播放成孤儿会话（无 owner、UI 不绑定、
                    // 退出不停声）；无新 owner 接管时立即停。
                    if Self.activeController == nil {
                        engine.stop()
                    }
                    return
                }
                self.loadReturnedAt = Date()
                // ended 切集同机换源：引擎保留暂停态，load
                // 返回不自动播（没设片尾时卡 00:00 暂停）。
                // wantsPlay 为真就显式 play 并挂看门狗核对。
                if self.wantsPlay {
                    engine.play()
                }
                // 用当前设定档（加载期间用户改档不被旧捕获值
                // 覆盖）；load 返回可能早于引擎内部真正起播，
                // 内部 play() 会把速率重置回 1x，故 .playing
                // 跃迁/首帧处还会重申（见 subscribe），单靠
                // 这里 setRate 真机表现为显示 2x 实际 1x。
                self.applyPlaybackRate()
                self.refreshTracksAndFacts()
                self.ensurePlayingAfterSwitch(generation: generation)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.loadGeneration == generation,
                      self.isOwner else { return }
                CrashLogStore.breadcrumb(
                    "起播load失败 gen=\(generation) \(error.localizedDescription) \(Self.loadFailureDetail(engine: engine, error: error))")
                self.reportFailure(message: error.localizedDescription)
            }
        }
        // 首帧看门狗：load 不报错也不出画（过期预载地址/
        // 切集解析到死链）时黑屏 0x0 无限卡住。15 秒无首帧
        // 且未播放即报失败，走自动换线/新鲜地址重试链。
        // 预载命中放宽到 30 秒（2026-12-21 18:52 诊断：
        // 第 13 集预载命中、洞内块现拉中，15 秒看门狗
        // 把在途 load 判死走同地址重试，探测标记已消费
        // 回 8MiB 重探，首帧拖到切集后 33 秒；地址已
        // 验活、块在落盘，等它拉完比重置重探快）。
        let watchdogSeconds: UInt64 = preloadHit ? 30 : 15
        firstFrameWatchdogTask?.cancel()
        firstFrameWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: watchdogSeconds * 1_000_000_000)
            guard let self, !Task.isCancelled,
                  self.loadGeneration == generation, self.isOwner
            else { return }
            // 认引擎首帧本身，不只认记录代次：sink 时序
            // 吞掉首帧信号时记录代次未对齐，旧版把已出
            // 画判起播超时走失败链拆 surface 闪黑。引擎
            // 已出首帧则补记（不种子推进戳，推进与否
            // 认时钟实测）并放行；真无进展起播仍有宿主
            // 25 秒进度看门狗兜底。
            let engineFirstFrame =
                self.engine?.hasFirstFrameReadyForDisplay ?? false
            let recordedFirstFrame =
                self.firstFrameRecordedGeneration == generation
            let shouldReport = self.wantsPlay && !self.currentIsLive
                && !recordedFirstFrame && !engineFirstFrame
                && !self.isPlaying
            CrashLogStore.breadcrumb(
                "首帧看门狗判定 \(Self.breadcrumbEpisodeText) gen=\(generation) wantsPlay\(self.wantsPlay) 直播\(self.currentIsLive) 首帧已记\(recordedFirstFrame) 引擎首帧\(engineFirstFrame) isPlaying\(self.isPlaying) 判定\(shouldReport ? "报起播超时" : (engineFirstFrame && !recordedFirstFrame ? "放行补记首帧" : "放行"))")
            if engineFirstFrame, !recordedFirstFrame {
                self.recordFirstFrame(seedProgressAdvance: false)
            }
            guard shouldReport else { return }
            self.reportFailure(
                message: "起播超时（\(watchdogSeconds) 秒无首帧），已自动重试")
        }
    }

    /// 起播探针分档（见 startLoad 注释）。probesize 单位
    /// 字节、maxAnalyzeDuration 单位微秒，nil = AE 默认。
    struct StartupProfile: Equatable {
        var probesize: Int64?
        var maxAnalyzeDurationMicroseconds: Int64?
        var nativeRemoteHLS = false
        var audioOnly = false
        var note: String
    }

    nonisolated static func startupProfile(
        url: URL, isLive: Bool, preloadHit: Bool = false,
        subtitlesWanted: Bool = false
    ) -> StartupProfile {
        let ext = url.pathExtension.lowercased()
        let audioExtensions = ["mp3", "m4a", "aac", "flac", "wav",
                               "ogg", "oga", "opus", "wma"]
        // 自家代理 direct.mp3 等是网盘伪装后缀（夸克极速
        // 视频伪装 mp3），不判纯音频；真音乐靠 route。
        if audioExtensions.contains(ext),
           !PrebufferCacheService.isOwnProxyURL(url.absoluteString),
           !PrebufferCacheService.isLoopbackHost(url.host) {
            return StartupProfile(
                probesize: 2 * 1024 * 1024,
                maxAnalyzeDurationMicroseconds: 2_000_000,
                audioOnly: true,
                note: "纯音频 probesize=2MiB analyze=2s")
        }
        if isLive {
            // 直播探针收紧：AE 默认 50MiB/15s 进直播
            // 4 秒异常退出疑似内存被杀（用户
            // 2026-12-16 两次）。
            return StartupProfile(
                probesize: 2 * 1024 * 1024,
                maxAnalyzeDurationMicroseconds: 2_000_000,
                note: "直播 probesize=2MiB analyze=2s")
        }
        let lower = url.absoluteString.lowercased()
        let isHLS = ext == "m3u8" || ext == "m3u"
            || url.path.lowercased().hasSuffix("/m3u8")
            || lower.contains("/m3u8/") || lower.contains("getm3u8")
            || lower.contains("type=m3u8") || lower.contains("format=m3u8")
        if isHLS {
            // 摄取优先（见 startLoad 注释）：远程采集 m3u8
            // 也不直交 AVPlayer，避免 native 缓冲判定 +
            // 失败回退摄取的双倍等待拖慢起播。
            return StartupProfile(
                probesize: 2 * 1024 * 1024,
                maxAnalyzeDurationMicroseconds: 2_000_000,
                nativeRemoteHLS: false,
                note: "m3u8 probesize=2MiB analyze=2s 摄取优先nativeRemoteHLS=关")
        }
        if preloadHit, !subtitlesWanted {
            // 预载命中降探测：文件头+片头落点已落盘，
            // 探针读本地缓存不等网络，2MiB/2s 压
            // load→首帧（实测 1.1–2.0 秒大头在此）；
            // 冷起播保持 8MiB/5s 防多轨漏解析。
            // 开字幕/有外挂禁用降探测（2026-12-21
            // 19:49 诊断：手动开字幕、提前量已恢复
            // 30s，预载命中 2MiB/2s 下引擎字幕轨仍
            // 0 条；字幕轨是晚解析轨，先保轨发现，
            // 切集首帧让位于字幕可用）。
            return StartupProfile(
                probesize: 2 * 1024 * 1024,
                maxAnalyzeDurationMicroseconds: 2_000_000,
                note: "直链/网盘原画 预载命中降探测 probesize=2MiB analyze=2s")
        }
        if subtitlesWanted {
            // 字幕开/有外挂探针放宽 30MiB 级（2026-12-23
            // AE 7.85 批）：8MiB/5s 下晚解析字幕轨仍
            // 0 条（2026-12-21 诊断），放宽到
            // 30MiB/15s（AE 默认 50MiB/60s 的收紧
            // 版，analyze 取直播默认量级防稀疏字幕包
            // 被 5s 媒体窗截断），预载命中也不降探测。
            // 探针多读的字节有 sharesSourceBytes
            // 共享给字幕/附件 reader，不二次下载；
            // 代价是字幕档首帧可能变慢（探针
            // fail-open，有流解析即起播，太紧才丢轨），
            // 真机对比字幕开/关首帧与轨数。HLS 字幕
            // 走 playlist rendition 不在此放宽。
            return StartupProfile(
                probesize: 30 * 1024 * 1024,
                maxAnalyzeDurationMicroseconds: 15_000_000,
                note: "直链/网盘原画 字幕探针放宽 probesize=30MiB analyze=15s"
                    + (preloadHit ? " 预载命中不降探测" : ""))
        }
        return StartupProfile(
            probesize: 8 * 1024 * 1024,
            maxAnalyzeDurationMicroseconds: 5_000_000,
            note: "直链/网盘原画 probesize=8MiB analyze=5s")
    }

    /// 引擎 load 头：HLS 线无 UA 补 okhttp（蜘蛛
    /// 采集线同，浏览器 UA 被采集 CDN 拒），
    /// 非 HLS 直链（网盘原画）补浏览器 UA 不变，
    /// 已有 UA 不覆盖。
    private static func effectiveHeaders(
        _ headers: [String: String], url: URL? = nil
    ) -> [String: String] {
        var result = headers
        if !result.keys.contains(where: { $0.lowercased() == "user-agent" }) {
            let hls = url.map {
                PrebufferCacheService.isHLSContent($0.absoluteString)
            } ?? false
            result["User-Agent"] = hls
                ? PrebufferCacheService.collectionUserAgent
                : browserUserAgent
        }
        return result
    }

    /// 切集前暂停保帧：只 pause 不 stop，上一集尾帧保留
    /// 到新集接管/正式 load 出画，禁止黑屏解析占位。
    /// 所有权/当前地址保留，play() 接管时 stop 旧机、
    /// 正式 load 同机换源；迟到 ended 封死防重复切集。
    func pauseForEpisodeSwitch() {
        guard isOwner else { return }
        cancelLateErrorGrace(reason: "切集保帧")
        switchPlayWatchdogTask?.cancel()
        switchPlayWatchdogTask = nil
        wantsPlay = false
        didReportEnded = true
        engine?.pause()
        isPlaying = false
        // 尾帧图盖层预抓：正式 load 同机换源时盖
        // surface 重建黑窗；接管路旧 surface 盖层
        // 优先，图自动作废。
        captureSwitchCoverImage()
    }

    func stop() {
        clearSwitchCover(reason: "退出播放撤盖层")
        switchCoverCaptureTask?.cancel()
        switchCoverCaptureTask = nil
        Self.releaseStandby()
        PowerDiagnosticMonitor.shared.sessionEnded()
        SparseMediaCache.shared.cancelPrefetch(
            reason: "退出播放器", formalPlaybackEnded: true)
        continuousCacheURL = nil
        cachedFractions = []
        cancelLateErrorGrace(reason: "退出播放器")
        progressAdvanceBaselinePosition = nil
        lastProgressAdvanceAt = nil
        loadTask?.cancel(); loadTask = nil
        firstFrameWatchdogTask?.cancel(); firstFrameWatchdogTask = nil
        switchPlayWatchdogTask?.cancel(); switchPlayWatchdogTask = nil
        seekTask?.cancel(); seekTask = nil
        foregroundRecoveryTask?.cancel(); foregroundRecoveryTask = nil
        backgroundedAt = nil
        pendingForegroundRecoveryPosition = nil
        pendingForegroundEngineDead = false
        foregroundRecoveryStartedAt = nil
        #if os(iOS)
        if let pip = pictureInPictureController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        pictureInPictureController = nil
        pictureInPictureDelegate = nil
        pipLayerID = nil
        pictureInPictureAvailable = false
        MainActor.assumeIsolated { engine?.pictureInPictureActive = false }
        #endif
        wantsPlay = false
        isTransientRateActive = false
        transientRate = nil
        onProgressChanged = nil
        onPlaybackEnded = nil
        onPlaybackFailed = nil
        loadGeneration += 1
        // 无 owner 时引擎可能正被孤儿 load 驱动（切集时序
        // 清掉所有权后 load 继续完成起播）：退出/返回调
        // stop 必须真停引擎，否则后台声音继续只能杀 App。
        // 有其他 owner 时不抢停别人的会话。
        if isOwner || Self.activeController == nil {
            engine?.stop()
            Self.activeController = nil
        }
        currentURLString = nil
        firstFrameURLString = nil
        currentHeaders = [:]
        currentSubtitles = []
        currentIsLive = false
        videoSize = .zero
        netSpeedText = "0B/s"
        badgeRuntimeSources = []
        subtitleCues = []
        isAudioOnly = false
        isPlaying = false
        isPreparing = false
    }

    func refreshSurface(resyncAfterBackground: Bool = false) {
        #if os(iOS)
        // PiP 激活/还原期拆 surface 会让 nativePlayerLayer
        // 脱离层级，AVKit 崩溃高发；期间不重建。
        if pictureInPictureController?.isPictureInPictureActive == true { return }
        #endif
        // 暂停进后台回前台：保留现有 surface 的最后一帧，
        // 不重建、不 seek、不重 load。旧版无条件
        // surfaceRevision+=1 拆掉 surface，暂停帧被清成
        // 黑屏，自动续播再等引擎重新出画/缓冲（用户真机
        // 「卡一下缓冲黑屏再播放」）。暂停态 clock 没走，
        // 无音画漂移要对齐；续播走
        // resumePlaybackOnForeground 只 engine.play()。
        // 已结束/报错/无当前资源时照常重建走恢复路径。
        if !wantsPlay, isOwner, currentURLString != nil,
           playbackError == nil {
            if let engine, case .ended = engine.state {
                // 已播完不保留，走下方重建。
            } else {
                let backgroundSeconds = backgroundedAt.map {
                    Date().timeIntervalSince($0)
                } ?? 0
                backgroundedAt = nil
                foregroundBackgroundSeconds = backgroundSeconds
                // AE 暂停后台默认 15 秒宽限后释放管线并置
                // needsForegroundVideoRestore；已开
                // retainsVideoPipelineWhenBackgrounded 保活，
                // 以该标志为准判定管线是否真被释放，不再按
                // 60 秒猜。管线保留：不拆 surface、保留暂停
                // 帧，点播放/自动续播直接 play（缓冲段还在），
                // 2.5 秒无进展再 reload 兜底失效解码会话。
                // 管线已释放：不白等探活，续播直接
                // reloadAtCurrentPosition（保留 reader/段缓存/
                // 原选项，比全量 startLoad 重探针快）。
                let needsRestore =
                    engine?.needsForegroundVideoRestore ?? false
                if backgroundSeconds < 15, !needsRestore {
                    AppDiagnosticStore.shared.appendForegroundNote(
                        "短后台\(Int(backgroundSeconds))s 暂停保留帧")
                    return
                }
                let stateNote = engine.map { "\($0.state)" } ?? "无引擎"
                let phaseNote = engine.map { "\($0.playbackPhase)" } ?? "无"
                let firstFrame = engine?.hasFirstFrameReadyForDisplay ?? false
                let dead: Bool = {
                    guard let engine else { return true }
                    if case .idle = engine.state { return true }
                    if case .error = engine.state { return true }
                    if case .error = engine.playbackPhase { return true }
                    if !currentIsLive, durationSeconds <= 0 { return true }
                    return false
                }()
                pendingForegroundRecoveryPosition =
                    currentIsLive ? 0 : max(currentTimeSeconds, 0)
                pendingForegroundEngineDead = dead || needsRestore
                // 管线保留时不拆 surface（拆了暂停帧清黑屏）；
                // 已释放/已死才重建 surface 等 reload 出画。
                if dead || needsRestore {
                    surfaceRevision += 1
                }
                let verdict = needsRestore
                    ? "管线已释放待reloadAtCurrentPosition"
                    : (dead ? "引擎已死待重载" : "管线保留探活播放")
                AppDiagnosticStore.shared.appendForegroundNote(
                    "后台\(Int(backgroundSeconds))s 健康检查 state=\(stateNote) phase=\(phaseNote) 首帧=\(firstFrame) 时长=\(Int(durationSeconds))s 进度=\(Int(currentTimeSeconds))s needsRestore=\(needsRestore) 判定=\(verdict)")
                return
            }
        }
        backgroundedAt = nil
        surfaceRevision += 1
        if wantsPlay, isOwner {
            engine?.play()
            applyPlaybackRate()
            // 后台音频 clock 一直走、视频管线可能已被释放，
            // 回前台只 play 会音画不同步（画面追到声音位置
            // 才出声，用户真机）。seek 到 clock 当前位置强制
            // 视频管线对齐；直播/无时长不 seek。
            if resyncAfterBackground, !currentIsLive,
               durationSeconds > 0, currentTimeSeconds > 0 {
                #if os(iOS)
                AppDiagnosticStore.shared.appendPiPNote(
                    "回前台音画重同步 seek \(currentTimeSeconds)s")
                #endif
                seek(to: currentTimeSeconds)
            }
        }
    }

    func noteBackgrounded() {
        if isOwner, currentURLString != nil {
            backgroundedAt = Date()
            // 切后台不算退出：不删缓存，连续预缓存继续
            // （有限后台时间，系统回收停、回前台续拉）。
            startCachePrefetch()
        }
    }

    /// 播放卡顿/重缓冲状态（phase/state 上报缓存让路）。
    private var cachePlaybackStruggling = false

    /// 大领先卡顿诊断（2026-12-23 项4）：领先
    /// 82.6s 仍卡 -1001 疑洞——记 buffered 尾/
    /// 播放点/领先、缓存区间连续性与首洞、最近
    /// demand 块距播放点、AE droppedFrames（遥测
    /// 未暴露该字段时反射列 frame/drop 相关字段
    /// 名如实标注，不编造属性）。10 秒节流，
    /// 只在首帧后卡顿/重缓冲触发。
    private func logStallDiagnostic(phase: String) {
        let now = Date()
        guard now.timeIntervalSince(lastStallDiagnosticAt) >= 10
        else { return }
        lastStallDiagnosticAt = now
        let buffered = engine?.clock.bufferedPosition ?? 0
        let lead = buffered.isFinite
            ? buffered - currentTimeSeconds : 0
        let fraction = durationSeconds > 0
            ? currentTimeSeconds / durationSeconds : 0
        let continuity = SparseMediaCache.shared
            .cacheContinuityNote(
                proxyURL: currentURLString,
                positionFraction: fraction)
        var droppedNote = "droppedFrames AE遥测未暴露"
        if let telemetry = engine?.liveTelemetry {
            let fields = Mirror(reflecting: telemetry).children
                .compactMap { child -> String? in
                    guard let label = child.label else { return nil }
                    let lower = label.lowercased()
                    guard lower.contains("drop")
                        || lower.contains("frame")
                    else { return nil }
                    return "\(label)=\(child.value)"
                }
            droppedNote = fields.isEmpty
                ? "droppedFrames AE遥测未暴露(无frame/drop字段)"
                : "遥测帧字段 " + fields.joined(separator: " ")
        }
        let line = "卡顿诊断 \(Self.breadcrumbEpisodeText) gen=\(loadGeneration) phase=\(phase) 播放点\(Self.safeSeconds(currentTimeSeconds))s 缓冲到\(Self.safeSeconds(buffered))s 领先\(Self.safeSeconds(lead))s \(continuity) \(droppedNote)"
        CrashLogStore.breadcrumb(line)
        AppDiagnosticStore.shared.appendStallDiagnosticNote(line)
    }

    /// 上报播放健康度给连续预缓存：缓冲领先按倍速折算
    /// 墙钟秒，<10s 或卡顿时缓存让路降速，其余全速。
    private func reportCachePlaybackHealth() {
        let ahead = bufferedSeconds.map {
            max(0, ($0 - currentTimeSeconds)
                / max(Double(effectivePlaybackRate), 0.5))
        }
        SparseMediaCache.shared.updatePlaybackHealth(
            bufferAheadSeconds: ahead,
            struggling: wantsPlay && cachePlaybackStruggling,
            rate: Double(effectivePlaybackRate))
    }

    /// 连续预缓存：首帧后从当前播放点顺序全速落盘到
    /// 上限/集尾，拉完即停；缓冲不足让路、暂停全速；
    /// seek 后 forceRestart 换锚点。首帧前不启动，
    /// 不与起播探针抢带宽。
    /// 连续预缓存范围：本剧片头结束→片尾开始（Rex
    /// 口径，范围外不预缓存）；无标记整集。标记按剧
    /// 存档键与字幕同口径，设置中途改由 5 秒轮询带
    /// 新范围进缓存层重启截停/起拉。
    private var cachePrefetchRange: ClosedRange<Double> {
        // 范围认有效片头尾（手动优先/社区补位）：
        // 社区直达起播时锚点=片头尾、范围下界同点，
        // 锚点→片尾连续判定不含片头洞；选版晚到
        // seek 时范围随社区值更新，startPrefetch
        // 见范围变化真换锚点重启。
        SparseMediaCache.prefetchRange(
            durationSeconds: durationSeconds,
            introSeconds: Int(effectiveIntroSeconds),
            outroSeconds: Int(effectiveOutroSeconds))
    }

    private func startCachePrefetch(forceRestart: Bool = false) {
        // 极速真单拉：startPrefetch 内停拉只登记
        // 锚点，缓存条按引擎落盘分片画。
        guard !currentIsLive, durationSeconds > 0,
              firstFrameRecordedGeneration == loadGeneration
        else { return }
        if prefetchStartBreadcrumbGeneration != loadGeneration {
            prefetchStartBreadcrumbGeneration = loadGeneration
            CrashLogStore.breadcrumb(
                "正式预缓存启动 \(Self.breadcrumbEpisodeText) gen=\(loadGeneration) 播放点\(Self.safeSeconds(currentTimeSeconds))s/时长\(Self.safeSeconds(durationSeconds))s 路径\(switchPath)")
        }
        reportCachePlaybackHealth()
        continuousCacheURL = currentURLString
        SparseMediaCache.shared.startPrefetch(
            proxyURL: currentURLString,
            positionFraction: currentTimeSeconds / durationSeconds,
            playing: wantsPlay, forceRestart: forceRestart,
            range: cachePrefetchRange,
            durationSeconds: durationSeconds)
        refreshCachedFractions(force: true)
    }

    /// 本集连续预缓存是否已按当前地址启动（时长已知后启动一次）。
    private var continuousCacheURL: String?
    private var lastCacheFractionPollAt = Date.distantPast
    func refreshCachedFractions(force: Bool = false) {
        let now = Date()
        guard force
            || now.timeIntervalSince(lastCacheFractionPollAt) >= 5
        else { return }
        lastCacheFractionPollAt = now
        // 连续预缓存自愈：5 秒轮询每次都以当前播放点
        // 申报。已在跑只更新限速档/anchor；被预载闸门
        // 挂起则更新恢复点为当前播放点；被停/失败/闸门
        // 泄漏恢复后自动重启。旧版只在地址变化时启动
        // 一次，被预载优先停掉后永不恢复、缓存条不动。
        reportCachePlaybackHealth()
        if isOwner, !currentIsLive, durationSeconds > 0,
           firstFrameRecordedGeneration == loadGeneration,
           currentURLString != nil, playbackError == nil {
            continuousCacheURL = currentURLString
            SparseMediaCache.shared.startPrefetch(
                proxyURL: currentURLString,
                positionFraction: currentTimeSeconds / durationSeconds,
                playing: wantsPlay, range: cachePrefetchRange,
                durationSeconds: durationSeconds)
        }
        // 缓存区间计算要枚举分片目录/逐块 stat，旧版在
        // 主线程每 5 秒同步跑，与淘汰扫盘/写块叠加时
        // 画面卡顿（2026-12-18 提示同刻卡 5 秒）。
        // 移后台算、回主线程只发布变化；地址已变的结果
        // 丢弃不串集。
        let fractionsURL = currentURLString
        Task.detached(priority: .utility) { [weak self] in
            let fractions = SparseMediaCache.shared.cachedFractions(
                proxyURL: fractionsURL)
            await MainActor.run { [weak self] in
                guard let self,
                      self.currentURLString == fractionsURL,
                      fractions != self.cachedFractions else { return }
                self.cachedFractions = fractions
            }
        }
    }

    /// 暂停后台回前台续播：管线已释放/引擎已死直接
    /// reloadAtCurrentPosition（AE 会话保留重建：保留
    /// reader、段缓存与原 LoadOptions，不重跑探针预算，
    /// 比全量 startLoad 快）；reload 被拒/抛错才全量
    /// startLoad 同地址同进度。管线保留则直接 play 吃
    /// 已缓冲段，2.5 秒未真正播放且进度未推进判定解码
    /// 会话已失效，走同一 reload 路径。重载再失败走
    /// reportFailure→宿主自动换线/新解析，不无限重试。
    private func beginForegroundRecovery() {
        guard isOwner, let engine,
              let position = pendingForegroundRecoveryPosition,
              let urlString = currentURLString,
              let url = URL(string: urlString) else { return }
        let dead = pendingForegroundEngineDead
        pendingForegroundRecoveryPosition = nil
        pendingForegroundEngineDead = false
        wantsPlay = true
        startCachePrefetch()
        PlayerAudioSession.activate()
        foregroundRecoveryStartedAt = Date()
        if dead {
            AppDiagnosticStore.shared.appendForegroundNote(
                "后台\(Int(foregroundBackgroundSeconds))s 管线已释放 reloadAtCurrentPosition 原进度\(Int(position))s")
            reloadAtCurrentPositionOrFullLoad(url: url, position: position)
            return
        }
        let startClock = currentTimeSeconds
        let generation = loadGeneration
        engine.play()
        applyPlaybackRate()
        AppDiagnosticStore.shared.appendForegroundNote(
            "后台\(Int(foregroundBackgroundSeconds))s 管线保留直play 进度\(Int(position))s 2.5秒看门狗")
        foregroundRecoveryTask?.cancel()
        foregroundRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !Task.isCancelled, self.isOwner,
                  self.loadGeneration == generation,
                  self.wantsPlay else { return }
            let advanced = self.currentTimeSeconds - startClock
            if self.isPlaying, advanced > 0.5 {
                AppDiagnosticStore.shared.appendForegroundNote(
                    "探活成功 已播放 进度推进\(String(format: "%.1f", advanced))s")
                return
            }
            AppDiagnosticStore.shared.appendForegroundNote(
                "探活失败 isPlaying=\(self.isPlaying) 进度推进\(String(format: "%.1f", advanced))s reloadAtCurrentPosition 原进度\(Int(position))s")
            self.foregroundRecoveryStartedAt = Date()
            self.reloadAtCurrentPositionOrFullLoad(
                url: url, position: position)
        }
    }

    /// AE 会话保留重建；抛错/被拒回退全量 startLoad。
    /// reload 完成仍要 play（恢复意图是播放）并重申倍速。
    private func reloadAtCurrentPositionOrFullLoad(
        url: URL, position: Double
    ) {
        guard let engine else { return }
        isPreparing = true
        let generation = loadGeneration
        Task { @MainActor [weak self] in
            do {
                try await engine.reloadAtCurrentPosition()
                guard let self, self.isOwner,
                      self.loadGeneration == generation else { return }
                if self.wantsPlay {
                    engine.play()
                    self.applyPlaybackRate()
                }
                AppDiagnosticStore.shared.appendForegroundNote(
                    "reloadAtCurrentPosition完成 已play")
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.isOwner,
                      self.loadGeneration == generation else { return }
                AppDiagnosticStore.shared.appendForegroundNote(
                    "reloadAtCurrentPosition失败 \(error.localizedDescription) 回退全量重载")
                self.startLoad(url: url, startPosition: position)
            }
        }
    }

    /// 恢复后首次真正播放：记后台时长与恢复耗时，
    /// 验证缓冲是否还随后台时长增长。
    private func noteForegroundRecoveryPlaying() {
        if let switchAt = switchStartedAt {
            switchStartedAt = nil
            AppDiagnosticStore.shared.appendPreloadNote(
                "切集出画 路径\(switchPath) 耗时\(Int(Date().timeIntervalSince(switchAt) * 1000))ms")
        }
        guard let startedAt = foregroundRecoveryStartedAt else { return }
        foregroundRecoveryStartedAt = nil
        let elapsed = Date().timeIntervalSince(startedAt)
        AppDiagnosticStore.shared.appendForegroundNote(
            "恢复播放 后台\(Int(foregroundBackgroundSeconds))s 点播放→播放耗时\(String(format: "%.1f", elapsed))s")
    }

    func togglePlayback() {
        guard let engine, isOwner else { return }
        if wantsPlay {
            // 缓冲/探活中 isPlaying 仍 false：按意图暂停，
            // 旧版再点只重复 play，暂停/播放都无用。
            wantsPlay = false
            // 用户暂停：宽限观察作废，不在暂停态进失败
            // 链重载；恢复播放后引擎再报 error 重新判定。
            cancelLateErrorGrace(reason: "用户暂停")
            foregroundRecoveryTask?.cancel()
            foregroundRecoveryTask = nil
            foregroundRecoveryStartedAt = nil
            engine.pause()
            // 暂停：连续流切换全速档，切回来秒播。
            startCachePrefetch()
        } else if pendingForegroundRecoveryPosition != nil {
            beginForegroundRecovery()
        } else {
            wantsPlay = true
            // 恢复播放：连续流切换播放全速档（缓冲不足让路），不停。
            startCachePrefetch()
            if case .ended = engine.state {
                reloadAt(0)
            } else {
                // play() 语义即速率回 1x，恢复播放必须紧跟
                // 重申设定档，否则暂停再播倍速丢失。
                engine.play()
                applyPlaybackRate()
            }
        }
    }

    func seek(to seconds: Double) {
        notePostFirstFrameEvent("seek目标\(Self.safeSeconds(seconds))s")
        guard let engine, isOwner else { return }
        guard seconds.isFinite else { return }
        let target = durationSeconds > 0 ? min(max(seconds, 0), durationSeconds) : max(seconds, 0)
        currentTimeSeconds = target
        subtitleSourceTime = target
        // seek 跳跃不算推进：推进戳重置，宽限观察中
        // 则以落点重基线并重新计时，按落点后推进判定。
        progressAdvanceBaselinePosition = target
        lastProgressAdvanceAt = nil
        if lateErrorGraceTask != nil,
           lateErrorGraceGeneration == loadGeneration {
            lateErrorGraceBaselinePosition = target
            lateErrorGraceStartedAt = Date()
            CrashLogStore.breadcrumb(
                "迟到error宽限seek重基线 \(Self.breadcrumbEpisodeText) gen=\(loadGeneration) 目标\(Self.safeSeconds(target))s")
        }
        if lateErrorRecheckTask != nil,
           lateErrorRecheckGeneration == loadGeneration {
            lateErrorRecheckBaselinePosition = target
        }
        // seek 健康度清零：bufferedSeconds 还是旧位置，
        // 不清则上报缓冲领先 0、预缓存被误判让路降速，
        // 滑到新位置缓存很慢。清零后 ahead=未知不让路，
        // 叠加缓存侧 seek 全速宽限，新锚点立即全速；
        // 引擎 bufferedPosition 更新后恢复真实上报。
        bufferedSeconds = nil
        cachePlaybackStruggling = false
        // seek 后从新位置重新连续缓存（已缓存段跳过）。
        startCachePrefetch(forceRestart: true)
        if case .ended = engine.state {
            reloadAt(target)
            return
        }
        seekTask?.cancel()
        seekTask = Task { @MainActor [weak self] in
            await engine.seek(to: target)
            // seek 后引擎恢复播放同样可能把速率重置回 1x。
            guard let self, self.isOwner, self.wantsPlay else { return }
            self.applyPlaybackRate()
        }
    }

    func seek(by offset: Double) { seek(to: currentTimeSeconds + offset) }

    /// 直播 DVR 窗内拖动：不走点播 seek 的 duration
    /// 钳制（直播 duration 语义是窗口/未知），目标钳
    /// 进 [窗口起点, 边缘-2s]；暂停态拖完保持暂停。
    func liveSeek(to seconds: Double) {
        guard let engine, isOwner, currentIsLive,
              seconds.isFinite else { return }
        let upper = max(liveWindowStartSeconds, liveEdgeSeconds - 2)
        let target = min(max(seconds, liveWindowStartSeconds), upper)
        currentTimeSeconds = target
        bufferedSeconds = nil
        seekTask?.cancel()
        seekTask = Task { @MainActor [weak self] in
            await engine.seek(to: target)
            guard let self, self.isOwner else { return }
            if self.wantsPlay {
                self.applyPlaybackRate()
            } else {
                // seek 可能带回播放态：暂停拖动保持暂停。
                engine.pause()
            }
        }
    }

    /// 回到直播边缘并播放（落后/暂停超窗都走这里）。
    func jumpToLiveEdge() {
        guard currentIsLive else { return }
        wantsPlay = true
        liveSeek(to: liveEdgeSeconds)
        engine?.play()
        applyPlaybackRate()
    }

    /// 窗口推进：边缘取已缓冲/已生产到的最远点且单调
    /// 不回退（seek 后 bufferedPosition 回落不缩窗口）。
    private func updateLiveWindow() {
        guard currentIsLive else { return }
        let edge = max(liveEdgeSeconds, currentTimeSeconds,
                       bufferedSeconds ?? 0)
        guard edge > liveEdgeSeconds else { return }
        liveEdgeSeconds = edge
        liveWindowStartSeconds = max(
            0, edge - Self.liveDvrWindowSeconds)
    }

    private func reloadAt(_ position: Double) {
        guard let urlString = currentURLString,
              let url = URL(string: urlString) else { return }
        startLoad(url: url, startPosition: position)
    }

    func setPlaybackRate(_ rate: Float) {
        // 视频档位上限 2x；纯音频/音频模式上限 3x。
        let rates = isAudioOnly
            ? Self.supportedPlaybackRates + [3.0]
            : Self.supportedPlaybackRates
        let normalized = rates
            .min(by: { abs($0 - rate) < abs($1 - rate) }) ?? 1.0
        playbackRate = normalized
        isTransientRateActive = false
        transientRate = nil
        // 暂停/加载中只记设定档、不直写引擎：对暂停态写
        // 非零速率可能把引擎带回播放；恢复播放/load 完成/
        // .playing 跃迁处统一重申（applyPlaybackRate）。
        if isPlaying { applyPlaybackRate() }
    }

    func setRateTransient(_ rate: Float) {
        guard isOwner else { return }
        isTransientRateActive = true
        transientRate = min(max(rate, 0.5), Self.maxRate)
        engine?.setRate(transientRate ?? rate)
    }

    func restorePlaybackRate() {
        isTransientRateActive = false
        transientRate = nil
        // 长按临时档已直写引擎，恢复设定档必须真下发，
        // 不能被去重标记吞掉。
        lastAppliedRate = nil
        if isPlaying { applyPlaybackRate() }
    }

    /// 把设定档重申给引擎。引擎内部 play()（load 自动起播/
    /// 暂停恢复/seek 恢复/回前台）会把速率重置回 1x，
    /// 只在 load 返回时 setRate 一次会被随后起播覆盖——
    /// 显示 2x 实际 1x 的根因；故每个起播跃迁点都重申。
    /// 长按临时档期间不覆盖。
    /// 本段连续播放已下发的倍速：.playing 跃迁/state 与
    /// phase 双路都会重申，同一段内重复 setRate(2) 可能
    /// 扰动 AVPlayer 时间基（音画漂移嫌疑之一）；引擎
    /// 内部 play() 重置速率发生在暂停/seek/卡顿恢复之后，
    /// 那些跃迁处清零本标记（见 subscribe/seek），保证
    /// 恢复播放仍重申一次、不丢倍速。
    private var lastAppliedRate: Float?

    private func applyPlaybackRate() {
        guard isOwner, !isTransientRateActive else { return }
        guard lastAppliedRate != playbackRate else { return }
        lastAppliedRate = playbackRate
        engine?.setRate(playbackRate)
    }

    func selectAudioTrack(id: Int) {
        guard isOwner else { return }
        engine?.selectAudioTrack(index: id)
        selectedAudioTrackID = id
    }

    func selectSubtitleTrack(id: Int?) {
        guard isOwner, let engine else { return }
        if let id {
            engine.selectSubtitleTrack(index: id)
        } else {
            engine.clearSubtitle()
        }
        selectedSubtitleTrackID = id
        AppSettings.setSubtitleEnabled(
            show: subtitleShowKey, enabled: id != nil)
        subtitleAutoNote = id == nil ? "手动关闭" : "手动选轨#\(id!)"
        subtitleSelectNote = id.map {
            "选轨结果 手动选#\($0) 引擎active"
                + "\(engine.activeSubtitleTrackIndex.map(String.init) ?? "无")"
        } ?? "选轨结果 手动关闭"
        updateSubtitleDiagnostic()
    }

    /// 导入/在线下载的外挂字幕：追加外挂轨并同地址同进度
    /// 重载（AE 外挂字幕在 LoadOptions 声明，无中途添加 API
    /// 线索）；重载后自动优先中文选中新轨。
    func addExternalSubtitle(url: URL, title: String,
                             origin: String = "外挂导入") {
        guard isOwner, let currentURLString,
              let mediaURL = URL(string: currentURLString) else { return }
        currentSubtitles.removeAll { $0.url == url }
        currentSubtitles.append(SourceSubtitle(
            title: title, url: url, language: "zh", headers: [:],
            origin: origin))
        // 用户主动导入/下载字幕即手动开，本剧记住。
        AppSettings.setSubtitleEnabled(
            show: subtitleShowKey, enabled: true)
        subtitleAutoNote = "手动\(origin)后自动选轨"
        updateSubtitleDiagnostic()
        startLoad(url: mediaURL,
                  startPosition: max(currentTimeSeconds, 0))
    }

    /// AE 缓存帧：只覆盖已生产/已缓存段（拖到未播远处
    /// 可能无帧），无第二连接、不消费一次性地址；5 秒桶
    /// 缓存上限 240。未命中由落盘物化/FrameExtractor/
    /// 视图层 AVAsset 抽帧兜底。只在用户拖动时现抽：
    /// 旧版首帧后自家预抽扫描与 AE 后台预生成双重做
    /// 同一件事（每 0.4 秒一桶），耗电优化已停预抽，
    /// AE 预生成（主机/备机均跟开关）为唯一后台来源。
    func scrubPreviewImage(seconds: Double) async -> PlatformImage? {
        guard isOwner, seconds.isFinite, seconds >= 0 else { return nil }
        // 新请求 supersede 上一桶在途抽帧：孤儿抽帧
        // 不取消会与本桶并发压同一抽帧器全饿死。
        frameExtractGeneration += 1
        frameExtractTask?.cancel()
        frameExtractTask = nil
        let bucket = Int(seconds / 5)
        if let cached = scrubPreviewCache[bucket] {
            logScrubState("命中本地桶",
                          "拖动预览命中(本地桶) \(Int(seconds))s")
            return cached
        }
        // 桶中心未命中时邻近偏移重试：后台预览帧按段生产，
        // 精确秒数常落空，±5/±10 秒内有帧即可显。
        var cgImage: CGImage?
        var hitSource = "AE缓存帧"
        if let engine, engine.supportsCacheBackedStills {
            for offset in [0.0, -5, 5, -10, 10] {
                let target = Double(bucket) * 5 + 2.5 + offset
                guard target >= 0 else { continue }
                if let frame = await engine.scrubThumbnail(
                    atSeconds: target) {
                    cgImage = frame
                    break
                }
            }
        }
        // 已落盘段优先本地抽帧：物化稀疏文件 AVAsset 抽
        // （MP4/MOV），无第二连接不抢带宽；MKV 本地
        // AVAsset 解不了，落到下方抽帧器——其请求经自家
        // 代理命中落盘块直喂，同样不走上游。
        var failureReason = "缓存帧未覆盖"
        if cgImage == nil, durationSeconds > 0 {
            let fraction = seconds / durationSeconds
            let proxyURL = currentURLString
            let cached = SparseMediaCache.shared.isCached(
                proxyURL: proxyURL, fraction: fraction)
            // 采集 HLS 单分片 AVPlayer 取帧（A 案
            // 2026-12-21）：AVAssetImageGenerator 对
            // 非 I-frame HLS 恒失败，落盘分片包本地
            // playlist 再抽是死路（上一包假设错了，
            // 认账删除）。改拼单分片 playlist 经自家
            // 代理 serve（分片/key/map 改写 /seg：
            // 落盘命中读盘、未落盘单飞拉一片落盘
            // 复用），静音暂停 AVPlayer seek 片内
            // 偏移 VideoOutput 取帧——AVPlayer 播
            // HLS 原生支持不受 I-frame 限。对齐 Rex
            // 抽帧读共享缓存的形态（其 FFmpeg 抽帧器
            // 直读单连接缓存，我们 AE 黑盒无自定义
            // IO，退到同份落盘分片+同代理取数）。
            let isHLS = proxyURL.map {
                PrebufferCacheService.isHLSContent($0)
            } ?? false
            if cgImage == nil, isHLS {
                // 极速真单拉：预览只读已落盘分片，
                // 未落盘不现拉一片做第二拉取者。
                let quarkFastPreview = proxyURL.map {
                    PrebufferCacheService.isQuarkFastURL($0)
                } ?? false
                if let plan = SparseMediaCache.shared
                    .hlsSegmentPreviewPlan(
                        proxyURL: proxyURL, fraction: fraction),
                   !quarkFastPreview || plan.landed {
                    let content = SparseMediaCache
                        .singleSegmentPreviewPlaylist(
                            upstream: plan.upstream,
                            index: plan.index,
                            durationSeconds: plan.durationSeconds,
                            headerLines: plan.headerLines)
                    if let previewURL = await PrebufferCacheService
                        .shared.previewPlaylistURL(
                            content: content,
                            headers: plan.headers,
                            quarkFast: quarkFastPreview),
                       let url = URL(string: previewURL) {
                        let result = await Self
                            .singleSegmentPlayerThumbnail(
                                playlistURL: url,
                                offsetSeconds: plan.offsetSeconds)
                        if let frame = result.image {
                            cgImage = frame
                            hitSource = plan.landed
                                ? "单分片AVPlayer取帧(落盘)"
                                : "单分片AVPlayer取帧(拉一片)"
                        } else {
                            failureReason =
                                "单分片AVPlayer取帧失败(\(result.reason))"
                        }
                    } else {
                        failureReason = "单分片预览代理起不来"
                    }
                } else {
                    failureReason = "无分片登记(未套代理/清单未到)"
                }
            }
            if cgImage == nil, !isHLS,
               let segment = await SparseMediaCache.shared
                   .segmentPreviewFile(
                       proxyURL: proxyURL, fraction: fraction),
               ["mp4", "mov", "m4v"].contains(
                   segment.file.pathExtension.lowercased()),
               let local = await Self.localFileThumbnail(
                   fileURL: segment.file,
                   seconds: segment.offsetSeconds) {
                cgImage = local
                hitSource = "分片本地抽帧"
            }
            let materialized: URL? = cached && cgImage == nil
                && !isHLS
                ? await Task.detached(priority: .utility) {
                    SparseMediaCache.shared.materializedPreviewFile(
                        proxyURL: proxyURL, fraction: fraction)
                }.value
                : nil
            if let fileURL = materialized,
               fileURL.pathExtension.lowercased() != "mkv" {
                // MKV AVAsset 解不了，跳过五次无效尝试
                // 直走 FrameExtractor（旧版每桶先耗一轮）。
                // 已缓存段本地抽帧多试邻近秒（关键帧稀疏时
                // 精确秒常落空），确保缓存段命中。
                for offset in [0.0, -5, 5, -15, 15] {
                    let target = seconds + offset
                    guard target >= 0 else { continue }
                    if let local = await Self.localFileThumbnail(
                        fileURL: fileURL, seconds: target) {
                        cgImage = local
                        hitSource = "落盘缓存本地抽帧"
                        break
                    }
                }
                if cgImage == nil {
                    failureReason = "已缓存段本地抽帧失败(MKV/无关键帧)"
                }
            } else if cached, !isHLS {
                failureReason = "已缓存段物化失败(头块缺失)"
            }
        }
        // 缓存帧未覆盖（未播远段/阶梯未爬到）：FrameExtractor
        // 第二 demuxer 任意时间点抽关键帧。spider 回环地址
        // 多连接可复用（预拉/备机/正式播放已证）；远程直链
        // 不开第二连接，仍只显时间不假预览。精确桶落空时
        // 邻近关键帧重试（±5/±15/±30s），失败原因进诊断。
        if cgImage == nil {
            if let extractor = extractorIfEligible() {
                let startedAt = Date()
                let isHLS = currentURLString.map {
                    PrebufferCacheService.isHLSContent($0)
                } ?? false
                // HLS 抽帧器二 demuxer 开 playlist+定位分片
                // 本就慢，7 个偏移串行只会拖满预算还没出图
                // 就被换桶取消；只试目标±5 秒。
                let offsets: [Double] = isHLS
                    ? [0, -5, 5] : [0, -5, 5, -15, 15, -30, 30]
                for offset in offsets {
                    // 抽帧总预算 4 秒封顶：旧版逐偏移串行等，
                    // spider 连接慢时单次拖动等 20 秒才报未
                    // 命中，期间还抢播放带宽。超时只显时间。
                    if Task.isCancelled
                        || Date().timeIntervalSince(startedAt) > 8 {
                        break
                    }
                    let target = Double(bucket) * 5 + 2.5 + offset
                    guard target >= 0,
                          durationSeconds <= 0
                            || target < durationSeconds else { continue }
                    // 竞速不用 withTaskGroup：抽帧器不响应
                    // 取消时任务组会等它跑完，真机报未命中
                    // 拖到 8-9.4 秒（2026-12-15）。超时直接
                    // 放弃并 shutdown 抽帧器，下次重建。
                    // 单飞：上一偏移/上一桶抽帧先取消，
                    // 不与本轮并发压同一抽帧器（并发即
                    // 饥饿让路全 nil 的来源之一）。
                    frameExtractGeneration += 1
                    frameExtractTask?.cancel()
                    let extractTask = Task {
                        await extractor.thumbnail(
                            at: target, maxWidth: 320)
                    }
                    frameExtractTask = extractTask
                    let frame: CGImage? = await withCheckedContinuation {
                        (continuation: CheckedContinuation<CGImage?, Never>) in
                        let once = OnceResumeBox()
                        Task {
                            let result = await extractTask.value
                            if once.claim() {
                                continuation.resume(returning: result)
                            }
                        }
                        Task {
                            try? await Task.sleep(
                                nanoseconds: isHLS
                                    ? 4_000_000_000
                                    : 8_000_000_000)
                            if once.claim() {
                                continuation.resume(returning: nil)
                            }
                        }
                    }
                    if frame == nil,
                       Date().timeIntervalSince(startedAt) > 8 {
                        extractTask.cancel()
                        frameExtractor = nil
                        frameExtractorURLString = nil
                        Task { await extractor.shutdown() }
                        break
                    }
                    if let frame {
                        cgImage = frame
                        hitSource = offset == 0
                            ? "FrameExtractor抽帧"
                            : "FrameExtractor邻近抽帧\(Int(offset))s"
                        break
                    }
                }
                if cgImage == nil {
                    // 超时放弃的在途抽帧真取消，不留孤儿
                    // 压下一桶（单飞口径）。
                    frameExtractTask?.cancel()
                    frameExtractTask = nil
                    let elapsed = Date().timeIntervalSince(startedAt)
                    failureReason = elapsed > 8
                        ? "抽帧超时/连接慢(\(String(format: "%.1f", elapsed))s)"
                        : (isHLS
                            ? "HLS抽帧器未出图(单飞串行后仍nil:饥饿让路/二连接被拒)"
                            : "抽帧无关键帧/连接失败")
                }
            } else {
                failureReason = "抽帧不可(远程直链不开第二连接)"
            }
        }
        guard let cgImage else {
            logScrubState("未命中\(failureReason)",
                          "拖动预览未命中 \(Int(seconds))s（\(failureReason)）")
            return nil
        }
        logScrubState("命中\(hitSource)",
                      "\(hitSource)命中 \(Int(seconds))s")
        #if os(iOS)
        let image = UIImage(cgImage: cgImage)
        #else
        let image = NSImage(cgImage: cgImage,
                            size: NSSize(width: cgImage.width,
                                         height: cgImage.height))
        #endif
        // 上限 240 桶（长剧预抽步长 10 秒约 40 分钟）；
        // 真机内存峰值 920MB（2026-12-15），预览桶
        // 不再放宽，满额淘汰最旧桶。
        if scrubPreviewCache.count >= 240 {
            scrubPreviewCache.removeValue(
                forKey: scrubPreviewCache.keys.min() ?? bucket)
        }
        scrubPreviewCache[bucket] = image
        // 采集 HLS 预热：单分片取帧命中后后台预抽
        // 邻近 ±10/±20 秒桶进缓存，继续拖动秒出，
        // 不再每桶现拉一片等数秒（对齐 Rex 预生成）。
        if hitSource.contains("单分片AVPlayer") {
            Task { @MainActor [weak self] in
                await self?.prewarmCollectionPreviewNeighbors(
                    around: seconds)
            }
        }
        return image
    }

    /// 采集预览邻桶预热（单飞）：只抽未缓存邻桶，
    /// 经自家代理落盘分片/单飞拉一片，不抢正式播放
    /// 需求窗；失败静默，下次拖到再现抽。
    private func prewarmCollectionPreviewNeighbors(
        around seconds: Double) async {
        // 极速真单拉：邻桶预热会现拉未落盘分片，
        // 整段跳过（拖到已落盘段仍可取帧）。
        guard !collectionPreviewPrewarmInFlight,
              durationSeconds > 0,
              !(currentURLString.map {
                  PrebufferCacheService.isQuarkFastURL($0)
              } ?? false) else { return }
        collectionPreviewPrewarmInFlight = true
        defer { collectionPreviewPrewarmInFlight = false }
        for delta in [10.0, -10.0, 20.0, -20.0] {
            let target = seconds + delta
            guard target >= 0, target < durationSeconds else {
                continue
            }
            let bucket = Int(target / 5)
            guard scrubPreviewCache[bucket] == nil,
                  let plan = SparseMediaCache.shared
                      .hlsSegmentPreviewPlan(
                          proxyURL: currentURLString,
                          fraction: target / durationSeconds)
            else { continue }
            let content = SparseMediaCache
                .singleSegmentPreviewPlaylist(
                    upstream: plan.upstream, index: plan.index,
                    durationSeconds: plan.durationSeconds,
                    headerLines: plan.headerLines)
            guard let previewURL = await PrebufferCacheService
                    .shared.previewPlaylistURL(
                        content: content, headers: plan.headers),
                  let url = URL(string: previewURL) else {
                continue
            }
            let result = await Self.singleSegmentPlayerThumbnail(
                playlistURL: url,
                offsetSeconds: plan.offsetSeconds)
            guard let frame = result.image else { continue }
            #if os(iOS)
            scrubPreviewCache[bucket] = UIImage(cgImage: frame)
            #else
            scrubPreviewCache[bucket] = NSImage(
                cgImage: frame,
                size: NSSize(width: frame.width,
                             height: frame.height))
            #endif
            logScrubState("采集预热",
                "采集预览邻桶预热命中 \(Int(target))s")
        }
    }

    /// 单分片 AVPlayer 取帧：静音暂停的 AVPlayer +
    /// VideoOutput，seek 到片内偏移后轮询像素缓冲；
    /// 暂停态帧迟迟不交付时静音短播兜底（音量 0+
    /// isMuted，不动音频会话/NowPlaying，正式播放
    /// 声音不受扰——真机验）。总预算 5 秒（未落盘
    /// 拉一片含在内），取消即拆。失败原因回调用方
    /// 进诊断定性，不静默。
    private static func singleSegmentPlayerThumbnail(
        playlistURL: URL, offsetSeconds: Double
    ) async -> (image: CGImage?, reason: String) {
        let item = AVPlayerItem(url: playlistURL)
        let output = AVPlayerItemVideoOutput(
            pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
            ])
        output.suppressesPlayerRendering = true
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.volume = 0
        player.automaticallyWaitsToMinimizeStalling = false
        defer {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        let deadline = Date().addingTimeInterval(5)
        while item.status == .unknown, Date() < deadline,
              !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard item.status == .readyToPlay else {
            let detail = item.error.map {
                " \(($0 as NSError).domain) \(($0 as NSError).code)"
            } ?? ""
            return (nil, Task.isCancelled
                ? "已取消" : "状态\(item.status.rawValue)\(detail)")
        }
        let target = CMTime(
            seconds: max(offsetSeconds, 0), preferredTimescale: 600)
        _ = await player.seek(
            to: target,
            toleranceBefore: CMTime(seconds: 1,
                                    preferredTimescale: 600),
            toleranceAfter: CMTime(seconds: 1,
                                   preferredTimescale: 600))
        func grab() -> CGImage? {
            let time = item.currentTime()
            guard let buffer = output.copyPixelBuffer(
                forItemTime: time, itemTimeForDisplay: nil)
            else { return nil }
            return Self.previewCGImage(from: buffer)
        }
        // 暂停态先轮询 1.5 秒（seek 落点帧交付）。
        let pausedDeadline = min(
            deadline, Date().addingTimeInterval(1.5))
        while Date() < pausedDeadline, !Task.isCancelled {
            if let frame = grab() { return (frame, "") }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if Task.isCancelled { return (nil, "已取消") }
        // 帧未交付：静音短播到出帧或预算耗尽。
        player.play()
        while Date() < deadline, !Task.isCancelled {
            if let frame = grab() { return (frame, "") }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return (nil, Task.isCancelled ? "已取消" : "5秒无帧交付")
    }

    private static let previewCIContext = CIContext(
        options: [.cacheIntermediates: false])

    /// 像素缓冲转 320 宽 CGImage（预览窗 160×90，
    /// 2x 足够；4K 分片整帧进桶缓存太吃内存）。
    private static func previewCGImage(
        from buffer: CVPixelBuffer) -> CGImage? {
        var image = CIImage(cvPixelBuffer: buffer)
        let width = image.extent.width
        if width > 320 {
            let scale = 320 / width
            image = image.transformed(
                by: CGAffineTransform(scaleX: scale, y: scale))
        }
        return previewCIContext.createCGImage(
            image, from: image.extent)
    }

    /// 本地物化文件抽帧（AVAsset，MP4/MOV；MKV 返回 nil
    /// 走抽帧器经代理吃落盘块）。
    private static func localFileThumbnail(
        fileURL: URL, seconds: Double) async -> CGImage? {
        let asset = AVURLAsset(url: fileURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 180)
        generator.requestedTimeToleranceBefore =
            CMTime(seconds: 5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter =
            CMTime(seconds: 5, preferredTimescale: 600)
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        return try? await generator.image(at: time).image
    }

    private func logScrubState(_ state: String, _ line: String) {
        guard lastScrubLogState != state else { return }
        lastScrubLogState = state
        AppDiagnosticStore.shared.appendSeekPreviewNote(line)
    }

    /// FrameExtractor 启用条件：当前地址为回环（spider 代理/
    /// 自家 direct 代理）或本地文件，且非直播。extractor 由
    /// 引擎按当前会话源构建（带会话头），地址变化重建。
    private func extractorIfEligible() -> FrameExtractor? {
        guard !currentIsLive, let engine,
              let urlString = currentURLString,
              let url = URL(string: urlString) else { return nil }
        // 远程 HLS（预缓冲关/绕代理直连）也放行：抽帧器
        // 带会话头开 playlist 二连接，采集 playlist 地址
        // 一般可复用，失败只回 nil 不影响正式播放；此前
        // 只认回环，这类线远段预览恒无图。远程直链仍不
        // 开（一次性 token 风险）。
        // 极速真单拉：抽帧器二 demuxer 不开
        // playlist/分片二连接。
        let eligible = !PrebufferCacheService
                .isQuarkFastURL(urlString)
            && (url.isFileURL
            || PrebufferCacheService.isLoopbackHost(url.host)
            || PrebufferCacheService.isHLSContent(urlString))
        guard eligible else { return nil }
        if frameExtractorURLString == urlString,
           let frameExtractor {
            return frameExtractor
        }
        let old = frameExtractor
        frameExtractor = engine.makeFrameExtractor()
        frameExtractorURLString = frameExtractor == nil
            ? nil : urlString
        if let old {
            Task { await old.shutdown() }
        }
        return frameExtractor
    }

    func applyPlayScale(_ mode: PlayScaleMode) {
        guard isOwner else { return }
        switch mode {
        case .fit: engine?.videoGravity = .resizeAspect
        case .fill: engine?.videoGravity = .resizeAspectFill
        case .stretch: engine?.videoGravity = .resize
        }
    }

    /// 画中画开关（顶栏按钮）：已开则关，未开则开。
    /// 开前重申音频会话 .playback/.moviePlayback（默认
    /// route-sharing policy）：AE 旧版 longFormAudio 策略
    /// 会让 isPictureInPicturePossible 恒 false。
    func togglePictureInPicture() {
        #if os(iOS)
        AppDiagnosticStore.shared.appendPiPNote(
            "点按PiP owner=\(isOwner) playing=\(isPlaying) "
            + "possible=\(pictureInPictureController?.isPictureInPicturePossible.description ?? "无控制器") "
            + "active=\(pictureInPictureController?.isPictureInPictureActive.description ?? "-")")
        guard isOwner else { return }
        if let pip = pictureInPictureController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
            return
        }
        PlayerAudioSession.activate()
        // 复用长命控制器（首帧/路线变化时已建）：只在
        // 没有时才建，不再每次点按重建重置 possible。
        if pictureInPictureController == nil {
            rebuildPictureInPictureController()
        }
        guard let pip = pictureInPictureController else {
            AppDiagnosticStore.shared.appendPiPNote(
                "点按PiP 无控制器（layer/source 均 nil）")
            return
        }
        pip.canStartPictureInPictureAutomaticallyFromInline =
            AppSettings.autoPiPOnBackground
        requestPictureInPictureStart(pip)
        #endif
    }

    /// 上滑进后台自动画中画（播放设置，默认开）：播放中
    /// 切后台（scenePhase inactive/background）时启动；
    /// canStartAutomaticallyFromInline 同步绑同一开关，
    /// 系统自动路径与此处显式启动双保险。暂停/音频模式
    /// 不进 PiP（调用方过滤音频模式）。
    func startPictureInPictureForBackground() {
        #if os(iOS)
        // 只做准备、不显式 start：自动 PiP 要求控制器在退
        // 后台前已存在且 layer 可见；旧版在 inactive/
        // background 各 rebuild+显式 start 一次，转场中换
        // 控制器+后台 start 是经典失败姿势（假设）。现靠
        // canStartAutomaticallyFromInline 系统自动开窗。
        guard isOwner, AppSettings.autoPiPOnBackground,
              isPlaying || wantsPlay else { return }
        if pictureInPictureController?.isPictureInPictureActive == true {
            return
        }
        PlayerAudioSession.activate()
        if pictureInPictureController == nil {
            rebuildPictureInPictureController()
        }
        guard let pip = pictureInPictureController else {
            AppDiagnosticStore.shared.appendPiPNote(
                "进后台准备PiP 无控制器")
            return
        }
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        AppDiagnosticStore.shared.appendPiPNote(
            "进后台准备PiP possible=\(pip.isPictureInPicturePossible)")
        #endif
    }

    /// 暂停进后台回播放界面自动播放（播放设置，默认开）：
    /// 回前台时若处于暂停且有当前资源则续播；已播完/
    /// 报错不自动重播。
    func resumePlaybackOnForeground() {
        guard isOwner, AppSettings.autoResumeOnForeground,
              !isPlaying, currentURLString != nil,
              playbackError == nil else { return }
        if let engine, case .ended = engine.state { return }
        if pendingForegroundRecoveryPosition != nil {
            beginForegroundRecovery()
        } else {
            togglePlayback()
        }
    }

    /// 按当前路线重建 PiP 控制器（AE 宿主契约）：原生
    /// 路线绕引擎 nativePlayerLayer 建，软件路线用
    /// softwarePiPSource.makePictureInPictureController()，
    /// source 每次变化必须重建；delegate 回报
    /// pictureInPictureActive 保后台管线存活。
    /// 真 PiP 启动：刚建控制器时 isPictureInPicturePossible
    /// 常为 false（layer 未就绪），旧版点按直接无反应。
    /// 不可能时 KVO 等它变 true 再 start（5 秒内）。
    private func requestPictureInPictureStart(
        _ pip: AVPictureInPictureController
    ) {
        #if os(iOS)
        if pip.isPictureInPicturePossible {
            AppDiagnosticStore.shared.appendPiPNote("possible=true 直接start")
            pip.startPictureInPicture()
            return
        }
        AppDiagnosticStore.shared.appendPiPNote("possible=false KVO等待")
        pipPendingStart = true
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = pip.observe(
            \.isPictureInPicturePossible, options: [.new]
        ) { [weak self] controller, _ in
            guard controller.isPictureInPicturePossible else { return }
            Task { @MainActor [weak self] in
                guard let self, self.pipPendingStart else { return }
                self.pipPendingStart = false
                self.pipPossibleObservation?.invalidate()
                self.pipPossibleObservation = nil
                AppDiagnosticStore.shared.appendPiPNote("possible变true 延迟start")
                controller.startPictureInPicture()
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.pipPendingStart else { return }
            self.pipPendingStart = false
            self.pipPossibleObservation?.invalidate()
            self.pipPossibleObservation = nil
            AppDiagnosticStore.shared.appendPiPNote(
                "5秒内 isPictureInPicturePossible 未变 true（possible永假）")
        }
        #endif
    }

    private func rebuildPictureInPictureController() {
        #if os(iOS)
        // 激活中的控制器被释放是 AVKit 经典崩法，激活期不重建。
        if pictureInPictureController?.isPictureInPictureActive == true { return }
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let engine else {
            pictureInPictureAvailable = false
            return
        }
        let pip: AVPictureInPictureController?
        if let layer = engine.nativePlayerLayer {
            // 同一 layer 已有控制器：保留长命控制器，只同步
            // 自动 PiP 开关，不重置 possible。
            if pictureInPictureController != nil,
               pipLayerID == ObjectIdentifier(layer) {
                pictureInPictureController?
                    .canStartPictureInPictureAutomaticallyFromInline =
                    AppSettings.autoPiPOnBackground
                pictureInPictureAvailable = true
                return
            }
            pipLayerID = ObjectIdentifier(layer)
            pip = AVPictureInPictureController(playerLayer: layer)
        } else if let source = engine.softwarePiPSource {
            pipLayerID = nil
            pip = source.makePictureInPictureController()
        } else {
            pipLayerID = nil
            pip = nil
        }
        guard let pip else {
            pictureInPictureController = nil
            pictureInPictureAvailable = false
            return
        }
        AppDiagnosticStore.shared.appendPiPNote(
            "建PiP控制器 possible=\(pip.isPictureInPicturePossible)")
        notePostFirstFrameEvent("PiP控制器新建")
        let delegate = AetherPiPDelegate(engine: engine)
        pictureInPictureDelegate = delegate
        pip.delegate = delegate
        pip.canStartPictureInPictureAutomaticallyFromInline =
            AppSettings.autoPiPOnBackground
        pictureInPictureController = pip
        pictureInPictureAvailable = true
        #endif
    }

    /// ended 上报：宿主接受（已切集/已排队）才标记
    /// 已报；被拒（解析中身份/自动连播关等）2 秒
    /// 节流重试，旧版先标记后回调被拒即永不切集。
    private func reportEndedIfNeeded() {
        guard !didReportEnded,
              Date().timeIntervalSince(lastEndedReportAt) >= 2
        else { return }
        lastEndedReportAt = Date()
        if onPlaybackEnded?() == true {
            didReportEnded = true
            // 自动切集标记：下一次 play 认自动、领先
            // 门生效（手动下一集不经此处不拦）。
            Self.nextPlayAutoSwitchAt = Date()
            CrashLogStore.breadcrumb(
                "ended自动切集标记 \(Self.breadcrumbEpisodeText) gen=\(loadGeneration)")
        }
    }

    private func subscribe(_ engine: AetherEngine) {
        engine.$state
            .sink { [weak self] state in
                guard let self, self.isOwner else { return }
                switch state {
                case .idle:
                    self.isPlaying = false
                case .loading, .seeking:
                    self.isPreparing = true
                    self.lastAppliedRate = nil
                case .playing:
                    self.isPlaying = true
                    self.isPreparing = false
                    self.playbackError = nil
                    self.noteForegroundRecoveryPlaying()
                    // 起播跃迁重申设定倍速（内部 play 已把
                    // 速率重置回 1x，见 applyPlaybackRate）。
                    self.applyPlaybackRate()
                case .paused:
                    self.isPlaying = false
                    self.isPreparing = false
                    self.lastAppliedRate = nil
                case .ended:
                    self.isPlaying = false
                    self.isPreparing = false
                    self.reportEndedIfNeeded()
                case .error(let message):
                    self.isPlaying = false
                    self.isPreparing = false
                    self.reportFailure(message: message)
                }
            }
            .store(in: &cancellables)
        engine.$playbackPhase
            .sink { [weak self] phase in
                guard let self, self.isOwner else { return }
                switch phase {
                case .loading, .rebuffering, .stalled, .seeking:
                    self.isPreparing = true
                    self.lastAppliedRate = nil
                    // 首帧后卡顿/重缓冲：连续预缓存让路降速，
                    // 不与正式播放抢带宽。
                    if self.firstFrameRecordedGeneration
                        == self.loadGeneration {
                        self.cachePlaybackStruggling = true
                        self.reportCachePlaybackHealth()
                        self.logStallDiagnostic(phase: String(describing: phase))
                    }
                case .playing:
                    self.cachePlaybackStruggling = false
                    self.reportCachePlaybackHealth()
                    self.isPlaying = true
                    self.isPreparing = false
                    self.noteForegroundRecoveryPlaying()
                    self.applyPlaybackRate()
                case .ended:
                    self.isPlaying = false
                    self.isPreparing = false
                    self.reportEndedIfNeeded()
                case .paused, .error:
                    self.cachePlaybackStruggling = false
                    self.reportCachePlaybackHealth()
                    // phase 侧暂停/结束也要清 isPlaying：只靠
                    // state 侧清，phase 已停而 state 未变时
                    // isPlaying 卡 true，灵动岛/锁屏一直显
                    // 在播放、暂停钮语义也跟着错。
                    self.isPlaying = false
                    self.isPreparing = false
                case .idle:
                    self.isPreparing = false
                }
            }
            .store(in: &cancellables)
        engine.clock.$currentTime
            .sink { [weak self] time in
                guard let self, self.isOwner, time.isFinite, time >= 0
                else { return }
                // 进度推进戳（迟到 error 宽限门）：0.25
                // 媒体秒步进刷新；回退（seek/换集）只重
                // 基线不盖戳，暂停期时钟移动不盖戳。
                if let baseline = self.progressAdvanceBaselinePosition {
                    if time < baseline - 1 {
                        self.progressAdvanceBaselinePosition = time
                    } else if time >= baseline + 0.25 {
                        self.progressAdvanceBaselinePosition = time
                        if self.wantsPlay {
                            self.lastProgressAdvanceAt = Date()
                        }
                    }
                } else {
                    self.progressAdvanceBaselinePosition = time
                }
                // 耗电: AE 时钟高频推送, @Published 逐 tick 驱动
                // chrome 整页重渲染。进度发布 0.2s 步进、进度
                // 回调 1s 节流(近尾/预载触发点不节流)。
                if abs(time - self.currentTimeSeconds) >= 0.5
                    || time < self.currentTimeSeconds {
                    self.currentTimeSeconds = time
                }
                self.updateLiveWindow()
                let nearEnd = self.durationSeconds > 0
                    && self.durationSeconds - time <= 200
                if nearEnd || self.lastProgressCallbackAt.map({
                    Date().timeIntervalSince($0) >= 1
                }) ?? true {
                    self.lastProgressCallbackAt = Date()
                    self.onProgressChanged?(
                        time, self.durationSeconds > 0 ? self.durationSeconds : nil)
                }
                // 播完兜底：AE 有时不发 ended 只停在尾帧，
                // 距尾 0.5s 内且曾播放即报结束切下一集。
                if self.durationSeconds > 10, self.wantsPlay,
                   time >= self.durationSeconds - 0.5 {
                    self.reportEndedIfNeeded()
                }
            }
            .store(in: &cancellables)
        engine.clock.$sourceTime
            .sink { [weak self] time in
                guard let self, self.isOwner, time.isFinite,
                      time >= 0 else { return }
                // 字幕时钟 0.1s 步进（cue 边界精度），
                // 回退（seek）立即发布清旧句。
                if abs(time - self.subtitleSourceTime) >= 0.1
                    || time < self.subtitleSourceTime {
                    self.subtitleSourceTime = time
                }
            }
            .store(in: &cancellables)
        engine.clock.$bufferedPosition
            .sink { [weak self] buffered in
                guard let self, self.isOwner else { return }
                let value: Double? = buffered > 0 ? buffered : nil
                if let value, let old = self.bufferedSeconds,
                   abs(value - old) < 1 {
                    // 1s 内变化不发布，防 10Hz 整页重渲染
                } else if value != self.bufferedSeconds {
                    self.bufferedSeconds = value
                }
                // 缓冲领先变化即时上报：不足让路、恢复全速，
                // 不等 5 秒轮询。
                self.updateLiveWindow()
                self.reportCachePlaybackHealth()
                self.refreshCachedFractions()
            }
            .store(in: &cancellables)
        engine.$duration
            .sink { [weak self] duration in
                guard let self, self.isOwner, duration.isFinite, duration > 0
                else { return }
                self.durationSeconds = duration
                // 接管时长后到：补立即重启（pending），
                // 不等轮询；否则时长后到且首帧已出
                // 立即启动全速预缓存。
                if self.pendingTakeoverPrefetchGeneration
                    == self.loadGeneration {
                    self.restartPrefetchAfterTakeoverNow()
                } else {
                    self.startCachePrefetch()
                }
            }
            .store(in: &cancellables)
        engine.$audioTracks
            .sink { [weak self] _ in
                guard let self, self.isOwner else { return }
                self.refreshTracksAndFacts()
            }
            .store(in: &cancellables)
        engine.$subtitleTracks
            .sink { [weak self] _ in
                guard let self, self.isOwner else { return }
                self.refreshTracksAndFacts()
            }
            .store(in: &cancellables)
        engine.$activeAudioTrackIndex
            .sink { [weak self] index in
                guard let self, self.isOwner else { return }
                self.selectedAudioTrackID = index
            }
            .store(in: &cancellables)
        engine.$activeSubtitleTrackIndex
            .sink { [weak self] index in
                guard let self, self.isOwner else { return }
                // 未手动开过却被引擎/容器默认自动选轨：
                // 立即清掉，默认关闭口径守住。
                if index != nil, !self.subtitleWanted {
                    self.engine?.clearSubtitle()
                    self.selectedSubtitleTrackID = nil
                    self.subtitleCues = []
                    self.subtitleAutoNote =
                        "自动选轨 容器默认选轨#\(index!)已被拦截清除"
                    self.subtitleSelectNote =
                        "选轨结果 容器默认#\(index!)已拦截"
                    self.updateSubtitleDiagnostic()
                    return
                }
                self.selectedSubtitleTrackID = index
                self.subtitleSelectNote = index.map {
                    "选轨结果 引擎active#\($0)"
                } ?? "选轨结果 无当前轨"
                self.updateSubtitleDiagnostic()
            }
            .store(in: &cancellables)
        engine.$subtitleCues
            .sink { [weak self] cues in
                guard let self, self.isOwner else { return }
                self.subtitleCues = cues
            }
            .store(in: &cancellables)
        // native rendition/字体附件迟到发布时刷新字幕诊断
        // 段（只写诊断字符串，不驱动 UI）。
        engine.$nativeSubtitleTracks
            .sink { [weak self] tracks in
                guard let self, self.isOwner else { return }
                self.nativeSubtitleTrackCount = tracks.count
                self.updateSubtitleDiagnostic()
            }
            .store(in: &cancellables)
        engine.$fontAttachments
            .sink { [weak self] attachments in
                guard let self, self.isOwner else { return }
                self.fontAttachmentCount = attachments.count
                self.updateSubtitleDiagnostic()
            }
            .store(in: &cancellables)
        engine.$sourceVideoWidth
            .combineLatest(engine.$sourceVideoHeight)
            .sink { [weak self] width, height in
                guard let self, self.isOwner else { return }
                if width > 0, height > 0 {
                    let size = CGSize(width: CGFloat(width),
                                      height: CGFloat(height))
                    if self.videoSize != size {
                        self.videoSize = size
                        self.notePostFirstFrameEvent("尺寸变化\(Int(size.width))x\(Int(size.height))")
                    }
                }
                self.refreshTracksAndFacts()
            }
            .store(in: &cancellables)
        engine.$videoFormat
            .sink { [weak self] _ in
                guard let self, self.isOwner else { return }
                self.refreshTracksAndFacts()
            }
            .store(in: &cancellables)
        engine.$videoRoute
            .sink { [weak self] route in
                guard let self, self.isOwner else { return }
                if route == .audio { self.isAudioOnly = true }
                else if self.engine?.sourceVideoWidth ?? 0 > 0 { self.isAudioOnly = false }
                // 同 route 重发不重建 PiP（重建换控制器
                // 是首帧后闪断嫌疑之一）；真切换记闪断窗。
                guard self.lastNotedVideoRoute != route.rawValue else { return }
                self.lastNotedVideoRoute = route.rawValue
                self.notePostFirstFrameEvent("route切换\(route.rawValue)")
                self.refreshTracksAndFacts()
                self.rebuildPictureInPictureController()
            }
            .store(in: &cancellables)
        #if os(iOS)
        engine.$softwarePiPSource
            .sink { [weak self] _ in
                guard let self, self.isOwner else { return }
                self.rebuildPictureInPictureController()
            }
            .store(in: &cancellables)
        #endif
        engine.diagnostics.$liveTelemetry
            .sink { [weak self] telemetry in
                guard let self, self.isOwner else { return }
                // 遥测高频推送：网速文案 1s 节流且值变才写，
                // 否则 @Published 逐 tick 驱动整页 chrome
                // 重渲染，起播期与首帧抢主线程。
                let now = Date()
                if self.lastNetSpeedUpdateAt.map({
                    now.timeIntervalSince($0) >= 1
                }) ?? true {
                    self.lastNetSpeedUpdateAt = now
                    // Rex 同口径：3 秒窗口上游实际到达
                    // 字节平均（含预缓存/预载，本地命中
                    // 不计），不显遥测瞬时尖峰。直连未
                    // 经代理时上游计数不动，回退遥测值
                    // 同样过窗口平滑（累计等效字节）。
                    let upstream = SparseMediaCache.shared
                        .upstreamReceivedBytesSnapshot()
                    let rate = self.netSpeedMeter.rate(
                        cumulativeBytes: upstream, at: now)
                    let text: String?
                    if let rate, rate > 0 {
                        text = NetSpeedFormat.display(
                            bytesPerSecond: rate)
                    } else if upstream == self.lastUpstreamBytes,
                              // 自家缓存代理不回退遥测：
                              // 遥测测引擎从本机代理收数据
                              // （命中缓存的回环交付可冲
                              // 100+MB/s），缓存条却不动，
                              // 与真实下载脱节（2026-12-19）。
                              // 此路径只显上游到达速率，
                              // 不动即0。spider 回环直连
                              // （9988）不是自家代理、无缓存
                              // 命中交付，遥测即上游速率，
                              // 须回退（旧版按 127 一刀切，
                              // 绕代理后网速恒 0B/s，
                              // 2026-12-20）。
                              !PrebufferCacheService.isOwnProxyURL(
                                self.currentURLString ?? ""),
                              let mbps = telemetry?
                                .networkThroughputMbps, mbps > 0 {
                        text = NetSpeedFormat.display(
                            bytesPerSecond: mbps * 1_000_000 / 8)
                    } else {
                        text = self.isPlaying ? "0B/s" : nil
                    }
                    self.lastUpstreamBytes = upstream
                    if let text, text != self.netSpeedText {
                        self.netSpeedText = text
                    }
                }
                self.refreshBadgeFacts(telemetry: telemetry)
            }
            .store(in: &cancellables)
        // 首帧信号撤黑幕/转圈：hasFirstFrameReadyForDisplay 为
        // 真即有画，不等 transport 完全滚动。
        engine.$hasFirstFrameReadyForDisplay
            .sink { [weak self] ready in
                guard let self, self.isOwner, ready else { return }
                if self.playbackError == nil { self.isPreparing = false }
                // 首帧已出画再重申一次设定倍速，兜 load 返回
                // 与内部起播时序交错时 setRate 被覆盖的窗口。
                if self.wantsPlay { self.applyPlaybackRate() }
                self.rebuildPictureInPictureController()
                self.recordFirstFrame()
            }
            .store(in: &cancellables)
        engine.liveSourceReset
            .sink { [weak self] in
                guard let self, self.isOwner, self.currentIsLive,
                      self.wantsPlay else { return }
                self.liveResetCount += 1
                if self.liveResetCount <= 3 {
                    self.reloadAt(0)
                } else {
                    self.reportFailure(message: "直播源多次重置，播放失败，请换台或重试")
                }
            }
            .store(in: &cancellables)
    }

    private func refreshTracksAndFacts() {
        guard let engine else { return }
        audioTracks = engine.audioTracks.map {
            PlayerTrackChoice(id: $0.id, name: Self.trackName($0))
        }
        selectedAudioTrackID = engine.activeAudioTrackIndex
        subtitleTracks = engine.subtitleTracks.map {
            PlayerTrackChoice(id: $0.id, name: Self.trackName($0))
        }
        if !subtitleTracks.isEmpty,
           subtitleTracksPublishedAt == nil {
            subtitleTracksPublishedAt = Date()
            notePostFirstFrameEvent("字幕轨发布\(subtitleTracks.count)条")
        }
        selectedSubtitleTrackID = subtitleWanted
            ? engine.activeSubtitleTrackIndex : nil
        // 偏好语言没匹配上（轨语言 und/轨名 Track 2 (ass)
        // 这类）时引擎不自动选，开着字幕却无当前轨：
        // 兜底选中文/ass/srt 优先、否则第一条。手动关
        // 会把按剧记忆写 false，wanted 变假不再兜底。
        if subtitleWanted, engine.activeSubtitleTrackIndex == nil,
           !subtitleTracks.isEmpty {
            let preferred = subtitleTracks.first {
                let name = $0.name.lowercased()
                return name.contains("简") || name.contains("中文")
                    || name.contains("chi") || name.contains("zh")
                    || name.contains("ass") || name.contains("srt")
            } ?? subtitleTracks[0]
            engine.selectSubtitleTrack(index: preferred.id)
            selectedSubtitleTrackID = preferred.id
            subtitleAutoNote = "自动选轨 偏好未匹配兜底选#\(preferred.id)"
            subtitleSelectNote =
                "选轨结果 兜底选#\(preferred.id) 引擎active"
                + "\(engine.activeSubtitleTrackIndex.map(String.init) ?? "无")"
        }
        // 视频宽未发布≠纯音频：HLS/极速音频轨先到、视频
        // 轨晚到时旧判定误进音频模式。只认引擎 route，
        // 或准备结束+时长已定仍无视频宽。
        if engine.sourceVideoWidth == 0, !engine.audioTracks.isEmpty,
           engine.videoRoute == .audio {
            isAudioOnly = true
        } else if engine.sourceVideoWidth > 0 {
            isAudioOnly = false
        }
        updateSubtitleDiagnostic()
        refreshBadgeFacts(telemetry: engine.liveTelemetry)
    }

    private static func trackName(_ track: TrackInfo) -> String {
        var parts: [String] = []
        let name = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { parts.append(name) }
        if !track.codec.isEmpty,
           !name.lowercased().contains(track.codec.lowercased()) {
            parts.append(track.codec.uppercased())
        }
        if track.isAtmos { parts.append("Atmos") }
        if track.channels > 0 {
            parts.append(BadgeRuntimeSources.channelsLabel(track.channels))
        }
        return parts.isEmpty ? "轨 \(track.id)" : parts.joined(separator: " · ")
    }

    private func refreshBadgeFacts(telemetry: LiveTelemetry?) {
        guard let engine else { return }
        // 徽章运行时事实首帧后再算：起播期 tracks/尺寸/格式/
        // 遥测每个 sink 都触发候选生成 + 徽章行重匹配 +
        // WKWebView 渲染，与首帧抢主线程/CPU。首帧前徽章行
        // 只用标题/地址候选；首帧后 2s 节流（码率/帧率抖动
        // 不值得逐 tick 重算，候选为空时不节流尽快补齐）。
        guard loadGeneration > 0,
              firstFrameRecordedGeneration == loadGeneration else {
            return
        }
        let now = Date()
        if let last = lastBadgeFactsRefreshAt,
           now.timeIntervalSince(last)
               < (badgeRuntimeSources.isEmpty ? 2 : 10) {
            return
        }
        lastBadgeFactsRefreshAt = now
        var facts = BadgeRuntimeFacts()
        facts.width = Int(engine.sourceVideoWidth)
        facts.height = Int(engine.sourceVideoHeight)
        switch engine.videoFormat {
        case .dolbyVision: facts.dynamicRangeRaw = "Dolby Vision"
        case .hdr10: facts.dynamicRangeRaw = "HDR10"
        case .hdr10Plus: facts.dynamicRangeRaw = "HDR10+"
        case .hlg: facts.dynamicRangeRaw = "HLG"
        // SDR 是 AE 明示的真实档位，徽章包有 SDR 枚；
        // 旧版留空恒少一枚。
        case .sdr: facts.dynamicRangeRaw = "SDR"
        }
        if let mbps = telemetry?.instantBitrateMbps
            ?? telemetry?.averageBitrateMbps, mbps > 0, mbps.isFinite {
            facts.videoBitrate = Int(min(mbps, 10_000) * 1_000_000)
        }
        if let fps = telemetry?.observedFps, fps > 0 {
            facts.frameRate = fps
        }
        let activeAudio = engine.audioTracks.first {
            $0.id == engine.activeAudioTrackIndex
        } ?? engine.audioTracks.first
        if let audio = activeAudio {
            facts.audioCodecRaw = [audio.codec, audio.profile ?? "",
                                   audio.name,
                                   audio.isAtmos ? "Atmos" : ""]
                .filter { !$0.isEmpty }.joined(separator: " ")
            facts.channels = audio.channels
            facts.sampleRate = audio.sampleRate
            facts.audioBitrate = Int(min(max(audio.bitrate, 0), 100_000_000))
        }
        // 文件头探针：每地址探一次（预拉片头/回环 Range），
        // 补编码/位深/帧率/容器；探到后重算候选。
        if let urlString = currentURLString, badgeProbeURL != urlString {
            badgeProbeURL = urlString
            badgeProbe = nil
            let headers = currentHeaders
            Task { [weak self] in
                let probed = await BadgeMediaProbe.probe(
                    urlString: urlString, headers: headers)
                guard let self, self.badgeProbeURL == urlString,
                      let probed else { return }
                self.badgeProbe = probed
                self.lastBadgeFactsRefreshAt = nil
                self.refreshBadgeFacts(
                    telemetry: self.engine?.liveTelemetry)
            }
        }
        if let probed = badgeProbe?.facts {
            if facts.videoCodecRaw.isEmpty {
                facts.videoCodecRaw = probed.videoCodecRaw
            }
            if facts.bitDepth <= 0 { facts.bitDepth = probed.bitDepth }
            if facts.frameRate <= 0 { facts.frameRate = probed.frameRate }
            if facts.containerMime.isEmpty {
                facts.containerMime = probed.containerMime
            }
            if facts.width <= 0 { facts.width = probed.width }
            if facts.height <= 0 { facts.height = probed.height }
            if facts.channels <= 0 { facts.channels = probed.channels }
            if facts.sampleRate <= 0 {
                facts.sampleRate = probed.sampleRate
            }
            // 探针动态范围（PQ/HLG/DV）优先于 AE 泛称 SDR。
            if !probed.dynamicRangeRaw.isEmpty {
                facts.dynamicRangeRaw = probed.dynamicRangeRaw
            }
        }
        var sources = BadgeRuntimeSources.candidates(
            facts: facts, urlString: currentURLString ?? "")
        for extra in badgeProbe?.extraCandidates ?? []
        where !sources.contains(extra) {
            sources.append(extra)
        }
        // 对照 YMBox 完整多枚：字幕轨语言（简中/繁中/英字）与
        // 全部音轨名（国语/粤语/Atmos）也是候选，只靠标题命中
        // 不了语言类徽章。
        for track in engine.subtitleTracks {
            let name = track.name.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !sources.contains(name) { sources.append(name) }
        }
        for track in engine.audioTracks {
            let name = track.name.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !sources.contains(name) { sources.append(name) }
            // 全部音轨编码（非当前轨的 DTS/Atmos 类也成候选）。
            let label = BadgeRuntimeSources.audioCodecLabel(
                [track.codec, track.profile ?? "",
                 track.isAtmos ? "Atmos" : ""]
                    .filter { !$0.isEmpty }.joined(separator: " "))
            if !label.isEmpty, !sources.contains(label) {
                sources.append(label)
            }
            if track.channels > 0 {
                let channels = BadgeRuntimeSources.channelsLabel(
                    track.channels)
                if !channels.isEmpty, !sources.contains(channels) {
                    sources.append(channels)
                }
            }
        }
        if sources != badgeRuntimeSources {
            badgeRuntimeSources = sources
        }
    }

    /// 起播分段计时进诊断：解析/净化代理段由详情页写入
    /// startupTimingNote，探活耗时在解析诊断里，这里补
    /// load 调用→load 返回→首帧，真机可定位慢在哪一段。
    private func notePostFirstFrameEvent(_ event: String) {
        guard let firstFrameAt else { return }
        let ms = Int(Date().timeIntervalSince(firstFrameAt) * 1000)
        guard ms >= 0, ms <= 10_000 else { return }
        CrashLogStore.breadcrumb(
            "首帧后闪断窗 +\(ms)ms \(event) gen=\(loadGeneration) 路径\(switchPath) 进度\(Self.safeSeconds(currentTimeSeconds))s route=\(engine.map { $0.videoRoute.rawValue } ?? "无") 尺寸\(Int(videoSize.width))x\(Int(videoSize.height)) surfaceRev=\(surfaceRevision)")
    }

    private func recordFirstFrame(
        seedProgressAdvance: Bool = true
    ) {
        guard let loadStartedAt,
              firstFrameRecordedGeneration != loadGeneration else { return }
        firstFrameRecordedGeneration = loadGeneration
        firstFrameAt = Date()
        firstFrameURLString = currentURLString
        // 首帧种子推进戳：首帧后 0.25 媒体秒内迟到
        // error 也能进宽限观察（吞与否看观察期持续
        // 推进，不凭种子放行）。看门狗迟到补记不种子，
        // 防无进展起播被误认推进中。
        if seedProgressAdvance, wantsPlay {
            progressAdvanceBaselinePosition = currentTimeSeconds
            lastProgressAdvanceAt = Date()
        }
        let now = Date()
        CrashLogStore.breadcrumb(
            "首帧 \(Self.breadcrumbEpisodeText) gen=\(loadGeneration) 路径\(switchPath) 播放点\(Self.safeSeconds(currentTimeSeconds))s 缓冲到\(engine.map { Self.safeSeconds($0.clock.bufferedPosition) } ?? 0)s load后\(Int(now.timeIntervalSince(loadStartedAt) * 1000))ms")
        let elapsedMs = Int(now.timeIntervalSince(loadStartedAt) * 1000)
        let loadMs = loadReturnedAt.map {
            Int($0.timeIntervalSince(loadStartedAt) * 1000)
        }
        let afterLoadMs = loadReturnedAt.map {
            Int(now.timeIntervalSince($0) * 1000)
        }
        let urlString = currentURLString ?? ""
        AppDiagnosticStore.shared.playbackSection = """
        地址 \(AppDiagnosticStore.maskedURL(urlString))
        起播 \(startupProfileNote) · progressiveSegmentDelivery=开 · forwardBufferSegments=6
        分段 \(AppDiagnosticStore.shared.startupTimingNote.isEmpty ? "解析段未记录（直连/下载/直播）" : AppDiagnosticStore.shared.startupTimingNote) · load调用→load返回 \(loadMs.map { "\($0)ms" } ?? "首帧先于load返回") · load返回→首帧 \(afterLoadMs.map { "\($0)ms" } ?? "—") · load→首帧 \(elapsedMs)ms
        AetherEngine \(AetherEngine.version) · videoRoute=\(engine.map { "\($0.videoRoute.rawValue)" } ?? "无") · videoFormat=\(engine.map { "\($0.videoFormat)" } ?? "无") · 尺寸 \(Int(videoSize.width))x\(Int(videoSize.height))
        \(nativeFallbackNote.isEmpty ? "原生HLS回退 未触发" : nativeFallbackNote + " · 回退后首帧成功")
        """
        // 首帧已出，补算被起播期推迟的徽章运行时事实。
        refreshBadgeFacts(telemetry: engine?.liveTelemetry)
        #if os(iOS)
        // 首帧出画即进场横屏落定，解除方向拦截。
        PlayerOrientation.markEntrySettled()
        #endif
        // 首帧后立即全速连续预缓存（用户 2026-12-15：
        // 网速拉满、缓存完即停更省电；缓冲不足自动
        // 让路降速）。时长未到时由 duration sink 补启动。
        // 接管 pending 时走立即重启口径清守卫。
        if pendingTakeoverPrefetchGeneration == loadGeneration {
            restartPrefetchAfterTakeoverNow()
        } else {
            startCachePrefetch()
        }
    }

    /// 失败入口：先记入口面包屑判层，再分流。首帧
    /// 已出（记录代次或引擎首帧）且进度最近 3 秒内
    /// 真推进过、用户意图播放、非直播的迟到 error
    /// 进宽限观察，不立即上报宿主（宿主同址重试
    /// stop+重建 surface 原进度续播即首播闪黑）；
    /// 其余（首帧未到/进度早冻结/直播/暂停）原失败
    /// 链不变。宽限中重复 error 只计数，不重起观察、
    /// 不刷面包屑；已上报过的失败重复进入静默忽略。
    private func reportFailure(message: String) {
        if lateErrorGraceTask != nil,
           lateErrorGraceGeneration == loadGeneration {
            lateErrorGraceSuppressedCount += 1
            return
        }
        guard !didReportFailure else { return }
        // 新失败集 supersede 吞后复查，判定以本次为准。
        lateErrorRecheckTask?.cancel()
        lateErrorRecheckTask = nil
        lateErrorRecheckGeneration = -1
        let generation = loadGeneration
        let firstFrameRecorded =
            firstFrameRecordedGeneration == generation
        let engineFirstFrame =
            engine?.hasFirstFrameReadyForDisplay ?? false
        let advanceAge = lastProgressAdvanceAt.map {
            Date().timeIntervalSince($0)
        }
        let graceEligible = !currentIsLive && wantsPlay
            && (firstFrameRecorded || engineFirstFrame)
            && (advanceAge.map { $0 <= 3 } ?? false)
        let buffered = engine?.clock.bufferedPosition ?? 0
        let lead = buffered.isFinite
            ? buffered - currentTimeSeconds : 0
        let kind = engine?.errorInfo.map { "\($0.kind)" } ?? "无"
        CrashLogStore.breadcrumb(
            "reportFailure入口 \(Self.breadcrumbEpisodeText) gen=\(generation) 首帧已记\(firstFrameRecorded) 引擎首帧\(engineFirstFrame) isPlaying\(isPlaying) wantsPlay\(wantsPlay) state=\(engine.map { "\($0.state)" } ?? "无") phase=\(engine.map { "\($0.playbackPhase)" } ?? "无") 进度\(Self.safeSeconds(currentTimeSeconds))s 缓冲到\(Self.safeSeconds(buffered))s 领先\(Int(min(max(lead, -86_400), 86_400)))s load后\(loadStartedAt.map { "\(Int(Date().timeIntervalSince($0) * 1000))ms" } ?? "未知") 路径\(switchPath) 最近推进\(advanceAge.map { "\(Int($0 * 1000))ms前" } ?? "无") kind=\(kind) 判定\(graceEligible ? "迟到error宽限观察" : "原失败链") message[\(String(message.prefix(120)))]")
        if graceEligible {
            beginLateErrorGrace(
                message: message, generation: generation)
            return
        }
        reportFailureNow(message: message)
    }

    /// 宽限观察：0.5 秒轮询至多 4 秒，期间不拆
    /// surface、不写 playbackError、不上报宿主。
    /// 吞判定：观察满 2 秒且（时钟持续推进≥1.5 媒体
    /// 秒且最近推进新鲜，或 phase/state 回 playing
    /// 且已推进≥0.5 秒）；到期 phase/state playing
    /// 或持续推进同样吞。判死：满 2.5 秒进度基本没
    /// 动（<0.25 秒）且领先耗尽或 phase 持续 error
    /// 提前进失败链；到期未达吞判定进失败链。真中途
    /// 死亡只是延迟至多 4 秒重试，不被无条件忽略。
    private func beginLateErrorGrace(
        message: String, generation: Int
    ) {
        lateErrorGraceGeneration = generation
        lateErrorGraceStartedAt = Date()
        let clock = engine?.clock.currentTime ?? currentTimeSeconds
        lateErrorGraceBaselinePosition = clock.isFinite
            ? clock : currentTimeSeconds
        lateErrorGraceSuppressedCount = 0
        lateErrorGraceTask?.cancel()
        lateErrorGraceTask = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled,
                      self.loadGeneration == generation,
                      self.lateErrorGraceGeneration == generation,
                      self.isOwner else { return }
                guard self.wantsPlay else {
                    self.cancelLateErrorGrace(reason: "用户暂停")
                    return
                }
                let startedAt = self.lateErrorGraceStartedAt ?? Date()
                let elapsed = Date().timeIntervalSince(startedAt)
                let clock = self.engine?.clock.currentTime
                    ?? self.currentTimeSeconds
                let advanced = clock.isFinite
                    ? clock - self.lateErrorGraceBaselinePosition : 0
                let phasePlaying = self.engine.map { engine in
                    if case .playing = engine.playbackPhase {
                        return true
                    }
                    return false
                } ?? false
                let statePlaying = self.engine.map { engine in
                    if case .playing = engine.state { return true }
                    return false
                } ?? false
                let phaseError = self.engine.map { engine in
                    if case .error = engine.playbackPhase {
                        return true
                    }
                    return false
                } ?? false
                let buffered = self.engine?.clock.bufferedPosition ?? 0
                let lead = buffered.isFinite && clock.isFinite
                    ? buffered - clock : 0
                let lastAdvanceAge = self.lastProgressAdvanceAt.map {
                    Date().timeIntervalSince($0)
                } ?? .infinity
                let sustainedAdvance = advanced >= 1.5
                    && lastAdvanceAge <= 1.0
                if elapsed >= 2,
                   sustainedAdvance
                    || ((phasePlaying || statePlaying)
                        && advanced >= 0.5) {
                    self.finishLateErrorGrace(
                        swallowed: true, message: message,
                        generation: generation, advanced: advanced)
                    return
                }
                if elapsed >= 2.5, advanced < 0.25,
                   lead <= 0.5 || phaseError {
                    self.finishLateErrorGrace(
                        swallowed: false, message: message,
                        generation: generation, advanced: advanced)
                    return
                }
                if elapsed >= 4 {
                    self.finishLateErrorGrace(
                        swallowed: phasePlaying || statePlaying
                            || sustainedAdvance,
                        message: message,
                        generation: generation, advanced: advanced)
                    return
                }
            }
        }
    }

    /// 宽限收尾：吞则清 playbackError/恢复播放态，
    /// surface 原样保留；判死则带观察证据进原失败链
    /// （native/证书回退与宿主上报口径不变）。
    private func finishLateErrorGrace(
        swallowed: Bool, message: String,
        generation: Int, advanced: Double
    ) {
        let suppressed = lateErrorGraceSuppressedCount
        let buffered = engine?.clock.bufferedPosition ?? 0
        let lead = buffered.isFinite
            ? buffered - currentTimeSeconds : 0
        let evidence = "gen=\(generation) 观察推进\(String(format: "%.1f", advanced))s 进度\(Self.safeSeconds(currentTimeSeconds))s 领先\(Int(min(max(lead, -86_400), 86_400)))s state=\(engine.map { "\($0.state)" } ?? "无") phase=\(engine.map { "\($0.playbackPhase)" } ?? "无") 最近推进\(lastProgressAdvanceAt.map { "\(Int(Date().timeIntervalSince($0) * 1000))ms前" } ?? "无") 抑制重复\(suppressed)"
        clearLateErrorGraceState()
        if swallowed {
            playbackError = nil
            isPreparing = false
            isPlaying = true
            cachePlaybackStruggling = false
            reportCachePlaybackHealth()
            CrashLogStore.breadcrumb(
                "迟到error宽限吞掉 \(Self.breadcrumbEpisodeText) \(evidence) surface未拆")
            scheduleLateErrorRecheck(
                message: message, generation: generation)
        } else {
            CrashLogStore.breadcrumb(
                "迟到error宽限到期进失败链 \(Self.breadcrumbEpisodeText) \(evidence)")
            reportFailureNow(message: message)
        }
    }

    /// 吞后 8 秒一次性复查（见字段注释）：仍推进或
    /// phase/state playing 放行；冻结且未回 playing
    /// 带原 message 进失败链延迟重试。暂停/切集/新
    /// 代次由 cancelLateErrorGrace 一并取消，seek
    /// 重基线，代次/owner/wantsPlay 守卫防串扰。
    private func scheduleLateErrorRecheck(
        message: String, generation: Int
    ) {
        lateErrorRecheckTask?.cancel()
        lateErrorRecheckGeneration = generation
        let clock = engine?.clock.currentTime ?? currentTimeSeconds
        lateErrorRecheckBaselinePosition = clock.isFinite
            ? clock : currentTimeSeconds
        lateErrorRecheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !Task.isCancelled,
                  self.loadGeneration == generation,
                  self.lateErrorRecheckGeneration == generation,
                  self.isOwner, self.wantsPlay,
                  !self.didReportFailure else { return }
            self.lateErrorRecheckTask = nil
            self.lateErrorRecheckGeneration = -1
            let clock = self.engine?.clock.currentTime
                ?? self.currentTimeSeconds
            let advanced = clock.isFinite
                ? clock - self.lateErrorRecheckBaselinePosition : 0
            let phasePlaying = self.engine.map { engine in
                if case .playing = engine.playbackPhase {
                    return true
                }
                return false
            } ?? false
            let statePlaying = self.engine.map { engine in
                if case .playing = engine.state { return true }
                return false
            } ?? false
            let lastAdvanceAge = self.lastProgressAdvanceAt.map {
                Date().timeIntervalSince($0)
            } ?? .infinity
            let alive = phasePlaying || statePlaying
                || (advanced >= 1 && lastAdvanceAge <= 2.5)
            let buffered = self.engine?.clock.bufferedPosition ?? 0
            let lead = buffered.isFinite
                ? buffered - self.currentTimeSeconds : 0
            CrashLogStore.breadcrumb(
                "迟到error宽限吞后复查 \(Self.breadcrumbEpisodeText) gen=\(generation) 复查推进\(String(format: "%.1f", advanced))s 进度\(Self.safeSeconds(self.currentTimeSeconds))s 领先\(Int(min(max(lead, -86_400), 86_400)))s state=\(self.engine.map { "\($0.state)" } ?? "无") phase=\(self.engine.map { "\($0.playbackPhase)" } ?? "无") 最近推进\(self.lastProgressAdvanceAt.map { "\(Int(Date().timeIntervalSince($0) * 1000))ms前" } ?? "无") 判定\(alive ? "放行" : "判死进失败链")")
            if !alive {
                self.reportFailureNow(message: message)
            }
        }
    }

    private func clearLateErrorGraceState() {
        lateErrorGraceTask = nil
        lateErrorGraceGeneration = -1
        lateErrorGraceStartedAt = nil
        lateErrorGraceSuppressedCount = 0
    }

    /// 取消宽限观察（新代次/切集/暂停/退出）：只在
    /// 确有观察在途时记面包屑，防各切换点刷屏。
    private func cancelLateErrorGrace(reason: String) {
        // 吞后复查一并取消（静默，复查本身低量）；
        // 面包屑只在确有宽限观察在途时记。
        lateErrorRecheckTask?.cancel()
        lateErrorRecheckTask = nil
        lateErrorRecheckGeneration = -1
        guard lateErrorGraceTask != nil else { return }
        CrashLogStore.breadcrumb(
            "迟到error宽限取消 \(Self.breadcrumbEpisodeText) gen=\(lateErrorGraceGeneration) 原因\(reason) 抑制重复\(lateErrorGraceSuppressedCount)")
        lateErrorGraceTask?.cancel()
        clearLateErrorGraceState()
    }

    private func reportFailureNow(message: String) {
        guard !didReportFailure else { return }
        // nativeRemoteHLS（remoteBypass）首帧前失败自动回退
        // 摄取/demux 重试一次：真机采集 m3u8 nativeItemFailed
        // 2335ms 首帧未到，ingest 回退默认开并未接住。采集
        // 地址可重试；一次性网盘直链不走 native，不在此列。
        if currentNativeRemoteHLS, !didNativeFallback, !currentIsLive,
           firstFrameRecordedGeneration != loadGeneration,
           let urlString = currentURLString,
           let url = URL(string: urlString) {
            didNativeFallback = true
            let kind = engine?.errorInfo.map { "\($0.kind)" } ?? "无"
            let route = engine.map { "\($0.videoRoute.rawValue)" } ?? "无"
            let elapsedMs = loadStartedAt.map {
                Int(Date().timeIntervalSince($0) * 1000)
            } ?? -1
            nativeFallbackNote = "原生HLS回退 已触发"
                + "（kind=\(kind) route=\(route) 首帧未到 \(elapsedMs)ms）"
            AppDiagnosticStore.shared.playbackSection = """
            地址 \(AppDiagnosticStore.maskedURL(urlString))
            \(nativeFallbackNote)，摄取/demux 路径重试中
            起播 \(startupProfileNote)
            """
            isPreparing = true
            playbackError = nil
            startLoad(url: url,
                      startPosition: max(currentTimeSeconds,
                                         currentStartPosition),
                      forceIngest: true)
            return
        }
        // 证书拒绝（音乐源 sourceCertificateRejected 等）：
        // AE 直连校验证书失败，改本地代理转发重试一次，
        // 代理侧接受上游证书（用户自配源），引擎只连 127.0.0.1。
        let certKind = engine?.errorInfo.map { "\($0.kind)" } ?? ""
        if !didCertProxyFallback, !currentIsLive,
           certKind.lowercased().contains("certificate"),
           let urlString = currentURLString,
           urlString.lowercased().hasPrefix("https://"),
           !urlString.contains("127.0.0.1") {
            didCertProxyFallback = true
            isPreparing = true
            playbackError = nil
            let headers = currentHeaders
            let position = max(currentTimeSeconds, currentStartPosition)
            Task { @MainActor [weak self] in
                // 真统一：预缓冲开时证书兜底也带缓存键走
                // 稀疏落盘（身份用地址本身，播放层无集键），
                // 不再纯转发绕过缓存；关时保持纯转发。
                let proxied = await PrebufferCacheService.shared
                    .proxiedDirectURL(
                        for: urlString, headers: headers,
                        cacheIdentity: AppSettings.prebufferToFile
                            ? urlString : nil)
                guard let self, self.isOwner else { return }
                if let proxied, let url = URL(string: proxied) {
                    self.currentURLString = proxied
                    AppDiagnosticStore.shared.playbackSection =
                        "证书拒绝已转本地代理转发重试 · kind=\(certKind)"
                    self.startLoad(url: url, startPosition: position)
                } else {
                    self.didReportFailure = false
                    self.reportFailure(message: message + "（本地代理转发不可用）")
                }
            }
            return
        }
        didReportFailure = true
        isPlaying = false
        isPreparing = false
        clearSwitchCover(reason: "播放失败撤盖层露错误态")
        let urlString = currentURLString ?? ""
        let stage = urlString.contains("127.0.0.1")
            && urlString.contains("/direct")
            ? "本地直链代理"
            : (urlString.contains("127.0.0.1")
            ? "预缓冲代理"
            : (urlString.contains("://localhost") ? "引擎代理"
               : (urlString.hasPrefix("file://") ? "本地/净化" : "直连")))
        let headerKeys = currentHeaders.keys.map { $0.lowercased() }
        let headerNote = "UA\(headerKeys.contains("user-agent") ? "有" : "无")"
            + "/UA类=\(PrebufferCacheService.userAgentKindNote(Self.effectiveHeaders(currentHeaders, url: URL(string: urlString))))"
            + "/Ref\(headerKeys.contains("referer") ? "有" : "无")"
            + "/Cookie\(headerKeys.contains("cookie") ? "有" : "无")"
            + "/头数\(currentHeaders.count)"
        let kind = engine?.errorInfo.map { "\($0.kind)" } ?? "无"
        let route = engine.map { "\($0.videoRoute.rawValue)" } ?? "无"
        playbackError = message
            + "\n[\(stage) · \(AppDiagnosticStore.maskedURL(urlString))"
            + " · \(headerNote) · AE kind=\(kind) route=\(route)]"
        AppDiagnosticStore.shared.playbackSection = """
        地址 \(AppDiagnosticStore.maskedURL(urlString))
        阶段 \(stage) · 头 \(headerNote) · 键 \(currentHeaders.keys.sorted().joined(separator: ","))
        AetherEngine \(AetherEngine.version) · state=\(engine.map { "\($0.state)" } ?? "无") · errorInfo.kind=\(kind) · videoRoute=\(route) · videoFormat=\(engine.map { "\($0.videoFormat)" } ?? "无")
        尺寸 \(Int(videoSize.width))x\(Int(videoSize.height)) · 音轨 \(audioTracks.count) · 字幕轨 \(subtitleTracks.count) · 倍速 \(playbackRate)x · prebuffer=\(AppSettings.prebufferToFile)
        起播 \(startupProfileNote) · progressiveSegmentDelivery=开 · forwardBufferSegments=\(AppSettings.prebufferToFile ? "预缓冲" : "6") · 首帧未到（load 后 \(loadStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1)ms 失败）
        分段 \(AppDiagnosticStore.shared.startupTimingNote.isEmpty ? "解析段未记录（直连/下载/直播）" : AppDiagnosticStore.shared.startupTimingNote) · load返回 \(loadReturnedAt == nil ? "未返回" : "已返回")
        \(nativeFallbackNote.isEmpty ? "原生HLS回退 未触发（非native路径或已出首帧）" : nativeFallbackNote + " · 回退后仍失败")
        单发直连（原生HLS回退外无重试梯队/看门狗，防重复消费一次性地址）
        """
        onPlaybackFailed?()
    }
}

#else

@MainActor
final class AetherPlayerSessionController: ObservableObject {
    static let supportedPlaybackRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    static let maxRate: Float = 2.0
    @Published var isPlaying = false
    @Published var isPreparing = false
    @Published var currentTimeSeconds: Double = 0
    @Published var durationSeconds: Double = 0
    @Published var bufferedSeconds: Double?
    @Published var cachedFractions: [ClosedRange<Double>] = []
    @Published var playbackRate: Float = 1.0
    var effectivePlaybackRate: Float { playbackRate }
    @Published var playbackError: String? = "当前构建不含 AetherEngine 内核"
    @Published var audioTracks: [PlayerTrackChoice] = []
    @Published var selectedAudioTrackID: Int?
    @Published var subtitleTracks: [PlayerTrackChoice] = []
    @Published var selectedSubtitleTrackID: Int?
    @Published var isAudioOnly = false
    @Published private(set) var firstFrameURLString: String?
    @Published var videoSize: CGSize = .zero
    @Published var netSpeedText = "0B/s"
    @Published var badgeRuntimeSources: [String] = []
    @Published private(set) var liveWindowStartSeconds: Double = 0
    @Published private(set) var liveEdgeSeconds: Double = 0
    static let liveDvrWindowSeconds: Double = 1800
    @Published private(set) var surfaceRevision = 0
    @Published private(set) var pictureInPictureAvailable = false
    var isActuallyPlaying: Bool { false }

    func play(url: URL, startPosition: Double, headers: [String: String] = [:],
              sourceSubtitles: [SourceSubtitle] = [], isLive: Bool = false,
              onProgressChanged: ((Double, Double?) -> Void)?,
              onPlaybackEnded: (() -> Bool)?,
              onPlaybackFailed: (() -> Void)?) {
        onPlaybackFailed?()
    }
    func stop() {}
    func refreshSurface(resyncAfterBackground: Bool = false) {
        surfaceRevision += 1
    }
    func noteBackgrounded() {}
    func resumePlaybackOnForeground() {}
    func startPictureInPictureForBackground() {}
    func togglePlayback() {}
    func seek(to seconds: Double) {}
    func seek(by offset: Double) {}
    func liveSeek(to seconds: Double) {}
    func jumpToLiveEdge() {}
    func setPlaybackRate(_ rate: Float) { playbackRate = rate }
    func setRateTransient(_ rate: Float) {}
    func restorePlaybackRate() {}
    func selectAudioTrack(id: Int) {}
    var subtitleShowKey = ""
    func selectSubtitleTrack(id: Int?) {}
    func scrubPreviewImage(seconds: Double) async -> PlatformImage? { nil }
    static func preloadStandby(url: URL, headers: [String: String],
                               subtitles: [SourceSubtitle],
                               source: String,
                               startPosition: Double = 0,
                               showKeys: [String] = [],
                               identityURLString: String? = nil,
                               fallbackURLString: String? = nil) {}
    static func standbyReady(for urlString: String) -> Bool { false }
    static func standbyInFlight(for urlString: String) -> Bool { false }
    static func standbyFailed(for urlString: String) -> Bool { false }
    static func standbyDirectFallback(
        for urlString: String) -> Bool { false }
    static func cancelStandby(reason: String) {}
    static func releaseStandby() {}
    @discardableResult
    static func prewarmNextEpisode(
        url: URL, headers: [String: String],
        source: String) async -> Bool { false }
    static func isPrewarmedNextEpisode(
        urlString: String) -> Bool { false }
    static func notePreloadHit(urlString: String) {}
    static var standbyDiagnosticLine: String { "备机 无AetherEngine" }
    func applyPlayScale(_ mode: PlayScaleMode) {}
    func togglePictureInPicture() {}
}

#endif

#if os(iOS) && canImport(AetherEngine)
/// PiP delegate：willStart 置 engine.pictureInPictureActive
/// 保后台管线/软件路线合成字幕，didStop/failed 清除
/// （AE 宿主契约，failed 也必须清否则软件层卡 PiP 形态）。
private final class AetherPiPDelegate: NSObject,
    AVPictureInPictureControllerDelegate {
    private weak var engine: AetherEngine?
    init(engine: AetherEngine) { self.engine = engine }
    func pictureInPictureControllerWillStartPictureInPicture(
        _ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            engine?.pictureInPictureActive = true
            AppDiagnosticStore.shared.appendPiPNote("willStart")
        }
    }
    func pictureInPictureControllerDidStartPictureInPicture(
        _ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            AppDiagnosticStore.shared.appendPiPNote("didStart 窗已开")
        }
    }
    func pictureInPictureControllerWillStopPictureInPicture(
        _ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            AppDiagnosticStore.shared.appendPiPNote("willStop")
        }
    }
    func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            engine?.pictureInPictureActive = false
            AppDiagnosticStore.shared.appendPiPNote("didStop")
        }
    }
    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated {
            engine?.pictureInPictureActive = false
            let ns = error as NSError
            AppDiagnosticStore.shared.appendPiPNote(
                "failedToStart \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        }
    }
    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
        completionHandler: @escaping (Bool) -> Void) {
        // 播放页是详情页 overlay 常驻、从未被 dismiss，
        // 回 app 即在前，直接报还原成功。
        MainActor.assumeIsolated {
            AppDiagnosticStore.shared.appendPiPNote("restoreUserInterface")
        }
        completionHandler(true)
    }
}
#endif

// MARK: - 字幕自绘 overlay（AE subtitleCues 宿主自绘）

#if canImport(AetherEngine)
private struct AetherSubtitleOverlay: View {
    let cues: [SubtitleCue]
    /// source PTS 时钟（cue 原始时间轴）。
    var sourceTime: Double = 0
    var secondaryText: String? = nil
    @AppStorage(HawkConfig.SUBTITLE_SIZE) private var subtitleSize = 17.0
    @AppStorage(HawkConfig.SUBTITLE_BOTTOM)
    private var subtitleBottom = 72.0
    @AppStorage(HawkConfig.SUBTITLE_BG) private var subtitleBG = 0.35
    /// 主字幕偏移（秒，+ 提前显示）：过滤口径
    /// start<=sourceTime+偏移<end。
    @AppStorage(HawkConfig.SUBTITLE_MAIN_DELAY)
    private var mainDelay = 0.0

    var body: some View {
        VStack(spacing: 4) {
            Spacer()
            // 按时间过滤多行堆叠（双说话人同刻两条）；
            // seek/片头/接管靠 sourceTime 跳变即时换句，
            // 无状态残留。
            ForEach(
                AetherPlayerSessionController.activeSubtitleCues(
                    cues, sourceTime: sourceTime, offset: mainDelay),
                id: \.id) { cue in
                cueView(cue)
            }
            if let secondaryText, !secondaryText.isEmpty {
                Text(secondaryText)
                    .font(.system(size: max(subtitleSize - 3, 12),
                                  weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.9),
                            radius: 2, x: 0, y: 1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(subtitleBG),
                                in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, subtitleBottom)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func cueView(_ cue: SubtitleCue) -> some View {
        switch cue.body {
        case .text, .richText:
            if let text = cue.text, !text.isEmpty {
                Text(text)
                    .font(.system(size: subtitleSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.9), radius: 2, x: 0, y: 1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(subtitleBG),
                                in: RoundedRectangle(cornerRadius: 6))
            }
        case .image(let image):
            #if os(iOS)
            Image(uiImage: UIImage(cgImage: image.cgImage))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 720, maxHeight: 160)
            #else
            Image(nsImage: NSImage(
                cgImage: image.cgImage,
                size: NSSize(width: image.cgImage.width,
                             height: image.cgImage.height)))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 720, maxHeight: 160)
            #endif
        }
    }
}
#endif

/// AetherEngine 点播/直播视图：共享 Chrome/手势/弹幕/音频模式
/// 与旧 KS 形态一致，只换解码内核。
struct AetherPlayerContentView: View {
    let urlString: String
    var headers: [String: String] = [:]
    var sourceSubtitles: [SourceSubtitle] = []
    var startPosition: Double = 0
    var isLive: Bool = false
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Bool)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    var sharedController: AetherPlayerSessionController? = nil
    var chromeContext: PlayerChromeContext? = nil
    var danmakuTitle: String = ""
    var danmakuEpisode: String = ""
    /// 弹幕 TMDB 校正标题与季/集映射（空/0 = 无 TMDB 匹配）。
    var danmakuCorrectedTitle: String = ""
    var danmakuSeason: Int = 0
    var danmakuEpisodeNumber: Int = 0
    var danmakuSiteEnabled: Bool = true
    /// TheOtherDB 会话（服务器预览优先，本地抽帧兜底）。
    var theOtherDB: TheOtherDBSession? = nil
    /// 本集有效片头/片尾秒数（手动优先/社区补位，
    /// 起播前同步进控制器供钳制/锚点范围）。
    var passedEffectiveIntroSeconds: Double = 0
    var passedEffectiveOutroSeconds: Double = 0
    var audioMode: Binding<Bool>? = nil
    var audioInfo: AudioModeInfo? = nil
    var onShowAudioMode: (() -> Void)? = nil
    var onPlaybackFailed: (() -> Void)? = nil
    /// 网速文案回调（直播显示网速用，AE 遥测口径）。
    var onNetSpeedChanged: ((String) -> Void)? = nil
    var onSwitchEngine: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var interactive: Bool = true

    @StateObject private var ownedController = AetherPlayerSessionController()
    @StateObject private var chrome = PlayerChromeState()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(HawkConfig.DANMAKU_ON) private var danmakuOn = true
    @AppStorage(HawkConfig.SEEK_PREVIEW_THUMBNAIL)
    private var seekPreviewThumbnail = true
    @StateObject private var danmakuLoader = DanmakuLoader()
    @State private var playScaleRaw = 0
    @State private var playAspectRatioRaw = 0
    @State private var scrubPreviewSeconds: Double?
    @State private var scrubSessionBuckets: Set<Int> = []
    /// 本次拖动每桶来源计数（诊断汇总判读独占是否
    /// 真生效：服务器桶/本地桶）。
    @State private var scrubServerBuckets: Set<Int> = []
    @State private var scrubLocalBuckets: Set<Int> = []
    @State private var scrubPreviewImage: PlatformImage?
    /// 服务器图已上屏的 5 秒桶：本地抽帧不覆盖同桶服务器图。
    @State private var serverPreviewBucket: Int?
    @State private var serverPreviewTask: Task<Void, Never>?
    @State private var serverPreviewTaskBucket: Int?
    @State private var scrubTask: Task<Void, Never>?
    /// 在途抽帧的 5 秒桶：松手不取消、跑完进桶，
    /// 同桶再拖复用在途任务不重启抽帧。
    @State private var scrubTaskBucket: Int?
    @StateObject private var seekPreviewFallback =
        SeekPreviewThumbnailProvider()
    @State private var sleepPreventionOwner = UUID()
    @State private var videoZoomScale: CGFloat = 1.0
    @State private var isBoosting = false
    @State private var showDanmakuSettings = false
    @State private var showSubtitleImporter = false
    @State private var importAsSecondary = false
    @State private var showOnlineSubtitle = false
    @State private var secondaryCues: [ExternalSubtitleParser.Cue] = []
    @AppStorage(HawkConfig.SUBTITLE_DELAY)
    private var subtitleDelay = 0.0
    @State private var danmakuPending = false
    /// 本次是否真正进过后台（scenePhase .background）：
    /// 回前台自动续播只认真后台，控制中心等 inactive 不算。
    @State private var wentToBackground = false
    @State private var danmakuDelayTask: Task<Void, Never>?

    private var controller: AetherPlayerSessionController {
        sharedController ?? ownedController
    }

    private var isFullScreen: Bool { chromeContext?.isFullScreen == true }
    /// 按剧记忆键（剧名；存档键归一化见 AppSettings）。
    private var aspectShowKey: String {
        let name = chromeContext?.showName ?? ""
        return name.isEmpty ? danmakuTitle : name
    }
    /// 同剧别名候选：站点剧名 + TMDB 校正名。详情名/列表名/
    /// 换站名口径不一时任一命中存档，写入时全部落键。
    private var aspectShowNames: [String] {
        [chromeContext?.showName ?? "", danmakuCorrectedTitle, danmakuTitle]
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
    /// 本会话画面适配来源：已加载的归一化键集 + 是否来自
    /// 本剧存档/用户手设。剧名口径中途变化（详情迟到/
    /// 换线换站名不同）且新键无存档时保留当前值并迁移
    /// 落盘，不重置默认（用户 2026-12-17）。
    @State private var aspectLoadedKeys: Set<String> = []
    @State private var aspectFromSavedOrUser = false
    private func handleSubtitleDelayChange(_ delay: Double) {
        let delayText: String = String(format: "%+.1f", delay)
        let section: String
        if secondaryCues.isEmpty {
            section = "第二字幕 未加载 延迟" + delayText + "s"
        } else {
            section = "第二字幕 外挂导入 \(secondaryCues.count)条 延迟"
                + delayText + "s"
        }
        AppDiagnosticStore.shared.subtitleSecondarySection = section
    }

    private func handleCorrectedTitleChange() {
        loadPlayAspectForShow()
        scheduleDanmaku()
    }

    private func handlePlayerAppear() {
        #if os(iOS)
        if isFullScreen {
            if audioMode?.wrappedValue == true {
                PlayerOrientation.enterAudioMode()
            } else {
                PlayerOrientation.allowLandscape()
            }
        }
        #endif
        seekPreviewFallback.configure(
            urlString: urlString, headers: headers)
        loadPlayAspectForShow()
        startPlayback()
        scheduleDanmaku()
        chrome.wake()
        let playing: Bool = controller.isPlaying
        chrome.setPlaying(playing)
    }

    private func handlePlayerURLChange() {
        endBoost()
        scrubPreviewSeconds = nil
        scrubPreviewImage = nil
        seekPreviewFallback.configure(
            urlString: urlString, headers: headers)
        startPlayback()
        scheduleDanmaku()
    }

    private func loadPlayAspectForShow() {
        let keys = Set(aspectShowNames.map(AppSettings.aspectShowKey)
            .filter { !$0.isEmpty })
        if let saved = AppSettings.savedPlayAspect(anyOf: aspectShowNames) {
            playScaleRaw = saved.scale
            playAspectRatioRaw = saved.ratio
            aspectLoadedKeys = keys
            aspectFromSavedOrUser = true
            // 别名键回填：本次靠任一口径命中，把其余候选
            // （迟到的 TMDB 名等）一并落键，下次换站别名
            // 不同也能命中。
            AppSettings.setPlayAspect(shows: aspectShowNames,
                                      scale: saved.scale, ratio: saved.ratio)
        } else if keys.isEmpty, aspectFromSavedOrUser {
            // 剧名瞬时为空（详情重载间隙）：保留当前值，
            // 不回落默认。
            controller.applyPlayScale(playScale)
            return
        } else if !keys.isEmpty, keys != aspectLoadedKeys,
                  aspectFromSavedOrUser {
            aspectLoadedKeys = keys
            savePlayAspectForShow()
        } else {
            let fallback = AppSettings.playAspect(show: aspectShowKey)
            playScaleRaw = fallback.scale
            playAspectRatioRaw = fallback.ratio
            aspectLoadedKeys = keys
            aspectFromSavedOrUser = false
        }
        controller.applyPlayScale(playScale)
    }
    private func savePlayAspectForShow() {
        aspectFromSavedOrUser = true
        aspectLoadedKeys = Set(aspectShowNames.map(AppSettings.aspectShowKey)
            .filter { !$0.isEmpty })
        AppSettings.setPlayAspect(shows: aspectShowNames,
                                  scale: playScaleRaw, ratio: playAspectRatioRaw)
    }
    private var playScale: PlayScaleMode { PlayScaleMode.from(raw: playScaleRaw) }
    private var playAspectRatio: PlayAspectRatioMode {
        PlayAspectRatioMode.from(raw: playAspectRatioRaw)
    }

    // MARK: - 播放器视图拆分
    //
    // 原 body 是一条约 265 行的单表达式修饰链（surface +
    // 五层 overlay + 弹窗 + 二十余个 onChange），CI
    // xcode-27 在链中段报 unable to type-check in
    // reasonable time。此处按原顺序拆成独立 computed
    // View 逐级叠加：每级只加一层 overlay / 一组
    // onChange，单个表达式显著减小；叠加顺序、条件与
    // 回调与拆分前逐项一致，不改变行为。

    var body: some View {
        playerWithArtworkHandler
            .onChange(of: scenePhase) { _, phase in
                handleScenePhaseChange(phase)
            }
            .onDisappear { handleDisappear() }
    }

    // MARK: Surface

    private var playerSurface: some View {
        ZStack {
            Color.black
            playerSurfaceContent
        }
    }

    @ViewBuilder
    private var playerSurfaceContent: some View {
        #if canImport(AetherEngine)
        if let engine = controller.engine {
            engineSurface(engine)
            switchCoverContent(engine: engine)
        } else {
            engineUnavailableText
        }
        #else
        engineUnavailableText
        #endif
    }

    private var engineUnavailableText: some View {
        Text(controller.playbackError ?? "AetherEngine 内核不可用")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white.opacity(0.85))
    }

    #if canImport(AetherEngine)
    private func engineSurface(_ engine: AetherEngine) -> some View {
        AetherPlayerSurface(engine: engine)
            .id(controller.surfaceRevision)
            .playAspectRatioFrame(interactive ? playAspectRatio : .original)
            .scaleEffect(videoZoomScale)
    }

    // 切集盖层：旧引擎 surface 整层保尾帧盖新 surface
    // 重建黑窗，新集首帧呈现后直撤（无 transition/
    // crossfade）；正式 load 同机换源用尾帧图盖。盖层
    // 不吃触摸，控制栏/手势层在其上照常。
    @ViewBuilder
    private func switchCoverContent(engine: AetherEngine) -> some View {
        if let coverEngine = controller.switchCoverEngine,
           coverEngine !== engine {
            AetherPlayerSurface(engine: coverEngine)
                .playAspectRatioFrame(interactive ? playAspectRatio : .original)
                .scaleEffect(videoZoomScale)
                .allowsHitTesting(false)
        } else if let coverImage = controller.switchCoverImage {
            switchCoverImageView(coverImage)
        }
    }

    @ViewBuilder
    private func switchCoverImageView(
        _ coverImage: PlatformImage
    ) -> some View {
        #if os(iOS)
        Image(uiImage: coverImage)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .allowsHitTesting(false)
        #else
        Image(nsImage: coverImage)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .allowsHitTesting(false)
        #endif
    }
    #endif

    // MARK: Overlay 层（顺序同拆分前）

    private var playerWithSubtitleOverlay: some View {
        playerSurface.overlay { subtitleOverlayContent }
    }

    @ViewBuilder
    private var subtitleOverlayContent: some View {
        #if canImport(AetherEngine)
        if interactive, audioMode?.wrappedValue != true {
            AetherSubtitleOverlay(
                cues: controller.subtitleCues,
                sourceTime: controller.subtitleSourceTime,
                secondaryText: secondarySubtitleText)
        }
        #endif
    }

    private var secondarySubtitleText: String? {
        ExternalSubtitleParser.activeText(
            in: secondaryCues,
            at: controller.currentTimeSeconds,
            delay: subtitleDelay)
    }

    private var playerWithDanmakuOverlay: some View {
        playerWithSubtitleOverlay.overlay { danmakuOverlayContent }
    }

    @ViewBuilder
    private var danmakuOverlayContent: some View {
        if interactive, danmakuOn, danmakuSiteEnabled,
           audioMode?.wrappedValue != true {
            DanmakuOverlay(
                items: danmakuLoader.items,
                currentTime: controller.currentTimeSeconds,
                isPlaying: controller.isPlaying,
                playbackRate: Double(controller.effectivePlaybackRate))
        }
    }

    // 手势面在控制栏之下：控制栏按钮先命中，空白区
    // 穿透到 UIKit 手势面（单击隐藏/双击暂停靠真实
    // bounds 判定；压在控制栏上靠转发命中会吞掉
    // SwiftUI 按钮，手机按键全失效，2026-12-21）。
    @ViewBuilder
    private var playerWithGestureOverlay: some View {
        #if os(iOS)
        playerWithDanmakuOverlay.overlay { gestureLayer }
        #else
        playerWithDanmakuOverlay
        #endif
    }

    #if os(iOS)
    private var gestureLayer: some View {
        PlayerGestureLayer(
            onSeekPreview: { seconds in
                scrubPreviewSeconds = seconds
                requestScrubPreview(seconds: seconds)
            },
            onSeekCommit: { controller.seek(to: $0) },
            onDoubleTap: handleDoubleTap,
            onToggleControls: { chrome.toggleControls() },
            onZoomChanged: { scale in
                withAnimation(.easeInOut(duration: 0.2)) {
                    videoZoomScale = scale
                }
            },
            onLongPressStart: startBoost,
            onLongPressEnd: endBoost,
            isLocked: chrome.locked,
            seekPreviewImage: gestureSeekPreviewImage,
            seekPreviewEnabled: seekPreviewThumbnail,
            controlsVisible: chrome.showControls,
            popupPresented: chrome.popupPresented,
            isFullScreen: isFullScreen,
            enabled: interactive && audioMode?.wrappedValue != true,
            centerPlayButtonVisible: chrome.centerPlayButtonVisible && !controller.isPlaying,
            lockButtonVisible: chrome.lockButtonVisible,
            errorPresented: controller.playbackError != nil,
            currentTime: controller.currentTimeSeconds,
            duration: controller.durationSeconds
        )
    }

    private var gestureSeekPreviewImage: PlatformImage? {
        seekPreviewThumbnail
            ? scrubPreviewImage ?? seekPreviewFallback.image
            : nil
    }
    #endif

    private var playerWithChromeOverlay: some View {
        playerWithGestureOverlay.overlay { chromeOverlayContent }
    }

    @ViewBuilder
    private var chromeOverlayContent: some View {
        if interactive, audioMode?.wrappedValue != true {
            PlayerChromeOverlay(
                state: chrome,
                context: chromeContext,
                model: chromeModel,
                actions: chromeActions
            ) {
                EmptyView()
            }
        }
    }

    // 音频层必须在手势面/控制栏之上（同控制栏口径）：
    // 音频时手势面停用、hitTest 返回 nil，但 iPad 上
    // SwiftUI overlay 容器仍吞掉下层命中，音频返回钮
    // 点了没反应（2026-12-21 iPad 实证；控制栏提到
    // 手势面之上后按键恢复，音频层漏了同一步）。
    // 音频/控制栏互斥显隐，提层不改画面。
    private var playerWithAudioOverlay: some View {
        playerWithChromeOverlay.overlay { audioOverlayContent }
    }

    @ViewBuilder
    private var audioOverlayContent: some View {
        if audioMode?.wrappedValue == true, let audioInfo {
            AudioModeView(info: audioInfo, playback: audioModePlayback)
        }
    }

    private var audioModePlayback: AudioModePlayback {
        AudioModePlayback(
            isPlaying: controller.isPlaying,
            isPreparing: controller.isPreparing,
            currentTime: controller.currentTimeSeconds,
            duration: controller.durationSeconds,
            rate: controller.playbackRate,
            onTogglePlayPause: { controller.togglePlayback() },
            onSeekTo: { controller.seek(to: $0) },
            onSelectRate: { controller.setPlaybackRate($0) })
    }

    // MARK: 弹窗 / 导入（顺序同拆分前）

    // 弹幕弹窗走播放器内 overlay（非系统 sheet）：系统
    // sheet dimming 会把整屏压黑且 SwiftUI 关不掉，
    // overlay 单层轻 scrim 下播放画面保留可见。
    private var playerWithDanmakuSettings: some View {
        playerWithAudioOverlay.danmakuSettingsOverlay(
            isPresented: $showDanmakuSettings,
            loader: danmakuLoader,
            title: danmakuSettingsTitle,
            episode: danmakuSettingsEpisode,
            danmakuOn: $danmakuOn,
            onPresentedChange: { chrome.setPopupPresented($0) })
    }

    // 在线搜索预填优先 TMDB 校正标题/映射集号。
    private var danmakuSettingsTitle: String {
        danmakuCorrectedTitle.isEmpty
            ? danmakuTitle : danmakuCorrectedTitle
    }

    private var danmakuSettingsEpisode: String {
        danmakuEpisodeNumber > 0
            ? "第\(danmakuEpisodeNumber)集" : danmakuEpisode
    }

    private var playerWithSubtitleImporter: some View {
        playerWithDanmakuSettings.fileImporter(
            isPresented: $showSubtitleImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            handleSubtitleImport(result)
        }
    }

    private var playerWithOnlineSubtitleSheet: some View {
        playerWithSubtitleImporter.sheet(
            isPresented: $showOnlineSubtitle
        ) {
            OnlineSubtitlePanel(
                initialQuery: onlineSubtitleQuery
            ) { fileURL, title in
                controller.addExternalSubtitle(url: fileURL, title: title,
                                               origin: "在线字幕")
                chrome.showOSD(icon: "captions.bubble",
                               text: "字幕已加载：\(title)")
            }
        }
    }

    private var onlineSubtitleQuery: String {
        danmakuSettingsTitle
            + (danmakuEpisode.isEmpty ? "" : " " + danmakuEpisode)
    }

    // MARK: 生命周期 / onChange（顺序同拆分前）

    private var playerWithDanmakuToggleHandlers: some View {
        playerWithOnlineSubtitleSheet
            .onChange(of: danmakuOn) { _, _ in loadDanmaku() }
            .onChange(of: subtitleDelay) { _, delay in
                handleSubtitleDelayChange(delay)
            }
    }

    @ViewBuilder
    private var playerWithAudioModeHandler: some View {
        #if os(iOS)
        playerWithDanmakuToggleHandlers
            .onChange(of: audioMode?.wrappedValue) { _, audio in
                handleAudioModeChange(audio)
            }
        #else
        playerWithDanmakuToggleHandlers
        #endif
    }

    #if os(iOS)
    private func handleAudioModeChange(_ audio: Bool?) {
        guard isFullScreen else { return }
        if audio == true {
            PlayerOrientation.enterAudioMode()
        } else {
            PlayerOrientation.exitAudioModeToVideo()
        }
    }
    #endif

    private var playerWithDanmakuIdentityHandlers: some View {
        playerWithAudioModeHandler
            .onChange(of: chromeContext?.showName) { _, _ in
                loadPlayAspectForShow()
            }
            .onChange(of: danmakuTitle) { _, _ in scheduleDanmaku() }
            .onChange(of: danmakuEpisode) { _, _ in scheduleDanmaku() }
    }

    // TMDB 匹配迟到/集映射补齐：以校正档重拉（旧弹幕保留
    // 至新结果落地，Loader key 含校正信息防同 key 吞掉）。
    private var playerWithDanmakuCorrectionHandlers: some View {
        playerWithDanmakuIdentityHandlers
            .onChange(of: danmakuCorrectedTitle) { _, _ in
                handleCorrectedTitleChange()
            }
            .onChange(of: danmakuEpisodeNumber) { _, _ in
                scheduleDanmaku()
            }
    }

    private var playerWithPlaybackStartHandlers: some View {
        playerWithDanmakuCorrectionHandlers
            .onAppear { handlePlayerAppear() }
            .onChange(of: urlString) { _, _ in handlePlayerURLChange() }
            .onChange(of: headers) { _, _ in
                startPlayback()
            }
    }

    // 选版晚到：社区标记同步进控制器，晚到 seek
    // 的锚点范围与落点一致；只写控制器不触
    // chrome，控制栏保持原显隐不被唤出。
    private var playerWithIntroOutroHandlers: some View {
        playerWithPlaybackStartHandlers
            .onChange(of: passedEffectiveIntroSeconds) { _, value in
                controller.passedEffectiveIntroSeconds = value
            }
            .onChange(of: passedEffectiveOutroSeconds) { _, value in
                controller.passedEffectiveOutroSeconds = value
            }
    }

    private var playerWithPlayingHandler: some View {
        playerWithIntroOutroHandlers
            .onChange(of: controller.isPlaying) { _, playing in
                handlePlayingChange(playing)
            }
    }

    private func handlePlayingChange(_ playing: Bool) {
        if playing, danmakuPending {
            danmakuPending = false
            danmakuDelayTask?.cancel()
            loadDanmaku()
        }
        chrome.setPlaying(playing)
        PlayerIdleTimer.shared.setActive(playing, owner: sleepPreventionOwner)
        updateNowPlaying()
    }

    private var playerWithProgressHandlers: some View {
        playerWithPlayingHandler
            .onChange(of: controller.currentTimeSeconds) { _, _ in
                updateNowPlaying()
            }
            .onChange(of: controller.netSpeedText) { _, text in
                onNetSpeedChanged?(text)
            }
    }

    private var playerWithPlaybackRateHandler: some View {
        playerWithProgressHandlers
            .onChange(of: controller.playbackRate) { _, rate in
                handlePlaybackRateChange(rate)
            }
    }

    private func handlePlaybackRateChange(_ rate: Float) {
        updateNowPlaying()
        AppSettings.setPlaybackRate(
            show: playbackRateShowName,
            rate: Double(rate))
    }

    private var playbackRateShowName: String {
        danmakuTitle.isEmpty
            ? (chromeContext?.showName ?? "") : danmakuTitle
    }

    private var playerWithArtworkHandler: some View {
        playerWithPlaybackRateHandler
            .onChange(of: audioInfo?.posterURL) { _, url in
                // 切歌封面跟随锁屏（前台 owner 已清时内部忽略）。
                PlayerNowPlaying.shared.updateArtwork(
                    owner: sleepPreventionOwner, artworkURL: url)
            }
    }

    private func handleScenePhaseChange(_ phase: ScenePhase) {
        if phase == .active {
            CrashLogStore.breadcrumb("回前台播放恢复")
            controller.refreshSurface(
                resyncAfterBackground: wentToBackground)
            // 回前台清除灵动岛（视频/音频前台均不显示）；
            // 不停用音频会话——前台播放中停用后无人重激活，
            // 上滑瞬间才 activate 可能晚于系统自动 PiP 判定。
            PlayerNowPlaying.shared.end(
                owner: sleepPreventionOwner,
                deactivateSession: false)
            // 暂停进后台回播放界面自动播放（设置开关）。
            if interactive, wentToBackground {
                wentToBackground = false
                controller.resumePlaybackOnForeground()
            }
        } else if interactive {
            // 切后台才写 Now Playing，灵动岛/锁屏显示。
            beginNowPlaying()
            if phase == .background {
                wentToBackground = true
                controller.noteBackgrounded()
            }
            // 上滑进后台自动画中画（设置开关，音频模式不进）。
            #if os(iOS)
            if audioMode?.wrappedValue != true {
                controller.startPictureInPictureForBackground()
            }
            #endif
        }
    }

    private func handleDisappear() {
        endBoost()
        scrubPreviewSeconds = nil
        // 画面适配会话标记随播放页退出清零：视图若被
        // 复用播另一部剧，不把本剧手设迁移过去。
        aspectLoadedKeys = []
        aspectFromSavedOrUser = false
        // 退出真取消在途抽帧（松手不取消只限页面存活期）。
        scrubTask?.cancel()
        scrubTask = nil
        scrubTaskBucket = nil
        seekPreviewFallback.cancel()
        danmakuDelayTask?.cancel()
        danmakuLoader.cancel()
        PlayerIdleTimer.shared.end(owner: sleepPreventionOwner)
        PlayerNowPlaying.shared.end(owner: sleepPreventionOwner)
        #if os(iOS)
        // 音频中切内核重建不恢复（保存的视频方向要留给
        // 退出音频）；关播放路径已在关 cover 前 restore。
        if isFullScreen, audioMode?.wrappedValue != true {
            PlayerOrientation.restore()
        }
        #endif
        if sharedController == nil { controller.stop() }
    }

    private var chromeModel: PlayerChromeModel {
        var model = PlayerChromeModel()
        model.isPlaying = controller.isPlaying
        model.currentTime = scrubPreviewSeconds ?? controller.currentTimeSeconds
        model.duration = controller.durationSeconds
        model.bufferedSeconds = controller.bufferedSeconds
        model.cachedFractions = controller.cachedFractions
        model.rate = controller.playbackRate
        model.rates = AetherPlayerSessionController.supportedPlaybackRates
        model.isPreparing = controller.isPreparing
        model.errorMessage = controller.playbackError
        model.danmakuOn = danmakuOn
        model.danmakuStatusText = danmakuSiteEnabled
            ? danmakuLoader.status.text : "本站配置已关闭弹幕"
        model.danmakuStatusPersistent = danmakuSiteEnabled
            && danmakuLoader.status.isProblem
        model.videoSizeLine = VideoSizeLine.format(controller.videoSize)
        model.netSpeedText = controller.netSpeedText
        model.badgeRuntimeSources = controller.badgeRuntimeSources
        model.badgeMediaURL = urlString
        if controller.videoSize.width > 0, controller.videoSize.height > 0 {
            model.badgeVideoSizeText =
                "\(Int(controller.videoSize.width.rounded()))x\(Int(controller.videoSize.height.rounded()))"
            model.badgeVideoQualityText = VideoSizeLine.qualityTag(
                shortSide: Int(min(controller.videoSize.width,
                                   controller.videoSize.height).rounded()))
        }
        model.audioTracks = controller.audioTracks
        model.selectedAudioTrackID = controller.selectedAudioTrackID
        model.subtitleTracks = controller.subtitleTracks
        model.selectedSubtitleTrackID = controller.selectedSubtitleTrackID
        model.playScale = playScale
        model.playAspectRatio = playAspectRatio
        #if os(iOS)
        model.screenshotAvailable = false
        #endif
        model.seekPreviewEnabled = seekPreviewThumbnail
        model.seekPreviewImage = seekPreviewThumbnail
            ? scrubPreviewImage ?? seekPreviewFallback.image : nil
        return model
    }

    private var chromeActions: PlayerChromeActions {
        var actions = PlayerChromeActions()
        actions.onTogglePlayPause = { togglePlaybackWithOSD() }
        actions.onSeekBy = { offset in
            controller.seek(by: offset)
            chrome.showOSD(icon: offset < 0 ? "gobackward.10" : "goforward.10",
                           text: offset < 0 ? "-10s" : "+10s")
        }
        actions.onSeekTo = { controller.seek(to: $0) }
        actions.onScrubbing = { seconds in
            scrubPreviewSeconds = seconds
            requestScrubPreview(seconds: seconds)
        }
        actions.onSelectRate = { controller.setPlaybackRate($0) }
        actions.onToggleFullScreen = onToggleFullScreen
        // 点按弹幕键出液态玻璃设置弹窗，开关在弹窗内；
        // 弹窗内开开关经 onChange(of: danmakuOn) 触发 loadDanmaku。
        actions.onShowDanmakuSettings = { showDanmakuSettings = true }
        actions.onSelectAudioTrack = { id in
            controller.selectAudioTrack(id: id)
            if let name = controller.audioTracks.first(where: { $0.id == id })?.name {
                chrome.showOSD(icon: "waveform", text: name)
            }
        }
        actions.onSelectSubtitleTrack = { id in
            controller.selectSubtitleTrack(id: id)
            let name = id.flatMap { selected in
                controller.subtitleTracks.first(where: { $0.id == selected })?.name
            } ?? "关闭字幕"
            chrome.showOSD(icon: "captions.bubble", text: name)
        }
        actions.onImportSubtitle = { secondary in
            importAsSecondary = secondary
            showSubtitleImporter = true
        }
        actions.onSearchOnlineSubtitle = { showOnlineSubtitle = true }
        actions.onSelectPlayScale = { mode in
            playScaleRaw = mode.rawValue
            savePlayAspectForShow()
            controller.applyPlayScale(mode)
            chrome.showOSD(text: "画面适配：\(mode.title)")
        }
        actions.onSelectPlayAspectRatio = { mode in
            playAspectRatioRaw = mode.rawValue
            savePlayAspectForShow()
            chrome.showOSD(text: "画面比例：\(mode.title)")
        }
        #if os(iOS)
        actions.onRotate = { PlayerOrientation.rotate() }
        #endif
        actions.onRetry = onRetry
        actions.onSwitchEngine = onSwitchEngine
        actions.onShowAudioMode = audioInfo == nil ? nil : onShowAudioMode
        #if os(iOS)
        actions.onTogglePictureInPicture =
            controller.pictureInPictureAvailable
                ? { controller.togglePictureInPicture() } : nil
        #endif
        actions.onInteract = { chrome.wake() }
        return actions
    }

    /// 弹幕让起播：未起播时只挂 pending，playing 后再拉
    /// （多源并行抓取与首帧抢带宽/CPU，旧版 onAppear 即拉
    /// +固定延迟 1.5s，慢起播时仍在首帧窗口内竞争）；
    /// 8s 未起播（失败/暂停）兜底照常拉，状态文案不缺席。
    /// 已在播（切集/TMDB 校正迟到）立即拉。
    private func handleSubtitleImport(
        _ result: Result<[URL], Error>
    ) {
        guard case .success(let urls) = result,
              let picked = urls.first else { return }
        let ext = picked.pathExtension.lowercased()
        guard OnlineSubtitleService.supportedExtensions.contains(ext)
        else {
            chrome.showOSD(text: "暂不支持该字幕格式（SRT/ASS/SSA/VTT）")
            return
        }
        let accessed = picked.startAccessingSecurityScopedResource()
        defer { if accessed { picked.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: picked),
              data.count <= OnlineSubtitleService.maxBytes else {
            chrome.showOSD(text: "字幕文件过大或读取失败")
            return
        }
        let cues = ExternalSubtitleParser.parse(data: data)
        guard !cues.isEmpty else {
            chrome.showOSD(text: "字幕解析为 0 条")
            return
        }
        if importAsSecondary {
            secondaryCues = cues
            AppDiagnosticStore.shared.subtitleSecondarySection =
                "第二字幕 外挂导入 \(cues.count)条"
                + " 延迟\(String(format: "%+.1f", subtitleDelay))s"
            chrome.showOSD(icon: "captions.bubble",
                           text: "第二字幕已加载 \(cues.count) 条")
            return
        }
        guard let directory = try? OnlineSubtitleService
            .subtitleDirectory() else { return }
        let file = directory.appendingPathComponent(
            picked.lastPathComponent)
        guard (try? data.write(to: file, options: .atomic)) != nil
        else { return }
        controller.addExternalSubtitle(
            url: file,
            title: picked.deletingPathExtension().lastPathComponent)
        chrome.showOSD(icon: "captions.bubble", text: "外挂字幕已加载")
    }

    private func scheduleDanmaku() {
        // 立即加载：详情预载缓存命中即上屏，未命中并行竞速
        // 不阻塞起播。旧版等 isPlaying 或 8s 超时才查，起播
        // 慢时弹幕首载再叠加数秒。
        danmakuPending = false
        danmakuDelayTask?.cancel()
        loadDanmaku()
    }

    private func loadDanmaku() {
        AppDiagnosticStore.shared.danmakuSwitchSection =
            "开关 用户\(danmakuOn ? "开" : "关")"
            + " 站点\(danmakuSiteEnabled ? "允许" : "禁用(danmaku=0)")"
            + " 交互\(interactive ? "是" : "否")"
            + " 来源接口 \(DanmakuLoader.primaryAPISource())"
            + " \(DanmakuLoader.primaryAPIURL().map(AppDiagnosticStore.maskedURL) ?? "内置多源竞速")"
            + " 手动覆盖\(danmakuLoader.isManualOverride ? "是" : "否")"
        danmakuLoader.load(title: danmakuTitle, episode: danmakuEpisode,
                           correctedTitle: danmakuCorrectedTitle,
                           season: danmakuSeason,
                           episodeNumber: danmakuEpisodeNumber,
                           enabled: interactive && danmakuSiteEnabled)
    }

    private func requestScrubPreview(seconds: Double?) {
        guard seekPreviewThumbnail, let seconds,
              controller.durationSeconds > 0 else {
            if seconds == nil {
                // 松手不取消在途抽帧：旧版松手即 cancel，
                // 抽帧常在出图前被掐、桶里永远没图，下次
                // 拖同位置还要从头抽。现在让它跑完进桶
                // （controller 内落 scrubPreviewCache），
                // 完成时已不在拖动、只进桶不显示。
                scrubPreviewImage = nil
                serverPreviewTask?.cancel()
                serverPreviewTask = nil
                serverPreviewTaskBucket = nil
                if scrubSessionBuckets.count > 1 {
                    AppDiagnosticStore.shared.appendSeekPreviewNote(
                        "拖动预览汇总 本次拖动\(scrubSessionBuckets.count)桶"
                        + " 服务器\(scrubServerBuckets.count)桶"
                        + " 本地\(scrubLocalBuckets.count)桶")
                }
                scrubSessionBuckets = []
                scrubServerBuckets = []
                scrubLocalBuckets = []
                seekPreviewFallback.endScrubbing()
            } else {
                // 开关关/无时长：真取消，不留后台抽帧。
                scrubTask?.cancel()
                scrubTask = nil
                scrubTaskBucket = nil
                seekPreviewFallback.request(
                    seconds: nil, enabled: false)
            }
            return
        }
        // AVAsset 抽帧兜底（HLS/MP4/本地/回环代理）与 AE
        // 缓存帧并行：AE 命中优先显示，兜底图只在 AE 无帧
        // 时露出（scrubPreviewImage ?? fallback.image）。
        // HLS 不跑 AVAsset playlist 兜底：AVAssetImageGenerator
        // 对 HLS 只认 I-frame playlist，采集源没有，恒失败；
        // 并行开 playlist+拉分片还与正式播放/抽帧器抢上游。
        // HLS 靠 AE 缓存帧+单分片 AVPlayer 取帧（控制器内
        // 串行单飞）+FrameExtractor 兜底。
        let fallbackOK = SeekPreviewThumbnailProvider
            .fallbackEligible(urlString: urlString)
            && !PrebufferCacheService.isHLSContent(urlString)
        let bucket = Int(seconds / 5)
        // 服务器雪碧图独占（Rex 形态）：有服务器图
        // 就不跑本地抽帧并行抢带宽/CPU，本地只在
        // 服务器回 nil 时兜底。旧版每帧新建任务现
        // 拉分片且本地并行，图回来桶已变被丢弃，
        // cue909 就绪仍全程本地（2026-12-25 诊断）。
        if let theOtherDB, theOtherDB.hasSprite {
            if scrubSessionBuckets.isEmpty {
                AppDiagnosticStore.shared.appendSeekPreviewNote(
                    "拖动预览请求 \(Int(seconds))s 服务器雪碧图独占")
                // 独占真停本地：此前兜底在途抽帧/AVAsset
                // 兜底一并取消，不再与服务器图竞速覆盖
                // （2026-12-25 诊断本地全程在跑）。
                scrubTask?.cancel()
                scrubTask = nil
                scrubTaskBucket = nil
                seekPreviewFallback.cancel()
            }
            scrubSessionBuckets.insert(bucket)
            // 分片数据已预拉：帧内同步解码裁切上屏跟手。
            if let image = theOtherDB.cachedPreviewImage(
                seconds: seconds) {
                scrubPreviewImage = image
                serverPreviewBucket = bucket
                scrubServerBuckets.insert(bucket)
                // 服务器已上屏，兜底在途本地抽帧停跑。
                if scrubTask != nil {
                    scrubTask?.cancel()
                    scrubTask = nil
                    scrubTaskBucket = nil
                }
                return
            }
            guard serverPreviewTaskBucket != bucket else {
                return
            }
            serverPreviewTask?.cancel()
            serverPreviewTaskBucket = bucket
            serverPreviewTask = Task { @MainActor in
                let image = await theOtherDB.previewImage(
                    seconds: seconds)
                if serverPreviewTaskBucket == bucket {
                    serverPreviewTaskBucket = nil
                    serverPreviewTask = nil
                }
                guard !Task.isCancelled,
                      let current = scrubPreviewSeconds
                else { return }
                // 图回来按最新拖动位置取图，不因桶变化
                // 丢弃（分片已进缓存，最新位置多半命中）。
                if let latest = theOtherDB.cachedPreviewImage(
                    seconds: current) {
                    scrubPreviewImage = latest
                    serverPreviewBucket = Int(current / 5)
                    scrubServerBuckets.insert(
                        Int(current / 5))
                } else if let image,
                          Int(current / 5) == bucket {
                    scrubPreviewImage = image
                    serverPreviewBucket = bucket
                    scrubServerBuckets.insert(bucket)
                } else if image == nil {
                    // 服务器真失败才本地兜底一次。
                    requestLocalScrubPreview(
                        seconds: current, fallbackOK: fallbackOK)
                }
            }
            return
        }
        // 诊断去重汇总：一次拖动只记首请求，结束记桶数，
        // 逐桶请求不再刷屏。
        if scrubSessionBuckets.isEmpty {
            AppDiagnosticStore.shared.appendSeekPreviewNote(
                "拖动预览请求 \(Int(seconds))s 开关开 AVAsset兜底\(fallbackOK ? "可" : "不可(远程直链/MKV)") 地址\(AppDiagnosticStore.maskedURL(urlString))")
        }
        requestLocalScrubPreview(
            seconds: seconds, fallbackOK: fallbackOK)
    }

    /// 本地抽帧兜底（无服务器雪碧图/服务器失败时）。
    private func requestLocalScrubPreview(
        seconds: Double, fallbackOK: Bool
    ) {
        let bucket = Int(seconds / 5)
        scrubSessionBuckets.insert(bucket)
        scrubLocalBuckets.insert(bucket)
        seekPreviewFallback.request(
            seconds: seconds, enabled: fallbackOK)
        // 同桶抽帧已在途（松手后未跑完又拖回同位置）：
        // 复用等它进桶显示，不取消重启；换桶才取消旧的。
        guard scrubTaskBucket != bucket else { return }
        scrubTask?.cancel()
        scrubTaskBucket = bucket
        scrubTask = Task { @MainActor in
            // 80ms 节流：快速拖动只在落点附近取帧。
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            let image = await controller.scrubPreviewImage(seconds: seconds)
            guard !Task.isCancelled else { return }
            // 结果已进桶；仅仍在拖同一桶才上屏，松手后
            // 跑完的不显示、不留旧图给下次拖动。
            if let image, let current = scrubPreviewSeconds,
               Int(current / 5) == bucket,
               serverPreviewBucket != bucket {
                scrubPreviewImage = image
            }
            if scrubTaskBucket == bucket {
                scrubTaskBucket = nil
                scrubTask = nil
            }
        }
    }

    /// 双击快进步长读播放设置（与系统内核/键盘一致）。
    private var seekStep: Double {
        let saved = UserDefaults.standard.integer(
            forKey: HawkConfig.PLAY_TIME_STEP)
        return Double(saved > 0 ? saved : 10)
    }

    private func handleDoubleTap(_ zone: PlayerDoubleTapZone) {
        switch zone {
        case .left:
            controller.seek(by: -seekStep)
            chrome.showOSD(icon: "gobackward.\(Int(seekStep))",
                           text: "-\(Int(seekStep))s")
        case .right:
            controller.seek(by: seekStep)
            chrome.showOSD(icon: "goforward.\(Int(seekStep))",
                           text: "+\(Int(seekStep))s")
        case .center:
            togglePlaybackWithOSD()
        }
    }

    private func startBoost() {
        guard controller.isPlaying, !isBoosting else { return }
        isBoosting = true
        let speed = min(Float(AppSettings.longPressSpeed),
                        AetherPlayerSessionController.maxRate)
        controller.setRateTransient(speed)
        chrome.showOSD(icon: "forward.fill",
                       text: String(format: "%.1fx", speed), persistent: true)
    }

    private func endBoost() {
        guard isBoosting else { return }
        isBoosting = false
        chrome.clearOSD()
        controller.restorePlaybackRate()
    }

    private func togglePlaybackWithOSD() {
        let willPlay = !controller.isPlaying
        controller.togglePlayback()
        chrome.showOSD(icon: willPlay ? "play.fill" : "pause.fill")
    }

    private func startPlayback() {
        guard let url = Self.sanitizedURL(from: urlString) else {
            controller.playbackError = "播放地址无效"
            onPlaybackFailed?()
            return
        }
        // 进播放先把已设倍速同步进 controller（显示档），
        // 引擎侧由 play 复用路径/load 完成/.playing 跃迁
        // 重申（applyPlaybackRate），只写显示档不写引擎
        // 正是「显示 2x 实际 1x」。无存档/存档无效回 1x，
        // 不沿用上一会话残留档。
        let savedRate = Float(AppSettings.playbackRate(
            show: danmakuTitle.isEmpty ? (chromeContext?.showName ?? "") : danmakuTitle))
        controller.playbackRate = savedRate > 0
            ? (AetherPlayerSessionController.supportedPlaybackRates
                .min(by: { abs($0 - savedRate) < abs($1 - savedRate) }) ?? 1.0)
            : 1.0
        controller.subtitleShowKey = aspectShowKey
        controller.passedEffectiveIntroSeconds = passedEffectiveIntroSeconds
        controller.passedEffectiveOutroSeconds =
            passedEffectiveOutroSeconds
        controller.play(
            url: url,
            startPosition: max(startPosition, 0),
            headers: headers,
            sourceSubtitles: sourceSubtitles,
            isLive: isLive,
            onProgressChanged: onProgressChanged,
            onPlaybackEnded: onPlaybackEnded,
            onPlaybackFailed: onPlaybackFailed
        )
        controller.applyPlayScale(playScale)
    }

    private func beginNowPlaying() {
        PlayerNowPlaying.shared.begin(
            owner: sleepPreventionOwner,
            title: chromeContext?.title ?? "",
            subtitle: audioInfo?.episode ?? chromeContext?.subtitle ?? "",
            artworkURL: audioInfo?.posterURL,
            actions: PlayerRemoteActions(
                onPlay: { if !controller.isPlaying { controller.togglePlayback() } },
                onPause: { if controller.isPlaying { controller.togglePlayback() } },
                onToggle: { controller.togglePlayback() },
                onSeekBy: { controller.seek(by: $0) },
                onSeekTo: { controller.seek(to: $0) },
                onNext: onPlayNext,
                onPrevious: chromeContext?.onPlayPrevious
            )
        )
        updateNowPlaying()
    }

    private func updateNowPlaying() {
        guard scenePhase != .active else { return }
        PlayerNowPlaying.shared.update(
            owner: sleepPreventionOwner,
            isPlaying: controller.isPlaying,
            elapsed: controller.currentTimeSeconds,
            duration: controller.durationSeconds,
            rate: controller.playbackRate
        )
    }

    private static func sanitizedURL(from urlString: String) -> URL? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), url.scheme != nil { return url }
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: encoded), url.scheme != nil {
            return url
        }
        return nil
    }
}
