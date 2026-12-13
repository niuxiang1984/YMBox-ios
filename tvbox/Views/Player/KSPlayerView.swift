import SwiftUI
import CoreMedia
#if canImport(KSPlayer)
import KSPlayer
#endif
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - KSPlayer 内核（对齐 Rex）
//
// Rex 内核为 KSPlayer（AVPlayer + FFmpeg 双引擎：HLS/MP4 走系统硬解，
// MKV/FLV/TS/AVI/DV/ASS 字幕走 FFmpeg KSMEPlayer）。本文件把 KSPlayer
// 接到现有共享 PlayerChrome/手势层，UI 形态不变，只换解码内核。
// 依赖锁定 2.3.4（最后源码版；5.x 免费版二进制无 iPhone 真机切片）。

#if canImport(KSPlayer)

/// KSPlayer 会话控制器：内联与全屏复用同一 KSPlayerLayer，避免重复拉流
/// （与系统/mpv 共享控制器同口径）。
@MainActor
final class KSPlayerSessionController: NSObject, ObservableObject, KSPlayerLayerDelegate {
    static let supportedPlaybackRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0]

    @Published var isPlaying = false
    @Published var isPreparing = true
    @Published var currentTimeSeconds: Double = 0
    @Published var durationSeconds: Double = 0
    @Published var playbackRate: Float = 1.0
    @Published var playbackError: String?
    @Published var audioTracks: [PlayerTrackChoice] = []
    /// 纯音频内容（音频轨非空且无视频轨，ready 时判定；
    /// 音乐播放页自动打开用，对齐 Android 轨道判定）。
    @Published var isAudioOnly = false
    @Published var selectedAudioTrackID: Int?
    /// 实际视频尺寸（标题第二行分辨率）；切集/换源先回 0 X 0。
    @Published var videoSize: CGSize = .zero
    /// 左下网速胶囊（缓冲段增长×轨道码率估算，约 1 秒刷新）。
    @Published var netSpeedText = "0B/s"
    /// 徽章运行时候选（尺寸/码率/轨名 + KVC 守卫探到的编码等，
    /// 变化才写，避免徽章行反复重匹配）。
    @Published var badgeRuntimeSources: [String] = []
    /// 渲染面版本号：layer 新建/引擎切换（AVPlayer→FFmpeg 时
    /// player.view 换实例）/回前台时递增，驱动 Surface 重新挂载。
    /// 此前 layer 非 Published 且 Surface 不观察控制器，首帧前
    /// 创建的容器永远等不到挂载，表现为有声无画/黑屏有进度；
    /// 是否有画取决于 layer 与容器谁先建好，故间歇出现。
    @Published private(set) var surfaceRevision = 0

    var isActuallyPlaying: Bool { isPlaying }

    private(set) var layer: KSPlayerLayer?
    private var currentURLString: String?
    private var currentHeaders: [String: String] = [:]
    private var wantsPlay = false
    private var didReportFailure = false
    /// 本地址是否已切 FFmpeg 引擎自愈过（每地址只切一次防循环）。
    private var didRetryWithFFmpeg = false
    /// 当前 layer 是否已强制 FFmpeg 首选引擎。
    private var usingFFmpegFirst = false
    /// 打开失败内部重试梯队已用次数（换 UA/换引擎，每地址重置）。
    private var openRetryCount = 0
    /// 引擎梯队每步结果（诊断完整显示用）。
    private var openAttemptNotes: [String] = []
    private var originalHeaders: [String: String] = [:]
    /// 源站未给 UA 时的浏览器 UA：KSOptions 默认 UA 是
    /// "KSPlayer"，不少 CDN 防盗链按 UA 拒（403 非媒体，
    /// avformat can't open input），与安卓壳口径一致用浏览器 UA。
    static let browserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
        + "Version/17.0 Mobile/15E148 Safari/604.1"
    private var firstFrameWatchdog: Task<Void, Never>?
    private var playStartPosition: Double = 0
    private var sawProgressAdvance = false
    private var lastSpeedSampleDate: Date?
    private var lastPlayableTime: Double = 0
    private var onProgressChanged: ((Double, Double?) -> Void)?
    private var onPlaybackEnded: (() -> Void)?
    private var onPlaybackFailed: (() -> Void)?

    private static var didConfigureEngine = false

    /// 全局引擎配置：第一引擎 AVPlayer（HLS 硬解），第二引擎
    /// FFmpeg KSMEPlayer（MKV/DV/ASS 等系统不支持的格式自动切换）。
    private static func configureEngineIfNeeded() {
        guard !didConfigureEngine else { return }
        didConfigureEngine = true
        KSOptions.secondPlayerType = KSMEPlayer.self
        KSOptions.isAutoPlay = true
        KSOptions.canBackgroundPlay = true
    }

    func play(
        url: URL,
        startPosition: Double,
        headers: [String: String] = [:],
        onProgressChanged: ((Double, Double?) -> Void)?,
        onPlaybackEnded: (() -> Void)?,
        onPlaybackFailed: (() -> Void)?
    ) {
        Self.configureEngineIfNeeded()
        PlayerAudioSession.activate()
        self.onProgressChanged = onProgressChanged
        self.onPlaybackEnded = onPlaybackEnded
        self.onPlaybackFailed = onPlaybackFailed
        wantsPlay = true

        // 同地址同请求头复用会话（内联↔全屏切换不重新拉流）。
        if let layer, currentURLString == url.absoluteString, currentHeaders == headers {
            surfaceRevision += 1
            if !layer.state.isPlaying { layer.play() }
            return
        }

        didRetryWithFFmpeg = false
        openRetryCount = 0
        openAttemptNotes = []
        originalHeaders = headers
        // 非 HLS/MP4 容器（MKV/FLV/TS/AVI 等）AVPlayer 必然失败或
        // 有声无画，直接 FFmpeg 首选，不走失败切换丢渲染面。
        let ext = url.pathExtension.lowercased()
        // 无扩展名直链（网盘原画/采集代理形态）AVPlayer 先开
        // 多半失败且消费一次性地址，FFmpeg 首选；仅明确
        // HLS/MP4 走系统硬解。UC 低清转码多为 m3u8 可播，
        // 夸克/百度原画无后缀直链失败与此相关。
        let ffmpegFirst = !["m3u8", "mp4", "m4v", "mov"].contains(ext)
        startLayer(url: url, startPosition: startPosition, headers: headers,
                   ffmpegFirst: ffmpegFirst)
    }

    private func startLayer(url: URL, startPosition: Double,
                            headers: [String: String], ffmpegFirst: Bool) {
        stopLayer()
        didReportFailure = false
        playbackError = nil
        isPreparing = true
        isPlaying = false
        currentTimeSeconds = max(startPosition, 0)
        playStartPosition = max(startPosition, 0)
        sawProgressAdvance = false
        durationSeconds = 0
        audioTracks = []
        selectedAudioTrackID = nil
        isAudioOnly = false
        // 切集/换源先回 0 X 0，不残留上一集分辨率/网速/徽章事实。
        videoSize = .zero
        netSpeedText = "0B/s"
        badgeRuntimeSources = []
        lastSpeedSampleDate = nil
        lastPlayableTime = 0
        currentURLString = url.absoluteString
        currentHeaders = headers
        usingFFmpegFirst = ffmpegFirst

        let options = KSOptions()
        // 请求头规范化：UA/Referer 走 KSOptions 专用字段
        // （formatContextOptions user_agent/referer），其余
        // （Cookie 等）appendHeader 透传。此前全走 appendHeader
        // 时 FFmpeg 同时带 user_agent=KSPlayer 与 headers 里的
        // UA 两个 UA，部分 CDN 直接拒。源站没给 UA 时补浏览器
        // UA，不再暴露 KSPlayer。
        var restHeaders: [String: String] = [:]
        var userAgent: String?
        var referer: String?
        for (key, value) in headers {
            switch key.lowercased() {
            case "user-agent": userAgent = value
            case "referer", "referrer": referer = value
            default: restHeaders[key] = value
            }
        }
        // KSPlayer 2.3.4 源码核对：userAgent 属性仅 FFmpeg
        // （formatContextOptions user_agent）；referer 属性有
        // 双前缀 bug（写 "Referer: x"，FFmpeg 再拼一遍，
        // 防盗链校验必挂）禁止使用；appendHeader 双内核
        // （AVPlayer 头字典 + FFmpeg headers 串）但不去重。
        // 口径：UA 走 userAgent 属性（FFmpeg 单行）+ appendHeader
        // 给 AVPlayer；Referer/Cookie 等只走 appendHeader。
        // appendHeader 里的 UA 行与 user_agent 在 FFmpeg 侧
        // 会重复，故 appendHeader 不带 UA，AVPlayer 的 UA
        // 单独补进 avOptions 头字典（appendHeader 已写的
        // 其余头保留，不整体覆盖）。
        let effectiveUA = (userAgent?.isEmpty == false)
            ? userAgent! : Self.browserUserAgent
        options.userAgent = effectiveUA
        var appendHeaders = restHeaders
        if let referer, !referer.isEmpty {
            appendHeaders["Referer"] = referer
        }
        if !appendHeaders.isEmpty {
            options.appendHeader(appendHeaders)
        }
        var avHeaders = (options.avOptions[
            "AVURLAssetHTTPHeaderFieldsKey"] as? [String: String]) ?? [:]
        avHeaders["User-Agent"] = effectiveUA
        options.avOptions["AVURLAssetHTTPHeaderFieldsKey"] = avHeaders
        // 伪装扩展名分片（.jpg/无后缀）默认被 FFmpeg HLS
        // demuxer allowed_extensions 拦截，采集源常见，放行全部。
        options.formatContextOptions["allowed_extensions"] = "ALL"
        options.startPlayTime = max(startPosition, 0)
        options.startPlayRate = playbackRate
        // 预缓冲（对齐 Rex）：KS 2.3.4 的 options.cache 是死
        // 开关不启用，落盘走 PrebufferCacheService 本地代理；
        // 这里按 Wi-Fi/蜂窝上限换算向前缓冲时长（关时默认
        // 3s/30s）。AVPlayer 引擎经 KSOptions 同步到
        // preferredForwardBufferDuration，FFmpeg 引擎用
        // maxBufferDuration 控制读包水位。
        // 预缓冲关时零影响：不写缓冲字段，保持 KSOptions 默认
        // 3s/30s 与可用包完全一致；开时才按上限换算。
        if AppSettings.prebufferToFile {
            let buffer = PrebufferCacheService.shared.bufferDurations()
            options.preferredForwardBufferDuration = buffer.preferred
            options.maxBufferDuration = buffer.max
        }
        // 直播/点播都允许后台播放（配合 UIBackgroundModes=audio）。
        options.registerRemoteControll = false

        // firstPlayerType 是全局静态：仅在建 layer 前临时切换，
        // 建完立即恢复默认，避免污染其它会话（直播/下载）。
        if ffmpegFirst {
            KSOptions.firstPlayerType = KSMEPlayer.self
        }
        let newLayer = KSPlayerLayer(url: url, isAutoPlay: true, options: options, delegate: self)
        if ffmpegFirst {
            KSOptions.firstPlayerType = KSAVPlayer.self
        }
        layer = newLayer
        surfaceRevision += 1
        newLayer.play()
        scheduleFirstFrameWatchdog()
    }

    /// 黑屏自愈：起播 8 秒后仍无首帧迹象（未 ready、或已播放但
    /// 进度不推进、或无视频轨只有音频）且未切过 FFmpeg，则以当前
    /// 位置切 FFmpeg 引擎重建。AVPlayer 对部分 HEVC/DV/封装会
    /// 有声无画且不报错，KS 内部失败切换不会触发，靠这里兜底。
    private func scheduleFirstFrameWatchdog() {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.checkFirstFrame()
        }
    }

    private func checkFirstFrame() {
        guard wantsPlay, let layer, !didRetryWithFFmpeg, !usingFFmpegFirst,
              let urlString = currentURLString, let url = URL(string: urlString)
        else { return }
        // 纯音频文件无视频轨是正常形态，不切 FFmpeg 自愈。
        let audioExtensions = ["mp3", "m4a", "aac", "flac", "wav",
                               "ogg", "oga", "opus", "wma"]
        if audioExtensions.contains(url.pathExtension.lowercased()) {
            return
        }
        let hasVideoTrack = !layer.player.tracks(mediaType: .video).isEmpty
        let noFirstFrame = (!hasVideoTrack && (isPlaying || !isPreparing))
            || (!sawProgressAdvance && !isPreparing)
        guard noFirstFrame else { return }
        didRetryWithFFmpeg = true
        startLayer(url: url,
                   startPosition: max(currentTimeSeconds, playStartPosition),
                   headers: currentHeaders, ffmpegFirst: true)
    }

    /// 回前台/旋转后强制渲染面重挂（Metal drawable 可能已失效）。
    func refreshSurface() {
        surfaceRevision += 1
        if wantsPlay, let layer, !layer.state.isPlaying {
            layer.play()
        }
    }

    func stop() {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        wantsPlay = false
        onProgressChanged = nil
        onPlaybackEnded = nil
        onPlaybackFailed = nil
        stopLayer()
        videoSize = .zero
        netSpeedText = "0B/s"
        badgeRuntimeSources = []
        currentURLString = nil
        currentHeaders = [:]
        isAudioOnly = false
        isPlaying = false
        isPreparing = false
    }

    private func stopLayer() {
        guard let layer else { return }
        layer.delegate = nil
        layer.pause()
        layer.stop()
        layer.player.view?.removeFromSuperview()
        self.layer = nil
    }

    func togglePlayback() {
        guard let layer else { return }
        if layer.state.isPlaying {
            wantsPlay = false
            layer.pause()
        } else {
            wantsPlay = true
            layer.play()
        }
    }

    func seek(to seconds: Double) {
        let target = max(seconds, 0)
        currentTimeSeconds = target
        layer?.seek(time: target, autoPlay: wantsPlay) { _ in }
    }

    func seek(by offset: Double) {
        seek(to: currentTimeSeconds + offset)
    }

    func setPlaybackRate(_ rate: Float) {
        let normalized = Self.supportedPlaybackRates.min(by: { abs($0 - rate) < abs($1 - rate) }) ?? 1.0
        playbackRate = normalized
        layer?.player.playbackRate = normalized
        UserDefaults.standard.set(Double(normalized), forKey: HawkConfig.PLAY_SPEED)
    }

    /// 长按倍速：只改底层 rate 不落盘，松开恢复。
    /// 倍速上限 4 倍对齐 Rex（KS 代码层不钳倍速）。
    func setRateTransient(_ rate: Float) {
        layer?.player.playbackRate = min(max(rate, 0.5), 4.0)
    }

    func restorePlaybackRate() {
        layer?.player.playbackRate = playbackRate
    }

    func selectAudioTrack(id: Int) {
        guard let layer else { return }
        let tracks = layer.player.tracks(mediaType: .audio)
        guard tracks.indices.contains(id) else { return }
        layer.player.select(track: tracks[id])
        selectedAudioTrackID = id
    }


    // MARK: KSPlayerLayerDelegate

    func player(layer: KSPlayerLayer, state: KSPlayerState) {
        guard layer === self.layer else { return }
        switch state {
        case .readyToPlay:
            isPreparing = false
            playbackError = nil
            durationSeconds = max(layer.player.duration, 0)
            refreshAudioTracks(layer: layer)
            isAudioOnly = !layer.player.tracks(mediaType: .audio).isEmpty
                && layer.player.tracks(mediaType: .video).isEmpty
            refreshVideoSize(layer: layer)
            layer.player.playbackRate = playbackRate
            // 引擎内部切换后 player.view 已换实例，必须重挂渲染面。
            surfaceRevision += 1
            if wantsPlay { layer.play() }
            // ready 但无视频轨 = 有声无画，不等看门狗立即切 FFmpeg。
            if layer.player.tracks(mediaType: .video).isEmpty {
                checkFirstFrame()
            }
        case .buffering, .preparing, .initialized:
            isPreparing = true
        case .bufferFinished:
            isPreparing = false
        case .paused:
            isPlaying = false
            isPreparing = false
        case .playedToTheEnd:
            isPlaying = false
            isPreparing = false
        case .error:
            isPlaying = false
            isPreparing = false
            reportFailure(message: playbackError ?? "KSPlayer 播放失败，请重试或换源/换线路")
        }
        if state.isPlaying {
            isPlaying = true
            isPreparing = false
        }
    }

    func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval) {
        guard layer === self.layer else { return }
        if currentTime.isFinite, currentTime >= 0 {
            currentTimeSeconds = currentTime
            if currentTime > playStartPosition + 0.5 {
                sawProgressAdvance = true
            }
        }
        if totalTime.isFinite, totalTime > 0 {
            durationSeconds = totalTime
        }
        refreshVideoSize(layer: layer)
        refreshBadgeRuntimeSources(layer: layer)
        updateNetSpeed(layer: layer)
        onProgressChanged?(currentTimeSeconds, durationSeconds > 0 ? durationSeconds : nil)
    }

    func player(layer: KSPlayerLayer, finish error: Error?) {
        guard layer === self.layer else { return }
        isPlaying = false
        isPreparing = false
        if let error {
            reportFailure(message: error.localizedDescription)
        } else {
            onPlaybackEnded?()
        }
    }

    func player(layer: KSPlayerLayer, bufferedCount: Int, consumeTime: TimeInterval) {
        guard layer === self.layer else { return }
        if bufferedCount > 0, !isPlaying {
            isPreparing = true
        }
    }

    func playerDidClear(layer: KSPlayerLayer) {
        guard layer === self.layer else { return }
        surfaceRevision += 1
    }

    /// 实际视频尺寸：KS 两引擎 player/track 的 naturalSize
    /// （含旋转显示方向）。2.3.4 协议面未公开该属性，走
    /// responds 守卫的 KVC 读取，取不到保持 0 X 0 不造假；
    /// 只认当前 layer（delegate 已守卫），切集已重置。
    private func refreshVideoSize(layer: KSPlayerLayer) {
        // naturalSize 是 MediaPlayback 协议公开属性（双引擎
        // 均实现），此前走 KVC responds 守卫探不到（Swift
        // 属性非 @objc），分辨率恒 0 X 0。直接读协议面。
        let size = layer.player.naturalSize
        if size.width > 0, size.height > 0 {
            if videoSize != size { videoSize = size }
            return
        }
        if let track = layer.player.tracks(mediaType: .video).first,
           let format = track.formatDescription {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            if dimensions.width > 0, dimensions.height > 0 {
                let trackSize = CGSize(width: CGFloat(dimensions.width),
                                       height: CGFloat(dimensions.height))
                if videoSize != trackSize { videoSize = trackSize }
            }
        }
    }

    /// 徽章运行时事实（KS 两引擎）：尺寸/轨道码率/轨名确定可取；
    /// 编码/帧率/声道/采样率/位深 2.3.4 协议面未公开，走
    /// responds 守卫的 KVC 探测，探到才填，探不到不造假。
    private func refreshBadgeRuntimeSources(layer: KSPlayerLayer) {
        var facts = BadgeRuntimeFacts()
        facts.width = Int(videoSize.width.rounded())
        facts.height = Int(videoSize.height.rounded())
        let videoTracks = layer.player.tracks(mediaType: .video)
        let audioTracks = layer.player.tracks(mediaType: .audio)
        if let video = videoTracks.first(where: { $0.isEnabled })
            ?? videoTracks.first {
            facts.videoBitrate = Int(video.bitRate)
            facts.frameRate = Double(video.nominalFrameRate)
            facts.bitDepth = Int(video.bitDepth)
            facts.videoCodecRaw = Self.probeString(
                video, keys: ["codecName", "codec", "codecs", "formatName",
                              "codecId", "pixelFormat"])
            facts.dynamicRangeRaw = Self.probeString(
                video, keys: ["dynamicRange", "colorSpace", "colorTransfer",
                              "transferFunction", "hdrType"])
            if facts.videoCodecRaw.isEmpty {
                facts.videoCodecRaw = video.name
            }
        }
        if let audio = audioTracks.first(where: { $0.isEnabled })
            ?? audioTracks.first {
            facts.audioBitrate = Int(audio.bitRate)
            facts.sampleRate = Self.probeInt(
                audio, keys: ["sampleRate", "samplingRate"])
            facts.channels = Self.probeInt(
                audio, keys: ["channels", "channelCount",
                              "numberOfChannels", "channelLayout"])
            let codec = Self.probeString(
                audio, keys: ["codecName", "codec", "codecs", "formatName",
                              "codecId"])
            // 轨名常带编码/声道信息（如 TrueHD 7.1），一并参与。
            facts.audioCodecRaw = [codec, audio.name]
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        let sources = BadgeRuntimeSources.candidates(
            facts: facts, urlString: currentURLString ?? "")
        if sources != badgeRuntimeSources {
            badgeRuntimeSources = sources
        }
    }

    private static func probeValue(_ track: Any, keys: [String]) -> Any? {
        guard let object = (track as AnyObject) as? NSObject else {
            return nil
        }
        for key in keys where object.responds(to: Selector(key)) {
            if let value = object.value(forKey: key) {
                return value
            }
        }
        return nil
    }

    private static func probeInt(_ track: Any, keys: [String]) -> Int {
        if let number = probeValue(track, keys: keys) as? NSNumber {
            return number.intValue
        }
        if let text = probeValue(track, keys: keys) as? String {
            return Int(text) ?? 0
        }
        return 0
    }

    private static func probeDouble(_ track: Any, keys: [String]) -> Double {
        if let number = probeValue(track, keys: keys) as? NSNumber {
            return number.doubleValue
        }
        if let text = probeValue(track, keys: keys) as? String {
            return Double(text) ?? 0
        }
        return 0
    }

    private static func probeString(_ track: Any, keys: [String]) -> String {
        if let text = probeValue(track, keys: keys) as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let number = probeValue(track, keys: keys) as? NSNumber {
            return number.stringValue
        }
        return ""
    }

    /// 网速估算：KS 无公开实时速率，用缓冲段（playableTime）
    /// 增长秒数 × 音视频轨道码率（bitRate）换算 B/s，约 1 秒
    /// 采样；缓冲不增长时为 0B/s。码率取不到保持 0B/s。
    private func updateNetSpeed(layer: KSPlayerLayer) {
        let now = Date()
        let playable = layer.player.playableTime
        guard playable.isFinite else { return }
        guard let lastDate = lastSpeedSampleDate else {
            lastSpeedSampleDate = now
            lastPlayableTime = playable
            return
        }
        let elapsed = now.timeIntervalSince(lastDate)
        guard elapsed >= 1 else { return }
        let bufferedGrowth = playable - lastPlayableTime
        lastSpeedSampleDate = now
        lastPlayableTime = playable
        var bitRate: Double = 0
        for track in layer.player.tracks(mediaType: .video)
            + layer.player.tracks(mediaType: .audio) where track.bitRate > 0 {
            bitRate += Double(track.bitRate)
        }
        guard bufferedGrowth > 0, bitRate > 0 else {
            netSpeedText = "0B/s"
            return
        }
        netSpeedText = NetSpeedFormat.display(
            bytesPerSecond: bufferedGrowth / elapsed * bitRate / 8)
    }

    private func reportFailure(message: String) {
        // 打开失败内部重试梯队（上报换线前）：KS 内部已做
        // AVPlayer→FFmpeg 切换，这里换请求形态再试——
        // 1) FFmpeg 首选 + 浏览器 UA（去源站 UA/Referer，
        //    防防盗链按头拒）；2) 系统引擎 + 原请求头。
        // 每地址最多两轮，仍失败才上报自动换线。
        if wantsPlay, openRetryCount < 3,
           let urlString = currentURLString,
           let url = URL(string: urlString),
           !url.isFileURL {
            openAttemptNotes.append(
                "\(usingFFmpegFirst ? "FFmpeg" : "系统→FFmpeg")失败:\(message.prefix(60))")
            openRetryCount += 1
            if openRetryCount == 1 {
                // 采集 CDN 常按 UA 白名单放行：安卓无头时发
                // okhttp UA，iOS 此前补浏览器 UA 被拒。先换
                // okhttp UA（保留源站 Referer/Cookie）。
                var headers = originalHeaders.filter {
                    $0.key.lowercased() != "user-agent"
                }
                headers["User-Agent"] = "okhttp/5.5.1"
                startLayer(url: url,
                           startPosition: playStartPosition,
                           headers: headers, ffmpegFirst: true)
            } else if openRetryCount == 2 {
                var headers = originalHeaders.filter {
                    !["user-agent", "referer", "referrer"]
                        .contains($0.key.lowercased())
                }
                headers["User-Agent"] = Self.browserUserAgent
                startLayer(url: url,
                           startPosition: playStartPosition,
                           headers: headers, ffmpegFirst: true)
            } else {
                startLayer(url: url,
                           startPosition: playStartPosition,
                           headers: originalHeaders,
                           ffmpegFirst: false)
            }
            return
        }
        // 诊断可见性：阶段+打码域名+引擎+后缀+请求头有无，
        // 截图定位，不泄露完整 token 地址。
        let urlString = currentURLString ?? ""
        let stage = urlString.contains("127.0.0.1")
            ? "预缓冲代理"
            : (urlString.contains("://localhost") ? "引擎代理"
               : (urlString.hasPrefix("file://") ? "净化" : "直连"))
        let parsed = URL(string: urlString)
        let host = parsed?.host ?? "本地文件"
        // 完整打码域名：保留 TLD 与标签数，首标签打码。
        let masked: String
        if host == "127.0.0.1" || host == "localhost" {
            masked = "本机代理"
        } else {
            let labels = host.split(separator: ".").map(String.init)
            masked = labels.enumerated().map { index, label in
                index == labels.count - 1 || label.count <= 2
                    ? label
                    : String(label.prefix(1)) + "***"
            }.joined(separator: ".")
        }
        let scheme = parsed?.scheme ?? "无scheme"
        let pathSuffix = parsed.map {
            String($0.path.suffix(24))
        } ?? ""
        let headerKeys = originalHeaders.keys
            .map { $0.lowercased() }
        let headerNote = "UA\(headerKeys.contains("user-agent") ? "有" : "无")"
            + "/Ref\(headerKeys.contains("referer") ? "有" : "无")"
            + "/Cookie\(headerKeys.contains("cookie") ? "有" : "无")"
            + "/头数\(originalHeaders.count)"
        let ladder = (openAttemptNotes
            + ["\(usingFFmpegFirst ? "FFmpeg" : "系统→FFmpeg")失败:\(message.prefix(60))"])
            .joined(separator: " → ")
        playbackError = message
            + "\n[\(stage) · \(scheme)://\(masked)\(pathSuffix)"
            + " · \(headerNote)]"
            + "\n[梯队 \(ladder)]"
        AppDiagnosticStore.shared.playbackSection = """
        地址 \(AppDiagnosticStore.maskedURL(urlString))
        阶段 \(stage) · 头 \(headerNote) · 键 \(originalHeaders.keys.sorted().joined(separator: ","))
        梯队 \(ladder)
        KSOptions userAgent=\(currentHeaders.keys.contains { $0.lowercased() == "user-agent" } ? "源站" : "浏览器兜底") referer属性=未用(双前缀bug规避) allowed_extensions=ALL prebuffer=\(AppSettings.prebufferToFile)
        """
        probeHTTPStatus(urlString: urlString)
        guard !didReportFailure else { return }
        didReportFailure = true
        onPlaybackFailed?()
    }

    /// 失败后 HEAD 探活补诊断：HTTP 状态+Content-Type
    /// 追加到失败文案（403=防盗链拒，200 非媒体=地址形态
    /// 问题）。只在最终失败后探一次，不消费起播。
    private func probeHTTPStatus(urlString: String) {
        guard let url = URL(string: urlString),
              url.scheme == "http" || url.scheme == "https"
        else { return }
        var request = URLRequest(url: url)
        // 不少 CDN 对 HEAD 直接 403/405，与播放 GET 结果无关；
        // 改 GET 拉首 512 字节验 #EXTM3U/媒体魔数，Range 不
        // 支持时靠 delegate 截断（data(for:) 全量下载风险由
        // 超时与小 Range 共同约束，playlist 本身体量小）。
        request.httpMethod = "GET"
        request.setValue("bytes=0-511", forHTTPHeaderField: "Range")
        request.timeoutInterval = 8
        for (key, value) in originalHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(Self.browserUserAgent,
                             forHTTPHeaderField: "User-Agent")
        }
        let baseError = playbackError ?? ""
        Task { [weak self] in
            let note: String
            do {
                let (data, response) = try await URLSession.shared
                    .data(for: request)
                if let http = response as? HTTPURLResponse {
                    let type = http.value(
                        forHTTPHeaderField: "Content-Type") ?? "?"
                    let head = String(
                        data: data.prefix(64), encoding: .utf8) ?? ""
                    let kind = head.contains("#EXTM3U")
                        ? "HLS清单"
                        : (head.trimmingCharacters(
                            in: .whitespacesAndNewlines).hasPrefix("<")
                            ? "网页HTML" : "非清单\(data.count)B")
                    let finalHost = http.url?.host ?? "?"
                    note = "探活 HTTP \(http.statusCode) · \(type)"
                        + " · \(kind) · 终点\(finalHost)"
                } else {
                    note = "探活 HTTP ?"
                }
            } catch {
                note = "探活失败 \((error as NSError).code)"
            }
            await MainActor.run {
                guard let self, self.playbackError == baseError
                else { return }
                self.playbackError = baseError + "\n[\(note)]"
                AppDiagnosticStore.shared.playbackSection += "\n探活 \(note)"
            }
        }
    }

    private func refreshAudioTracks(layer: KSPlayerLayer) {
        let tracks = layer.player.tracks(mediaType: .audio)
        audioTracks = tracks.enumerated().map { index, track in
            let name = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return PlayerTrackChoice(
                id: index,
                name: name.isEmpty ? "音轨 \(index + 1)" : name
            )
        }
        selectedAudioTrackID = tracks.firstIndex(where: { $0.isEnabled })
    }
}

