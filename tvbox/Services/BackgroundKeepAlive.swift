import Foundation
#if os(iOS)
import AVFoundation
import UIKit
#endif

/// 静音音频后台保活（按需开关，参考 MiraPlay 的静音循环、
/// 按 UZN 的克制只在有后台任务时开）：
///
/// - 开关条件：App 在后台 且 存在未结束的后台任务
///   （预载/连续预缓存、接口站点检测）时，循环播放自生成
///   的 1 秒静音 WAV，系统按音频 App 不挂起进程，接口
///   worker、检测与预载状态得以保留，切回不冷启动。
/// - 回前台、或任务全部结束（空闲）即停，不常驻。
/// - 真实播放中本就靠真实音频保活；本服务只在非播放的
///   后台任务期补位。静音样本全零、无 Now Playing 信息，
///   不抢锁屏/灵动岛；与播放并存时也不改播放的音频会话
///   类别（已是 .playback 则只确保 active）。
/// - 前提：Info.plist UIBackgroundModes 含 audio（已有）。
///
/// begin/end 按 reason 引用计数，任意线程可调；播放器
/// 启停统一收敛到主线程 evaluate()。
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()

    enum Reason: String, CaseIterable {
        /// 下一集预载 / 连续预缓存进行中。
        case preload
        /// 接口站点检测（自动或手动）进行中。
        case verification
    }

    private let lock = NSLock()
    private var counts: [Reason: Int] = [:]
    #if os(iOS)
    private var player: AVAudioPlayer?
    private var observersInstalled = false
    #endif

    /// 任务有无变化时回调（任意线程）：网关生命周期协调
    /// 据此在后台任务开始时恢复服务、全部结束时轻量停服。
    var onActivityChanged: ((Bool) -> Void)?

    private init() {}

    func begin(_ reason: Reason) {
        lock.lock()
        let wasActive = counts.values.contains { $0 > 0 }
        counts[reason, default: 0] += 1
        lock.unlock()
        scheduleEvaluate()
        if !wasActive { onActivityChanged?(true) }
    }

    func end(_ reason: Reason) {
        lock.lock()
        counts[reason] = max(0, (counts[reason] ?? 0) - 1)
        let isActive = counts.values.contains { $0 > 0 }
        lock.unlock()
        scheduleEvaluate()
        if !isActive { onActivityChanged?(false) }
    }

    var hasActiveReason: Bool {
        lock.lock()
        defer { lock.unlock() }
        return counts.values.contains { $0 > 0 }
    }

    private func scheduleEvaluate() {
        #if os(iOS)
        DispatchQueue.main.async { [weak self] in
            self?.evaluate()
        }
        #endif
    }

    #if os(iOS)
    /// 主线程：按「后台 + 有任务」决定静音循环启停。
    private func evaluate() {
        installObserversIfNeeded()
        let shouldPlay = hasActiveReason
            && UIApplication.shared.applicationState == .background
        if shouldPlay {
            startSilentLoopIfNeeded()
        } else {
            stopSilentLoop()
        }
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification,
                     UIApplication.willEnterForegroundNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                // didEnterBackground 时 applicationState 已是
                // .background；willEnterForeground 时仍是
                // .background，靠通知名区分停播。
                if name == UIApplication.willEnterForegroundNotification {
                    self?.stopSilentLoop()
                } else {
                    self?.evaluate()
                }
            }
        }
        // 来电等打断后系统暂停音频；打断结束且仍需保活则续播。
        center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey]
                    as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended
            else { return }
            self?.evaluate()
        }
    }

    private func startSilentLoopIfNeeded() {
        if let player, player.isPlaying { return }
        let session = AVAudioSession.sharedInstance()
        // 真实播放已把会话设为 .playback 时不改类别/mode，
        // 避免扰动播放与锁屏；非播放期才自设 .playback
        // 并 mixWithOthers，不打断其它 App 的音频。
        if session.category != .playback {
            try? session.setCategory(.playback, mode: .default,
                                     options: [.mixWithOthers])
        }
        try? session.setActive(true)
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silentWAVData())
            player?.numberOfLoops = -1
            player?.volume = 1
            player?.prepareToPlay()
        }
        if player?.play() == true {
            CrashLogStore.breadcrumb("静音保活开始")
        }
    }

    private func stopSilentLoop() {
        guard let player, player.isPlaying else { return }
        player.stop()
        player.currentTime = 0
        CrashLogStore.breadcrumb("静音保活停止")
        // 不 deactivate 音频会话：真实播放可能正共用同一
        // 会话，停用会误杀播放/锁屏；无音频输出时会话
        // active 本身不保活，退出播放的 deactivate 兜底。
    }

    /// 自生成 1 秒静音 WAV（8kHz/16bit/单声道，样本全零），
    /// 不打包任何第三方音频文件。
    private static func silentWAVData() -> Data {
        let sampleRate = 8000
        let dataBytes = sampleRate * 2
        var data = Data()
        func appendLE32(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        func appendLE16(_ value: UInt16) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        appendLE32(UInt32(36 + dataBytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE32(16)
        appendLE16(1) // PCM
        appendLE16(1) // 单声道
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * 2)) // byte rate
        appendLE16(2) // block align
        appendLE16(16) // bits per sample
        data.append(contentsOf: Array("data".utf8))
        appendLE32(UInt32(dataBytes))
        data.append(Data(count: dataBytes))
        return data
    }
    #endif
}
