import SwiftUI

#if canImport(VLCKitSPM)
import VLCKitSPM
#if os(iOS)
import UIKit
#endif

/// VLCKit does not annotate `VLCMediaPlayer` as `Sendable`, but releasing it on
/// the main thread can synchronously wait on libVLC for several seconds. The
/// ticket transfers sole teardown ownership to one serial utility queue, which
/// also prevents several players from contending during rapid source changes.
private final class VLCMediaPlayerReleaseTicket: @unchecked Sendable {
    private var player: VLCMediaPlayer?

    init(player: VLCMediaPlayer) {
        self.player = player
    }

    func releasePlayer() {
        player = nil
    }
}

private enum VLCMediaPlayerReleaser {
    private static let queue = DispatchQueue(
        label: "com.tvbox.vlc-player-release",
        qos: .utility
    )

    static func release(_ player: VLCMediaPlayer) {
        let ticket = VLCMediaPlayerReleaseTicket(player: player)
        queue.async {
            ticket.releasePlayer()
        }
    }
}

@MainActor
final class VLCPlayerController: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    let subtitles = SubtitleState()
    static let supportedPlaybackRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    private static let defaultVolume = 100
    private static let maxVolume = 200
    private static let drawableSizeChangeThreshold: CGFloat = 24
    private static let drawableRebindMinimumInterval: TimeInterval = 1.2
    // 这些选项在播放器实例级别生效，优先约束 libvlc 的追时钟/丢帧行为。
    private static let stablePlaybackOptions: [String] = [
        "--no-drop-late-frames",
        "--no-skip-frames",
        "--clock-synchro=0",
        "--clock-jitter=0"
    ]
    private var _mediaPlayer: VLCMediaPlayer?
    var mediaPlayer: VLCMediaPlayer {
        if let existing = _mediaPlayer {
            return existing
        }
        let player = VLCMediaPlayer(options: VLCPlayerController.stablePlaybackOptions)
        _mediaPlayer = player
        player.delegate = self
        player.drawable = persistentDrawableView
        return player
    }
    @Published var isPreparing = true
    var isActuallyPlaying: Bool { isPlaying }
    @Published var isPlaying = false
    @Published var currentTimeSeconds: Double = 0
    @Published var durationSeconds: Double = 0
    @Published var playbackRate: Float = 1.0
    @Published var volume: Int = defaultVolume
    /// 点播错误态（统一错误层展示；直播不使用）。
    @Published var playbackError: String?
    @Published var audioTracks: [PlayerTrackChoice] = []
    @Published var selectedAudioTrackID: Int?
    @Published var videoTracks: [PlayerTrackChoice] = []
    @Published var selectedVideoTrackID: Int?
    #if os(macOS)
    private let persistentDrawableView = NSView(frame: .zero)
    private weak var lastAttachedContainer: NSView?
    #else
    private let persistentDrawableView = UIView(frame: .zero)
    private weak var lastAttachedContainer: UIView?
    #endif
    private var rebindWorkItems: [DispatchWorkItem] = []
    private var lastDrawableContainerIdentifier: ObjectIdentifier?
    private var lastDrawableContainerSize: CGSize = .zero
    private var lastDrawableRebindAt: Date = .distantPast
    
    var hasValidDuration: Bool {
        durationSeconds > 0
    }
    
    private var progressTimer: Timer?
    private var pendingSeekSeconds: Double?
    private var isLive = false
    private var isInBufferingState = false
    private var pendingVodBufferingConfirmWorkItem: DispatchWorkItem?
    private var bufferingBaselineSecondsVod: Double = 0
    private var decodeMode: VideoDecodeMode = .auto
    private var decodeModeOverride: VideoDecodeMode?
    private var hasAttemptedSoftDecodeFallback = false
    private var bufferMode: VLCBufferMode = .defaultMode
    private var bufferingFallbackWorkItem: DispatchWorkItem?
    private var delayedPreparingWorkItem: DispatchWorkItem?
    private var currentMediaURLString: String?
    private var currentMediaHeaders: [String: String] = [:]
    private var currentMediaIsLive = false
    private var currentMediaDecodeMode: VideoDecodeMode = .auto
    private var currentMediaBufferMode: VLCBufferMode = .defaultMode
    private var onProgressChanged: ((Double, Double?) -> Void)?
    private var onPlaybackEnded: (() -> Void)?
    private var onPlaybackFailed: (() -> Void)?
    private let progressUpdateIntervalVod: TimeInterval = 0.5
    private let progressUpdateIntervalLive: TimeInterval = 1.0
    private let bufferingFallbackThresholdLive: TimeInterval = 4.0
    private let bufferingConfirmDelayVod: TimeInterval = 0.35
    private let bufferingIndicatorDelayVod: TimeInterval = 1.2
    private let vodBufferingProgressAdvanceThreshold: Double = 0.25
    private let progressPublishThreshold: Double = 0.25
    private let durationPublishThreshold: Double = 0.5
    private var lastNonZeroVolume = defaultVolume
    
    override init() {
        super.init()
        let savedObj = UserDefaults.standard.object(forKey: HawkConfig.PLAY_SPEED)
        let savedRate = savedObj != nil ? Float(UserDefaults.standard.double(forKey: HawkConfig.PLAY_SPEED)) : 1.0
        playbackRate = Self.normalizedPlaybackRate(from: savedRate)
        decodeMode = VideoDecodeMode.fromStoredValue(
            UserDefaults.standard.integer(forKey: HawkConfig.PLAY_DECODE_MODE)
        )
        bufferMode = VLCBufferMode.fromStoredValue(
            UserDefaults.standard.integer(forKey: HawkConfig.PLAY_VLC_BUFFER_MODE)
        )
        let savedVolumeObj = UserDefaults.standard.object(forKey: HawkConfig.PLAY_VOLUME)
        let savedVolume = savedVolumeObj != nil ? UserDefaults.standard.integer(forKey: HawkConfig.PLAY_VOLUME) : Self.defaultVolume
        volume = Self.normalizedVolume(from: savedVolume)
        if volume > 0 {
            lastNonZeroVolume = volume
        }
        #if os(macOS)
        persistentDrawableView.wantsLayer = true
        persistentDrawableView.layer?.backgroundColor = NSColor.black.cgColor
        #else
        persistentDrawableView.backgroundColor = .black
        #endif
    }
    
    deinit {
        progressTimer?.invalidate()
        rebindWorkItems.forEach { $0.cancel() }
        pendingVodBufferingConfirmWorkItem?.cancel()
        bufferingFallbackWorkItem?.cancel()
        delayedPreparingWorkItem?.cancel()
        if let player = _mediaPlayer {
            _mediaPlayer = nil
            // VLCMediaPlayer 的 dealloc 会阻塞（libvlc_media_player_release 内部 dispatch_sync 到主线程）。
            // 将唯一引用交给串行后台释放器，避免阻塞主线程和多个实例同时析构。
            VLCMediaPlayerReleaser.release(player)
        }
    }
    
    func play(
        url: URL,
        startPosition: Double,
        isLive: Bool,
        headers: [String: String] = [:],
        onProgressChanged: ((Double, Double?) -> Void)?,
        onPlaybackEnded: (() -> Void)?,
        onPlaybackFailed: (() -> Void)?
    ) {
        PlayerAudioSession.activate()
        let targetURLString = url.absoluteString
        let isNewMedia = currentMediaURLString != targetURLString
            || currentMediaIsLive != isLive
            || currentMediaHeaders != headers
        if isNewMedia {
            resetPlaybackRecoveryState()
            subtitles.reset()
            playbackError = nil
            audioTracks = []
            videoTracks = []
            selectedAudioTrackID = nil
            selectedVideoTrackID = nil
        }
        syncDecodeModeFromSettings()
        syncBufferModeFromSettings()
        
        // 同一路径/同场景（点播或直播）时复用当前实例，避免切全屏触发重新加载
        if currentMediaURLString == targetURLString,
           currentMediaIsLive == isLive,
           currentMediaHeaders == headers,
           currentMediaDecodeMode == decodeMode,
           currentMediaBufferMode == bufferMode,
           mediaPlayer.media != nil {
            self.onProgressChanged = onProgressChanged
            self.onPlaybackEnded = onPlaybackEnded
            self.onPlaybackFailed = onPlaybackFailed
            self.isLive = isLive
            applyPlaybackRate()
            applyVolume()
            refreshPlaybackFlags()
            emitProgress()
            return
        }
        
        stopProgressTimer()
        cancelBufferingFallbackTimer()
        cancelDelayedPreparingIndicator()
        cancelPendingVodBufferingConfirmation()
        isInBufferingState = false
        self.onProgressChanged = onProgressChanged
        self.onPlaybackEnded = onPlaybackEnded
        self.onPlaybackFailed = onPlaybackFailed
        self.isLive = isLive
        pendingSeekSeconds = isLive ? nil : max(startPosition, 0)
        setPlaybackStatus(preparing: true, playing: false)
        resetProgressState()
        
        mediaPlayer.stop()
        let media = VLCMedia(url: url)
        
        let cacheConfig = Self.cacheConfig(isLive: isLive, bufferMode: bufferMode)
        let enableFrameDrop = isLive ? bufferMode.enableFrameDrop : false
        let enableSkipFrames = isLive && bufferMode.enableFrameDrop
        var mediaOptions: [String: Any] = [
            "network-caching": cacheConfig.network,
            "live-caching": cacheConfig.live,
            "file-caching": cacheConfig.file,
            "http-reconnect": 1,
            "http-user-agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        ]
        for (name, value) in headers {
            switch name.lowercased() {
            case "user-agent": mediaOptions["http-user-agent"] = value
            case "referer", "referrer": mediaOptions["http-referrer"] = value
            case "cookie": mediaOptions["http-cookie"] = value
            default: break
            }
        }
        if !isLive {
            mediaOptions["avcodec-hurry-up"] = 0
            mediaOptions["clock-synchro"] = 0
        }

        if let hwOption = decodeMode.vlcHardwareDecodeOption {
            mediaOptions["avcodec-hw"] = hwOption
        }
        if isLive {
            mediaOptions["avcodec-fast"] = 1
        }
        if url.scheme?.lowercased() == "rtsp" {
            mediaOptions["rtsp-tcp"] = 1
        }
        
        media.addOptions(mediaOptions)
        // 对布尔型选项使用显式 no- 前缀，避免 0/1 在不同 libvlc 版本下解释不一致。
        media.addOption(enableFrameDrop ? "drop-late-frames" : "no-drop-late-frames")
        media.addOption(enableSkipFrames ? "skip-frames" : "no-skip-frames")
        
        mediaPlayer.media = media
        mediaPlayer.play()
        applyPlaybackRate()
        applyVolume()
        startProgressTimer()
        currentMediaURLString = targetURLString
        currentMediaHeaders = headers
        currentMediaIsLive = isLive
        currentMediaDecodeMode = decodeMode
        currentMediaBufferMode = bufferMode
    }
    
    func stop() {
        subtitles.reset()
        stopProgressTimer()
        resetPlaybackRecoveryState()
        cancelScheduledRebinds()
        onProgressChanged = nil
        onPlaybackEnded = nil
        onPlaybackFailed = nil
        pendingSeekSeconds = nil
        setPlaybackStatus(preparing: false, playing: false)
        resetProgressState()
        currentMediaURLString = nil
        currentMediaHeaders = [:]
        currentMediaIsLive = false
        currentMediaDecodeMode = .auto
        currentMediaBufferMode = .defaultMode
        guard let player = _mediaPlayer else { return }
        // 立即静音（audio.volume 是轻量属性设置，不会 dispatch_sync）
        player.audio?.volume = 0
        // 将 mediaPlayer 引用移到后台释放。
        // 不调用 pause/stop/media=nil 等 VLC API — 它们会 dispatch_sync 回主线程导致卡顿。
        // VLCMediaPlayer 的 dealloc 会在后台线程自然完成清理。
        _mediaPlayer = nil
        VLCMediaPlayerReleaser.release(player)
    }
    
    func selectSubtitle(_ selection: SubtitleSelection) {
        if case .track(let id) = selection, !subtitles.tracks.contains(where: { $0.id == id }) { return }
        subtitles.selection = selection
        applySubtitleSelection()
    }

    private func applySubtitleSelection() {
        guard let player = _mediaPlayer else { return }
        let id = subtitles.desiredTrackID()
        player.currentVideoSubTitleIndex = Int32(id ?? -1)
        subtitles.selectedTrackID = id
    }

    private func refreshSubtitleTracks() {
        guard let player = _mediaPlayer else { return }
        let names = player.videoSubTitlesNames as? [String] ?? []
        let indexes = (player.videoSubTitlesIndexes as? [NSNumber] ?? []).map(\.intValue)
        let tracks = SubtitleTrack.vlcTracks(names: names, indexes: indexes)
        if subtitles.tracks != tracks {
            subtitles.tracks = tracks
            applySubtitleSelection()
        }
        let loading = tracks.isEmpty && [.opening, .buffering].contains(player.state)
        if subtitles.isLoading != loading { subtitles.isLoading = loading }
        let id = player.currentVideoSubTitleIndex
        let selected = id >= 0 ? Int(id) : nil
        if subtitles.selectedTrackID != selected { subtitles.selectedTrackID = selected }
    }

    func selectAudioTrack(id: Int) {
        mediaPlayer.currentAudioTrackIndex = Int32(id)
        selectedAudioTrackID = id
    }

    func selectVideoTrack(id: Int) {
        mediaPlayer.currentVideoTrackIndex = Int32(id)
        selectedVideoTrackID = id
    }

    /// 长按倍速：只改底层 rate，不落盘；松开 restorePlaybackRate。
    func setRateTransient(_ rate: Float) {
        mediaPlayer.rate = rate
    }

    func restorePlaybackRate() {
        mediaPlayer.rate = playbackRate
    }

    #if os(iOS)
    /// VLC 抓帧到临时文件再读回；失败返回 nil（降级提示）。
    func snapshotImage() -> UIImage? {
        let path = NSTemporaryDirectory() + "vlc-snapshot-\(UUID().uuidString).png"
        mediaPlayer.saveVideoSnapshot(at: path, withWidth: 0, andHeight: 0)
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              !data.isEmpty else { return nil }
        return UIImage(data: data)
    }
    #endif

    private func refreshTracks() {
        guard let player = _mediaPlayer else { return }
        let audio = SubtitleTrack.vlcTracks(
            names: player.audioTrackNames as? [String] ?? [],
            indexes: (player.audioTrackIndexes as? [NSNumber] ?? []).map(\.intValue)
        ).map { PlayerTrackChoice(id: $0.id, name: $0.title) }
        if audioTracks != audio { audioTracks = audio }
        let audioID = player.currentAudioTrackIndex
        let selectedAudio = audioID >= 0 ? Int(audioID) : nil
        if selectedAudioTrackID != selectedAudio { selectedAudioTrackID = selectedAudio }
        let video = SubtitleTrack.vlcTracks(
            names: player.videoTrackNames as? [String] ?? [],
            indexes: (player.videoTrackIndexes as? [NSNumber] ?? []).map(\.intValue)
        ).map { PlayerTrackChoice(id: $0.id, name: $0.title) }
        if videoTracks != video { videoTracks = video }
        let videoID = player.currentVideoTrackIndex
        let selectedVideo = videoID >= 0 ? Int(videoID) : nil
        if selectedVideoTrackID != selectedVideo { selectedVideoTrackID = selectedVideo }
    }

    func togglePlayback() {
        if isPlaying {
            mediaPlayer.pause()
        } else {
            mediaPlayer.play()
            applyPlaybackRate()
        }
    }
    
    func setPlaybackRate(_ rate: Float) {
        let normalized = Self.normalizedPlaybackRate(from: rate)
        playbackRate = normalized
        UserDefaults.standard.set(Double(normalized), forKey: HawkConfig.PLAY_SPEED)
        applyPlaybackRate()
    }
    
    func increasePlaybackRate() {
        guard let index = Self.supportedPlaybackRates.firstIndex(of: playbackRate),
              index + 1 < Self.supportedPlaybackRates.count else { return }
        setPlaybackRate(Self.supportedPlaybackRates[index + 1])
    }
    
    func decreasePlaybackRate() {
        guard let index = Self.supportedPlaybackRates.firstIndex(of: playbackRate),
              index - 1 >= 0 else { return }
        setPlaybackRate(Self.supportedPlaybackRates[index - 1])
    }

    func setVolume(_ value: Int) {
        let normalized = Self.normalizedVolume(from: value)
        if volume != normalized {
            volume = normalized
        }
        if normalized > 0 {
            lastNonZeroVolume = normalized
        }
        UserDefaults.standard.set(normalized, forKey: HawkConfig.PLAY_VOLUME)
        applyVolume()
    }

    func toggleMute() {
        if volume == 0 {
            let restored = lastNonZeroVolume > 0 ? lastNonZeroVolume : Self.defaultVolume
            setVolume(restored)
        } else {
            setVolume(0)
        }
    }
    
    #if os(macOS)
    func attachDrawable(to container: NSView) {
        let containerIdentifier = ObjectIdentifier(container)
        let containerSize = container.bounds.size
        let containerChanged = lastDrawableContainerIdentifier != containerIdentifier
        let sizeChanged = hasSignificantContainerSizeChange(to: containerSize)
        let canRebindForSizeChange = canRebindDrawableForSizeChange()
        lastAttachedContainer = container
        lastDrawableContainerIdentifier = containerIdentifier
        lastDrawableContainerSize = containerSize
        let shouldRebind = containerChanged || (sizeChanged && canRebindForSizeChange) || persistentDrawableView.superview !== container || mediaPlayer.drawable == nil

        if persistentDrawableView.superview !== container {
            persistentDrawableView.removeFromSuperview()
            persistentDrawableView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(persistentDrawableView)
            NSLayoutConstraint.activate([
                persistentDrawableView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                persistentDrawableView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                persistentDrawableView.topAnchor.constraint(equalTo: container.topAnchor),
                persistentDrawableView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            container.layoutSubtreeIfNeeded()
        }

        guard shouldRebind else { return }

        cancelScheduledRebinds()
        refreshDrawableBinding()
        scheduleDelayedDrawableRebind(for: container)
        resumePlaybackAfterDrawableRebindIfNeeded()
    }
    
    func detachDrawable(from container: NSView) {
        if lastAttachedContainer === container {
            lastAttachedContainer = nil
            lastDrawableContainerIdentifier = nil
            lastDrawableContainerSize = .zero
        }
        cancelScheduledRebinds()
        if persistentDrawableView.superview === container {
            persistentDrawableView.removeFromSuperview()
        }
    }
    #else
    func attachDrawable(to container: UIView) {
        let containerIdentifier = ObjectIdentifier(container)
        let containerSize = container.bounds.size
        let containerChanged = lastDrawableContainerIdentifier != containerIdentifier
        let sizeChanged = hasSignificantContainerSizeChange(to: containerSize)
        let canRebindForSizeChange = canRebindDrawableForSizeChange()
        lastAttachedContainer = container
        lastDrawableContainerIdentifier = containerIdentifier
        lastDrawableContainerSize = containerSize
        let shouldRebind = containerChanged || (sizeChanged && canRebindForSizeChange) || persistentDrawableView.superview !== container || mediaPlayer.drawable == nil

        if persistentDrawableView.superview !== container {
            persistentDrawableView.removeFromSuperview()
            persistentDrawableView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(persistentDrawableView)
            NSLayoutConstraint.activate([
                persistentDrawableView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                persistentDrawableView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                persistentDrawableView.topAnchor.constraint(equalTo: container.topAnchor),
                persistentDrawableView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            container.layoutIfNeeded()
        }

        guard shouldRebind else { return }

        cancelScheduledRebinds()
        refreshDrawableBinding()
        scheduleDelayedDrawableRebind(for: container)
        resumePlaybackAfterDrawableRebindIfNeeded()
    }
    
    func detachDrawable(from container: UIView) {
        if lastAttachedContainer === container {
            lastAttachedContainer = nil
            lastDrawableContainerIdentifier = nil
            lastDrawableContainerSize = .zero
        }
        cancelScheduledRebinds()
        if persistentDrawableView.superview === container {
            persistentDrawableView.removeFromSuperview()
        }
    }
    #endif

    private func refreshDrawableBinding() {
        #if os(macOS)
        // macOS: 强制重绑视频输出，规避切全屏后偶发“有声音无画面”
        mediaPlayer.drawable = nil
        mediaPlayer.drawable = persistentDrawableView
        #else
        // iOS: 直接赋值，不置空 drawable，避免触发 state change 导致 SwiftUI dismiss 动画中断
        mediaPlayer.drawable = persistentDrawableView
        #endif
        lastDrawableRebindAt = Date()
    }

    private func cancelScheduledRebinds() {
        rebindWorkItems.forEach { $0.cancel() }
        rebindWorkItems.removeAll()
    }

    private func hasSignificantContainerSizeChange(to newSize: CGSize) -> Bool {
        let previousSize = lastDrawableContainerSize
        guard previousSize != .zero else { return false }
        let widthChanged = abs(newSize.width - previousSize.width) > Self.drawableSizeChangeThreshold
        let heightChanged = abs(newSize.height - previousSize.height) > Self.drawableSizeChangeThreshold
        return widthChanged || heightChanged
    }

    private func canRebindDrawableForSizeChange() -> Bool {
        Date().timeIntervalSince(lastDrawableRebindAt) >= Self.drawableRebindMinimumInterval
    }

    private func resumePlaybackAfterDrawableRebindIfNeeded() {
        guard mediaPlayer.media != nil else { return }
        if !mediaPlayer.isPlaying,
           mediaPlayer.state != .opening,
           mediaPlayer.state != .buffering {
            mediaPlayer.play()
        }
        applyPlaybackRate()
    }

    #if os(macOS)
    private func scheduleDelayedDrawableRebind(for container: NSView) {
        [0.05, 0.18].forEach { delay in
            let workItem = DispatchWorkItem { [weak self, weak container] in
                guard let self, let container else { return }
                guard self.lastAttachedContainer === container else { return }
                guard self.persistentDrawableView.superview === container else { return }
                self.refreshDrawableBinding()
                self.resumePlaybackAfterDrawableRebindIfNeeded()
            }
            rebindWorkItems.append(workItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }
    #else
    private func scheduleDelayedDrawableRebind(for container: UIView) {
        [0.05, 0.18].forEach { delay in
            let workItem = DispatchWorkItem { [weak self, weak container] in
                guard let self, let container else { return }
                guard self.lastAttachedContainer === container else { return }
                guard self.persistentDrawableView.superview === container else { return }
                self.refreshDrawableBinding()
                self.resumePlaybackAfterDrawableRebindIfNeeded()
            }
            rebindWorkItems.append(workItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }
    #endif
    
    func seek(by offset: Double) {
        guard !isLive else { return }
        var target = max(currentTimeSeconds + offset, 0)
        if hasValidDuration {
            target = min(target, durationSeconds)
        }
        seek(to: target)
    }
    
    func seek(to seconds: Double) {
        guard !isLive else { return }
        let maxSeconds = min(durationSeconds > 0 ? durationSeconds : Double(Int32.max) / 1000.0, Double(Int32.max) / 1000.0)
        let value = max(0, min(seconds, maxSeconds))
        mediaPlayer.time = VLCTime(int: Int32(value * 1000.0))
        emitProgress()
    }
    
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        Task { @MainActor [weak self] in
            self?.handlePlayerStateChanged()
        }
    }
    
    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        // 使用定时器统一采样进度，避免 VLC 高频 time 回调带来主线程负载。
    }
    
    private func handlePlayerStateChanged() {
        switch mediaPlayer.state {
        case .opening, .buffering:
            handleBufferingState()
        case .playing:
            handlePlayingState()
        case .paused:
            isInBufferingState = false
            cancelDelayedPreparingIndicator()
            cancelPendingVodBufferingConfirmation()
            setPlaybackStatus(preparing: false, playing: false)
            cancelBufferingFallbackTimer()
        case .ended:
            isInBufferingState = false
            cancelDelayedPreparingIndicator()
            cancelPendingVodBufferingConfirmation()
            setPlaybackStatus(preparing: false, playing: false)
            cancelBufferingFallbackTimer()
            onPlaybackEnded?()
        case .error:
            isInBufferingState = false
            cancelDelayedPreparingIndicator()
            cancelPendingVodBufferingConfirmation()
            setPlaybackStatus(preparing: false, playing: false)
            cancelBufferingFallbackTimer()
            if !isLive {
                playbackError = "VLC 播放失败（格式不支持或网络错误）"
            }
            onPlaybackFailed?()
        case .stopped:
            isInBufferingState = false
            cancelDelayedPreparingIndicator()
            cancelPendingVodBufferingConfirmation()
            setPlaybackStatus(preparing: false, playing: false)
            cancelBufferingFallbackTimer()
        default:
            break
        }
    }
    
    private func startProgressTimer() {
        stopProgressTimer()
        let interval = isLive ? progressUpdateIntervalLive : progressUpdateIntervalVod
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.emitProgress()
            }
        }
        timer.tolerance = interval * 0.25
        progressTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    
    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }
    
    private func applyPendingSeekIfNeeded() {
        guard let pendingSeekSeconds, pendingSeekSeconds > 0 else { return }
        seek(to: pendingSeekSeconds)
        self.pendingSeekSeconds = nil
    }
    
    private func emitProgress() {
        refreshPlaybackFlags()
        refreshSubtitleTracks()
        refreshTracks()
        guard !isLive else { return }
        let current = currentSeconds()
        guard current.isFinite, current >= 0 else { return }
        
        let roundedCurrent = (current / progressPublishThreshold).rounded() * progressPublishThreshold
        let didUpdateCurrent = abs(roundedCurrent - currentTimeSeconds) >= progressPublishThreshold
        if didUpdateCurrent {
            currentTimeSeconds = roundedCurrent
        }
        
        var didUpdateDuration = false
        if let duration = durationSecondsFromMedia() {
            if abs(duration - durationSeconds) >= durationPublishThreshold {
                durationSeconds = duration
                didUpdateDuration = true
            }
        }
        
        guard didUpdateCurrent || didUpdateDuration else { return }
        onProgressChanged?(currentTimeSeconds, hasValidDuration ? durationSeconds : nil)
    }
    
    private func refreshPlaybackFlags() {
        // 部分直播源会长时间停留在 buffering/opening 回调，但实际已开始渲染。
        // 使用底层 isPlaying 兜底，避免“永远加载中”。
        if mediaPlayer.isPlaying {
            isInBufferingState = false
            cancelDelayedPreparingIndicator()
            cancelPendingVodBufferingConfirmation()
            setPlaybackStatus(preparing: false, playing: true)
            cancelBufferingFallbackTimer()
            return
        }
        
        switch mediaPlayer.state {
        case .opening, .buffering:
            setPlaybackStatus(preparing: true, playing: false)
        case .playing:
            setPlaybackStatus(preparing: false, playing: true)
        case .paused, .stopped, .ended, .error:
            setPlaybackStatus(preparing: false, playing: false)
        default:
            break
        }
    }
    
    private func applyPlaybackRate() {
        guard mediaPlayer.rate != playbackRate else { return }
        mediaPlayer.rate = playbackRate
    }

    private func applyVolume() {
        let target = Int32(volume)
        guard mediaPlayer.audio?.volume != target else { return }
        mediaPlayer.audio?.volume = target
    }
    
    private func syncDecodeModeFromSettings() {
        if let decodeModeOverride {
            decodeMode = decodeModeOverride
            return
        }
        decodeMode = VideoDecodeMode.fromStoredValue(
            UserDefaults.standard.integer(forKey: HawkConfig.PLAY_DECODE_MODE)
        )
    }

    private func syncBufferModeFromSettings() {
        bufferMode = VLCBufferMode.fromStoredValue(
            UserDefaults.standard.integer(forKey: HawkConfig.PLAY_VLC_BUFFER_MODE)
        )
    }
    
    private static func normalizedPlaybackRate(from raw: Float) -> Float {
        guard !supportedPlaybackRates.isEmpty else { return 1.0 }
        return supportedPlaybackRates.min(by: { abs($0 - raw) < abs($1 - raw) }) ?? 1.0
    }

    private static func normalizedVolume(from raw: Int) -> Int {
        min(max(raw, 0), maxVolume)
    }
    
    private static func cacheConfig(isLive: Bool, bufferMode: VLCBufferMode) -> (network: Int, live: Int, file: Int) {
        bufferMode.cacheConfig(isLive: isLive)
    }

    private func scheduleBufferingFallbackIfNeeded() {
        guard isLive else { return }
        guard bufferingFallbackWorkItem == nil else { return }
        guard !hasAttemptedSoftDecodeFallback else { return }
        guard decodeMode != .software else { return }
        guard mediaPlayer.media != nil else { return }

        let delay = bufferingFallbackThresholdLive
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.attemptSoftDecodeFallbackIfNeeded()
            }
        }
        bufferingFallbackWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelBufferingFallbackTimer() {
        bufferingFallbackWorkItem?.cancel()
        bufferingFallbackWorkItem = nil
    }

    private func attemptSoftDecodeFallbackIfNeeded() {
        cancelBufferingFallbackTimer()
        guard !hasAttemptedSoftDecodeFallback else { return }
        guard decodeMode != .software else { return }
        guard let urlString = currentMediaURLString, let url = URL(string: urlString) else { return }
        guard mediaPlayer.media != nil else { return }

        hasAttemptedSoftDecodeFallback = true
        decodeModeOverride = .software
        let resumePosition = isLive ? 0 : max(currentSeconds(), 0)
        play(
            url: url,
            startPosition: resumePosition,
            isLive: isLive,
            onProgressChanged: onProgressChanged,
            onPlaybackEnded: onPlaybackEnded,
            onPlaybackFailed: onPlaybackFailed
        )
    }

    private func handleBufferingState() {
        if isLive {
            if !isInBufferingState {
                isInBufferingState = true
            }
            setPlaybackStatus(preparing: true, playing: false)
            scheduleBufferingFallbackIfNeeded()
            return
        }

        if isInBufferingState {
            if isPlaying {
                isPlaying = false
            }
            scheduleDelayedPreparingIndicatorForVod()
            return
        }

        scheduleVodBufferingConfirmationIfNeeded()
    }

    private func handlePlayingState() {
        playbackError = nil
        refreshTracks()
        cancelPendingVodBufferingConfirmation()
        isInBufferingState = false
        cancelDelayedPreparingIndicator()
        setPlaybackStatus(preparing: false, playing: true)
        cancelBufferingFallbackTimer()
        applyPlaybackRate()
        applyVolume()
        applyPendingSeekIfNeeded()
    }

    private func scheduleDelayedPreparingIndicatorForVod() {
        guard !isLive else { return }
        guard delayedPreparingWorkItem == nil else { return }
        guard !isPreparing else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.isInBufferingState, !self.mediaPlayer.isPlaying else { return }
            guard self.isStillStalledSinceBufferingStartedVod() else { return }
            self.setPlaybackStatus(preparing: true, playing: false)
        }
        delayedPreparingWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + bufferingIndicatorDelayVod, execute: workItem)
    }

    private func cancelDelayedPreparingIndicator() {
        delayedPreparingWorkItem?.cancel()
        delayedPreparingWorkItem = nil
    }

    private func scheduleVodBufferingConfirmationIfNeeded() {
        guard !isLive else { return }
        guard pendingVodBufferingConfirmWorkItem == nil else { return }
        bufferingBaselineSecondsVod = max(currentSeconds(), currentTimeSeconds)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingVodBufferingConfirmWorkItem = nil
            guard self.isBufferingLikeState(self.mediaPlayer.state) else { return }
            guard !self.mediaPlayer.isPlaying else { return }
            guard self.isStillStalledSinceBufferingStartedVod() else { return }
            self.enterConfirmedVodBufferingState()
        }
        pendingVodBufferingConfirmWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + bufferingConfirmDelayVod, execute: workItem)
    }

    private func cancelPendingVodBufferingConfirmation() {
        pendingVodBufferingConfirmWorkItem?.cancel()
        pendingVodBufferingConfirmWorkItem = nil
    }

    private func enterConfirmedVodBufferingState() {
        guard !isLive else { return }
        guard !mediaPlayer.isPlaying else { return }
        if !isInBufferingState {
            isInBufferingState = true
        }
        if isPlaying {
            isPlaying = false
        }
        scheduleDelayedPreparingIndicatorForVod()
    }

    private func isStillStalledSinceBufferingStartedVod() -> Bool {
        let current = max(currentSeconds(), currentTimeSeconds)
        return (current - bufferingBaselineSecondsVod) < vodBufferingProgressAdvanceThreshold
    }

    private func isBufferingLikeState(_ state: VLCMediaPlayerState) -> Bool {
        switch state {
        case .opening, .buffering:
            return true
        default:
            return false
        }
    }

    private func resetPlaybackRecoveryState() {
        cancelBufferingFallbackTimer()
        cancelDelayedPreparingIndicator()
        cancelPendingVodBufferingConfirmation()
        hasAttemptedSoftDecodeFallback = false
        decodeModeOverride = nil
        isInBufferingState = false
        bufferingBaselineSecondsVod = 0
    }
    
    private func setPlaybackStatus(preparing: Bool, playing: Bool) {
        if isPreparing != preparing {
            isPreparing = preparing
        }
        if isPlaying != playing {
            isPlaying = playing
        }
    }
    
    private func resetProgressState() {
        if currentTimeSeconds != 0 {
            currentTimeSeconds = 0
        }
        if durationSeconds != 0 {
            durationSeconds = 0
        }
    }
    
    private func currentSeconds() -> Double {
        let raw = mediaPlayer.time.intValue
        if raw < 0 { return 0 }
        return Double(raw) / 1000.0
    }
    
    private func durationSecondsFromMedia() -> Double? {
        let raw = mediaPlayer.media?.length.intValue ?? 0
        guard raw > 0 else { return nil }
        return Double(raw) / 1000.0
    }
}