#if os(iOS)
extension PlayScaleMode {
    /// KSPlayer 两引擎（AVPlayer/FFmpeg）共用 contentMode：
    /// 适应/填充保比例，拉伸变形铺满；画面比例框由外层修饰器决定。
    var uiContentMode: UIView.ContentMode {
        switch self {
        case .fit: return .scaleAspectFit
        case .fill: return .scaleAspectFill
        case .stretch: return .scaleToFill
        }
    }
}
#endif

/// KSPlayer 渲染面：把 layer.player.view 挂进 SwiftUI 容器。
/// 必须 @ObservedObject 观察控制器：layer 在 onAppear 后才创建、
/// 引擎切换时 player.view 换实例，不观察则 updateUIView 不再
/// 被调用，容器停留在黑底（有声无画的间歇黑屏主因）。
private struct KSPlayerSurfaceView: UIViewRepresentable {
    @ObservedObject var controller: KSPlayerSessionController
    var playScale: PlayScaleMode = .fit

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        attach(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        _ = controller.surfaceRevision
        attach(to: container)
    }

    private func attach(to container: UIView) {
        // 画面比例随挂载应用：引擎切换换 player 实例后也不丢档位。
        #if canImport(KSPlayer)
        controller.layer?.player.contentMode = playScale.uiContentMode
        #endif
        guard let playerView = controller.layer?.player.view else { return }
        // 清掉旧引擎残留的渲染视图，避免叠在新画面上呈黑。
        for subview in container.subviews where subview !== playerView {
            subview.removeFromSuperview()
        }
        if playerView.superview === container {
            playerView.frame = container.bounds
            return
        }
        playerView.removeFromSuperview()
        playerView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(playerView)
        NSLayoutConstraint.activate([
            playerView.topAnchor.constraint(equalTo: container.topAnchor),
            playerView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            playerView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            playerView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])
    }
}

