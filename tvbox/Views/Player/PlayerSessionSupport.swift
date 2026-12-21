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
//   横屏、旋转按钮切换；iPad 全方向。退出时序：不管横/竖屏播放，
//   关 cover 前先 restore() 恢复竖屏掩码+几何（光碟出场动画期间
//   完成旋转），详情页只以竖屏露面，不闪横屏；播放器 onDisappear
//   的 restore() 仅作兜底（旧版只靠它，cover 先关、详情页横屏
//   露一秒才转竖屏）。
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

    /// 退出播放停用会话：只清 NowPlaying 信息而会话仍
    /// active 时，系统仍把本 app 当在播音频源，灵动岛/
    /// 锁屏播放态不退。notifyOthers 让被打断的其它音频恢复。
    static func deactivate() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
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

    /// 音频模式前的视频方向掩码（退出音频回视频时恢复）；
    /// nil 表示不在音频模式。详情音乐键进入时保存的是
    /// 详情竖屏，返回走关闭路径 restore() 清除，不回视频。
    @MainActor private static var savedVideoMask: UIInterfaceOrientationMask?

    /// 进入全屏播放页：默认横屏（此前只放开掩码不请求
    /// 几何更新，停在竖屏、旋转钮也切不动）。音频模式
    /// 中切内核重建子视图时仍保持音频方向，不抢横屏。
    /// 待执行的延迟恢复（切集解析期播放器短暂卸载触发的
    /// onDisappear 恢复）：新播放器/占位页出现即取消，
    /// 切集全程保持横屏不先竖后横。
    @MainActor private static var pendingRestore: Task<Void, Never>?
    /// 全屏播放会话进行中：切集时播放器卸载/占位/新播放器
    /// 的 onAppear 不再强制横屏，保持上一集方向（横保持横、
    /// 竖保持竖）加载；真退出 force restore 清除，下次进
    /// 播放仍默认横屏。旧版占位/新播放器 allowLandscape
    /// 恒强制横屏，且 onDisappear 延迟恢复可能排在占位
    /// 取消之后、解析超 0.6 秒即先竖后横。
    @MainActor private static var sessionActive = false

    /// 播放层/解析占位当前挂载集合。播放层是同窗口 overlay，
    /// 仍在详情页导航栈内：侧滑 pop 必须靠 sessionActive
    /// 把关（见 SwipeBack）；挂载集合则兜底任何绕过门禁的
    /// 串页——播放层真卸载且无新层接管时恢复竖屏，不让
    /// 别的页面被横屏掩码永久锁住。
    @MainActor private static var overlayMounts: Set<UUID> = []

    /// 首次进播放的横屏落定期：从 allowLandscape 首次
    /// 强制横屏起，到首帧出画（markEntrySettled）止。
    /// 期间解析占位↔播放器换挂载、内核重建的卸载
    /// 延迟恢复一律拦截，不许把横屏缓冲打回竖屏再
    /// 转横屏（用户 2026-12-15 报告偶发横→竖→横
    /// 缓冲）。用户手动旋转/进音频/真退出立即解除；
    /// 30 秒未首帧自动过期，异常卸载仍能恢复竖屏，
    /// 不把其它页面永久锁横屏。
    @MainActor private static var entryLandscapePending = false
    @MainActor private static var entryGeneration = 0

    /// 真退出后的竖屏锁：出场期间播放层/解析占位可能因
    /// 地址清空、内核重建、失败重解析而重挂载，其
    /// onAppear 的 allowLandscape/keepCurrent 在会话已
    /// 结束时会被误判为首次进播放，重新把掩码+几何打
    /// 回横屏——详情已竖屏落定又转横屏（用户
    /// 2026-12-19）。锁定期内一切非显式方向请求拦截，
    /// 只有用户显式点播/直播全屏/下载播放入口
    /// beginExplicitPlaybackEntry 解锁。
    @MainActor private static var portraitLockAfterExit = false

    @MainActor
    static func beginExplicitPlaybackEntry() {
        portraitLockAfterExit = false
    }

    @MainActor
    private static func blockedByExitPortraitLock(
        _ event: String
    ) -> Bool {
        guard portraitLockAfterExit, !sessionActive else {
            return false
        }
        logOrientation("退出竖屏锁拦截\(event)")
        return true
    }

    @MainActor static var isPlaybackSessionActive: Bool {
        sessionActive || !overlayMounts.isEmpty
    }

    /// 方向事件诊断：掩码/几何每次变化与延迟恢复的
    /// 拦截/放行都记，偶发横→竖→横再出现时能定位
    /// 是哪条路径把掩码打回竖屏。
    @MainActor
    private static func logOrientation(_ event: String) {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        let interface = scene?.interfaceOrientation
        let interfaceText: String
        switch interface {
        case .portrait: interfaceText = "竖屏"
        case .landscapeLeft: interfaceText = "横屏左"
        case .landscapeRight: interfaceText = "横屏右"
        case .portraitUpsideDown: interfaceText = "倒竖屏"
        default: interfaceText = "未知"
        }
        AppDiagnosticStore.shared.appendOrientationNote(
            "\(event) 掩码=\(maskText(mask)) 界面=\(interfaceText) "
            + "会话=\(sessionActive) 挂载=\(overlayMounts.count) "
            + "进场落定期=\(entryLandscapePending)")
    }

    @MainActor
    private static func maskText(
        _ value: UIInterfaceOrientationMask
    ) -> String {
        switch value {
        case .portrait: return "竖屏"
        case .landscape: return "横屏"
        case .allButUpsideDown: return "全方向"
        case .all: return "全部"
        default: return "掩码\(value.rawValue)"
        }
    }

    /// 首帧出画：进场横屏已落定，解除落定期拦截，
    /// 之后卸载恢复走正常口径。
    @MainActor
    static func markEntrySettled() {
        guard entryLandscapePending else { return }
        entryLandscapePending = false
        logOrientation("首帧落定解除进场拦截")
    }

    @MainActor
    static func registerPlaybackOverlay(_ id: UUID) {
        overlayMounts.insert(id)
        // 不在此置 sessionActive：sessionActive 表示本会话
        // 方向已确立（首次入口已强制横屏/音频已进入）。
        // 注册先于占位 keepCurrent/播放器 allowLandscape，
        // 提前置位会让首次点播被误判为切集保持方向，
        // apply(竖屏掩码) 直接竖屏进播放（真机回归）。
        // 侧滑门禁看 isPlaybackSessionActive（含挂载集合），
        // 不依赖此处。首次入口由 allowLandscape 置位，
        // 之后切集重挂载才走保持方向分支。
        pendingRestore?.cancel()
        pendingRestore = nil
    }

    @MainActor
    static func unregisterPlaybackOverlay(_ id: UUID) {
        overlayMounts.remove(id)
        guard overlayMounts.isEmpty, sessionActive else { return }
        // 进场落定期内占位↔播放器换挂载的空窗不恢复：
        // 旧版此处排的 1.2 秒延迟恢复若赶上解析/起播
        // 慢，会在横屏缓冲中途把界面打回竖屏，播放器
        // 重挂载再转横屏（横→竖→横缓冲）。落定期过期
        // 任务兜底异常卸载，不永久锁横屏。
        if entryLandscapePending {
            logOrientation("进场落定期拦截卸载恢复")
            return
        }
        // 切集时占位/新播放器会先挂载再卸载旧层，集合不空；
        // 真串页/异常卸载集合归零，宽限后恢复方向。正常退出
        // 已 force restore 清 sessionActive，不会走到这里。
        logOrientation("播放层卸载归零排延迟恢复")
        pendingRestore?.cancel()
        pendingRestore = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, overlayMounts.isEmpty,
                  !entryLandscapePending else { return }
            pendingRestore = nil
            logOrientation("卸载延迟恢复放行")
            performRestore()
        }
    }

    @MainActor
    static func allowLandscape() {
        if blockedByExitPortraitLock("横屏请求") { return }
        pendingRestore?.cancel()
        pendingRestore = nil
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            // iPad 首次进播放放开全方向随重力感应（无旋转
            // 钮、保留分屏）；会话中切集/内核重建重挂载不
            // 重置掩码，避免无谓通知系统重查。退出恢复
            // 负责回到全方向。
            if !sessionActive {
                setMask(.allButUpsideDown)
            }
            sessionActive = true
            return
        }
        if savedVideoMask != nil {
            // 音频中切内核重建：保持当前方向，只确保掩码
            // 放开随重力感应，不强制几何。
            setMask(.allButUpsideDown)
            return
        }
        if sessionActive {
            // 进场落定期内掩码若已被打回竖屏（延迟恢复
            // 漏网），重挂载时自愈回横屏，不等首帧。
            if entryLandscapePending, mask != .landscape {
                logOrientation("进场落定期自愈横屏")
                apply(.landscape)
                return
            }
            // 切集重挂载：保持上一集方向，只重申当前掩码
            // 几何，不强制横屏（上一集竖屏就竖屏加载）。
            apply(mask)
            return
        }
        sessionActive = true
        entryLandscapePending = true
        entryGeneration += 1
        let generation = entryGeneration
        logOrientation("首次进播放强制横屏")
        apply(.landscape)
        // 落定期过期兜底：30 秒未首帧（起播失败/异常
        // 卸载）解除拦截；若播放层已不在且会话仍在，
        // 恢复竖屏不锁死其它页面。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard generation == entryGeneration,
                  entryLandscapePending else { return }
            entryLandscapePending = false
            logOrientation("进场落定期过期")
            if sessionActive, overlayMounts.isEmpty {
                performRestore()
            }
        }
    }

    /// 切集解析占位：取消延迟恢复并保持当前方向加载，
    /// 不强制横屏。会话未开始（详情直进解析）时按进播放
    /// 默认横屏口径。
    @MainActor
    static func keepCurrentForEpisodeSwitch() {
        if blockedByExitPortraitLock("占位保持方向") { return }
        pendingRestore?.cancel()
        pendingRestore = nil
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        if savedVideoMask != nil { return }
        if sessionActive {
            // 进场落定期占位挂载同样自愈横屏（见
            // allowLandscape 同口径）。
            if entryLandscapePending, mask != .landscape {
                logOrientation("进场落定期占位自愈横屏")
                apply(.landscape)
            } else {
                apply(mask)
            }
        } else {
            allowLandscape()
        }
    }

    /// 进入音频模式：手机默认竖屏进入、之后放开掩码随
    /// 重力感应转屏（不锁竖屏）；先保存当前视频方向
    /// （横/竖均可）供退出恢复；iPad 不变（全方向）。
    /// 重复进入（切内核重建）不覆盖已保存的视频方向，
    /// 也不再强制竖屏几何，保留用户已转到的方向。
    @MainActor
    static func enterAudioMode() {
        if blockedByExitPortraitLock("音频模式") { return }
        pendingRestore?.cancel()
        pendingRestore = nil
        // 音频默认竖屏是用户意图，解除进场横屏拦截。
        entryLandscapePending = false
        sessionActive = true
        logOrientation("进入音频模式")
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            // iPad 进音频保持当前方向掩码随重力感应，
            // 理由同 allowLandscape。
            return
        }
        if savedVideoMask == nil {
            savedVideoMask = mask
            apply(mask: .allButUpsideDown, geometry: .portrait)
        } else {
            setMask(.allButUpsideDown)
        }
    }

    /// 退出音频回视频：恢复进音频前的视频方向口径
    /// ；未在音频模式时无操作，
    /// 关闭播放路径已 restore() 清除时不抢方向。
    @MainActor
    static func exitAudioModeToVideo() {
        if blockedByExitPortraitLock("退出音频回视频") { return }
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let saved = savedVideoMask else { return }
        savedVideoMask = nil
        apply(saved)
    }

    @MainActor
    static func rotate() {
        // iPad 无旋转钮、保留分屏：方向恒随重力感应，
        // 任何入口都不锁横/竖屏（用户 2026-12-21）。
        guard UIDevice.current.userInterfaceIdiom != .pad else {
            setMask(.allButUpsideDown)
            return
        }
        if blockedByExitPortraitLock("旋转请求") { return }
        // 用户手动旋转是明确意图，解除进场横屏拦截，
        // 缓冲期转竖屏也不被自愈打回。
        entryLandscapePending = false
        sessionActive = true
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        let isLandscape = scene?.interfaceOrientation.isLandscape ?? false
        logOrientation("用户手动旋转")
        apply(isLandscape ? .portrait : .landscape)
    }

    @MainActor
    private static func apply(_ target: UIInterfaceOrientationMask) {
        apply(mask: target, geometry: target)
    }

    /// 掩码与几何分离：音频模式掩码全放开随重力感应，
    /// 几何只在进入时请求一次竖屏作默认方向。
    @MainActor
    private static func apply(
        mask targetMask: UIInterfaceOrientationMask,
        geometry: UIInterfaceOrientationMask
    ) {
        setMask(targetMask)
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        scene?.requestGeometryUpdate(
            .iOS(interfaceOrientations: geometry)) { error in
            // 几何请求被拒曾被静默吞掉：掩码已竖屏、界面
            // 仍横屏且无人重发，整界面卡横屏到切后台才
            // 恢复（用户 2026-12-19）。记诊断定位拒因，
            // 收尾自愈见 reassertPortraitAfterExit。
            guard error != nil else { return }
            Task { @MainActor in
                logOrientation("几何请求被拒 \(maskText(geometry))")
            }
        }
    }

    /// 出场收尾自愈：掩码已恢复竖屏、会话已结束，但
    /// 界面仍横屏（转屏动画被收尾撤播放层/撤转场窗
    /// 打断，或几何请求被拒），重申竖屏掩码+几何。
    /// 立即与 0.35/0.8 秒后各查一次，覆盖撤层落定
    /// 前后；期间用户已重进播放（sessionActive）或
    /// 掩码已不是竖屏则不抢方向。
    @MainActor
    static func reassertPortraitAfterExit() {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            return
        }
        for delay in [0.0, 0.35, 0.8, 1.6, 2.5] {
            Task { @MainActor in
                if delay > 0 {
                    try? await Task.sleep(
                        nanoseconds: UInt64(delay * 1_000_000_000))
                }
                // 竖屏锁在且会话未重开：掩码被迟到请求改回
                // 横屏/全方向同样纠正，不只看界面已横屏——
                // 详情先竖屏落定、几何迟到才转横屏正是
                // 掩码先被改、界面后跟（用户 2026-12-19）。
                // 用户已显式重进播放时锁已解，不抢方向。
                guard portraitLockAfterExit, !sessionActive,
                      mask != .portrait || isPhoneLandscape
                else { return }
                logOrientation("出场收尾自愈竖屏")
                sessionActive = false
                entryLandscapePending = false
                savedVideoMask = nil
                apply(.portrait)
            }
        }
    }

    @MainActor
    private static func setMask(_ target: UIInterfaceOrientationMask) {
        // 先改掩码再通知：顺序反了几何请求会因掩码仍是
        // 旧方向被系统拒绝/忽略。
        mask = target
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        // 全部窗口 root 与呈现链逐级通知：全屏 cover 呈现
        // 时系统查的是最上层呈现 VC 的方向，只通知 root
        // 可能不触发重查，旋转要等 cover 关闭后才开始
        // （退出闪横屏详情页的成因之一）。光碟转场独立
        // 窗口成为 key window 后，只通知 key 窗口会漏掉
        // 主窗口，掩码变化必须两窗都收到。退出恢复必须
        // 在 cover 还盖着时就真正转回竖屏。
        for window in scene?.windows ?? [] {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
    }

    /// 退出播放：iPhone 一律先恢复竖屏掩码并请求竖屏几何
    /// （调用方在关 cover 前调，见文件头时序）；iPad 不限，
    /// 只恢复全方向掩码、不强制几何。
    /// force=true 为真退出路径（关 cover/光碟出场）立即
    /// 恢复；默认延迟 0.6 秒可取消——切集解析期播放器
    /// 卸载的 onDisappear 恢复会被占位页/新播放器的
    /// allowLandscape 取消，画面不先竖屏再横屏。
    @MainActor
    static func restore(force: Bool = false) {
        pendingRestore?.cancel()
        pendingRestore = nil
        if force {
            logOrientation("真退出强制恢复竖屏")
            performRestore()
            return
        }
        // 会话进行中的非强制恢复只来自切集卸载 onDisappear：
        // 占位可能已先出现取消过一次，卸载后排的延迟恢复
        // 会在解析超 0.6 秒时把横屏打回竖屏。真退出路径
        // 全部 force，此处直接忽略，方向保持到下一集。
        // 进场落定期同口径拦截并记诊断。
        if sessionActive || entryLandscapePending {
            logOrientation("拦截非强制恢复")
            return
        }
        logOrientation("排延迟恢复")
        pendingRestore = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            // 放行前复查：排队期间新会话已开始/播放层
            // 已挂载/进场落定期内，一律不恢复。旧版只查
            // 取消标记，新会话若走不取消的路径进来会被
            // 这条旧任务在缓冲中途打回竖屏。
            guard !Task.isCancelled, !sessionActive,
                  overlayMounts.isEmpty,
                  !entryLandscapePending else {
                logOrientation("延迟恢复复查拦截")
                return
            }
            pendingRestore = nil
            logOrientation("延迟恢复放行")
            performRestore()
        }
    }

    @MainActor
    private static func performRestore() {
        sessionActive = false
        entryLandscapePending = false
        savedVideoMask = nil
        if UIDevice.current.userInterfaceIdiom == .phone {
            portraitLockAfterExit = true
            apply(.portrait)
        } else {
            // 回全方向并通知系统重查，旧版只改变量不通知，
            // 详情页可能仍停在播放方向。
            setMask(.allButUpsideDown)
        }
    }

    /// iPhone 界面当前是否仍横屏：退出关 cover 前的等待
    /// 判定（旋转未完成先不露详情页）。iPad 恒 false，
    /// 不受竖屏口径限制。
    @MainActor
    static var isPhoneLandscape: Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        return scene?.interfaceOrientation.isLandscape ?? false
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

    /// 常驻 MPVolumeView：旧实现每次 set 新建一个、挂上
    /// window 后 0.1 秒就移除，滑杆子视图未完成布局挂载
    /// 时赋值不生效，表现为右滑调音量失效（用户
    /// 2026-12-13 报告）。常驻复用同一滑杆，赋值前确保
    /// 已挂在 key window 并完成布局。
    @MainActor
    private static var sharedVolumeView: MPVolumeView?

    @MainActor
    private static func volumeSlider() -> UISlider? {
        let volumeView: MPVolumeView
        if let sharedVolumeView {
            volumeView = sharedVolumeView
        } else {
            volumeView = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
            volumeView.alpha = 0.01
            volumeView.isUserInteractionEnabled = false
            sharedVolumeView = volumeView
        }
        if volumeView.superview == nil,
           let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) {
            window.addSubview(volumeView)
        }
        volumeView.layoutIfNeeded()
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
        // 先以暂停态登记（rate 0 + playbackState .paused），
        // 紧随的 update 按真实 isPlaying 纠正；旧版只写标题
        // 不写 rate/playbackState，系统默认当在播，起播前/
        // 暂停后灵动岛都显在播放。
        MPNowPlayingInfoCenter.default().playbackState = .paused
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title.isEmpty ? "正在播放" : title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0,
            MPNowPlayingInfoPropertyPlaybackRate: 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1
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

    /// 切集/切歌封面更新（后台连播时锁屏跟随）：先清旧图，
    /// 新图加载完再写；无图保持无封面不残留上一首。
    func updateArtwork(owner: UUID, artworkURL: URL?) {
        guard self.owner == owner else { return }
        #if os(iOS)
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info.removeValue(forKey: MPMediaItemPropertyArtwork)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        guard let artworkURL else { return }
        Task { @MainActor [weak self] in
            guard let image = try? await ImageLoader.shared.load(
                url: artworkURL, maxPixelSize: 600),
                  self?.owner == owner else { return }
            var current = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            current[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
                boundsSize: image.size) { _ in image }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = current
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
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = Double(rate)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        // playbackState 必须与 rate 同步写：只写 rate=0 而
        // playbackState 停在 .playing 时，灵动岛/锁屏仍按
        // 在播显示（波形动画不停），暂停不反映。
        MPNowPlayingInfoCenter.default().playbackState =
            isPlaying ? .playing : .paused
        #endif
    }

    /// deactivateSession=false 供回前台清灵动岛用：前台
    /// 播放中停用会话后无人重激活，上滑进后台瞬间才
    /// activate 可能晚于系统自动 PiP 判定。真正退出播放
    /// （onDisappear）仍走默认停用。
    func end(owner: UUID, deactivateSession: Bool = true) {
        guard self.owner == owner else { return }
        self.owner = nil
        actions = PlayerRemoteActions()
        #if os(iOS)
        // 退出三件套：playbackState .stopped + 清信息 +
        // 停用音频会话。只清信息时系统仍保留在播态，
        // 灵动岛退出播放后一直挂着显在播放。
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        if deactivateSession { PlayerAudioSession.deactivate() }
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
