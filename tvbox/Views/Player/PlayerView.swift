import SwiftUI
import AVKit

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 跨平台播放器：macOS 使用 AVPlayerView； iOS 使用 AVPlayerLayer（画面比例需要 layer）。
struct PlatformVideoPlayer: View {
    let player: AVPlayer

    var body: some View {
        #if os(macOS)
        MacOSPlayerView(player: player)
        #else
        VideoPlayer(player: player)
        #endif
    }
}

#if os(macOS)
private struct MacOSPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.showsFullScreenToggleButton = false
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player = nil
    }
}
#else
/// iOS AVPlayerLayer 渲染层：替代 SwiftUI VideoPlayer（其自带控制层与自绘 Chrome 冲突）。
struct AVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var playScale: PlayScaleMode = .fit

    private var videoGravity: AVLayerVideoGravity {
        switch playScale {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        // 拉伸变形铺满；画面比例框由外层修饰器决定。
        case .stretch: return .resize
        }
    }

    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = videoGravity
        return view
    }

    func updateUIView(_ uiView: LayerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        let gravity = videoGravity
        if uiView.playerLayer.videoGravity != gravity {
            uiView.playerLayer.videoGravity = gravity
        }
    }

    static func dismantleUIView(_ uiView: LayerView, coordinator: ()) {
        uiView.playerLayer.player = nil
    }
}
#endif

/// 系统播放器会话控制器：用于在页面内联与全屏视图间复用同一 AVPlayer，避免重复拉流
@MainActor
final class SystemPlayerSessionController: ObservableObject {
    let subtitles = SystemSubtitleController()
    var isActuallyPlaying: Bool { player?.timeControlStatus == .playing }
    fileprivate var player: AVPlayer?
    fileprivate var mediaURLString: String?
    fileprivate var mediaHeaders: [String: String] = [:]

    func setPlayer(_ newPlayer: AVPlayer, urlString: String, headers: [String: String]) {
        if player !== newPlayer {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
        }
        player = newPlayer
        mediaURLString = urlString
        mediaHeaders = headers
    }

    /// 单曲循环重播（系统核/macOS）：回 0 起播，速率沿用
    /// defaultRate；无播放器（iOS 走 AE 核）时 no-op。
    func replayFromStart() {
        guard let player else { return }
        player.seek(to: .zero, toleranceBefore: .zero,
                    toleranceAfter: .zero) { finished in
            guard finished else { return }
            player.playImmediately(
                atRate: player.defaultRate > 0 ? player.defaultRate : 1)
        }
    }

    func stop() {
        subtitles.reset()
        let stoppingPlayer = player
        player?.pause()
        player = nil
        mediaURLString = nil
        mediaHeaders = [:]
        // AVPlayer.replaceCurrentItem(with: nil) 在播放网络流时会同步阻塞主线程数秒。
        // 将其移到后台执行，闭包持有 AVPlayer 强引用防止提前 dealloc。
        if let stoppingPlayer {
            DispatchQueue.global(qos: .utility).async {
                stoppingPlayer.replaceCurrentItem(with: nil)
            }
        }
    }
}