struct VLCVodPlayerView: View {
    let urlString: String
    var headers: [String: String] = [:]
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Void)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    var sharedController: VLCPlayerController? = nil
    var chromeContext: PlayerChromeContext? = nil
    var onPlaybackFailed: (() -> Void)? = nil
    var onSwitchEngine: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    @StateObject private var ownedController = VLCPlayerController()
    @StateObject private var chrome = PlayerChromeState()
    @AppStorage(HawkConfig.DANMAKU_ON) private var danmakuOn = true
    @State private var scrubPreviewSeconds: Double?
    @State private var startPlaybackTask: Task<Void, Never>?
    @State private var sleepPreventionOwner = UUID()
    @State private var videoZoomScale: CGFloat = 1.0
    @State private var isBoosting = false

    private var controller: VLCPlayerController {
        sharedController ?? ownedController
    }

    private var isFullScreen: Bool { chromeContext?.isFullScreen == true }

    var body: some View {
        ZStack {
            Color.black
            VLCDrawableView(controller: controller)
                .scaleEffect(videoZoomScale)
            #if !os(iOS)
                .onTapGesture(count: 2) {
                    onToggleFullScreen?()
                }
                .onTapGesture(count: 1) {
                    chrome.toggleControls()
                }
            #endif
        }
        #if os(iOS)
        .overlay {
            PlayerGestureLayer(
                onSeekPreview: { scrubPreviewSeconds = $0 },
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
                currentTime: controller.currentTimeSeconds,
                duration: controller.durationSeconds
            )
        }
        #endif
        .overlay {
            PlayerChromeOverlay(
                state: chrome,
                context: chromeContext,
                model: chromeModel,
                actions: chromeActions
            ) {
                SubtitleMenu(state: controller.subtitles, iconOnly: isFullScreen) { selection in
                    chrome.wake()
                    controller.selectSubtitle(selection)
                }
            }
        }
        .overlay {
            KeyboardShortcutCaptureView(
                onLeft: { chrome.wake(); controller.seek(by: -seekStep); chrome.showOSD(icon: "gobackward.\(Int(seekStep))") },
                onRight: { chrome.wake(); controller.seek(by: seekStep); chrome.showOSD(icon: "goforward.\(Int(seekStep))") },
                onTogglePlayPause: { chrome.wake(); togglePlaybackWithOSD() },
                onToggleFullScreen: { chrome.wake(); onToggleFullScreen?() },
                onDecreaseSpeed: { chrome.wake(); controller.decreasePlaybackRate(); chrome.showOSD(icon: "tortoise.fill") },
                onIncreaseSpeed: { chrome.wake(); controller.increasePlaybackRate(); chrome.showOSD(icon: "hare.fill") },
                onVolumeDown: {
                    chrome.wake()
                    controller.setVolume(controller.volume - volumeStep)
                    chrome.showOSD(icon: controller.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                },
                onVolumeUp: {
                    chrome.wake()
                    controller.setVolume(controller.volume + volumeStep)
                    chrome.showOSD(icon: controller.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
            )
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(_): chrome.wake()
            case .ended: break
            }
        }
        .onAppear {
            PlayerAudioSession.activate()
            startPlayback()
            chrome.wake()
            chrome.setPlaying(controller.isPlaying)
            beginNowPlaying()
            #if os(macOS)
            PlaybackSleepPreventer.shared.setPlaybackActive(controller.isPlaying, owner: sleepPreventionOwner)
            #endif
        }
        .onChange(of: urlString) { _, _ in
            startPlayback()
            chrome.wake()
            beginNowPlaying()
        }
        .onChange(of: headers) { _, _ in
            startPlayback()
            chrome.wake()
        }
        .onChange(of: controller.isPlaying) { _, playing in
            chrome.setPlaying(playing)
            PlayerIdleTimer.shared.setActive(playing, owner: sleepPreventionOwner)
            updateNowPlaying()
            #if os(macOS)
            PlaybackSleepPreventer.shared.setPlaybackActive(playing, owner: sleepPreventionOwner)
            #endif
        }
        .onChange(of: controller.currentTimeSeconds) { _, _ in
            updateNowPlaying()
        }
        .onDisappear {
            #if os(macOS)
            PlaybackSleepPreventer.shared.end(owner: sleepPreventionOwner)
            #endif
            PlayerIdleTimer.shared.end(owner: sleepPreventionOwner)
            PlayerNowPlaying.shared.end(owner: sleepPreventionOwner)
            #if os(iOS)
            if isFullScreen { PlayerOrientation.restore() }
            #endif
            startPlaybackTask?.cancel()
            startPlaybackTask = nil
            if sharedController == nil {
                controller.stop()
            }
        }
    }

    // MARK: - Chrome 模型/动作
    // 降级说明：VLC 无可靠缓冲段/网速（media stats 不稳定），缓冲层只显示指示器；
    // PiP 需 AVPlayerLayer，VLC 不提供画中画按钮（切系统内核可用）。

    private var chromeModel: PlayerChromeModel {
        var model = PlayerChromeModel()
        model.isPlaying = controller.isPlaying
        model.currentTime = scrubPreviewSeconds ?? controller.currentTimeSeconds
        model.duration = controller.durationSeconds
        model.bufferedSeconds = nil
        model.rate = controller.playbackRate
        model.rates = VLCPlayerController.supportedPlaybackRates
        model.isPreparing = controller.isPreparing
        model.bufferingText = nil
        model.errorMessage = controller.playbackError
        model.danmakuOn = danmakuOn
        model.audioTracks = controller.audioTracks
        model.selectedAudioTrackID = controller.selectedAudioTrackID
        model.videoTracks = controller.videoTracks
        model.selectedVideoTrackID = controller.selectedVideoTrackID
        model.aspectFill = nil
        #if os(iOS)
        model.screenshotAvailable = isFullScreen
        #endif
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
        actions.onScrubbing = { scrubPreviewSeconds = $0 }
        actions.onSelectRate = { controller.setPlaybackRate($0) }
        actions.onToggleFullScreen = onToggleFullScreen
        actions.onToggleDanmaku = {
            danmakuOn.toggle()
            chrome.showOSD(icon: danmakuOn ? "text.bubble.fill" : "text.bubble",
                           text: danmakuOn ? "弹幕已开启 · 暂无弹幕源" : "弹幕已关闭")
        }
        actions.onSelectAudioTrack = { id in
            controller.selectAudioTrack(id: id)
            if let name = controller.audioTracks.first(where: { $0.id == id })?.name {
                chrome.showOSD(icon: "waveform", text: name)
            }
        }
        actions.onSelectVideoTrack = { id in
            controller.selectVideoTrack(id: id)
            if let name = controller.videoTracks.first(where: { $0.id == id })?.name {
                chrome.showOSD(icon: "film", text: name)
            }
        }
        #if os(iOS)
        actions.onScreenshot = { takeScreenshot() }
        actions.onRotate = { PlayerOrientation.rotate() }
        #endif
        actions.onRetry = onRetry
        actions.onSwitchEngine = onSwitchEngine
        actions.onInteract = { chrome.wake() }
        return actions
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
        guard controller.isPlaying else { return }
        isBoosting = true
        // 长按倍速（播放设置，默认 3x）；只改底层 rate 不落盘，松开恢复。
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

    #if os(iOS)
    private func takeScreenshot() {
        guard let image = controller.snapshotImage() else {
            chrome.showOSD(icon: "camera.fill", text: "截图失败（当前流不支持抓帧）")
            return
        }
        Task { @MainActor in
            let message = await PlayerPhotoSaver.save(image)
            chrome.showOSD(icon: "camera.fill", text: message)
        }
    }
    #endif

    // MARK: - Now Playing（与 AV 共用会话/远程命令）

    private func beginNowPlaying() {
        PlayerNowPlaying.shared.begin(
            owner: sleepPreventionOwner,
            title: chromeContext?.title ?? "",
            subtitle: chromeContext?.subtitle ?? "",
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
        let targetStartPosition = max(startPosition, 0)
        startPlaybackTask?.cancel()
        startPlaybackTask = Task { @MainActor in
            // 先让出一个主线程周期，避免点击瞬间布局与播放器初始化竞争。
            await Task.yield()
            guard !Task.isCancelled else { return }
            controller.play(
                url: url,
                startPosition: targetStartPosition,
                isLive: false,
                headers: headers,
                onProgressChanged: onProgressChanged,
                onPlaybackEnded: onPlaybackEnded,
                onPlaybackFailed: onPlaybackFailed
            )
        }
    }

    /// 将原始 URL 字符串转换为合法的 URL，处理未编码的特殊字符。
    private static func sanitizedURL(from urlString: String) -> URL? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed) {
            return url
        }
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: encoded) {
            return url
        }
        return nil
    }

    private var seekStep: Double {
        let saved = UserDefaults.standard.integer(forKey: HawkConfig.PLAY_TIME_STEP)
        return Double(saved > 0 ? saved : 10)
    }

    private var volumeStep: Int { 10 }
}

