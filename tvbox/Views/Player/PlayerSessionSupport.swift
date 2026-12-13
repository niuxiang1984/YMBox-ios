import Foundation
#if os(iOS)
import AVFoundation
import MediaPlayer
import Photos
import UIKit
#endif

// MARK: - 播放会话支持（iOS 专有能力，macOS 全部降级为空操作）
//
// - 后台播放：AVAudioSession .playback + Info.plist UIBackgroundModes=audio，
//   各内核共用同一会话；NowPlaying + 远程命令供锁屏控制。
// - 防息屏：UIApplication.isIdleTimerDisabled，owner 引用计数（内联/全屏短暂并存）。
// - 方向：AppDelegate.supportedInterfaceOrientations 返回 PlayerOrientation.mask。
//   iPhone 除播放页外锁定竖屏（默认 mask=.portrait），全屏播放页放开
//   横屏、旋转按钮切换，退出恢复竖屏；iPad 全方向。
// - 系统音量：MPVolumeView 隐藏滑杆（Apple 无公开 setter，这是通行做法）；
//   读数走 AVAudioSession.outputVolume。注：改的是系统音量，不是 player.volume。

enum PlayerAudioSession {
    static func activate() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
        #endif
    }
}

@MainActor
final class PlayerIdleTimer {
    static let shared = PlayerIdleTimer()
    private var owners: Set<UUID> = []

    func setActive(_ active: Bool, owner: UUID) {
        if active {
            owners.insert(owner)
        } else {
            owners.remove(owner)
        }
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = !owners.isEmpty
        #endif
    }

    func end(owner: UUID) {
        setActive(false, owner: owner)
    }
}

#if os(iOS)
enum PlayerOrientation {
    /// AppDelegate 读取的方向掩码：iPhone 默认锁竖屏，iPad 全方向。
    @MainActor static var mask: UIInterfaceOrientationMask =
        UIDevice.current.userInterfaceIdiom == .phone ? .portrait : .allButUpsideDown

    /// 进入全屏播放页：默认横屏（此前只放开掩码不请求
    /// 几何更新，停在竖屏、旋转钮也切不动）。
    @MainActor
    static func allowLandscape() {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            mask = .allButUpsideDown
            return
        }
        apply(.landscape)
    }

    @MainActor
    static func rotate() {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        let isLandscape = scene?.interfaceOrientation.isLandscape ?? false
        apply(isLandscape ? .portrait : .landscape)
    }

    @MainActor
    private static func apply(_ target: UIInterfaceOrientationMask) {
        mask = target
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        scene?.keyWindow?.rootViewController?
            .setNeedsUpdateOfSupportedInterfaceOrientations()
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
    }

    @MainActor
    static func restore() {
        mask = UIDevice.current.userInterfaceIdiom == .phone
            ? .portrait : .allButUpsideDown
        if UIDevice.current.userInterfaceIdiom == .phone {
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }.first
            scene?.keyWindow?.rootViewController?
                .setNeedsUpdateOfSupportedInterfaceOrientations()
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        }
    }
}

enum PlayerSystemVolume {
    static var current: Float {
        AVAudioSession.sharedInstance().outputVolume
    }

    @MainActor
    static func set(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        guard let slider = volumeSlider() else { return }
        slider.value = clamped
        slider.sendActions(for: .valueChanged)
    }

    @MainActor
    private static func volumeSlider() -> UISlider? {
        let volumeView = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
        volumeView.alpha = 0.01
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) {
            window.addSubview(volumeView)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                volumeView.removeFromSuperview()
            }
        }
        return volumeView.subviews.compactMap { $0 as? UISlider }.first
    }
}

enum PlayerPhotoSaver {
    /// 保存截图到相册；返回面向用户的提示文案。需 NSPhotoLibraryAddUsageDescription。
    @MainActor
    static func save(_ image: UIImage) async -> String {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return "未获相册权限，截图未保存"
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            return "截图已保存到相册"
        } catch {
            return "截图保存失败"
        }
    }
}
#endif

// MARK: - Now Playing / 远程命令

struct PlayerRemoteActions {
    var onPlay: () -> Void = {}
    var onPause: () -> Void = {}
    var onToggle: () -> Void = {}
    var onSeekBy: (Double) -> Void = { _ in }
    var onSeekTo: (Double) -> Void = { _ in }
    var onNext: (() -> Void)? = nil
    var onPrevious: (() -> Void)? = nil
}

@MainActor
final class PlayerNowPlaying {
    static let shared = PlayerNowPlaying()

    private var owner: UUID?
    private var actions = PlayerRemoteActions()
    #if os(iOS)
    private var commandsInstalled = false
    #endif

    func begin(owner: UUID, title: String, subtitle: String,
               artworkURL: URL? = nil, actions: PlayerRemoteActions) {
        self.owner = owner
        self.actions = actions
        #if os(iOS)
        installCommandsIfNeeded()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title.isEmpty ? "正在播放" : title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue
        ]
        if !subtitle.isEmpty {
            info[MPMediaItemPropertyArtist] = subtitle
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if let artworkURL {
            Task { @MainActor [weak self] in
                guard let image = try? await ImageLoader.shared.load(
                    url: artworkURL, maxPixelSize: 600),
                      self?.owner == owner else { return }
                var current = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                current[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
                    boundsSize: image.size) { _ in image }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = current
            }
        }
        #endif
    }

    func update(owner: UUID, isPlaying: Bool, elapsed: Double, duration: Double, rate: Float) {
        guard self.owner == owner else { return }
        #if os(iOS)
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(elapsed, 0)
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(rate) : 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }

    func end(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        actions = PlayerRemoteActions()
        #if os(iOS)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #endif
    }

    #if os(iOS)
    private func installCommandsIfNeeded() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.actions.onPlay() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.actions.onPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.actions.onToggle() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.actions.onSeekBy(10) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.actions.onSeekBy(-10) }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor [weak self] in self?.actions.onSeekTo(position) }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.actions.onNext?() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.actions.onPrevious?() }
            return .success
        }
    }
    #endif
}