/// 视频播放器组件 - 对应 Android 版 PlayFragment。
/// iOS 单内核 AetherEngine（对齐 Rex），失败不跳内核，停在可见错误层
/// 重试/换源；macOS 系统 AVPlayer。
struct PlayerView: View {
    let urlString: String
    var headers: [String: String] = [:]
    var sourceSubtitles: [SourceSubtitle] = []
    /// 宿主同地址强制重载信号（同地址经缓存重试）：url
    /// 不变时递增触发引擎重 load，续播当前位置。
    var hostReloadToken: Int = 0
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Bool)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    var systemController: SystemPlayerSessionController? = nil
    var aetherController: AetherPlayerSessionController? = nil
    /// 全屏宿主上下文（标题/集名/线路/选集入口等）；nil 为内联紧凑形态。
    var chromeContext: PlayerChromeContext? = nil
    /// 弹幕匹配用片名/集名（空则不拉弹幕，如下载本地播放）。
    var danmakuTitle: String = ""
    var danmakuEpisode: String = ""
    /// 弹幕 TMDB 校正标题与季/集映射（空/0 = 无 TMDB 匹配）。
    var danmakuCorrectedTitle: String = ""
    var danmakuSeason: Int = 0
    var danmakuEpisodeNumber: Int = 0
    /// 站点配置 danmaku=0 时关该站弹幕。
    var danmakuSiteEnabled: Bool = true
    /// TheOtherDB 身份（TMDB+季集，详情下传优先）；
    /// nil 时用提示在播放器内自解析兜底。
    var theOtherDBIdentity: TheOtherDBIdentity? = nil
    var theOtherDBIdentityHint: TheOtherDBIdentityHint? = nil
    /// 时长提示（上一集/历史时长，宿主下传）：load 前
    /// 按提示选版取社区片头尾作起播点，与备机/预载
    /// 同一提示同一选版，防正式/备机起播点分叉。
    var theOtherDBDurationHint: Double = 0
    /// 音频模式（唱片页）开关与宿主信息；nil 无音频入口（下载等）。
    var audioMode: Binding<Bool>? = nil
    var audioInfo: AudioModeInfo? = nil
    var onShowAudioMode: (() -> Void)? = nil
    /// 播放失败自动换线请求（宿主按线路顺序试下一条同集，
    /// 返回是否已换线；全部线路失败返回 false 显错误态）。
    var onAutoSwitchLine: (() -> Bool)? = nil
    @AppStorage(HawkConfig.PLAY_TYPE_VOD) private var vodPlayTypeRaw = -1
    @AppStorage(HawkConfig.PLAY_TYPE) private var legacyPlayTypeRaw = PlayerEngine.system.rawValue

    @State private var overrideEngine: PlayerEngine?
    /// 本集已自动试过的内核（回退链每内核只试一次）。
    @State private var triedEngines: Set<PlayerEngine> = []
    /// 起播看门狗：进度真正推进过才算起播成功。
    @State private var playbackStarted = false
    /// 起播失败且无可回退内核（错误必须可见，不许黑屏转圈装死）。
    @State private var allEnginesFailed = false
    @State private var reloadToken = 0
    /// 最近播放位置：切内核/重试后从此处续播，而不是回到起始位置。
    @State private var lastKnownPosition: Double = 0
    /// lastKnownPosition 所属地址：换集后 onChange 重置
    /// 晚于新地址 body 求值，起播点先按身份守卫，
    /// 旧集位置不进新集（接管补 seek 旧集片尾根源）。
    @State private var lastKnownURL: String?
    /// 片尾触发武装地址：本集先观测到片尾窗外进度
    /// 才允许片尾触发，旧集迟到近尾 tick 不切新集。
    @State private var outroArmedURL: String?
    /// 已触发跳过片尾的地址（每集只触发一次；换集后由 urlString 变化重置）。
    @State private var outroTriggeredURL: String?
    /// 片尾触发被宿主拒绝（解析中等）时的重试节流时刻。
    @State private var outroRetryAt = Date.distantPast
    /// 已请求自动换线的地址（播放中断每地址只请求一次）。
    @State private var autoLineRequestedURL: String?
    /// TheOtherDB 会话（标记+雪碧图，与起播并行查询）。
    @StateObject private var theOtherDB = TheOtherDBSession()
    /// 社区片头已跳地址（每集只跳一次，用户拖回不重跳）。
    @State private var communityIntroSkippedURL: String?
    /// TheOtherDB 身份所属播放地址：同址身份瞬时变 nil
    /// （TMDB 重匹配/详情重载）保留会话不清空已选版
    /// 雪碧图，换集且无身份才清（2026-12-24 诊断
    /// 选版雪碧图有、拖动整段走本地）。
    @State private var theOtherDBIdentityURL: String?
    /// 自解析去重键（不含线路/地址：同集换线不重查；
    /// 切集集名/序位变才重查）。无匹配清键允许下次重试。
    @State private var theOtherDBSelfKey: String?
    @State private var theOtherDBSelfResolved:
        (signature: String, identity: TheOtherDBIdentity)?
    @State private var theOtherDBSelfTask: Task<Void, Never>?
    /// 身份来源诊断去重（详情/自解析/无只记变化）。
    @State private var theOtherDBLoggedKey: String?
    /// 本集真实时长（进度回调）：选版后有效片尾按
    /// 真实时长换算同步控制器锚点范围，提示时长
    /// 只用于 load 前选版/起播点。
    @State private var lastDurationSeconds: Double = 0

    private var preferredEngine: PlayerEngine {
        let defaults = UserDefaults.standard
        // AetherEngine 默认内核迁移未跑时（没进过设置页）也直接用 KS，
        // 不等 SettingsViewModel 落盘。
        if PlayerEngine.isAetherAvailable,
           !defaults.bool(forKey: HawkConfig.PLAY_KS_DEFAULT_MIGRATED) {
            return OfflinePlaybackPolicy.engine(for: URL(string: urlString), preferred: .aether)
        }
        let rawValue: Int
        if defaults.object(forKey: HawkConfig.PLAY_TYPE_VOD) != nil {
            rawValue = vodPlayTypeRaw
        } else if defaults.object(forKey: HawkConfig.PLAY_TYPE) != nil {
            rawValue = legacyPlayTypeRaw
        } else {
            rawValue = PlayerEngine.defaultEngine.rawValue
        }
        return OfflinePlaybackPolicy.engine(for: URL(string: urlString), preferred: PlayerEngine.fromStoredValue(rawValue))
    }

    private var selectedEngine: PlayerEngine { overrideEngine ?? preferredEngine }

    private var showName: String {
        danmakuTitle.isEmpty ? (chromeContext?.showName ?? "") : danmakuTitle
    }
    /// 片头片尾多候选键取最大（资源名/清洗名/TMDB 名，
    /// 与预载触发同口径）：标记存任一候选都生效。
    private var skipMarks: (intro: Int, outro: Int) {
        AppSettings.skipMarks(anyOf: [
            showName, TmdbService.cleanTitle(showName),
            danmakuCorrectedTitle])
    }
    /// 本集 TheOtherDB 身份（详情下传优先；自解析
    /// 只认签名与当前提示一致的已解析身份，防切集
    /// 首帧 body 拿上一集身份窥预热仓错位起播）。
    private var currentTheOtherDBIdentity: TheOtherDBIdentity? {
        if let theOtherDBIdentity { return theOtherDBIdentity }
        guard let hint = theOtherDBIdentityHint,
              let resolved = theOtherDBSelfResolved,
              resolved.signature == [
                hint.title, hint.year, hint.altName,
                String(hint.episodeIndex),
                String(hint.episodeCount),
                hint.episodeName].joined(separator: "|")
        else { return nil }
        return resolved.identity
    }

    /// load 前已知社区标记：同步窥详情预热仓（详情
    /// 预热当前集+下一集，见 DetailView），会话已
    /// 选版且属本址时以会话为准。已知即作起播点，
    /// 不先播文件头再 seek（2026-12-26 用户归因）。
    private var knownCommunityMarkers:
        (introEnd: Double?, creditsStart: Double?) {
        // 自动片头片尾关：社区标记完全不用（会话
        // 残留/预热仓都不漏），有效片头尾只认手动。
        guard AppSettings.theOtherDBMarkers else {
            return (nil, nil)
        }
        if theOtherDBIdentityURL == urlString,
           theOtherDB.introEnd != nil
            || theOtherDB.creditsStart != nil {
            return (theOtherDB.introEnd,
                    theOtherDB.creditsStart)
        }
        guard let identity = currentTheOtherDBIdentity
        else { return (nil, nil) }
        return TheOtherDBPrewarm.shared.knownMarkers(
            for: identity,
            durationHint: theOtherDBDurationHint)
    }

    /// 有效片头秒数：手动优先，未设用已知社区片头尾。
    private var effectiveIntroSeconds: Double {
        TheOtherDBIntroPolicy.effectiveIntroSeconds(
            manualIntroSeconds: skipMarks.intro,
            communityIntroEnd: knownCommunityMarkers.introEnd)
    }

    /// 有效片尾秒数（提示口径）：手动优先，未设用
    /// 已知社区 credits 按时长提示换算，供预缓存
    /// 范围终点与正式片尾触发同源；真实时长选版后
    /// effectiveOutroSeconds(duration:) 接管。
    private var effectiveOutroSecondsHint: Double {
        TheOtherDBIntroPolicy.effectiveOutroSeconds(
            manualOutroSeconds: skipMarks.outro,
            creditsStart: knownCommunityMarkers.creditsStart,
            duration: lastDurationSeconds > 60
                ? lastDurationSeconds
                : theOtherDBDurationHint)
    }

    private var childStartPosition: Double {
        // 身份守卫：同址重试的 reloadToken/lastKnown
        // 只认同地址；换集首帧 body 先于 onChange
        // 重置求值，旧集片尾位置不得当新集起播点。
        // 片头取有效值（手动优先/社区已知）：起播点
        // 首帧前定位片头尾，自动切集同理（控制器
        // 自动钳制同认有效片头，见 Aether play）。
        EpisodeStartPolicy.resolve(
            identityMatches: lastKnownURL == urlString,
            retrying: overrideEngine != nil || reloadToken > 0,
            playbackStarted: playbackStarted,
            lastKnownPosition: lastKnownPosition,
            startPosition: startPosition,
            introSeconds: effectiveIntroSeconds)
    }

    private func handleProgress(_ seconds: Double, _ duration: Double?) {
        if seconds > 0.5 {
            playbackStarted = true
        }
        if abs(seconds - lastKnownPosition) > 1 {
            lastKnownPosition = seconds
        }
        if let duration, duration > 0 {
            if abs(duration - lastDurationSeconds) > 1 {
                lastDurationSeconds = duration
            }
            theOtherDB.updateDuration(duration)
        }
        checkCommunityIntro(seconds: seconds)
        checkSkipOutro(seconds: seconds, duration: duration)
        onProgressChanged?(seconds, duration)
    }

    /// 社区片头晚到跳过（兜底）：标记 load 前已知时
    /// 已作起播点直达片头尾（childStartPosition），
    /// 不走这里；仅选版晚到（预热未命中/多版等真实
    /// 时长选版/自解析迟到）且进度仍在片头区间内才
    /// seek，每集一次。已播过片头尾即消费标记不回
    /// 跳，用户拖回片头不重跳。seek 不唤控制栏
    /// （controller.seek 不触 chrome，显隐保持切集
    /// 前状态）；锚点随 seek 真换（seek 内以落点
    /// forceRestart 连续预缓存，范围认有效片头尾）。
    private func checkCommunityIntro(seconds: Double) {
        guard AppSettings.theOtherDBMarkers,
              skipMarks.intro == 0,
              communityIntroSkippedURL != urlString,
              theOtherDBIdentityURL == urlString,
              let introEnd = TheOtherDBIntroPolicy
                .validated(theOtherDB.introEnd)
        else { return }
        if seconds >= introEnd - 2
            || startPosition >= introEnd - 2 {
            // 直达起播/续播已过片头：消费不跳。
            communityIntroSkippedURL = urlString
            return
        }
        guard let target = TheOtherDBIntroPolicy
            .lateSeekTarget(
                manualIntroSeconds: skipMarks.intro,
                alreadyHandled:
                    communityIntroSkippedURL == urlString,
                introEnd: introEnd, seconds: seconds,
                startPosition: startPosition)
        else { return }
        communityIntroSkippedURL = urlString
        AppDiagnosticStore.shared.appendSeekPreviewNote(
            "TheOtherDB社区片头选版晚到seek \(Int(seconds))s→\(Int(target))s 不唤控制栏 锚点随seek换")
        if let aetherController {
            aetherController.seek(to: target)
        } else if let player = systemController?.player {
            player.seek(
                to: CMTime(seconds: target, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    /// 有效片尾秒数：手动标记优先，未设用社区 credits
    /// 起点换算距尾（须在后半程、距尾 5...600s）。
    private func effectiveOutroSeconds(duration: Double) -> Double {
        TheOtherDBIntroPolicy.effectiveOutroSeconds(
            manualOutroSeconds: skipMarks.outro,
            creditsStart: !AppSettings.theOtherDBMarkers
                ? nil
                : theOtherDBIdentityURL == urlString
                ? theOtherDB.creditsStart
                : knownCommunityMarkers.creditsStart,
            duration: duration)
    }

    /// 跳过片尾（播放设置）：距尾达片尾点时走与播完相同的 onPlaybackEnded
    /// 通道切集（自动连播关闭时详情页忽略，播到自然结束）。每集只触发一次；
    /// 片尾点距片头不足 10 秒（短视频）不触发，避免起播即切集。
    private func checkSkipOutro(seconds: Double, duration: Double?) {
        let outro = duration.map { effectiveOutroSeconds(duration: $0) } ?? 0
        // 不要求 seconds<duration：2 倍速/卡顿后时钟
        // 可从片尾点前直接跳到集尾，旧版越过即永不触发；
        // 宿主拒绝（解析中/身份不符）不消费触发，2 秒
        // 节流重试（旧版先标记后回调，被拒即到片尾不切）。
        guard outro > 0,
              let duration, duration.isFinite, duration - outro > 10
        else { return }
        // 武装：本集先观测到片尾窗外进度才允许触发；
        // 接管补 seek 误入片尾窗/旧集迟到近尾 tick
        // 未武装不切。续播点本在片尾窗内则播到
        // 自然结束走 ended 切集，不跳过本集。
        if seconds < duration - outro {
            outroArmedURL = urlString
            return
        }
        guard outroArmedURL == urlString,
              outroTriggeredURL != urlString,
              Date().timeIntervalSince(outroRetryAt) >= 2
        else { return }
        outroRetryAt = Date()
        if onPlaybackEnded?() == true {
            outroTriggeredURL = urlString
            AppDiagnosticStore.shared.appendPreloadNote(
                "片尾自动切集触发 距尾\(max(Int(duration - seconds), 0))s 片尾标记\(Int(outro))s")
        }
    }

    /// 下一个可试内核：回退链里第一个没试过的（手动切换不看已试集）。
    private var alternateEngine: PlayerEngine? {
        selectedEngine.fallbackChain.first
    }

    private var nextUntriedEngine: PlayerEngine? {
        selectedEngine.fallbackChain.first { !triedEngines.contains($0) }
    }

    /// 内核报告播放失败/起播超时：有回退链时逐个试；
    /// 现无第二内核，直接停在可见错误态，错误层可重试/换源。
    private func handleEngineFailure() {
        // 判定面包屑（闪黑判读）：已起播走宿主换线/
        // 同址重试链会 stop+重建 surface，未起播走
        // 内核回退/换线；与 reportFailure入口/宽限
        // 面包屑合看分真 reload 与重缓冲。
        let position = lastKnownPosition.isFinite
            ? Int(min(max(lastKnownPosition, 0), 86_400)) : 0
        let evidence = "playbackStarted\(playbackStarted) lastKnownPosition\(position)s 位置属本址\(lastKnownURL == urlString) 内核\(selectedEngine.title)"
        // 播放中断报错（已起播）：直接请求宿主自动换线，
        // 同一地址只请求一次防循环；无可换线路显错误态。
        if playbackStarted {
            guard autoLineRequestedURL != urlString else {
                CrashLogStore.breadcrumb(
                    "handleEngineFailure判定 \(evidence) 决策忽略同址已请求换线")
                return
            }
            autoLineRequestedURL = urlString
            let switched = onAutoSwitchLine?() == true
            CrashLogStore.breadcrumb(
                "handleEngineFailure判定 \(evidence) 决策\(switched ? "请求宿主换线已受理" : "宿主无可换线路显错误态")")
            if !switched {
                allEnginesFailed = true
            }
            return
        }
        triedEngines.insert(selectedEngine)
        guard let next = nextUntriedEngine else {
            // 起播失败且无回退内核：先自动换线，换不了才错误态。
            let switched = onAutoSwitchLine?() == true
            CrashLogStore.breadcrumb(
                "handleEngineFailure判定 \(evidence) 决策\(switched ? "未起播无回退内核请求宿主换线已受理" : "未起播无回退内核无可换线路显错误态")")
            if !switched {
                allEnginesFailed = true
            }
            return
        }
        CrashLogStore.breadcrumb(
            "handleEngineFailure判定 \(evidence) 决策切回退内核\(next.title)")
        overrideEngine = next
    }

    private func switchEngineManually() {
        guard let alternate = alternateEngine else { return }
        triedEngines.insert(selectedEngine)
        playbackStarted = false
        overrideEngine = alternate
    }

    private func retryCurrentEngine() {
        // 真 reload 标记（闪黑判读）：宿主同址重试/手动
        // 重试在此 stop+重建子视图，与重缓冲（无此行、
        // 无新起播load）区分。
        CrashLogStore.breadcrumb(
            "宿主同址重试 stop重建surface reloadToken\(reloadToken + 1) playbackStarted\(playbackStarted) lastKnownPosition\(lastKnownPosition.isFinite ? Int(min(max(lastKnownPosition, 0), 86_400)) : 0)s")
        // 先停共享会话，避免复用已失败的 item/media，再重建子视图。
        systemController?.stop()
        aetherController?.stop()
        playbackStarted = false
        allEnginesFailed = false
        triedEngines = []
        // 重载后再失败须能再次请求宿主下一级重试/换线，
        // 不被同地址只请求一次的守卫挡死。
        autoLineRequestedURL = nil
        reloadToken += 1
    }

    var body: some View {
        Group {
            switch selectedEngine {
            case .system:
                AVPlayerContentView(
                    urlString: urlString,
                    headers: headers,
                    startPosition: childStartPosition,
                    onProgressChanged: handleProgress,
                    onPlaybackEnded: onPlaybackEnded,
                    onToggleFullScreen: onToggleFullScreen,
                    canPlayNext: canPlayNext,
                    onPlayNext: onPlayNext,
                    sharedController: systemController,
                    chromeContext: chromeContext,
                    danmakuTitle: danmakuTitle,
                    danmakuEpisode: danmakuEpisode,
                    danmakuCorrectedTitle: danmakuCorrectedTitle,
                    danmakuSeason: danmakuSeason,
                    danmakuEpisodeNumber: danmakuEpisodeNumber,
                    danmakuSiteEnabled: danmakuSiteEnabled,
                    theOtherDB: theOtherDB,
                    audioMode: audioMode,
                    audioInfo: audioInfo,
                    onShowAudioMode: onShowAudioMode,
                    onPlaybackFailed: handleEngineFailure,
                    onSwitchEngine: alternateEngine == nil ? nil : switchEngineManually,
                    onRetry: retryCurrentEngine
                )
            case .aether:
                AetherPlayerContentView(
                    urlString: urlString,
                    headers: headers,
                    sourceSubtitles: sourceSubtitles,
                    startPosition: childStartPosition,
                    onProgressChanged: handleProgress,
                    onPlaybackEnded: onPlaybackEnded,
                    onToggleFullScreen: onToggleFullScreen,
                    canPlayNext: canPlayNext,
                    onPlayNext: onPlayNext,
                    sharedController: aetherController,
                    chromeContext: chromeContext,
                    danmakuTitle: danmakuTitle,
                    danmakuEpisode: danmakuEpisode,
                    danmakuCorrectedTitle: danmakuCorrectedTitle,
                    danmakuSeason: danmakuSeason,
                    danmakuEpisodeNumber: danmakuEpisodeNumber,
                    danmakuSiteEnabled: danmakuSiteEnabled,
                    theOtherDB: theOtherDB,
                    passedEffectiveIntroSeconds:
                        effectiveIntroSeconds,
                    passedEffectiveOutroSeconds:
                        effectiveOutroSecondsHint,
                    audioMode: audioMode,
                    audioInfo: audioInfo,
                    onShowAudioMode: onShowAudioMode,
                    onPlaybackFailed: handleEngineFailure,
                    onSwitchEngine: alternateEngine == nil ? nil : switchEngineManually,
                    onRetry: retryCurrentEngine
                )
            }
        }
        .environment(\.colorScheme, .dark)
        .environment(\.playerChromeNextEpisode, onPlayNext.map {
            PlayerChromeNextEpisode(canPlayNext: canPlayNext, action: $0)
        })
        .id("\(selectedEngine.rawValue)-\(reloadToken)")
        .onAppear {
            if lastKnownURL == nil {
                lastKnownURL = urlString
            }
            refreshTheOtherDBIdentity()
            stopOtherEngines()
        }
        .onChange(of: theOtherDBIdentity) { _, _ in
            refreshTheOtherDBIdentity()
        }
        .onChange(of: theOtherDBIdentityHint) { _, _ in
            refreshTheOtherDBIdentity()
        }
        .onChange(of: selectedEngine) { _, _ in
            stopOtherEngines()
        }
        .onChange(of: urlString) { _, _ in
            // 换集/换线路后恢复设置内核，自动兜底重新计数。
            overrideEngine = nil
            triedEngines = []
            playbackStarted = false
            allEnginesFailed = false
            reloadToken = 0
            lastKnownPosition = 0
            lastDurationSeconds = 0
            lastKnownURL = urlString
            outroArmedURL = nil
            outroTriggeredURL = nil
            communityIntroSkippedURL = nil
            outroRetryAt = .distantPast
            autoLineRequestedURL = nil
            // 换集/换线刷新身份：详情身份续用、同集换线
            // 自解析签名复用不重查，切集按新集重解析。
            refreshTheOtherDBIdentity()
        }
        .onChange(of: hostReloadToken) { _, token in
            // 同地址经缓存重试：url 不变，强制重建引擎
            // load 同一（缓存代理）地址，childStartPosition
            // 以 lastKnownPosition 续播，不回片头。
            guard token != 0 else { return }
            retryCurrentEngine()
        }
        .task(id: "\(selectedEngine.rawValue)-\(urlString)-\(reloadToken)") {
            // 起播看门狗：25 秒进度没推进（无限缓冲/黑屏卡死）
            // 判定起播失败，进可见错误态（iOS 不跳内核）。
            // 已起播后中途卡顿不触发，避免误切。
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled, !playbackStarted else { return }
            handleEngineFailure()
        }
    }

    /// TheOtherDB 身份刷新：详情身份优先；缺失时用
    /// 提示自解析（片名+年份+英文名查 TMDB，季取
    /// 季提示、集优先集名解析限 1..集数，先按提示
    /// 身份查询、集元数据映射不同再修正重查）。同集
    /// 换线签名复用不重查；无匹配清键允许下次重试，
    /// 不阻塞播放（对齐 Android 同口径自写）。
    private func refreshTheOtherDBIdentity() {
        if let identity = theOtherDBIdentity {
            theOtherDBSelfTask?.cancel()
            theOtherDBIdentityURL = urlString
            logTheOtherDBSource(
                key: "detail|\(identity.cacheKey)",
                note: "TheOtherDB身份来源 详情 "
                    + "tmdb\(identity.tmdbId) "
                    + "\(identity.mediaType) "
                    + "S\(identity.season)E\(identity.episode)")
            theOtherDB.configure(identity: identity)
            return
        }
        guard let hint = theOtherDBIdentityHint,
              !hint.title.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        else {
            // 无提示：同址身份瞬时变 nil 保留会话，
            // 换集无身份清旧集防错位预览。
            if theOtherDBIdentityURL != urlString {
                theOtherDBIdentityURL = nil
                logTheOtherDBSource(
                    key: "none|\(urlString)",
                    note: "TheOtherDB身份来源 无")
                theOtherDB.configure(identity: nil)
            }
            return
        }
        let key = [hint.title, hint.year, hint.altName,
                   String(hint.episodeIndex),
                   String(hint.episodeCount),
                   hint.episodeName].joined(separator: "|")
        if key == theOtherDBSelfKey {
            if let resolved = theOtherDBSelfResolved,
               resolved.signature == key {
                theOtherDBIdentityURL = urlString
                theOtherDB.configure(
                    identity: resolved.identity)
            }
            return
        }
        theOtherDBSelfKey = key
        if let resolved = theOtherDBSelfResolved,
           resolved.signature == key {
            theOtherDBIdentityURL = urlString
            theOtherDB.configure(identity: resolved.identity)
            return
        }
        theOtherDB.configure(identity: nil)
        theOtherDBSelfTask?.cancel()
        theOtherDBSelfTask = Task { @MainActor in
            let match = await TmdbService.shared.match(
                name: hint.title, year: hint.year,
                altName: hint.altName)
            guard !Task.isCancelled,
                  theOtherDBSelfKey == key,
                  theOtherDBIdentity == nil else { return }
            guard let match else {
                // 无匹配清键：下次进入/换线可重试，
                // 本集手动标记与本地抽帧照常。
                theOtherDBSelfKey = nil
                logTheOtherDBSource(
                    key: "none|\(key)",
                    note: "TheOtherDB身份来源 无"
                        + "（自解析无匹配）")
                return
            }
            var season = 0
            var episode = 0
            if match.mediaType == "tv" {
                season = hint.seasonHint ?? 1
                let named = DetailEpisodeSheet
                    .extractEpisodeNumber(
                        from: hint.episodeName)
                if let named,
                   (1...max(hint.episodeCount, 1))
                    .contains(named) {
                    episode = named
                } else {
                    episode = hint.episodeIndex + 1
                }
            }
            @MainActor func publish(
                _ season: Int, _ episode: Int
            ) {
                let identity = TheOtherDBIdentity(
                    tmdbId: match.id,
                    mediaType: match.mediaType,
                    season: season, episode: episode)
                theOtherDBSelfResolved = (key, identity)
                theOtherDBIdentityURL = urlString
                logTheOtherDBSource(
                    key: "self|\(identity.cacheKey)",
                    note: "TheOtherDB身份来源 自解析 "
                        + "tmdb\(match.id) "
                        + "\(match.mediaType) "
                        + "S\(season)E\(episode)")
                theOtherDB.configure(identity: identity)
            }
            publish(season, episode)
            // 集元数据映射修正：序位映射与提示身份
            // 不同再重查，相同 configure 无操作。
            if match.mediaType == "tv",
               hint.episodeCount > 1,
               hint.episodeIndex < hint.episodeCount,
               let refs = DetailView.mapEpisodes(
                seasons: match.seasons ?? [],
                episodeCount: hint.episodeCount,
                seasonHint: hint.seasonHint),
               refs.indices.contains(hint.episodeIndex) {
                let ref = refs[hint.episodeIndex]
                if ref.season > 0, ref.episode > 0,
                   ref.season != season
                    || ref.episode != episode {
                    publish(ref.season, ref.episode)
                }
            }
        }
    }

    private func logTheOtherDBSource(
        key: String, note: String
    ) {
        guard theOtherDBLoggedKey != key else { return }
        theOtherDBLoggedKey = key
        AppDiagnosticStore.shared
            .appendSeekPreviewNote(note)
    }

    private func stopOtherEngines() {
        if selectedEngine != .system {
            systemController?.stop()
        }
        if selectedEngine != .aether {
            aetherController?.stop()
        }
    }
}

/// 基于系统 AVPlayer 的点播播放器实现
struct AVPlayerContentView: View {
    private static let supportedPlaybackRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0]
    let urlString: String
    var headers: [String: String] = [:]
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Bool)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    var sharedController: SystemPlayerSessionController? = nil
    var chromeContext: PlayerChromeContext? = nil
    /// 弹幕匹配用片名/集名与站点开关。
    var danmakuTitle: String = ""
    var danmakuEpisode: String = ""
    /// 弹幕 TMDB 校正标题与季/集映射（空/0 = 无 TMDB 匹配）。
    var danmakuCorrectedTitle: String = ""
    var danmakuSeason: Int = 0
    var danmakuEpisodeNumber: Int = 0
    var danmakuSiteEnabled: Bool = true
    /// TheOtherDB 会话（服务器预览优先，本地抽帧兜底）。
    var theOtherDB: TheOtherDBSession? = nil
    var audioMode: Binding<Bool>? = nil
    var audioInfo: AudioModeInfo? = nil
    var onShowAudioMode: (() -> Void)? = nil
    var onPlaybackFailed: (() -> Void)? = nil
    var onSwitchEngine: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    @AppStorage(HawkConfig.PLAY_SPEED) private var savedPlaybackRate = 1.0
    @AppStorage(HawkConfig.DANMAKU_ON) private var danmakuOn = true
    @AppStorage(HawkConfig.SEEK_PREVIEW_THUMBNAIL)
    private var seekPreviewThumbnail = true
    @StateObject private var danmakuLoader = DanmakuLoader()
    @StateObject private var chrome = PlayerChromeState()
    @StateObject private var seekPreview = SeekPreviewThumbnailProvider()
    @State private var serverPreviewImage: PlatformImage?
    @State private var serverPreviewBucket: Int?
    @State private var serverPreviewTask: Task<Void, Never>?
    @State private var player: AVPlayer?
    @State private var playbackEndObserver: NSObjectProtocol?
    @State private var playbackFailedObserver: NSObjectProtocol?
    @State private var timeObserverToken: Any?

    // UI 状态
    @State private var isPlaying = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var bufferedSeconds: Double?
    @State private var bufferingText: String?
    @State private var scrubPreviewSeconds: Double?
    @State private var volume: Double = 1.0
    @State private var rate: Float = 1.0
    @State private var isBoosting = false
    @State private var isPreparing = true
    @State private var playbackError: String?
    /// 实际视频尺寸（标题第二行分辨率）；切集/换源先回 0 X 0。
    @State private var videoSize: CGSize = .zero
    /// 左下网速胶囊（accessLog observedBitrate，约 1 秒刷新）。
    @State private var netSpeedText = "0B/s"
    @State private var netSpeedMeter = NetSpeedMeter()
    /// 徽章运行时候选（轨道 formatDescriptions，约 1 秒刷新，
    /// 变化才写，避免徽章行反复重匹配）。
    @State private var badgeRuntimeSources: [String] = []
    @State private var showDanmakuSettings = false
    @State private var playerObservers: [NSKeyValueObservation] = []
    @State private var ownedSubtitles = SystemSubtitleController()
    private var subtitles: SystemSubtitleController { sharedController?.subtitles ?? ownedSubtitles }
    @State private var sleepPreventionOwner = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @State private var videoZoomScale: CGFloat = 1.0
    /// 画面适配方式（播放设置 PLAY_SCALE）：适应屏幕/填满屏幕/拉伸填满（Rex 三档）；
    /// 播放器内切换与设置页共用同一键，跨集保留。
    @State private var playScaleRaw = 0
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
    }
    private func savePlayAspectForShow() {
        aspectFromSavedOrUser = true
        aspectLoadedKeys = Set(aspectShowNames.map(AppSettings.aspectShowKey)
            .filter { !$0.isEmpty })
        AppSettings.setPlayAspect(shows: aspectShowNames,
                                  scale: playScaleRaw, ratio: playAspectRatioRaw)
    }
    /// 服务器雪碧图预览：分片预拉后同步查缓存上屏；
    /// 同桶不重启任务，图回来按最新位置取图不丢弃
    /// （旧版每帧 cancel+现拉，恒被桶守卫丢弃）。
    private func requestServerPreview(seconds: Double?) {
        guard seekPreviewThumbnail, let seconds,
              let theOtherDB, theOtherDB.hasSprite else {
            if seconds == nil {
                serverPreviewTask?.cancel()
                serverPreviewTask = nil
                serverPreviewImage = nil
                serverPreviewBucket = nil
            }
            return
        }
        let bucket = Int(seconds / 5)
        if let image = theOtherDB.cachedPreviewImage(
            seconds: seconds) {
            serverPreviewImage = image
            serverPreviewBucket = bucket
            return
        }
        guard serverPreviewBucket != bucket
                || serverPreviewTask == nil else { return }
        serverPreviewBucket = bucket
        serverPreviewTask?.cancel()
        serverPreviewTask = Task { @MainActor in
            let image = await theOtherDB.previewImage(
                seconds: seconds)
            guard !Task.isCancelled,
                  let current = scrubPreviewSeconds
            else { return }
            if let latest = theOtherDB.cachedPreviewImage(
                seconds: current) {
                serverPreviewImage = latest
                serverPreviewBucket = Int(current / 5)
            } else if let image,
                      Int(current / 5) == bucket {
                serverPreviewImage = image
            } else if image == nil {
                // 服务器真失败才本地兜底一次（有雪碧图
                // 时本地请求已被独占关掉）。
                seekPreview.request(
                    seconds: current,
                    enabled: seekPreviewThumbnail
                        && duration > 0)
            }
        }
    }
    private var playScale: PlayScaleMode { PlayScaleMode.from(raw: playScaleRaw) }
    /// 画面比例（PLAY_ASPECT_RATIO）：原始/16:9/4:3/21:9，与适配方式组合。
    @State private var playAspectRatioRaw = 0
    private var playAspectRatio: PlayAspectRatioMode {
        PlayAspectRatioMode.from(raw: playAspectRatioRaw)
    }
    // 音轨（audible 组）
    @State private var audioGroup: AVMediaSelectionGroup?
    @State private var audioOptions: [AVMediaSelectionOption] = []
    @State private var selectedAudioTrackID: Int?

    private var isFullScreen: Bool { chromeContext?.isFullScreen == true }

    var body: some View {
        ZStack {
            Color.black
            if let player = player {
                #if os(iOS)
                AVPlayerLayerView(player: player, playScale: playScale)
                .playAspectRatioFrame(playAspectRatio)
                .scaleEffect(videoZoomScale)
                #else
                PlatformVideoPlayer(player: player)
                .playAspectRatioFrame(playAspectRatio)
                #endif
            }
        }
        .overlay {
            if danmakuOn, danmakuSiteEnabled, audioMode?.wrappedValue != true {
                DanmakuOverlay(items: danmakuLoader.items,
                               currentTime: currentTime, isPlaying: isPlaying,
                               playbackRate: Double(rate))
            }
        }
        #if !os(iOS)
        .onTapGesture(count: 2) {
            onToggleFullScreen?()
        }
        .onTapGesture(count: 1) {
            chrome.toggleControls()
        }
        #endif
        .overlay {
            SystemPlayerKeyboardCaptureView(
                onLeft: { seek(by: -seekStep) },
                onRight: { seek(by: seekStep) },
                onTogglePlayPause: { togglePlayPause() },
                onToggleFullScreen: { onToggleFullScreen?() },
                onVolumeDown: { chrome.wake(); adjustVolume(by: -volumeStep) },
                onVolumeUp: { chrome.wake(); adjustVolume(by: volumeStep) }
            )
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
        }
        #if os(iOS)
        // 手势面在控制栏之下：控制栏按钮先命中，空白区
        // 穿透到 UIKit 手势面（单击隐藏/双击暂停靠真实
        // bounds 判定；压在控制栏上靠转发命中会吞掉
        // SwiftUI 按钮，手机按键全失效，2026-12-21）。
        .overlay {
            PlayerGestureLayer(
                onSeekPreview: { seconds in
                    scrubPreviewSeconds = seconds
                    seekPreview.request(
                        seconds: seconds,
                        enabled: seekPreviewThumbnail && duration > 0 && !(theOtherDB?.hasSprite ?? false))
                    requestServerPreview(seconds: seconds)
                },
                onSeekCommit: { seek(to: $0) },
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
                seekPreviewImage: seekPreviewThumbnail
                    ? serverPreviewImage ?? seekPreview.image : nil,
                seekPreviewEnabled: seekPreviewThumbnail,
                controlsVisible: chrome.showControls,
                popupPresented: chrome.popupPresented,
                isFullScreen: isFullScreen,
                enabled: audioMode?.wrappedValue != true,
                centerPlayButtonVisible: chrome.centerPlayButtonVisible && !isPlaying,
                lockButtonVisible: chrome.lockButtonVisible,
                errorPresented: playbackError != nil,
                currentTime: currentTime,
                duration: duration
            )
        }
        #endif
        .overlay {
            if audioMode?.wrappedValue != true {
            PlayerChromeOverlay(
                state: chrome,
                context: chromeContext,
                model: chromeModel,
                actions: chromeActions
            ) {
                SubtitleMenu(state: subtitles.state, iconOnly: isFullScreen) { selection in
                    chrome.wake()
                    subtitles.select(selection)
                }
            }
            }
        }
        // 音频层必须在手势面/控制栏之上（同控制栏口径）：
        // 音频时手势面停用、hitTest 返回 nil，但 iPad 上
        // SwiftUI overlay 容器仍吞掉下层命中，音频返回钮
        // 点了没反应（2026-12-21 iPad 实证；控制栏提到
        // 手势面之上后按键恢复，音频层漏了同一步）。
        // 音频/控制栏互斥显隐，提层不改画面。
        .overlay {
            if audioMode?.wrappedValue == true, let audioInfo {
                AudioModeView(info: audioInfo, playback: AudioModePlayback(
                    isPlaying: isPlaying, isPreparing: isPreparing,
                    currentTime: currentTime, duration: duration, rate: rate,
                    onTogglePlayPause: { togglePlayPause() },
                    onSeekTo: { seek(to: $0) },
                    onSelectRate: { setPlaybackRate($0) }))
            }
        }
        // 弹幕弹窗走播放器内 overlay（非系统 sheet）：系统
        // sheet dimming 会把整屏压黑且 SwiftUI 关不掉，
        // overlay 单层轻 scrim 下播放画面保留可见。
        .danmakuSettingsOverlay(
            isPresented: $showDanmakuSettings,
            loader: danmakuLoader,
            // 在线搜索预填优先 TMDB 校正标题/映射集号。
            title: danmakuCorrectedTitle.isEmpty
                ? danmakuTitle : danmakuCorrectedTitle,
            episode: danmakuEpisodeNumber > 0
                ? "第\(danmakuEpisodeNumber)集" : danmakuEpisode,
            danmakuOn: $danmakuOn,
            onPresentedChange: { chrome.setPopupPresented($0) })
        .onChange(of: danmakuOn) { _, on in
            if on { loadDanmaku() }
        }
        #if os(iOS)
        .onChange(of: audioMode?.wrappedValue) { _, audio in
            guard isFullScreen else { return }
            if audio == true {
                PlayerOrientation.enterAudioMode()
            } else {
                PlayerOrientation.exitAudioModeToVideo()
            }
        }
        #endif
        // 切集时地址先变、片名/集名后到（或反之）：任一变化都重拉，
        // Loader 按 key 去重，同集不重复请求。
        .onChange(of: chromeContext?.showName) { _, _ in loadPlayAspectForShow() }
        .onChange(of: danmakuTitle) { _, _ in loadDanmaku() }
        .onChange(of: danmakuEpisode) { _, _ in loadDanmaku() }
        // TMDB 匹配迟到/集映射补齐：以校正档重拉（旧弹幕保留
        // 至新结果落地，Loader key 含校正信息防同 key 吞掉）。
        .onChange(of: danmakuCorrectedTitle) { _, _ in
            loadPlayAspectForShow()
            loadDanmaku()
        }
        .onChange(of: danmakuEpisodeNumber) { _, _ in loadDanmaku() }
        .onContinuousHover { phase in
            switch phase {
            case .active(_): chrome.wake()
            case .ended: break
            }
        }
        .onAppear {
            #if os(iOS)
            if isFullScreen {
                // 详情音乐键直进音频：默认竖屏，不先抢横屏；
                // 播放器入口进音频走下方 onChange 同口径。
                if audioMode?.wrappedValue == true {
                    PlayerOrientation.enterAudioMode()
                } else {
                    PlayerOrientation.allowLandscape()
                }
            }
            #endif
            PlayerAudioSession.activate()
            loadPlayAspectForShow()
            syncRateFromSettings()
            setupPlayer()
            seekPreview.configure(urlString: urlString, headers: headers)
            loadDanmaku()
            chrome.wake()
            chrome.setPlaying(isPlaying)
            // 前台不写 Now Playing，切后台才写（灵动岛）。
            #if os(macOS)
            PlaybackSleepPreventer.shared.setPlaybackActive(isPlaying, owner: sleepPreventionOwner)
            #endif
        }
        .onChange(of: urlString) { _, _ in
            endBoost()
            scrubPreviewSeconds = nil
            syncRateFromSettings()
            setupPlayer()
            seekPreview.configure(urlString: urlString, headers: headers)
            loadDanmaku()
            // 切集/换线不 wake：保持切集前显隐，自动切集
            // 后不弹控制栏，点击屏幕才出（toggleControls）。
        }
        .onChange(of: audioInfo?.posterURL) { _, url in
            // 切歌封面跟随锁屏（前台 owner 已清时内部忽略）。
            PlayerNowPlaying.shared.updateArtwork(
                owner: sleepPreventionOwner, artworkURL: url)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // 回前台不清音频会话（同 Aether 路径）。
                PlayerNowPlaying.shared.end(
                    owner: sleepPreventionOwner,
                    deactivateSession: false)
            } else {
                beginNowPlaying()
            }
        }
        .onChange(of: headers) { _, _ in
            syncRateFromSettings()
            setupPlayer()
        }
        .onChange(of: isPlaying) { _, playing in
            chrome.setPlaying(playing)
            PlayerIdleTimer.shared.setActive(playing, owner: sleepPreventionOwner)
            updateNowPlaying()
            #if os(iOS)
            // 系统内核起播即进场横屏落定，解除方向拦截。
            if playing, isFullScreen {
                PlayerOrientation.markEntrySettled()
            }
            #endif
            #if os(macOS)
            PlaybackSleepPreventer.shared.setPlaybackActive(playing, owner: sleepPreventionOwner)
            #endif
        }
        .onDisappear {
            endBoost()
            scrubPreviewSeconds = nil
            // 画面适配会话标记随播放页退出清零：视图若被
            // 复用播另一部剧，不把本剧手设迁移过去。
            aspectLoadedKeys = []
            aspectFromSavedOrUser = false
            #if os(macOS)
            PlaybackSleepPreventer.shared.end(owner: sleepPreventionOwner)
            #endif
            PlayerIdleTimer.shared.end(owner: sleepPreventionOwner)
            PlayerNowPlaying.shared.end(owner: sleepPreventionOwner)
            #if os(iOS)
            // 兜底恢复：正常退出已在关 cover 前恢复竖屏
            // （见 DetailView 出场时序），此处防异常消失漏恢复。
            // 音频中切内核重建不恢复（保存的视频方向要留给
            // 退出音频）；关播放路径已在关 cover 前 restore。
            if isFullScreen, audioMode?.wrappedValue != true {
                PlayerOrientation.restore()
            }
            #endif
            seekPreview.cancel()
            cleanupPlayer(keepSharedPlayer: sharedController != nil)
        }
    }

    // MARK: - Chrome 模型/动作

    private func loadDanmaku() {
        danmakuLoader.load(title: danmakuTitle, episode: danmakuEpisode,
                           correctedTitle: danmakuCorrectedTitle,
                           season: danmakuSeason,
                           episodeNumber: danmakuEpisodeNumber,
                           enabled: danmakuSiteEnabled)
    }

    private var chromeModel: PlayerChromeModel {
        var model = PlayerChromeModel()
        model.isPlaying = isPlaying
        model.currentTime = scrubPreviewSeconds ?? currentTime
        model.duration = duration
        model.bufferedSeconds = bufferedSeconds
        model.rate = rate
        model.rates = Self.supportedPlaybackRates
        model.isPreparing = isPreparing
        model.bufferingText = bufferingText
        model.errorMessage = playbackError
        model.danmakuOn = danmakuOn
        model.danmakuStatusText = danmakuSiteEnabled
            ? danmakuLoader.status.text : "本站配置已关闭弹幕"
        model.danmakuStatusPersistent = danmakuSiteEnabled
            && danmakuLoader.status.isProblem
        model.videoSizeLine = VideoSizeLine.format(videoSize)
        model.netSpeedText = netSpeedText
        model.badgeRuntimeSources = badgeRuntimeSources
        model.badgeMediaURL = urlString
        if videoSize.width > 0, videoSize.height > 0 {
            model.badgeVideoSizeText =
                "\(Int(videoSize.width.rounded()))x\(Int(videoSize.height.rounded()))"
            model.badgeVideoQualityText = VideoSizeLine.qualityTag(
                shortSide: Int(min(videoSize.width, videoSize.height).rounded()))
        }
        model.audioTracks = audioOptions.enumerated().map {
            PlayerTrackChoice(id: $0.offset, name: $0.element.displayName)
        }
        model.selectedAudioTrackID = selectedAudioTrackID
        model.playScale = playScale
        model.playAspectRatio = playAspectRatio
        #if os(iOS)
        model.screenshotAvailable = isFullScreen
        #endif
        model.seekPreviewEnabled = seekPreviewThumbnail
        model.seekPreviewImage = seekPreviewThumbnail
            ? serverPreviewImage ?? seekPreview.image : nil
        return model
    }

    private var chromeActions: PlayerChromeActions {
        var actions = PlayerChromeActions()
        actions.onTogglePlayPause = { togglePlayPauseWithOSD() }
        actions.onSeekBy = { offset in
            seek(by: offset)
            chrome.showOSD(icon: offset < 0 ? "gobackward.10" : "goforward.10",
                           text: offset < 0 ? "-10s" : "+10s")
        }
        actions.onSeekTo = { seek(to: $0) }
        actions.onScrubbing = { seconds in
            scrubPreviewSeconds = seconds
            seekPreview.request(
                seconds: seconds,
                enabled: seekPreviewThumbnail && duration > 0 && !(theOtherDB?.hasSprite ?? false))
            // 服务器雪碧图优先，本地抽帧兜底（同手势面）。
            requestServerPreview(seconds: seconds)
        }
        actions.onSelectRate = { setPlaybackRate($0) }
        actions.onToggleFullScreen = onToggleFullScreen
        // 点按弹幕键出液态玻璃设置弹窗，开关在弹窗内；
        // 弹窗内开开关经 onChange(of: danmakuOn) 触发 loadDanmaku。
        actions.onShowDanmakuSettings = { showDanmakuSettings = true }
        actions.onSelectAudioTrack = { selectAudioTrack(id: $0) }
        actions.onSelectPlayScale = { mode in
            playScaleRaw = mode.rawValue
            savePlayAspectForShow()
            chrome.showOSD(text: "画面适配：\(mode.title)")
        }
        actions.onSelectPlayAspectRatio = { mode in
            playAspectRatioRaw = mode.rawValue
            savePlayAspectForShow()
            chrome.showOSD(text: "画面比例：\(mode.title)")
        }
        #if os(iOS)
        actions.onScreenshot = { takeScreenshot() }
        actions.onRotate = { PlayerOrientation.rotate() }
        #endif
        actions.onRetry = onRetry
        actions.onSwitchEngine = onSwitchEngine
        actions.onShowAudioMode = audioInfo == nil ? nil : onShowAudioMode
        actions.onInteract = { chrome.wake() }
        return actions
    }

    private func handleDoubleTap(_ zone: PlayerDoubleTapZone) {
        switch zone {
        case .left:
            seek(by: -seekStep)
            chrome.showOSD(icon: "gobackward.\(Int(seekStep))",
                           text: "-\(Int(seekStep))s")
        case .right:
            seek(by: seekStep)
            chrome.showOSD(icon: "goforward.\(Int(seekStep))",
                           text: "+\(Int(seekStep))s")
        case .center:
            togglePlayPauseWithOSD()
        }
    }

    private func startBoost() {
        guard let player, player.rate > 0, !isBoosting else { return }
        isBoosting = true
        // 长按倍速（播放设置，默认 3x，最高 4 倍）；不落盘、不覆盖默认倍速，松开恢复。
        let speed = Float(AppSettings.longPressSpeed)
        player.rate = speed
        chrome.showOSD(icon: "forward.fill", text: String(format: "%.1fx", speed), persistent: true)
    }

    private func endBoost() {
        guard isBoosting else { return }
        isBoosting = false
        chrome.clearOSD()
        if let player, player.rate > 0 {
            player.rate = rate
        }
    }

    #if os(iOS)
    private func takeScreenshot() {
        guard let item = player?.currentItem else { return }
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let time = item.currentTime()
        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, cgImage, _, result, _ in
            Task { @MainActor in
                if result == .succeeded, let cgImage {
                    let message = await PlayerPhotoSaver.save(UIImage(cgImage: cgImage))
                    chrome.showOSD(icon: "camera.fill", text: message)
                } else {
                    chrome.showOSD(icon: "camera.fill", text: "截图失败（当前流不支持抓帧）")
                }
            }
        }
    }
    #endif

    // MARK: - Now Playing

    private func beginNowPlaying() {
        PlayerNowPlaying.shared.begin(
            owner: sleepPreventionOwner,
            title: chromeContext?.title ?? "",
            subtitle: audioInfo?.episode ?? chromeContext?.subtitle ?? "",
            artworkURL: audioInfo?.posterURL,
            actions: PlayerRemoteActions(
                onPlay: { if let player { playAtPreferredRate(player) } },
                onPause: { player?.pause() },
                onToggle: { togglePlayPause() },
                onSeekBy: { seek(by: $0) },
                onSeekTo: { seek(to: $0) },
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
            isPlaying: isPlaying,
            elapsed: currentTime,
            duration: duration,
            rate: rate
        )
    }

    // MARK: - 音轨

    private func loadAudioTracks(for item: AVPlayerItem) {
        Task { @MainActor in
            let group = try? await item.asset.loadMediaSelectionGroup(for: .audible)
            guard player?.currentItem === item else { return }
            audioGroup = group
            audioOptions = group?.options.filter(\.isPlayable) ?? []
            if let group {
                selectedAudioTrackID = item.currentMediaSelection
                    .selectedMediaOption(in: group)
                    .flatMap { audioOptions.firstIndex(of: $0) }
            } else {
                selectedAudioTrackID = nil
            }
        }
    }

    private func selectAudioTrack(id: Int) {
        guard let item = player?.currentItem, let audioGroup,
              audioOptions.indices.contains(id) else { return }
        item.select(audioOptions[id], in: audioGroup)
        selectedAudioTrackID = id
        chrome.showOSD(icon: "waveform", text: audioOptions[id].displayName)
    }

    private func setupPlayer() {
        guard let url = Self.sanitizedURL(from: urlString) else {
            playbackError = "播放地址无效"
            onPlaybackFailed?()
            return
        }
        let targetURLString = url.absoluteString
        let preferredRate = normalizedSavedPlaybackRate
        rate = preferredRate
        playbackError = nil

        if let sharedController,
           sharedController.mediaURLString == targetURLString,
           sharedController.mediaHeaders == headers,
           let sharedPlayer = sharedController.player {
            cleanupPlayer(keepSharedPlayer: true)
            player = sharedPlayer
            applyPreferredPlaybackRate(to: sharedPlayer)
            bindPlayerObservers(for: sharedPlayer)
            reportProgress(for: sharedPlayer)
            return
        }

        // 切集/换源先回 0 X 0，不残留上一集分辨率/网速/徽章事实。
        videoSize = .zero
        netSpeedText = "0B/s"
        badgeRuntimeSources = []
        // 清理旧播放器
        cleanupPlayer()

        // Spider 播放结果可能要求 User-Agent、Referer 或 Cookie。
        let options: [String: Any]? = headers.isEmpty
            ? nil
            : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        asset.resourceLoader.setDelegate(nil, queue: nil)
        let playerItem = AVPlayerItem(asset: asset)
        // 预缓冲开时按上限换算向前缓冲（系统引擎无落盘，
        // HLS 落盘靠本地缓存代理分片文件）；关时 0=系统默认。
        playerItem.preferredForwardBufferDuration =
            AppSettings.prebufferToFile
                ? PrebufferCacheService.shared.bufferDurations().preferred
                : 0
        let newPlayer = AVPlayer(playerItem: playerItem)
        newPlayer.defaultRate = preferredRate
        // 后台/锁屏继续播放（配合 UIBackgroundModes=audio）。
        newPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        if let sharedController {
            sharedController.setPlayer(newPlayer, urlString: targetURLString, headers: headers)
        }

        player = newPlayer
        bindPlayerObservers(for: newPlayer)
        startPlayback(for: newPlayer)
    }

    /// 将原始 URL 字符串转换为合法的 URL，处理未编码的特殊字符。
    private static func sanitizedURL(from urlString: String) -> URL? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed) {
            return url
        }
        // 尝试对整个字符串进行百分号编码（保留已编码部分）
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: encoded) {
            return url
        }
        return nil
    }

    private func bindPlayerObservers(for player: AVPlayer) {
        playerObservers = [
            player.observe(\.timeControlStatus, options: [.new]) { p, _ in
                let status = p.timeControlStatus
                DispatchQueue.main.async { isPlaying = status == .playing }
            },
            player.observe(\.reasonForWaitingToPlay, options: [.new]) { p, _ in
                let reason = p.reasonForWaitingToPlay
                DispatchQueue.main.async { isPreparing = reason != nil }
            },
            player.observe(\.volume, options: [.new]) { p, _ in
                let vol = Double(p.volume)
                DispatchQueue.main.async { volume = vol }
            },
            player.observe(\.rate, options: [.new]) { p, _ in
                let currentRate = p.rate
                guard currentRate > 0 else { return }
                DispatchQueue.main.async {
                    // 长按 2 倍速不落盘、不覆盖用户倍速。
                    guard !isBoosting else { return }
                    let normalized = Self.normalizedPlaybackRate(from: currentRate)
                    rate = normalized
                    if abs(savedPlaybackRate - Double(normalized)) > 0.001 {
                        savedPlaybackRate = Double(normalized)
                    }
                }
            }
        ]
        // 监听 AVPlayerItem 状态，捕获加载失败的具体原因
        if let item = player.currentItem {
            subtitles.showKey = aspectShowKey
            subtitles.bind(to: item)
            loadAudioTracks(for: item)
            let itemObserver = item.observe(\.status, options: [.new]) { observedItem, _ in
                if observedItem.status == .failed {
                    let errorDesc = observedItem.error?.localizedDescription ?? "未知错误"
                    DispatchQueue.main.async {
                        isPreparing = false
                        playbackError = errorDesc
                        onPlaybackFailed?()
                    }
                } else if observedItem.status == .readyToPlay {
                    DispatchQueue.main.async {
                        playbackError = nil
                    }
                }
            }
            playerObservers.append(itemObserver)
            // 实际视频尺寸（presentationSize 已含旋转显示方向），
            // 只认当前 item，切集重置后由新 item 重新上报。
            if item.presentationSize.width > 0 {
                videoSize = item.presentationSize
            }
            let sizeObserver = item.observe(\.presentationSize, options: [.new]) { observedItem, _ in
                let size = observedItem.presentationSize
                DispatchQueue.main.async {
                    guard player.currentItem === observedItem, size.width > 0 else { return }
                    videoSize = size
                }
            }
            playerObservers.append(sizeObserver)
        }
        observePlaybackProgress(for: player)
        observePlaybackEnd(for: player)
        isPlaying = player.timeControlStatus == .playing
        isPreparing = player.reasonForWaitingToPlay != nil
        volume = Double(player.volume)
        rate = normalizedSavedPlaybackRate
    }

    private func detachPlayerObservers() {
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let observer = playbackEndObserver {
            NotificationCenter.default.removeObserver(observer)
            playbackEndObserver = nil
        }
        if let observer = playbackFailedObserver {
            NotificationCenter.default.removeObserver(observer)
            playbackFailedObserver = nil
        }
        playerObservers.forEach { $0.invalidate() }
        playerObservers.removeAll()
    }

    private func cleanupPlayer(keepSharedPlayer: Bool = false) {
        let currentPlayer = player
        detachPlayerObservers()

        guard let currentPlayer else { return }
        if keepSharedPlayer, sharedController?.player === currentPlayer {
            player = nil
            return
        }
        subtitles.reset()

        currentPlayer.pause()
        if sharedController?.player === currentPlayer {
            sharedController?.player = nil
            sharedController?.mediaURLString = nil
        }
        player = nil
        // replaceCurrentItem(with: nil) 在播放网络流时会阻塞主线程，移到后台
        DispatchQueue.global(qos: .utility).async {
            currentPlayer.replaceCurrentItem(with: nil)
        }
    }

    private func startPlayback(for player: AVPlayer) {
        let target = max(startPosition, 0)

        if target > 0 {
            let seekTime = CMTime(seconds: target, preferredTimescale: 600)
            player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                reportProgress(for: player)
                playAtPreferredRate(player)
            }
        } else {
            playAtPreferredRate(player)
        }
    }

    private func togglePlayPause() {
        guard let player = player else { return }
        if player.rate == 0 {
            playAtPreferredRate(player)
        } else {
            player.pause()
        }
    }

    private func togglePlayPauseWithOSD() {
        let willPlay = player?.rate == 0
        togglePlayPause()
        chrome.showOSD(icon: willPlay ? "play.fill" : "pause.fill")
    }

    private func observePlaybackEnd(for player: AVPlayer) {
        guard let item = player.currentItem else { return }

        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            _ = onPlaybackEnded?()
        }
        playbackFailedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            isPreparing = false
            playbackError = error?.localizedDescription ?? "播放中断"
            onPlaybackFailed?()
        }
    }

    private func observePlaybackProgress(for player: AVPlayer) {
        let interval = CMTime(seconds: 1, preferredTimescale: 2)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { _ in
            reportProgress(for: player)
        }
    }

    private func reportProgress(for player: AVPlayer?) {
        guard let player else { return }
        let current = player.currentTime().seconds
        guard current.isFinite, current >= 0 else { return }

        if scrubPreviewSeconds == nil {
            self.currentTime = current
        }

        let rawDuration = player.currentItem?.duration.seconds
        if let rawDuration, rawDuration.isFinite, rawDuration >= 0 {
            self.duration = rawDuration
        }
        updateBufferingInfo(for: player)
        updateNowPlaying()
        onProgressChanged?(current, duration > 0 ? duration : nil)
    }

    /// 缓冲段（loadedTimeRanges 末端）与网速（accessLog observedBitrate）/缓冲百分比。
    private func updateBufferingInfo(for player: AVPlayer) {
        guard let item = player.currentItem else { return }
        let bufferedEnd = item.loadedTimeRanges
            .map { $0.timeRangeValue.end.seconds }
            .filter { $0.isFinite }
            .max()
        bufferedSeconds = bufferedEnd

        // 网速胶囊：Rex 同口径 3 秒窗口上游到达
        // 字节平均（含预缓存/预载，本地命中不计）；
        // 未经代理直连时回退 observedBitrate。
        let upstreamRate = netSpeedMeter.rate(
            cumulativeBytes: SparseMediaCache.shared
                .upstreamReceivedBytesSnapshot()) ?? 0
        if upstreamRate > 0 {
            netSpeedText = NetSpeedFormat.display(
                bytesPerSecond: upstreamRate)
        } else if let event = item.accessLog()?.events.last,
                  event.observedBitrate > 0 {
            netSpeedText = NetSpeedFormat.display(
                bytesPerSecond: event.observedBitrate / 8)
        } else {
            netSpeedText = "0B/s"
        }

        var parts: [String] = []
        if let event = item.accessLog()?.events.last, event.observedBitrate > 0 {
            let mbps = event.observedBitrate / 1_000_000
            parts.append(mbps >= 1
                ? String(format: "%.1f Mbps", mbps)
                : String(format: "%.0f Kbps", event.observedBitrate / 1_000))
        }
        if let bufferedEnd, duration > 0 {
            let percent = Int(min(max(bufferedEnd / duration, 0), 1) * 100)
            parts.append("已缓冲 \(percent)%")
        }
        bufferingText = parts.isEmpty ? nil : parts.joined(separator: " · ")
        refreshBadgeRuntimeSources(item: item)
    }

    /// 徽章运行时事实（系统内核）：启用音视频轨的
    /// formatDescriptions——编码 fourcc、色彩 transfer、位深、
    /// 帧率、码率、采样率、声道；尺寸用 presentationSize。
    private func refreshBadgeRuntimeSources(item: AVPlayerItem) {
        var facts = BadgeRuntimeFacts()
        facts.width = Int(videoSize.width.rounded())
        facts.height = Int(videoSize.height.rounded())
        let enabled = item.tracks.filter { $0.isEnabled }
        if let video = enabled.first(where: {
            $0.assetTrack?.mediaType == .video
        })?.assetTrack {
            if facts.width <= 0 {
                let size = video.naturalSize.applying(video.preferredTransform)
                facts.width = Int(abs(size.width).rounded())
                facts.height = Int(abs(size.height).rounded())
            }
            facts.frameRate = Double(video.nominalFrameRate)
            facts.videoBitrate = Int(video.estimatedDataRate)
            if let desc = video.formatDescriptions.first.map({ $0 as! CMFormatDescription }) {
                facts.videoCodecRaw = Self.fourCCString(
                    CMFormatDescriptionGetMediaSubType(desc))
                let extensions = (CMFormatDescriptionGetExtensions(desc)
                    as? [String: Any]) ?? [:]
                let transfer = extensions[
                    kCMFormatDescriptionExtension_TransferFunction as String]
                    as? String ?? ""
                let primaries = extensions[
                    kCMFormatDescriptionExtension_ColorPrimaries as String]
                    as? String ?? ""
                facts.dynamicRangeRaw = [transfer, primaries]
                    .filter { !$0.isEmpty }.joined(separator: " ")
                if let bits = extensions["BitsPerComponent"] as? NSNumber {
                    facts.bitDepth = bits.intValue
                }
            }
        }
        if let audio = enabled.first(where: {
            $0.assetTrack?.mediaType == .audio
        })?.assetTrack {
            facts.audioBitrate = Int(audio.estimatedDataRate)
            if let desc = audio.formatDescriptions.first.map({ $0 as! CMFormatDescription }) {
                facts.audioCodecRaw = Self.fourCCString(
                    CMFormatDescriptionGetMediaSubType(desc))
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                    facts.sampleRate = Int(asbd.pointee.mSampleRate.rounded())
                    facts.channels = Int(asbd.pointee.mChannelsPerFrame)
                }
            }
        }
        let sources = BadgeRuntimeSources.candidates(facts: facts,
                                                     urlString: urlString)
        if sources != badgeRuntimeSources {
            badgeRuntimeSources = sources
        }
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff), UInt8(code & 0xff),
        ]
        return String(bytes: bytes, encoding: .ascii)?
            .trimmingCharacters(in: .whitespaces) ?? ""
    }

    private var seekStep: Double {
        let saved = UserDefaults.standard.integer(forKey: HawkConfig.PLAY_TIME_STEP)
        return Double(saved > 0 ? saved : 10)
    }

    private var volumeStep: Double { 0.1 }

    private func normalizedSavedPlaybackRateValue() -> Float {
        Self.normalizedPlaybackRate(from: Float(savedPlaybackRate))
    }

    private var normalizedSavedPlaybackRate: Float {
        normalizedSavedPlaybackRateValue()
    }

    private static func normalizedPlaybackRate(from raw: Float) -> Float {
        guard !supportedPlaybackRates.isEmpty else { return 1.0 }
        return supportedPlaybackRates.min(by: { abs($0 - raw) < abs($1 - raw) }) ?? 1.0
    }

    private func syncRateFromSettings() {
        rate = normalizedSavedPlaybackRate
    }

    private func setPlaybackRate(_ value: Float) {
        let normalized = Self.normalizedPlaybackRate(from: value)
        rate = normalized
        savedPlaybackRate = Double(normalized)
        guard let player else { return }
        player.defaultRate = normalized
        if player.rate > 0, !isBoosting {
            player.rate = normalized
        }
    }

    private func applyPreferredPlaybackRate(to player: AVPlayer) {
        let normalized = normalizedSavedPlaybackRate
        rate = normalized
        player.defaultRate = normalized
        if player.rate > 0 {
            player.rate = normalized
        }
    }

    private func playAtPreferredRate(_ player: AVPlayer) {
        let normalized = normalizedSavedPlaybackRate
        rate = normalized
        player.defaultRate = normalized
        player.playImmediately(atRate: normalized)
    }

    private func seek(to seconds: Double) {
        guard let player = player else { return }
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func seek(by offset: Double) {
        guard let player else { return }

        let current = player.currentTime().seconds
        guard current.isFinite else { return }
        let wasPlaying = player.rate != 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate

        var target = max(current + offset, 0)
        if let duration = player.currentItem?.duration.seconds, duration.isFinite {
            target = min(target, duration)
        }

        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { _ in
            reportProgress(for: player)
            if wasPlaying {
                playAtPreferredRate(player)
            }
        }
    }

    private func adjustVolume(by delta: Double) {
        guard let player else { return }
        let current = Double(player.volume)
        let target = min(max(current + delta, 0), 1)
        player.volume = Float(target)
        chrome.showOSD(icon: target <= 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
    }
}

#if os(macOS)
private struct SystemPlayerKeyboardCaptureView: NSViewRepresentable {
    let onLeft: () -> Void
    let onRight: () -> Void
    let onTogglePlayPause: () -> Void
    let onToggleFullScreen: () -> Void
    let onVolumeDown: () -> Void
    let onVolumeUp: () -> Void
    
    func makeNSView(context: Context) -> SystemPlayerKeyCaptureNSView {
        let view = SystemPlayerKeyCaptureNSView(frame: .zero)
        applyCallbacks(to: view)
        DispatchQueue.main.async {
            view.activate()
        }
        return view
    }
    
    func updateNSView(_ nsView: SystemPlayerKeyCaptureNSView, context: Context) {
        applyCallbacks(to: nsView)
        DispatchQueue.main.async {
            nsView.activate()
        }
    }
    
    private func applyCallbacks(to view: SystemPlayerKeyCaptureNSView) {
        view.onLeft = onLeft
        view.onRight = onRight
        view.onTogglePlayPause = onTogglePlayPause
        view.onToggleFullScreen = onToggleFullScreen
        view.onVolumeDown = onVolumeDown
        view.onVolumeUp = onVolumeUp
    }
}

private final class SystemPlayerKeyCaptureNSView: NSView {
    var onLeft: (() -> Void)?
    var onRight: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onVolumeDown: (() -> Void)?
    var onVolumeUp: (() -> Void)?
    
    override var acceptsFirstResponder: Bool { true }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        activate()
    }
    
    func activate() {
        window?.makeFirstResponder(self)
    }
    
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty == false {
            super.keyDown(with: event)
            return
        }
        
        switch event.keyCode {
        case 123: // left
            onLeft?()
            return
        case 124: // right
            onRight?()
            return
        case 125: // down
            onVolumeDown?()
            return
        case 126: // up
            onVolumeUp?()
            return
        case 49: // space
            onTogglePlayPause?()
            return
        default: break
        }
        
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch key {
        case "k": onTogglePlayPause?()
        case "f": onToggleFullScreen?()
        default: super.keyDown(with: event)
        }
    }
}
#else
private struct SystemPlayerKeyboardCaptureView: UIViewRepresentable {
    let onLeft: () -> Void
    let onRight: () -> Void
    let onTogglePlayPause: () -> Void
    let onToggleFullScreen: () -> Void
    let onVolumeDown: () -> Void
    let onVolumeUp: () -> Void
    