#else

/// 无 KSPlayer 构建时的占位控制器（保持调用方签名一致）。
@MainActor
final class KSPlayerSessionController: ObservableObject {
    @Published var isPlaying = false
    @Published var isPreparing = false
    @Published var currentTimeSeconds: Double = 0
    @Published var durationSeconds: Double = 0
    @Published var playbackRate: Float = 1.0
    @Published var playbackError: String? = "当前构建不含 KSPlayer 内核"
    @Published var audioTracks: [PlayerTrackChoice] = []
    @Published var isAudioOnly = false
    @Published var selectedAudioTrackID: Int?
    @Published var videoSize: CGSize = .zero
    @Published var netSpeedText = "0B/s"
    @Published var badgeRuntimeSources: [String] = []
    @Published private(set) var surfaceRevision = 0
    var isActuallyPlaying: Bool { false }

    func play(url: URL, startPosition: Double, headers: [String: String] = [:],
              onProgressChanged: ((Double, Double?) -> Void)?,
              onPlaybackEnded: (() -> Void)?,
              onPlaybackFailed: (() -> Void)?) {
        onPlaybackFailed?()
    }
    func stop() {}
    func refreshSurface() { surfaceRevision += 1 }
    func togglePlayback() {}
    func seek(to seconds: Double) {}
    func seek(by offset: Double) {}
    func setPlaybackRate(_ rate: Float) { playbackRate = rate }
    func setRateTransient(_ rate: Float) {}
    func restorePlaybackRate() {}
    func selectAudioTrack(id: Int) {}
}