struct VLCLivePlayerView: View {
    let urlString: String
    var activityToken: Int = 0
    var onPlaybackFailed: (() -> Void)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    /// 首次进入播放状态回调（直播超时换源用）。
    var onPlaybackStarted: (() -> Void)? = nil
    @StateObject private var controller = VLCPlayerController()
    private var volumeStep: Int { 10 }
    
    @State private var osdIcon: String?
    @State private var osdOpacity: Double = 0
    @State private var osdTimer: Timer?
    @State private var showControls = true
    @State private var controlsTimer: Timer?
    #if os(macOS)
    @State private var sleepPreventionOwner = UUID()
    #endif
    
    var body: some View {
        ZStack {
            VLCDrawableView(controller: controller)
                .background(Color.black)
            #if !os(iOS)
                .onTapGesture(count: 2) {
                    onToggleFullScreen?()
                }
                .onTapGesture(count: 1) {
                    togglePlaybackWithOSD()
                }
            #endif
            
            if controller.isPreparing {
                ProgressView()
                    .tint(.white)
            }
            
            if let osdIcon = osdIcon {
                Image(systemName: osdIcon)
                    .font(.system(size: 60, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(30)
                    .background(.ultraThinMaterial)
                    .clipShape(Circle())
                    .environment(\.colorScheme, .dark)
                    .opacity(osdOpacity)
                    .allowsHitTesting(false)
            }
        }
        #if os(iOS)
        .overlay {
            LivePlayerGestureLayer(
                onTogglePlayPause: { togglePlaybackWithOSD() },
                onToggleControls: { wakeUpControls() },
                onVolumeChanged: { delta in
                    let newVol = max(0, min(200, controller.volume + Int(delta * 200)))
                    controller.setVolume(newVol)
                }
            )
        }
        .overlay(alignment: .bottom) {
            liveControlsOverlay
                .opacity(showControls ? 1.0 : 0.0)
                .allowsHitTesting(showControls)
                .animation(.easeInOut(duration: 0.3), value: showControls)
        }
        #endif
        .overlay {
            KeyboardShortcutCaptureView(
                onLeft: { },
                onRight: { },
                onTogglePlayPause: { togglePlaybackWithOSD() },
                onToggleFullScreen: { onToggleFullScreen?() },
                onDecreaseSpeed: { },
                onIncreaseSpeed: { },
                onVolumeDown: {
                    controller.setVolume(controller.volume - volumeStep)
                    showOSD(icon: controller.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                },
                onVolumeUp: {
                    controller.setVolume(controller.volume + volumeStep)
                    showOSD(icon: controller.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
            )
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
        }
        .onAppear {
            startPlayback()
            wakeUpControls()
            #if os(macOS)
            PlaybackSleepPreventer.shared.setPlaybackActive(controller.isPlaying, owner: sleepPreventionOwner)
            #endif
        }
        .onChange(of: urlString) { _, _ in
            startPlayback()
            wakeUpControls()
        }
        .onChange(of: activityToken) { _, _ in
            wakeUpControls()
        }
        .onChange(of: controller.isPlaying) { _, playing in
            if playing { onPlaybackStarted?() }
            #if os(macOS)
            PlaybackSleepPreventer.shared.setPlaybackActive(playing, owner: sleepPreventionOwner)
            #endif
        }
        .onDisappear {
            #if os(macOS)
            PlaybackSleepPreventer.shared.end(owner: sleepPreventionOwner)
            #endif
            controller.stop()
            osdTimer?.invalidate()
            controlsTimer?.invalidate()
        }
    }
    
    // MARK: - iOS Live Controls Overlay
    
    #if os(iOS)
    private var liveControlsOverlay: some View {
        HStack(spacing: 20) {
            // Play/Pause button
            Button {
                wakeUpControls()
                togglePlaybackWithOSD()
            } label: {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 48, height: 48)
                    .background(Color.white.opacity(0.15))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .glassCard(cornerRadius: 14)
        .padding(.bottom, 20)
        .padding(.horizontal, 16)
    }
    #endif
    
    // MARK: - Controls Timer
    
    private func wakeUpControls() {
        withAnimation { showControls = true }
        controlsTimer?.invalidate()
        controlsTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { _ in
            withAnimation(.easeOut(duration: 0.5)) {
                showControls = false
            }
        }
    }
    
    private func showOSD(icon: String) {
        osdIcon = icon
        osdOpacity = 1.0
        osdTimer?.invalidate()
        osdTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { _ in
            withAnimation(.easeOut(duration: 0.5)) {
                osdOpacity = 0.0
            }
        }
    }
    
    private func togglePlaybackWithOSD() {
        controller.togglePlayback()
        showOSD(icon: controller.isPlaying ? "pause.fill" : "play.fill")
    }
    
    private func startPlayback() {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) ?? trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap({ URL(string: $0) }) else {
            onPlaybackFailed?()
            return
        }
        controller.play(
            url: url,
            startPosition: 0,
            isLive: true,
            onProgressChanged: nil,
            onPlaybackEnded: nil,
            onPlaybackFailed: onPlaybackFailed
        )
    }
}

private struct VLCDrawableView: View {
    let controller: VLCPlayerController
    
    var body: some View {
        #if os(macOS)
        VLCMacDrawableView(controller: controller)
        #else
        VLCIOSDrawableView(controller: controller)
        #endif
    }
}

private struct KeyboardShortcutCaptureView: View {
    let onLeft: () -> Void
    let onRight: () -> Void
    let onTogglePlayPause: () -> Void
    let onToggleFullScreen: () -> Void
    let onDecreaseSpeed: () -> Void
    let onIncreaseSpeed: () -> Void
    let onVolumeDown: () -> Void
    let onVolumeUp: () -> Void
    
    var body: some View {
        #if os(macOS)
        MacKeyboardCaptureView(
            onLeft: onLeft,
            onRight: onRight,
            onTogglePlayPause: onTogglePlayPause,
            onToggleFullScreen: onToggleFullScreen,
            onDecreaseSpeed: onDecreaseSpeed,
            onIncreaseSpeed: onIncreaseSpeed,
            onVolumeDown: onVolumeDown,
            onVolumeUp: onVolumeUp
        )
        #else
        IOSKeyboardCaptureView(
            onLeft: onLeft,
            onRight: onRight,
            onTogglePlayPause: onTogglePlayPause,
            onToggleFullScreen: onToggleFullScreen,
            onDecreaseSpeed: onDecreaseSpeed,
            onIncreaseSpeed: onIncreaseSpeed,
            onVolumeDown: onVolumeDown,
            onVolumeUp: onVolumeUp
        )
        #endif
    }
}

#if os(macOS)
private struct VLCMacDrawableView: NSViewRepresentable {
    let controller: VLCPlayerController
    
    final class Coordinator {
        let controller: VLCPlayerController
        
        init(controller: VLCPlayerController) {
            self.controller = controller
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }
    
    func makeNSView(context: Context) -> VLCOutputNSView {
        let view = VLCOutputNSView(frame: .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.onLifecycle = { container in
            context.coordinator.controller.attachDrawable(to: container)
        }
        view.requestLifecycleUpdate()
        return view
    }
    
    func updateNSView(_ nsView: VLCOutputNSView, context: Context) {
        nsView.onLifecycle = { container in
            context.coordinator.controller.attachDrawable(to: container)
        }
        nsView.requestLifecycleUpdate()
    }
    
    static func dismantleNSView(_ nsView: VLCOutputNSView, coordinator: Coordinator) {
        nsView.onLifecycle = nil
        coordinator.controller.detachDrawable(from: nsView)
    }
}

private final class VLCOutputNSView: NSView {
    var onLifecycle: ((NSView) -> Void)?
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        requestLifecycleUpdate()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        requestLifecycleUpdate()
    }
    
    override func layout() {
        super.layout()
        requestLifecycleUpdate()
    }
    
    func requestLifecycleUpdate() {
        onLifecycle?(self)
    }
}

private struct MacKeyboardCaptureView: NSViewRepresentable {
    let onLeft: () -> Void
    let onRight: () -> Void
    let onTogglePlayPause: () -> Void
    let onToggleFullScreen: () -> Void
    let onDecreaseSpeed: () -> Void
    let onIncreaseSpeed: () -> Void
    let onVolumeDown: () -> Void
    let onVolumeUp: () -> Void
    
    func makeNSView(context: Context) -> MacKeyCaptureNSView {
        let view = MacKeyCaptureNSView(frame: .zero)
        applyCallbacks(to: view)
        DispatchQueue.main.async {
            view.activate()
        }
        return view
    }
    
    func updateNSView(_ nsView: MacKeyCaptureNSView, context: Context) {
        applyCallbacks(to: nsView)
        DispatchQueue.main.async {
            nsView.activate()
        }
    }
    
    private func applyCallbacks(to view: MacKeyCaptureNSView) {
        view.onLeft = onLeft
        view.onRight = onRight
        view.onTogglePlayPause = onTogglePlayPause
        view.onToggleFullScreen = onToggleFullScreen
        view.onDecreaseSpeed = onDecreaseSpeed
        view.onIncreaseSpeed = onIncreaseSpeed
        view.onVolumeDown = onVolumeDown
        view.onVolumeUp = onVolumeUp
    }
}

private final class MacKeyCaptureNSView: NSView {
    var onLeft: (() -> Void)?
    var onRight: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onDecreaseSpeed: (() -> Void)?
    var onIncreaseSpeed: (() -> Void)?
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
        default:
            break
        }
        
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch key {
        case "k":
            onTogglePlayPause?()
        case "f":
            onToggleFullScreen?()
        case "[":
            onDecreaseSpeed?()
        case "]":
            onIncreaseSpeed?()
        default:
            super.keyDown(with: event)
        }
    }
}
#else
private struct VLCIOSDrawableView: UIViewRepresentable {
    let controller: VLCPlayerController
    
    final class Coordinator {
        let controller: VLCPlayerController
        
        init(controller: VLCPlayerController) {
            self.controller = controller
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }
    
    func makeUIView(context: Context) -> VLCOutputUIView {
        let view = VLCOutputUIView(frame: .zero)
        view.backgroundColor = .black
        view.onLifecycle = { container in
            context.coordinator.controller.attachDrawable(to: container)
        }
        view.requestLifecycleUpdate()
        return view
    }
    
    func updateUIView(_ uiView: VLCOutputUIView, context: Context) {
        uiView.onLifecycle = { container in
            context.coordinator.controller.attachDrawable(to: container)
        }
        uiView.requestLifecycleUpdate()
    }
    
    static func dismantleUIView(_ uiView: VLCOutputUIView, coordinator: Coordinator) {
        uiView.onLifecycle = nil
        coordinator.controller.detachDrawable(from: uiView)
    }
}

private final class VLCOutputUIView: UIView {
    var onLifecycle: ((UIView) -> Void)?
    
    override func didMoveToWindow() {
        super.didMoveToWindow()
        requestLifecycleUpdate()
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        requestLifecycleUpdate()
    }
    
    override func layoutSubviews() {
        super.layoutSubviews()
        requestLifecycleUpdate()
    }
    
    func requestLifecycleUpdate() {
        onLifecycle?(self)
    }
}

private struct IOSKeyboardCaptureView: UIViewRepresentable {
    let onLeft: () -> Void
    let onRight: () -> Void
    let onTogglePlayPause: () -> Void
    let onToggleFullScreen: () -> Void
    let onDecreaseSpeed: () -> Void
    let onIncreaseSpeed: () -> Void
    let onVolumeDown: () -> Void
    let onVolumeUp: () -> Void
    
    func makeUIView(context: Context) -> IOSKeyCaptureView {
        let view = IOSKeyCaptureView(frame: .zero)
        applyCallbacks(to: view)
        DispatchQueue.main.async {
            view.activate()
        }
        return view
    }
    
    func updateUIView(_ uiView: IOSKeyCaptureView, context: Context) {
        applyCallbacks(to: uiView)
        DispatchQueue.main.async {
            uiView.activate()
        }
    }
    
    private func applyCallbacks(to view: IOSKeyCaptureView) {
        view.onLeft = onLeft
        view.onRight = onRight
        view.onTogglePlayPause = onTogglePlayPause
        view.onToggleFullScreen = onToggleFullScreen
        view.onDecreaseSpeed = onDecreaseSpeed
        view.onIncreaseSpeed = onIncreaseSpeed
        view.onVolumeDown = onVolumeDown
        view.onVolumeUp = onVolumeUp
    }
}

private final class IOSKeyCaptureView: UIView {
    var onLeft: (() -> Void)?
    var onRight: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onToggleFullScreen: (() -> Void)?
    var onDecreaseSpeed: (() -> Void)?
    var onIncreaseSpeed: (() -> Void)?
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
            UIKeyCommand(input: "f", modifierFlags: [], action: #selector(handleToggleFullScreen)),
            UIKeyCommand(input: "[", modifierFlags: [], action: #selector(handleDecreaseSpeed)),
            UIKeyCommand(input: "]", modifierFlags: [], action: #selector(handleIncreaseSpeed))
        ]
    }
    
    override func didMoveToWindow() {
        super.didMoveToWindow()
        activate()
    }
    
    func activate() {
        becomeFirstResponder()
    }
    
    @objc private func handleLeft() {
        onLeft?()
    }
    
    @objc private func handleRight() {
        onRight?()
    }
    
    @objc private func handleTogglePlayPause() {
        onTogglePlayPause?()
    }
    
    @objc private func handleToggleFullScreen() {
        onToggleFullScreen?()
    }
    
    @objc private func handleDecreaseSpeed() {
        onDecreaseSpeed?()
    }
    
    @objc private func handleIncreaseSpeed() {
        onIncreaseSpeed?()
    }

    @objc private func handleVolumeDown() {
        onVolumeDown?()
    }

    @objc private func handleVolumeUp() {
        onVolumeUp?()
    }
}
#endif

#else

final class VLCPlayerController: ObservableObject {
    var isActuallyPlaying: Bool { false }
    func stop() {}
}

struct VLCVodPlayerView: View {
    let urlString: String
    var headers: [String: String] = [:]
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Void)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    
    var body: some View {
        AVPlayerContentView(
            urlString: urlString,
            headers: headers,
            startPosition: startPosition,
            onProgressChanged: onProgressChanged,
            onPlaybackEnded: onPlaybackEnded,
            onToggleFullScreen: onToggleFullScreen,
            canPlayNext: canPlayNext,
            onPlayNext: onPlayNext
        )
    }
}

struct VLCLivePlayerView: View {
    let urlString: String
    var activityToken: Int = 0
    var onPlaybackFailed: (() -> Void)? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var onPlaybackStarted: (() -> Void)? = nil
    
    var body: some View {
        Color.black
    }
}

#endif