    func makeUIView(context: Context) -> SystemPlayerKeyCaptureUIView {
        let view = SystemPlayerKeyCaptureUIView(frame: .zero)
        applyCallbacks(to: view)
        DispatchQueue.main.async {
            view.activate()
        }
        return view
    }
    
    func updateUIView(_ uiView: SystemPlayerKeyCaptureUIView, context: Context) {
        applyCallbacks(to: uiView)
        DispatchQueue.main.async {
            uiView.activate()
        }
    }
    
    private func applyCallbacks(to view: SystemPlayerKeyCaptureUIView) {
        view.onLeft = onLeft
        view.onRight = onRight
        view.onTogglePlayPause = onTogglePlayPause
        view.onToggleFullScreen = onToggleFullScreen
        view.onVolumeDown = onVolumeDown
        view.onVolumeUp = onVolumeUp
    }
}

private final class SystemPlayerKeyCaptureUIView: UIView {
    var onLeft: (() -> Void)?
    var onRight: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onVolumeDown: (() -> Void)?
    var onVolumeUp: (() -> Void)?
    
    override var canBecomeFirstResponder: Bool { true }
    
    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(handleLeft)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(handleRight)),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(handleVolumeDown)),
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(handleVolumeUp)),
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(handleTogglePlayPause)),
            UIKeyCommand(input: "k", modifierFlags: [], action: #selector(handleTogglePlayPause)),
            UIKeyCommand(input: "f", modifierFlags: [], action: #selector(handleToggleFullScreen))
        ]
    }
    
    override func didMoveToWindow() {
        super.didMoveToWindow()
        activate()
    }
    
    func activate() {
        becomeFirstResponder()
    }
    
    @objc private func handleLeft() { onLeft?() }
    @objc private func handleRight() { onRight?() }
    @objc private func handleVolumeDown() { onVolumeDown?() }
    @objc private func handleVolumeUp() { onVolumeUp?() }
    @objc private func handleTogglePlayPause() { onTogglePlayPause?() }
    @objc private func handleToggleFullScreen() { onToggleFullScreen?() }
}
#endif