#endif

/// KSPlayer 点播视图：共享 Chrome/手势与系统内核同形态。
struct KSPlayerContentView: View {
    let urlString: String
    var headers: [String: String] = [:]
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Void)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    var sharedController: KSPlayerSessionController? = nil
    var chromeContext: PlayerChromeContext? = nil
    /// 弹幕匹配用片名/集名与站点开关。
    var danmakuTitle: String = ""
    var danmakuEpisode: String = ""
    var danmakuSiteEnabled: Bool = true
    var audioMode: Binding<Bool>? = nil
    var audioInfo: AudioModeInfo? = nil
    var onShowAudioMode: (() -> Void)? = nil
    var onPlaybackFailed: (() -> Void)? = nil
    var onSwitchEngine: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    /// 直播预览等场景关 Chrome/手势（外层自有 OSD 与手势）。
    var interactive: Bool = true

    @StateObject private var ownedController = KSPlayerSessionController()
    @StateObject private var chrome = PlayerChromeState()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(HawkConfig.DANMAKU_ON) private var danmakuOn = true
    @AppStorage(HawkConfig.SEEK_PREVIEW_THUMBNAIL)
    private var seekPreviewThumbnail = true
    @StateObject private var danmakuLoader = DanmakuLoader()
    @StateObject private var seekPreview = SeekPreviewThumbnailProvider()
    @AppStorage(HawkConfig.PLAY_SCALE) private var playScaleRaw = 0
    /// 画面比例（PLAY_ASPECT_RATIO）：原始/16:9/4:3/21:9，与适配方式组合；
    /// 直播预览（interactive=false）不套框，走直播独立 LIVE_SCALE。
    @AppStorage(HawkConfig.PLAY_ASPECT_RATIO) private var playAspectRatioRaw = 0
    @State private var scrubPreviewSeconds: Double?
    @State private var sleepPreventionOwner = UUID()
    @State private var videoZoomScale: CGFloat = 1.0
    @State private var isBoosting = false
    @State private var showDanmakuSettings = false

    private var controller: KSPlayerSessionController {
        sharedController ?? ownedController
    }

    private var isFullScreen: Bool { chromeContext?.isFullScreen == true }
    private var playScale: PlayScaleMode { PlayScaleMode.from(raw: playScaleRaw) }
    private var playAspectRatio: PlayAspectRatioMode {
        PlayAspectRatioMode.from(raw: playAspectRatioRaw)
    }

    var body: some View {
        ZStack {
            Color.black
            #if canImport(KSPlayer) && os(iOS)
            KSPlayerSurfaceView(controller: controller, playScale: playScale)
                .playAspectRatioFrame(interactive ? playAspectRatio : .original)
                .scaleEffect(videoZoomScale)
            #else
            Text(controller.playbackError ?? "KSPlayer 内核不可用")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
            #endif
        }
        .overlay {
            if interactive, danmakuOn, danmakuSiteEnabled,
               audioMode?.wrappedValue != true {
                DanmakuOverlay(
                    items: danmakuLoader.items,
                    currentTime: controller.currentTimeSeconds,
                    isPlaying: controller.isPlaying)
            }
        }
        .overlay {
            if audioMode?.wrappedValue == true, let audioInfo {
                AudioModeView(info: audioInfo, playback: AudioModePlayback(
                    isPlaying: controller.isPlaying,
                    isPreparing: controller.isPreparing,
                    currentTime: controller.currentTimeSeconds,
                    duration: controller.durationSeconds,
                    rate: controller.playbackRate,
                    onTogglePlayPause: { controller.togglePlayback() },
                    onSeekTo: { controller.seek(to: $0) },
                    onSelectRate: { controller.setPlaybackRate($0) }))
            }
        }
        #if os(iOS)
        .overlay {
            if interactive, audioMode?.wrappedValue != true {
                PlayerGestureLayer(
                    onSeekPreview: { seconds in
                        scrubPreviewSeconds = seconds
                        seekPreview.request(
                            seconds: seconds,
                            enabled: seekPreviewThumbnail
                                && controller.durationSeconds > 0)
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
                    seekPreviewImage: seekPreview.image,
                    controlsVisible: chrome.showControls,
                    popupPresented: chrome.popupPresented,
                    isFullScreen: isFullScreen,
                    currentTime: controller.currentTimeSeconds,
                    duration: controller.durationSeconds
                )
            }
        }
        #endif
        .overlay {
            if interactive, audioMode?.wrappedValue != true {
                PlayerChromeOverlay(
                    state: chrome,
                    context: chromeContext,
                    model: chromeModel,
                    actions: chromeActions
                ) {
                    // 内嵌字幕由 KSPlayer 自行渲染（ASS/SRT/PGS）；
                    // 外挂字幕菜单暂无可选轨时不渲染假 UI。
                    EmptyView()
                }
            }
        }
        .sheet(isPresented: $showDanmakuSettings) {
            DanmakuSettingsSheet(loader: danmakuLoader, title: danmakuTitle,
                                 episode: danmakuEpisode, danmakuOn: $danmakuOn)
        }
        .onChange(of: danmakuOn) { _, on in
            if on { loadDanmaku() }
        }
        // 切集时地址先变、片名/集名后到（或反之）：任一变化都重拉，
        // Loader 按 key 去重，同集不重复请求。
        .onChange(of: danmakuTitle) { _, _ in loadDanmaku() }
        .onChange(of: danmakuEpisode) { _, _ in loadDanmaku() }
        .onAppear {
            #if os(iOS)
            if isFullScreen { PlayerOrientation.allowLandscape() }
            #endif
            startPlayback()
            seekPreview.configure(urlString: urlString, headers: headers)
            loadDanmaku()
            chrome.wake()
            chrome.setPlaying(controller.isPlaying)
            if interactive { beginNowPlaying() }
        }
        .onChange(of: urlString) { _, _ in
            endBoost()
            startPlayback()
            seekPreview.configure(urlString: urlString, headers: headers)
            loadDanmaku()
            chrome.wake()
            if interactive { beginNowPlaying() }
        }
        .onChange(of: headers) { _, _ in
            startPlayback()
            chrome.wake()
        }
        .onChange(of: controller.isPlaying) { _, playing in
            chrome.setPlaying(playing)
            PlayerIdleTimer.shared.setActive(playing, owner: sleepPreventionOwner)
            updateNowPlaying()
        }
        .onChange(of: controller.currentTimeSeconds) { _, _ in
            updateNowPlaying()
        }
        .onChange(of: scenePhase) { _, phase in
            // 后台回来 Metal drawable 可能失效，重挂渲染面自愈。
            if phase == .active {
                controller.refreshSurface()
            }
        }
        .onDisappear {
            endBoost()
            PlayerIdleTimer.shared.end(owner: sleepPreventionOwner)
            PlayerNowPlaying.shared.end(owner: sleepPreventionOwner)
            #if os(iOS)
            // 兜底恢复：正常退出已在关 cover 前恢复竖屏
            // （见 DetailView 出场时序），此处防异常消失漏恢复。
            if isFullScreen { PlayerOrientation.restore() }
            #endif
            seekPreview.cancel()
            if sharedController == nil {
                controller.stop()
            }
        }
    }

    private var chromeModel: PlayerChromeModel {
        var model = PlayerChromeModel()
        model.isPlaying = controller.isPlaying
        model.currentTime = scrubPreviewSeconds ?? controller.currentTimeSeconds
        model.duration = controller.durationSeconds
        model.bufferedSeconds = nil
        model.rate = controller.playbackRate
        model.rates = KSPlayerSessionController.supportedPlaybackRates
        model.isPreparing = controller.isPreparing
        model.bufferingText = nil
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
        model.playScale = playScale
        model.playAspectRatio = playAspectRatio
        #if os(iOS)
        model.screenshotAvailable = false
        #endif
        model.seekPreviewImage = seekPreview.image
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
            seekPreview.request(
                seconds: seconds,
                enabled: seekPreviewThumbnail
                    && controller.durationSeconds > 0)
        }
        actions.onSelectRate = { controller.setPlaybackRate($0) }
        actions.onToggleFullScreen = onToggleFullScreen
        actions.onToggleDanmaku = {
            danmakuOn.toggle()
            if danmakuOn { loadDanmaku() }
            chrome.showOSD(icon: danmakuOn ? "text.bubble.fill" : "text.bubble",
                           text: danmakuOn
                               ? (danmakuLoader.status.text ?? "弹幕已开启")
                               : "弹幕已关闭")
        }
        actions.onShowDanmakuSettings = { showDanmakuSettings = true }
        actions.onSelectAudioTrack = { id in
            controller.selectAudioTrack(id: id)
            if let name = controller.audioTracks.first(where: { $0.id == id })?.name {
                chrome.showOSD(icon: "waveform", text: name)
            }
        }
        actions.onSelectPlayScale = { mode in
            playScaleRaw = mode.rawValue
            applyPlayScale()
            chrome.showOSD(text: "画面适配：\(mode.title)")
        }
        actions.onSelectPlayAspectRatio = { mode in
            playAspectRatioRaw = mode.rawValue
            chrome.showOSD(text: "画面比例：\(mode.title)")
        }
        #if os(iOS)
        actions.onRotate = { PlayerOrientation.rotate() }
        #endif
        actions.onRetry = onRetry
        actions.onSwitchEngine = onSwitchEngine
        actions.onShowAudioMode = audioInfo == nil ? nil : onShowAudioMode
        actions.onInteract = { chrome.wake() }
        return actions
    }

    private func loadDanmaku() {
        danmakuLoader.load(title: danmakuTitle, episode: danmakuEpisode,
                           enabled: interactive && danmakuSiteEnabled)
    }

    private func applyPlayScale() {
        #if canImport(KSPlayer)
        controller.layer?.player.contentMode = playScale.uiContentMode
        #endif
    }

    private func handleDoubleTap(_ zone: PlayerDoubleTapZone) {
        switch zone {
        case .left:
            controller.seek(by: -10)
            chrome.showOSD(icon: "gobackward.10", text: "-10s")
        case .right:
            controller.seek(by: 10)
            chrome.showOSD(icon: "goforward.10", text: "+10s")
        case .center:
            togglePlaybackWithOSD()
        }
    }

    private func startBoost() {
        guard controller.isPlaying, !isBoosting else { return }
        isBoosting = true
        let speed = Float(AppSettings.longPressSpeed)
        controller.setRateTransient(speed)
        chrome.showOSD(icon: "forward.fill", text: String(format: "%.1fx", speed), persistent: true)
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
        // 恢复保存倍速（与系统内核同键）。
        let savedRate = UserDefaults.standard.object(forKey: HawkConfig.PLAY_SPEED)
            .map { _ in Float(UserDefaults.standard.double(forKey: HawkConfig.PLAY_SPEED)) } ?? 1.0
        if savedRate > 0 {
            controller.playbackRate = KSPlayerSessionController.supportedPlaybackRates
                .min(by: { abs($0 - savedRate) < abs($1 - savedRate) }) ?? 1.0
        }
        controller.play(
            url: url,
            startPosition: max(startPosition, 0),
            headers: headers,
            onProgressChanged: onProgressChanged,
            onPlaybackEnded: onPlaybackEnded,
            onPlaybackFailed: onPlaybackFailed
        )
        applyPlayScale()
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
        if let url = URL(string: trimmed), url.scheme != nil {
            return url
        }
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: encoded), url.scheme != nil {
            return url
        }
        return nil
    }
}
