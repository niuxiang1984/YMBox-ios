import SwiftUI
#if os(iOS)
import AVKit
import UIKit
#endif

// MARK: - 播放页共享 Chrome（对齐 Android 壳子 ui/player）
//
// 量值来源（ymbox-latest 只读参考）：
// - PlayerTopBar.kt：渐变黑 0.65→0.28(0.45)→0，高 140；返回图标 30；
//   标题 bold、副标题白 72%；右侧动作盒 42、图标 28，间距 8；
//   竖屏动作行移到底栏（portraitActions）。
// - PlayerBottomBar.kt：渐变 0→0.35(0.5)→0.7；边距 16（宽屏 48）；
//   进度轨 5、拇指半径 6→拖动 9，底轨白 30%、缓冲白 40%、进度白 95%；
//   时间白字、宽 48（带小时位 66）；步进 10s；胶囊底黑 20%。
// - PlayerActionsDelegate.kt：控制栏空闲自动隐藏 10s；
//   VideoPlayerController.kt：锁定按钮 3s 后隐藏；PlayerOverlay.kt：OSD 提示 1s。
// - PlayerLayers.kt：缓冲指示居中、网速文字在其下方；侧边按钮左旋转/右锁。
// dp→pt 1:1。种子色仅用于选中态（清晰度/音轨勾选、弹幕开启），不覆盖 Android 白字规格。

/// 宿主（详情页）传给播放器的上下文。nil 表示内联紧凑形态（无顶栏）。
struct PlayerChromeContext {
    /// 左上标题（对齐 YMBox：片名 第X集 - TMDB 剧情标题）。
    var title: String = ""
    /// 集名 · 线路名（仅供锁屏 NowPlaying 副标题，不再显示在
    /// 标题下方；第二行改分辨率，见 PlayerChromeModel.videoSizeLine）。
    var subtitle: String = ""
    var isFullScreen: Bool = false
    var onClose: (() -> Void)? = nil
    /// 打开选集弹窗（内含线路 chip 与清晰度；「线路」按钮已删，
    /// 用户 2026-12-12：与选集同弹窗，功能行只留选集）。
    var onShowEpisodes: (() -> Void)? = nil
    var qualityOptions: [PlayerQualityChoice] = []
    var selectedQualityID: String = ""
    var onSelectQuality: ((String) -> Void)? = nil
    var canPlayPrevious: Bool = false
    var onPlayPrevious: (() -> Void)? = nil
    /// 左下 Logo 行：TMDB 片名 Logo（详情同源）与文字兜底片名。
    var logoURL: URL? = nil
    var showName: String = ""
    /// 徽章匹配的片源元数据候选（片名/备注/地区/类型/站名/
    /// 线路/集名+原始地址，对齐 Android playerBadgeSources）。
    var badgeSources: [String] = []
}

/// 分辨率第二行格式（对齐 YMBox VideoSizeGate/PlayerTopBar）。
enum VideoSizeLine {
    static let unknown = "0 X 0"

    static func format(_ size: CGSize) -> String {
        let width = Int(size.width.rounded())
        let height = Int(size.height.rounded())
        guard width > 0, height > 0 else { return unknown }
        return "\(width) X \(height) · \(qualityTag(shortSide: min(width, height)))"
    }

    static func qualityTag(shortSide: Int) -> String {
        switch shortSide {
        case 2160...: return "2160P"
        case 1440...: return "1440P"
        case 1080...: return "1080P"
        case 720...: return "720P"
        case 480...: return "480P"
        case 360...: return "360P"
        case 240...: return "240P"
        default: return "144P"
        }
    }
}

/// 网速文案（对齐 YMBox PlayerTextFormat.displaySpeed）。
enum NetSpeedFormat {
    static func display(bytesPerSecond: Double) -> String {
        let speed = Int64(max(bytesPerSecond, 0))
        if speed > 1048576 {
            return String(format: "%.2fMB/s", Double(speed) / 1048576.0)
        } else if speed > 1024 {
            return "\(speed / 1024)KB/s"
        } else if speed > 0 {
            return "\(speed)B/s"
        }
        return "0B/s"
    }
}

/// 网速平滑口径（对齐 Rex）：3 秒滑动窗口实际
/// 到达字节平均，不显示瞬时尖峰。喂累计字节，
/// 窗口内差值/跨度即速率；本地缓存命中不计入
/// 累计（上游到达才计），故不会冲 100-200MB/s。
final class NetSpeedMeter {
    static let windowSeconds: TimeInterval = 3
    private var samples: [(at: Date, bytes: Int64)] = []

    func reset() { samples.removeAll() }

    /// 返回窗口平均 B/s；样本不足返回 nil。
    func rate(cumulativeBytes: Int64,
                       at now: Date = Date()) -> Double? {
        if let last = samples.last, cumulativeBytes < last.bytes {
            samples.removeAll() // 计数重置（切集/重启）
        }
        samples.append((now, cumulativeBytes))
        let cutoff = now.addingTimeInterval(-Self.windowSeconds)
        while samples.count > 2, samples[1].at <= cutoff {
            samples.removeFirst()
        }
        guard let first = samples.first, samples.count > 1 else {
            return nil
        }
        let span = now.timeIntervalSince(first.at)
        guard span >= 0.5 else { return nil }
        return Double(cumulativeBytes - first.bytes) / span
    }
}

struct PlayerQualityChoice: Identifiable, Equatable {
    let id: String
    let name: String
}

/// 音轨/视频轨选项（AV audible 组、KSPlayer 轨道等统一成此形态）。
struct PlayerTrackChoice: Identifiable, Equatable {
    let id: Int
    let name: String
}

/// 画面适配方式（Rex 同款三档，PLAY_SCALE 持久化，播放器菜单与
/// 设置页共用同一键，跨集/重启记忆）。旧 16:9/4:3 值回落适应屏幕。
enum PlayScaleMode: Int, CaseIterable {
    case fit = 0
    case fill = 1
    case stretch = 2

    var title: String {
        switch self {
        case .fit: return "适应屏幕"
        case .fill: return "填满屏幕"
        case .stretch: return "拉伸填满"
        }
    }

    static func from(raw: Int) -> PlayScaleMode {
        PlayScaleMode(rawValue: raw) ?? .fit
    }
}

/// 画面比例（与画面适配方式并存的独立一组，Rex 同形态：
/// PLAY_ASPECT_RATIO 持久化，播放器菜单与设置页共用同一键，
/// 跨集/重启记忆）。原始=不加框；其余把视频面收进居中的
/// 该比例框，适配方式三档在框内生效。
enum PlayAspectRatioMode: Int, CaseIterable {
    case original = 0
    case ratio16x9 = 1
    case ratio4x3 = 2
    case ratio21x9 = 3

    var title: String {
        switch self {
        case .original: return "原始"
        case .ratio16x9: return "16:9"
        case .ratio4x3: return "4:3"
        case .ratio21x9: return "21:9"
        }
    }

    /// 比例框宽高比；原始 nil 不加框。
    var ratio: CGFloat? {
        switch self {
        case .original: return nil
        case .ratio16x9: return 16.0 / 9.0
        case .ratio4x3: return 4.0 / 3.0
        case .ratio21x9: return 21.0 / 9.0
        }
    }

    static func from(raw: Int) -> PlayAspectRatioMode {
        PlayAspectRatioMode(rawValue: raw) ?? .original
    }
}

/// 画面比例框：选 16:9/4:3/21:9 时把渲染面收进屏幕内最大
/// 该比例矩形居中（框外黑底由宿主 ZStack 提供），适配方式
/// 三档在框内生效（适应完整显示/填满裁剪铺满/拉伸变形铺满）；
/// 原始全幅。只套视频面，弹幕/OSD/控制层仍全屏。
struct PlayAspectRatioFrameModifier: ViewModifier {
    let mode: PlayAspectRatioMode

    func body(content: Content) -> some View {
        if let ratio = mode.ratio {
            GeometryReader { proxy in
                let width = min(proxy.size.width, proxy.size.height * ratio)
                content
                    .frame(width: width, height: width / ratio)
                    .clipped()
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            }
        } else {
            content
        }
    }
}

extension View {
    func playAspectRatioFrame(_ mode: PlayAspectRatioMode) -> some View {
        modifier(PlayAspectRatioFrameModifier(mode: mode))
    }
}

/// 双内核共用的控制栏状态：显隐/锁定/OSD 与各自计时，避免两份复制。
@MainActor
final class PlayerChromeState: ObservableObject {
    /// 视频控制栏无操作 5 秒自动隐藏（用户 2026-12-24 定版，与音频模式同口径）。
    static let autoHideInterval: TimeInterval = 5
    /// Android LOCK_HIDE_DELAY_MS = 3_000。
    static let lockButtonHideInterval: TimeInterval = 3
    /// Android seek/slide hint delay = 1_000。
    static let osdInterval: TimeInterval = 1

    @Published var showControls = true
    @Published var locked = false
    /// 倍速/画面自绘弹窗是否打开。打开期间宿主停用手势层
    /// （弹窗选项伸进手势区，单击手势会抢点把控制栏切掉、
    /// 弹窗跟着关，表现为选项要点多次），且暂停自动隐藏
    /// （旧系统 Menu 打开不重置计时，5 秒到点控制栏隐藏
    /// 会把弹窗锚点一起拆掉）。
    @Published var popupPresented = false
    @Published var lockButtonVisible = false
    @Published var osdIcon: String?
    @Published var osdText: String?
    /// 双击/控制栏暂停后常驻的中间播放圆钮（用户
    /// 2026-12-15）：不随 OSD 计时消失，点圆钮续播；
    /// 续播（play OSD 或 setPlaying(true)）后按原逻辑淡出。
    /// 自动切集/缓冲停顿不走暂停 OSD，不会误弹圆钮。
    @Published var centerPlayButtonVisible = false

    private var hideTimer: Timer?
    private var lockTimer: Timer?
    private var osdTimer: Timer?
    /// 暂停时不自动隐藏（Android paused 时 removeCallbacks(idleHideRunnable)）。
    private var autoHideEnabled = true

    deinit {
        hideTimer?.invalidate()
        lockTimer?.invalidate()
        osdTimer?.invalidate()
    }

    func setPlaying(_ playing: Bool) {
        autoHideEnabled = playing
        if playing {
            // 任意路径续播（圆钮/双击/遥控/切集自动播）
            // 都收起常驻圆钮，避免播放中残留。
            if centerPlayButtonVisible {
                withAnimation(.easeOut(duration: 0.3)) {
                    centerPlayButtonVisible = false
                }
            }
            restartHideTimer()
        } else {
            // 暂停只停自动隐藏、不主动弹出：自动切集的
            // pauseForEpisodeSwitch 与缓冲停顿都会走这里，
            // 旧版强制 showControls=true 使切集后控制栏
            // 自己弹出来。保持切集前显隐，点按才出。
            hideTimer?.invalidate()
        }
    }

    /// 显示控制栏并重置自动隐藏计时（锁定态只闪现解锁钮）。
    func wake() {
        if locked {
            showLockButtonTemporarily()
            return
        }
        withAnimation(.easeInOut(duration: 0.25)) { showControls = true }
        restartHideTimer()
    }

    /// 单击显隐切换（Android toggleControls）。
    func toggleControls() {
        if locked {
            showLockButtonTemporarily()
            return
        }
        if showControls {
            hide()
        } else {
            wake()
        }
    }

    func hide() {
        hideTimer?.invalidate()
        popupPresented = false
        withAnimation(.easeInOut(duration: 0.25)) { showControls = false }
    }

    /// 弹窗开/关：打开暂停自动隐藏，关闭恢复计时。
    func setPopupPresented(_ presented: Bool) {
        guard popupPresented != presented else { return }
        popupPresented = presented
        if presented {
            hideTimer?.invalidate()
        } else {
            restartHideTimer()
        }
    }

    func lock() {
        locked = true
        popupPresented = false
        hideTimer?.invalidate()
        withAnimation(.easeInOut(duration: 0.25)) { showControls = false }
        showLockButtonTemporarily()
    }

    func unlock() {
        locked = false
        lockTimer?.invalidate()
        lockButtonVisible = false
        wake()
    }

    func showLockButtonTemporarily() {
        withAnimation(.easeInOut(duration: 0.2)) { lockButtonVisible = true }
        lockTimer?.invalidate()
        lockTimer = Timer.scheduledTimer(withTimeInterval: Self.lockButtonHideInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                withAnimation(.easeInOut(duration: 0.3)) { self?.lockButtonVisible = false }
            }
        }
    }

    /// 顶部提示 OSD；persistent 为长按倍速等持续状态，松开时 clearOSD。
    func showOSD(icon: String? = nil, text: String? = nil, persistent: Bool = false) {
        // 暂停不再是 1 秒即逝的 pause 图标：转成常驻
        // 中间播放圆钮，点圆钮续播（双击暂停与底栏
        // 暂停都走这里）。续播的 play 图标仍按原逻辑
        // 闪现 1 秒淡出，并收起常驻圆钮。
        if icon == "pause.fill", text == nil {
            osdTimer?.invalidate()
            osdIcon = nil
            osdText = nil
            withAnimation(.easeInOut(duration: 0.25)) {
                centerPlayButtonVisible = true
            }
            return
        }
        if icon == "play.fill", text == nil, centerPlayButtonVisible {
            withAnimation(.easeOut(duration: 0.3)) {
                centerPlayButtonVisible = false
            }
        }
        osdIcon = icon
        osdText = text
        osdTimer?.invalidate()
        guard !persistent else { return }
        osdTimer = Timer.scheduledTimer(withTimeInterval: Self.osdInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.clearOSD() }
        }
    }

    func clearOSD() {
        osdTimer?.invalidate()
        withAnimation(.easeOut(duration: 0.3)) {
            osdIcon = nil
            osdText = nil
        }
    }

    private func restartHideTimer() {
        hideTimer?.invalidate()
        guard autoHideEnabled, showControls, !locked, !popupPresented else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: Self.autoHideInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.hide() }
        }
    }
}

/// 解析花瓣与缓冲花瓣互斥门：切集解析期宿主在尾帧上叠
/// 「正在解析播放地址…」花瓣，此时旧引擎 isPreparing
/// 往往同真，缓冲花瓣再叠一层就是双花瓣（用户
/// 2026-12-18 截图）。优先级明确：解析期只显解析花瓣，
/// 缓冲花瓣整段抑制；解析结束（地址发布进 load）才轮
/// 缓冲花瓣，且重走 1.2 秒宽限防交接闪现。由
/// DetailViewModel.isResolvingPlayback didSet 同步。
/// 失败层同门互斥：播放器错误层（延迟 3 秒后）出现时
/// 宿主解析花瓣整段让路——fail-open 重解析期间错误层
/// 还挂着，解析花瓣再叠上去就是两层（用户
/// 2026-12-19 录屏：播放失败重试/关闭与花瓣正在解析
/// 重叠）。由 PlayerChromeOverlay 同步 delayedErrorMessage。
@MainActor
final class PlaybackPetalGate: ObservableObject {
    static let shared = PlaybackPetalGate()
    @Published var resolveActive = false
    @Published var errorLayerVisible = false
    private init() {}
}

/// 播放失败唯一组件（用户 2026-12-19）：播放器错误层
/// 与详情宿主两处解析失败共用同一尺寸，避免点重试后
/// 第二次失败比第一次大/小一圈。只显三角叹号、
/// 播放失败、重试、关闭。
struct PlaybackFailureView: View {
    /// 具体原因只供长按「播放失败」复制，不上屏（简洁口径
    /// 不变，用户 2026-12-19 定版）。
    var detail: String? = nil
    var onRetry: (() -> Void)?
    var onClose: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 36))
                .foregroundStyle(AppTheme.primary)
            Text("播放失败")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .onLongPressGesture {
                    guard let detail, !detail.isEmpty else { return }
                    #if os(iOS)
                    UIPasteboard.general.string = detail
                    #endif
                }
            HStack(spacing: 12) {
                if let onRetry {
                    failureButton("重试", prominent: true, action: onRetry)
                }
                if let onClose {
                    failureButton("关闭", action: onClose)
                }
            }
        }
        .padding(24)
        .background(Color.black.opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 20))
    }

    private func failureButton(_ title: String,
                               prominent: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .padding(.vertical, 9)
                .background(prominent ? AppTheme.primary
                            : Color.white.opacity(0.16),
                            in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 预载百分比纯计算：分母取预拉目标与文件总长较小者
/// （短集整集不足目标也能到 100%）；内部进度封顶
/// 99.99%，首段拉满判定置真 100%（无备机，用户
/// 2026-12-21 定：备机 load 接入画面卡顿）。
/// 进度条片头/片尾小标记位置（对齐 Rex）：片头结束处
/// 与片尾开始处各一竖标记；无设置/时长未知不画。
enum SkipMarkMath {
    static func fractions(introSeconds: Int, outroSeconds: Int,
                          duration: Double) -> [Double] {
        guard duration > 0 else { return [] }
        var result: [Double] = []
        if introSeconds > 0, Double(introSeconds) < duration {
            result.append(Double(introSeconds) / duration)
        }
        if outroSeconds > 0, Double(outroSeconds) < duration {
            result.append((duration - Double(outroSeconds)) / duration)
        }
        return result
    }
}

enum PreloadProgressMath {
    /// 首段登记目标：先拉约 16MB 落盘登记可消费，
    /// 切集不等续拉完成。
    static let headTargetBytes = 16 * 1024 * 1024

    /// 预拉总目标（2026-12-21 用户定改 150MB）：
    /// 直链从文件头连续拉 150MB，不再估算片头
    /// 落点窗口（估偏盖不住落点、拉满切集仍
    /// 缓冲）；落点在 150MB 内切集直接命中。
    /// 首段登记后续拉到 150MB，百分比
    /// 分母即此目标，100%=150MB 落盘
    /// （短集按总长取小，无备机）。
    static let targetBytes = 150 * 1024 * 1024

    /// 播放中下一集预载目标（2026-12-22 用户
    /// 定，对齐 UZN）：80% 晚触发后只慢速拉
    /// 首段，首段拉完即就绪 100%（闪电口径），
    /// 百分比母即首段目标；随即挂备机秒切+宿主续拉
    /// 预缓存（200MB 封顶，见下），切集备机
    /// 接管秒切、缓存条可见已拉量。不用 AE
    /// prewarm（预载期 SIGABRT 两次复现嫌疑
    /// 停用）。
    static let nextEpisodeTargetBytes = headTargetBytes

    /// 下一集预缓存上限（2026-12-23 用户定
    /// 约200MB即可，不再对齐 UZN 的500MB）：
    /// 宿主续拉落盘到 200MB 封顶即停，短集
    /// 整集小于200MB照常拉完（备机
    /// pause 后 producer 不自拉满，真机定性
    /// 见 DetailViewModel continuationPull）；
    /// 同数值也落到备机 AE
    /// `sessionCacheByteBudget` 作保留上限。
    static let nextEpisodeStandbyBufferByteLimit =
        200 * 1024 * 1024

    static func fraction(fetchedBytes: Int, targetBytes: Int,
                         totalBytes: Int64) -> Double {
        let denominator = totalBytes > 0
            ? min(Int64(targetBytes), totalBytes)
            : Int64(targetBytes)
        guard denominator > 0 else { return 0 }
        return min(Double(fetchedBytes) / Double(denominator),
                   0.9999)
    }

    static func text(fraction: Double) -> String {
        String(format: "%.2f%%", min(max(fraction, 0), 1) * 100)
    }

    /// 100% 判定（无备机）：预拉满 150MB 目标即就绪，
    /// 切集正式 load 命中缓存；预拉 0KB
    /// 永不报满，走限次重备/正式解析。
    static func isReady(fraction: Double,
                        fetchedBytes: Int) -> Bool {
        fetchedBytes > 0 && fraction >= 0.999
    }
}

/// HLS 预拉 0KB 死预备重备预算（2026-12-20 循环
/// 修复）：分片上游持续拒绝（夸克极速 400）时旧版
/// 每 30 秒删死预备重新解析+备机 load，整集无限
/// 轮转与正式播放抢上游、百分比恒 0.00%。现限
/// 重备 2 次（首备+2 共 3 轮），退避 30→120 秒，
/// 耗尽本集放弃预载，到片尾走正式解析；换集/换线
/// key 变自动重置。
enum ZeroKBPreloadRetryPolicy {
    static let maxReprepares = 2

    /// 已重备次数对应的下次重备冷却；耗尽返回 nil。
    static func cooldown(repreparesDone: Int) -> TimeInterval? {
        switch repreparesDone {
        case ..<0: return 30
        case 0: return 30
        case 1: return 120
        default: return nil
        }
    }

    static func shouldGiveUp(repreparesDone: Int) -> Bool {
        repreparesDone >= maxReprepares
    }
}

/// 备机不拆继续缓冲（2026-12-20）：load 返回后
/// 6 秒无缓冲旧版即判失败 stop 引擎，watch 重试/
/// 调度重备再新建备机 load，缓冲每轮清零重来，
/// 慢分片线永远攒不到就绪（旧版备机能真实缓冲
/// 到 149s 秒切）。现 6 秒只作首查点：无缓冲不
/// 拆机、不判失败，同一引擎暂停待命继续缓冲到
/// 120 秒，期间 standbyInFlight 保持，watch 不
/// 同址重试、调度不删死预备重备；到点仍无缓冲
/// 才判失败拆机，交给限次重备/片尾正式解析。
/// watchdog 须盖住 load 本身耗时+继续缓冲窗。
enum StandbyBufferPolicy {
    static let initialCheckSeconds: TimeInterval = 6
    static let keepBufferingSeconds: TimeInterval = 120
    static let watchdogSeconds: TimeInterval = 150
    /// 手动点播等备机上限与无缓冲早放弃：备机自
    /// 启动起 2 秒仍领先 0/无首帧多半上游已拒
    /// （seg 403/404），等满 5 秒再正式同址 load
    /// 只拖起播；早放弃走重解析/换线。有缓冲
    /// 进展（领先>0）不早放弃，等满上限接管。
    static let manualWaitSeconds: TimeInterval = 5
    static let noBufferGiveUpSeconds: TimeInterval = 2

    static func shouldAbandonManualWait(
        standbyElapsed: TimeInterval, leadSeconds: Double,
        adoptable: Bool, failed: Bool
    ) -> Bool {
        if failed { return true }
        if adoptable { return false }
        return standbyElapsed >= noBufferGiveUpSeconds
            && leadSeconds <= 0
    }
}

/// 切集起播点身份守卫：同址重试留下的 reloadToken/
/// lastKnownPosition 是旧集的，SwiftUI onChange 重置
/// 发生在新地址 body 求值之后，新集首帧 body 会拿
/// 旧集片尾位置当起播点（备机接管补 seek 到旧集
/// 2576s、新集进片尾窗再自动切一集即此）。位置只
/// 认同地址；自动切集起播钳到片头点，不认旧位置。
enum EpisodeStartPolicy {
    static func resolve(
        identityMatches: Bool, retrying: Bool,
        playbackStarted: Bool, lastKnownPosition: Double,
        startPosition: Double, introSeconds: Double
    ) -> Double {
        guard identityMatches else {
            return max(startPosition, introSeconds, 0)
        }
        if retrying {
            if playbackStarted {
                return max(lastKnownPosition, 0)
            }
            return max(lastKnownPosition, startPosition,
                       introSeconds, 0)
        }
        return max(startPosition, introSeconds, 0)
    }

    static func autoSwitchStart(
        startPosition: Double, introSeconds: Double,
        isAutoSwitch: Bool
    ) -> Double {
        guard isAutoSwitch else {
            return max(startPosition, 0)
        }
        // 自动切集起播点=有效片头本身（手动优先/社区
        // 已知）：宿主给 0 时抬到片头作 load 初始位置，
        // 旧 min 口径把 0 钳回文件头、再靠 load 后
        // seek 跳片头（黑闪半秒）；宿主漏进旧集片尾
        // 位置时压回片头。无片头标记（手动未设且
        // 自动标记关/未命中）认宿主起播点（续播点
        // 不被钳回文件头）。
        if introSeconds > 0 {
            return introSeconds
        }
        return max(startPosition, 0)
    }

    /// 备机 load 点与正式起播点是否同点（±2s 容差，
    /// 与接管判定同口径）：错位备机不接管补 seek，
    /// 起播点必须作 load 初始位置首帧前定位——
    /// 错位走正式 load（吃已落盘缓存），手动片头/
    /// 社区片头尾/续播点三路同认。
    static func standbyMatchesStart(
        standbyStart: Double, startPosition: Double
    ) -> Bool {
        abs(standbyStart - startPosition) <= 2
    }
}

/// 预载百分比显示窗：串行链可早于显示窗完成，
/// 内部照常跟踪，剩余进片尾+600秒才露出百分比。
/// 触发时机由正式预缓存真正拉完/兜底决定，不再80%。
enum StandbyDeferPolicy {
    static func standbyStartRemaining(
        outroSeconds: Int) -> Double {
        600 + Double(max(outroSeconds, 0))
    }

    static func shouldDefer(remaining: Double,
                            outroSeconds: Int) -> Bool {
        remaining > standbyStartRemaining(
            outroSeconds: outroSeconds)
    }
}

/// 预载百分比独立模型（2026-12-20 用户定：预载与
/// 预缓存串行排队，百分比正常显示推进、100% 时在
/// 网速前绿色闪电；内部 fraction 仍逐块跟踪供
/// 100% 判定与诊断）。独立小模型只让底栏百分比重绘，
/// 不触发 DetailView/播放层整页重算。key 守卫防续拉
/// 中切集/取消后旧回调复活百分比；单调递增防回调
/// 乱序回退；变化不足 0.01% 不发布防重绘风暴。
@MainActor
final class PreloadProgressModel: ObservableObject {
    static let shared = PreloadProgressModel()
    @Published private(set) var fraction: Double?
    /// 百分比是否已到显示窗（剩余≤片尾+600 秒）：
    /// 窗外内部照常跟踪供
    /// 100% 判定/诊断，底栏不露（用户
    /// 2026-12-21：离片尾 10 分钟再开始显示）。
    @Published private(set) var isVisible = false
    /// UI 可见百分比：显示窗内推进，100% 变绿。
    var visibleFraction: Double? {
        isVisible ? fraction : nil
    }
    private var activeKey: String?
    /// 真实数据诊断：目标/已拉/总长/起止时刻，百分比
    /// 停滞时与缓存段片头预拉状态对账。
    private(set) var fetchedBytes = 0
    private(set) var targetBytes = 0
    private(set) var totalBytes: Int64 = 0
    private(set) var beganAt: Date?
    private(set) var updatedAt: Date?
    private(set) var lastClearedNote = "未清除"
    private init() {}

    /// visible=nil 时同 key 重 begin（prepare 内）
    /// 保留既有显隐、新 key 默认显示；下一集
    /// 调度按剩余显式传 false/true。
    func begin(key: String, targetBytes: Int = 0,
               visible: Bool? = nil) {
        if let visible {
            isVisible = visible
        } else if activeKey != key {
            isVisible = true
        }
        if activeKey == key, fraction != nil {
            // 同 key 重 begin（详情预载重备）不清已推进
            // 百分比，否则热播两集恒回 0.00%。
            if targetBytes > 0 { self.targetBytes = targetBytes }
            updatedAt = Date()
            return
        }
        activeKey = key
        fraction = 0
        fetchedBytes = 0
        self.targetBytes = targetBytes
        totalBytes = 0
        beganAt = Date()
        updatedAt = Date()
    }

    func update(key: String, fraction newValue: Double,
                fetchedBytes: Int? = nil, targetBytes: Int? = nil,
                totalBytes: Int64? = nil) {
        guard activeKey == key else { return }
        if let fetchedBytes { self.fetchedBytes = fetchedBytes }
        if let targetBytes { self.targetBytes = targetBytes }
        if let totalBytes, totalBytes > 0 {
            self.totalBytes = totalBytes
        }
        updatedAt = Date()
        let clamped = min(max(newValue, 0), 0.9999)
        guard clamped > (fraction ?? 0) else { return }
        if let current = fraction, current < 1,
           clamped - current < 0.0001 { return }
        fraction = clamped
    }

    /// 到显示窗露出百分比（进度 tick 调，幂等）。
    func reveal(key: String) {
        guard activeKey == key, !isVisible else { return }
        isVisible = true
    }

    func finish(key: String) {
        guard activeKey == key else { return }
        fraction = 1
        updatedAt = Date()
    }

    func clear(key: String? = nil) {
        if let key, activeKey != key { return }
        if activeKey != nil {
            lastClearedNote = "已清除 百分比"
                + PreloadProgressMath.text(fraction: fraction ?? 0)
                + " 已拉\(fetchedBytes / 1024)KB"
                + " @\(ISO8601DateFormatter().string(from: Date()))"
        }
        activeKey = nil
        fraction = nil
        isVisible = false
    }

    func isActive(key: String) -> Bool { activeKey == key }

    var diagnosticLine: String {
        guard activeKey != nil else {
            return "百分比模型 无活动预载 \(lastClearedNote)"
        }
        let denominator = totalBytes > 0
            ? min(Int64(targetBytes), totalBytes)
            : Int64(targetBytes)
        return "百分比模型 "
            + (isVisible ? "显示中 " : "未到显示窗隐藏 ")
            + PreloadProgressMath.text(fraction: fraction ?? 0)
            + " 已拉\(fetchedBytes / 1024)KB"
            + "/分母\(denominator / 1024 / 1024)MB"
            + "（目标\(targetBytes / 1024 / 1024)MB"
            + " 总长\(totalBytes / 1024 / 1024)MB）"
            + " 开始\(beganAt.map { "\(Int(Date().timeIntervalSince($0)))s前" } ?? "未知")"
            + " 更新\(updatedAt.map { "\(Int(Date().timeIntervalSince($0)))s前" } ?? "未知")"
    }
}

/// 双内核统一的播放状态快照（值类型，视图每帧构造）。
struct PlayerChromeModel {
    var isPlaying = false
    var currentTime: Double = 0
    var duration: Double = 0
    /// 已缓冲到的秒数（AV loadedTimeRanges；无可靠值时 nil，不画缓冲段）。
    var bufferedSeconds: Double? = nil
    /// 实际落盘缓存区间（0...1）：与 AE 缓冲取并集绘制。
    var cachedFractions: [ClosedRange<Double>] = []
    var rate: Float = 1
    var rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    var isPreparing = false
    /// 缓冲层副文案：网速 / 缓冲百分比，能取才传。
    var bufferingText: String? = nil
    var errorMessage: String? = nil
    var danmakuOn = false
    /// 弹幕加载状态文案（分型：无匹配/解析 0 条/HTTP 码/反爬拦截…），nil 不显示。
    var danmakuStatusText: String? = nil
    /// 问题态状态提示：显示窗口内不随控制栏隐藏、停留更久，
    /// 便于定位断在哪一环；窗口过后自动退场（见覆盖层
    /// danmakuStatusToastText），不再常显。
    var danmakuStatusPersistent = false
    /// 标题第二行分辨率（对齐 YMBox PlayerTopBar sizeLine：
    /// 「宽 X 高 · 质量档」，未知「0 X 0」不拼质量档）。
    var videoSizeLine: String = VideoSizeLine.unknown
    /// 网速文案（约 1 秒刷新）；nil 不显示。
    var netSpeedText: String? = nil
    /// 徽章运行时候选串（分辨率/编码/动态范围/音频/容器，
    /// 对齐 Android BadgeRuntimeSources）；空表示内核未取到。
    var badgeRuntimeSources: [String] = []
    /// 当前媒体地址（徽章候选的原始片源地址 + 容器扩展名）。
    var badgeMediaURL: String = ""
    /// 徽章候选的视频尺寸串「宽x高」/短边质量档（无运行时候选
    /// 时质量档兜底参与匹配，对齐 Android playerBadgeSources）。
    var badgeVideoSizeText: String = ""
    var badgeVideoQualityText: String = ""
    var audioTracks: [PlayerTrackChoice] = []
    var selectedAudioTrackID: Int? = nil
    var subtitleTracks: [PlayerTrackChoice] = []
    var selectedSubtitleTrackID: Int? = nil
    var videoTracks: [PlayerTrackChoice] = []
    var selectedVideoTrackID: Int? = nil
    /// 当前画面适配方式档位；nil 表示该内核不支持切换。
    var playScale: PlayScaleMode? = nil
    /// 当前画面比例档位；nil 表示该内核不支持切换。
    var playAspectRatio: PlayAspectRatioMode? = nil
    var screenshotAvailable = false
    /// 拖动预览画面（对齐 Rex）；nil 只显时间气泡。
    var seekPreviewImage: PlatformImage? = nil
    /// 拖动预览开关：关时进度条拖动连预览小窗一起不显。
    var seekPreviewEnabled = true
}

/// 双内核统一的动作回调；nil 的动作不渲染对应按钮（降级不做假 UI）。
struct PlayerChromeActions {
    var onTogglePlayPause: () -> Void = {}
    var onSeekBy: (Double) -> Void = { _ in }
    var onSeekTo: (Double) -> Void = { _ in }
    /// 进度条拖动预览（跟随显示），松开走 onSeekTo。
    var onScrubbing: ((Double?) -> Void)? = nil
    var onSelectRate: (Float) -> Void = { _ in }
    var onToggleFullScreen: (() -> Void)? = nil
    /// 点按弹幕键打开弹幕设置液态玻璃弹窗（对齐 YMBox Android
    /// onDanmuSettingClicked）；弹幕开关在弹窗标题行内，弹幕键
    /// 本身不再点按开关、也不长按开弹窗。
    var onShowDanmakuSettings: (() -> Void)? = nil
    var onSelectAudioTrack: ((Int) -> Void)? = nil
    /// 字幕选择（nil id = 关闭字幕）；非 nil 时字幕入口走自绘弹窗。
    var onSelectSubtitleTrack: ((Int?) -> Void)? = nil
    /// 导入外挂字幕（主/第二字幕）；nil 不渲染（借鉴 Arcane）。
    var onImportSubtitle: ((Bool) -> Void)? = nil
    /// 在线搜索字幕（迅雷/assrt）；nil 不渲染。
    var onSearchOnlineSubtitle: (() -> Void)? = nil
    var onSelectVideoTrack: ((Int) -> Void)? = nil
    var onSelectPlayScale: ((PlayScaleMode) -> Void)? = nil
    var onSelectPlayAspectRatio: ((PlayAspectRatioMode) -> Void)? = nil
    var onScreenshot: (() -> Void)? = nil
    /// 进入音频模式（唱片页）；nil 不渲染入口（下载/直播等）。
    var onShowAudioMode: (() -> Void)? = nil
    /// 画中画开关（顶栏按钮，用户 2026-12-13 要求恢复）；
    /// nil 不渲染（内核/路线不支持时不放假按钮）。
    var onTogglePictureInPicture: (() -> Void)? = nil
    var onRotate: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var onSwitchEngine: (() -> Void)? = nil
    /// 任意交互后调用，重置自动隐藏计时。
    var onInteract: () -> Void = {}
}

// MARK: - 覆盖层

/// 倍速/画面自绘弹窗（不用系统 Menu：弹窗选项伸进手势区，
/// 手势层单击会抢点切掉控制栏、弹窗随锚点关闭，选项要
/// 点多次；自绘面板在覆盖层最上层，打开期间手势层停用、
/// 自动隐藏暂停，选项一遍选中）。
private enum PlayerChromePopup: Equatable {
    case rate
    case video
    case audio
    case subtitle
    case quality
    case skipMark
}

struct PlayerChromeOverlay<SubtitleMenuView: View>: View {
    @ObservedObject var state: PlayerChromeState
    var context: PlayerChromeContext?
    var model: PlayerChromeModel
    var actions: PlayerChromeActions
    @ViewBuilder var subtitleMenu: () -> SubtitleMenuView
    @State private var activePopup: PlayerChromePopup?
    /// 弹幕状态提示的限时显示文案：状态文案本身会一直保留
    /// 在模型里（已加载 N 条/问题分型），若直接按文案非空
    /// 渲染，控制栏每次显示都挂着小胶囊不消失。改为文案
    /// 变化时闪现一个窗口后自动退场（.task(id:) 计时，
    /// 文案再变重新计时）。
    @State private var danmakuStatusToastText: String?
    /// 错误层延迟显示：起播失败先自动换线/fail-open
    /// 重解析，3 秒内恢复就不弹（采集经常弹播放失败，
    /// 用户 2026-12-15；过期预备地址重解析 14 秒，
    /// 期间只显解析花瓣）。
    @State private var delayedErrorMessage: String?
    /// 片头/片尾标记与音频模式、设置滑杆共用同一键。
    @State private var skipIntroSeconds = 0
    @State private var skipOutroSeconds = 0
    /// 片头/片尾设置成功提示：只显「片头已设为 xx:xx」/
    /// 「片尾已设为 xx:xx」玻璃胶囊，居中上方四分之一
    /// （弹幕区下方），1.8 秒后淡出。generation 计数
    /// 驱动 .task(id:) 计时，连续设置（标记/步进连点）
    /// 文案相同也刷新计时，不被旧计时提前清掉。
    @State private var skipMarkToastText: String?
    @State private var skipMarkToastGeneration = 0
    /// 缓冲花瓣宽限：isPreparing 持续满 1.2 秒才显示
    /// （对齐 YMBox），切集 1 秒内出画不闪花瓣。
    @State private var showBufferingPetal = false
    /// 解析期抑制缓冲花瓣（互斥门，见 PlaybackPetalGate）。
    @ObservedObject private var petalGate = PlaybackPetalGate.shared
    /// 预载百分比（网速前，底栏随控制栏显隐）。
    @ObservedObject private var preloadProgress =
        PreloadProgressModel.shared
    @AppStorage(HawkConfig.SUBTITLE_SIZE) private var subtitleSize = 17.0
    @AppStorage(HawkConfig.SUBTITLE_BOTTOM) private var subtitleBottom = 72.0
    @AppStorage(HawkConfig.SUBTITLE_BG) private var subtitleBG = 0.35
    @AppStorage(HawkConfig.SUBTITLE_DELAY) private var subtitleDelay = 0.0
    @AppStorage(HawkConfig.SUBTITLE_MAIN_DELAY) private var subtitleMainDelay = 0.0

    private var isFullScreen: Bool { context?.isFullScreen == true }
    private var controlsHitTesting: Bool {
        state.showControls && !state.locked && delayedErrorMessage == nil
    }
    /// 徽章触发稳定键（抹遥测抖动，事实变化才重匹配）。
    private var badgeTriggerKey: String {
        guard let context else { return "none" }
        return BadgeRowView.stableTaskKey(
            sources: badgeSources(context: context), revision: 0)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            // 全屏宿主 ignoresSafeArea，顶/底栏必须自己避开安全区：
            // 竖屏顶栏原顶距仅 12，与状态栏重合点不到（用户
            // 2026-12-12 报告）；横屏避刘海侧边、底栏避 Home 指示条。
            // 全屏宿主 ignoresSafeArea 时 GeometryReader 的
            // safeAreaInsets 为 0，顶栏会压状态栏（截图实证）；
            // 取 key window 安全区兜底，竖屏至少避开状态栏。
            let insets: EdgeInsets = {
                var value = proxy.safeAreaInsets
                #if os(iOS)
                if value.top == 0 {
                    let windowTop = UIApplication.shared.connectedScenes
                        .compactMap { $0 as? UIWindowScene }
                        .flatMap { $0.windows }
                        .first { $0.isKeyWindow }?.safeAreaInsets.top ?? 0
                    value.top = windowTop > 0 ? windowTop : (width < 560 ? 59 : 0)
                }
                #endif
                return value
            }()
            let portraitActions = isFullScreen && width < 560
            ZStack {
                // 全屏占位只撑开 ZStack 供 overlay 贴边定位，
                // 关命中不挡下层手势层。
                Color.clear
                    .allowsHitTesting(false)
                if delayedErrorMessage == nil {
                    osdLayer(topInset: insets.top)
                    bufferingLayer
                } else {
                    // 失败界面只留叹号/播放失败/重试/关闭，
                    // 顶栏底栏侧钮 OSD 一并隐藏（用户
                    // 2026-12-19：诊断按钮太多，简单点）。
                    errorLayer
                }
                if model.danmakuOn, let danmakuStatus = model.danmakuStatusText,
                   danmakuStatusToastText == danmakuStatus,
                   state.showControls || model.danmakuStatusPersistent,
                   !state.locked, isFullScreen,
                   delayedErrorMessage == nil {
                    // 弹幕状态如实提示：限时闪现后自动退场；
                    // 窗口内常规态随控制栏显隐，问题态
                    // （失败分型/无匹配）控制栏隐藏时也显示。
                    VStack {
                        Text(danmakuStatus)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.45), in: Capsule())
                            .padding(.top, 76 + insets.top)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            // 顶/底/侧栏用 overlay 贴边、只占自身尺寸：
            // 旧版 .frame(maxWidth:maxHeight:.infinity) 全屏
            // frame 在控制栏可见（allowsHitTesting 开）时
            // 把整屏空白命中吞掉，下层手势层收不到单击，
            // iPad 呼出控制栏后点屏幕无法隐藏（隐藏时
            // allowsHitTesting 关、点按能穿透呼出，故只
            // 坏在隐藏方向）。overlay 内容尺寸即栏本身，
            // 栏外空白直达手势层（2026-12-19）。
            .overlay(alignment: .top) {
                // 顶栏（内联无顶栏；竖屏动作行下移到底栏，
                // 对齐 Android portraitActions）
                if let context, isFullScreen {
                    topBar(context: context, showActions: !portraitActions, width: width, insets: insets)
                        .opacity(state.showControls && !state.locked && delayedErrorMessage == nil ? 1 : 0)
                        .allowsHitTesting(controlsHitTesting)
                }
            }
            .overlay(alignment: .bottom) {
                // 底栏：隐形时禁用点击（修复旧版 opacity 0 仍可点）
                bottomBar(width: width, portraitActions: portraitActions, insets: insets)
                    .opacity(state.showControls && !state.locked && delayedErrorMessage == nil ? 1 : 0)
                    .allowsHitTesting(controlsHitTesting)
            }
            .overlay(alignment: .leading) {
                if delayedErrorMessage == nil {
                    rotateSideButton(width: width, insets: insets)
                }
            }
            .overlay(alignment: .trailing) {
                if delayedErrorMessage == nil {
                    lockSideButton(width: width, insets: insets)
                }
            }
            .overlay {
                // 倍速/画面弹窗：覆盖层最上层，scrim 点按关闭
                // （不切控制栏），选项整行按钮一遍选中。
                if let activePopup, delayedErrorMessage == nil {
                    popupLayer(activePopup, width: width,
                               height: proxy.size.height, insets: insets)
                }
            }
            .overlay {
                // 片头/片尾设置成功胶囊：挂弹窗之上（弹窗
                // 内标记/步进不关窗也要看得见确认），居中
                // 上方四分之一、弹幕区下方，不挡命中。
                if let skipMarkToastText,
                   delayedErrorMessage == nil {
                    VStack(spacing: 0) {
                        Spacer()
                            .frame(height: max(
                                proxy.size.height * 0.25 - 18,
                                insets.top + 64))
                        Text(skipMarkToastText)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .monospacedDigit()
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .glassCapsule(
                                tint: Color(white: 0.18,
                                            opacity: 0.55))
                            .accessibilityLabel(skipMarkToastText)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.25), value: state.showControls)
            .animation(.easeInOut(duration: 0.25), value: state.locked)
            .animation(.easeInOut(duration: 0.2), value: activePopup)
            .animation(.easeInOut(duration: 0.25), value: danmakuStatusToastText)
            .animation(.easeOut(duration: 0.25), value: skipMarkToastText)
            // 片头/片尾提示 1.8 秒后淡出：generation 变
            // 即重计时，连续设置只认最后一次。
            .task(id: skipMarkToastGeneration) {
                guard skipMarkToastGeneration > 0 else { return }
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    skipMarkToastText = nil
                }
            }
            // 弹幕状态限时退场：加载中封顶 8 秒（抓取再慢也
            // 不挂屏，结果到达文案变化会重新闪现）、问题态
            // 6 秒、已加载等常规态 2.5 秒；文案清空立即退。
            .task(id: model.danmakuStatusText) {
                guard let text = model.danmakuStatusText else {
                    danmakuStatusToastText = nil
                    return
                }
                danmakuStatusToastText = text
                let nanoseconds: UInt64 = model.danmakuStatusPersistent
                    ? 6_000_000_000
                    : (text.contains("加载中") ? 8_000_000_000 : 2_500_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled else { return }
                danmakuStatusToastText = nil
            }
            // 播放失败时徽章行可能未挂载/任务被取消，诊断停在
            // 初始「（未匹配）」；失败即用标题候选强制匹配一次，
            // 诊断写候选/规则/未命中原因（无运行时事实口径）。
            .task(id: model.errorMessage) {
                // 错误层延迟 3 秒：自动换线/重解析恢复
                // 即清，不弹播放失败。
                if let error = model.errorMessage {
                    try? await Task.sleep(
                        nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled,
                          model.errorMessage == error else { return }
                    delayedErrorMessage = error
                } else {
                    delayedErrorMessage = nil
                }
            }
            .task(id: model.errorMessage) {
                guard model.errorMessage != nil,
                      let context else { return }
                _ = await BadgeStore.shared.match(
                    candidates: badgeSources(context: context))
            }
            // 徽章匹配触发不依赖徽章行挂载/全屏：覆盖层常驻，
            // 候选（标题/尺寸/运行时事实）一变即匹配，行只负责
            // 显示。旧版只靠 BadgeRowView 空 Group 的 .task，
            // 真机诊断「匹配未被调用」。
            .task(id: badgeTriggerKey) {
                guard let context else { return }
                let sources = badgeSources(context: context)
                guard !sources.isEmpty else { return }
                _ = await BadgeStore.shared.match(candidates: sources)
            }
            .onChange(of: delayedErrorMessage) { _, message in
                // 失败层与宿主解析花瓣互斥（见 PlaybackPetalGate）。
                petalGate.errorLayerVisible = message != nil
            }
            .onDisappear {
                if delayedErrorMessage != nil {
                    petalGate.errorLayerVisible = false
                }
            }
            .onAppear {
                let marks = AppSettings.skipMarks(show: context?.showName ?? "")
                skipIntroSeconds = marks.intro
                skipOutroSeconds = marks.outro
            }
            .onChange(of: context?.showName) { _, showName in
                let marks = AppSettings.skipMarks(show: showName ?? "")
                skipIntroSeconds = marks.intro
                skipOutroSeconds = marks.outro
            }
            .onChange(of: skipIntroSeconds) { _, _ in
                AppSettings.setSkipMarks(show: context?.showName ?? "",
                                         intro: skipIntroSeconds,
                                         outro: skipOutroSeconds)
            }
            .onChange(of: skipOutroSeconds) { _, _ in
                AppSettings.setSkipMarks(show: context?.showName ?? "",
                                         intro: skipIntroSeconds,
                                         outro: skipOutroSeconds)
            }
            .onChange(of: activePopup) { _, popup in
                state.setPopupPresented(popup != nil)
            }
            .onChange(of: state.showControls) { _, shown in
                if !shown { activePopup = nil }
            }
            .onChange(of: state.locked) { _, locked in
                if locked { activePopup = nil }
            }
        }
    }

    // MARK: 顶栏

    private func topBar(context: PlayerChromeContext, showActions: Bool, width: CGFloat, insets: EdgeInsets) -> some View {
        let edge: CGFloat = width >= 600 ? 48 : 16
        return ZStack(alignment: .top) {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.65), location: 0),
                    .init(color: .black.opacity(0.28), location: 0.45),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: 140 + insets.top)
            .allowsHitTesting(false)

            HStack(alignment: .top, spacing: 8) {
                Button {
                    actions.onInteract()
                    context.onClose?()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")

                VStack(alignment: .leading, spacing: 2) {
                    Text(context.title)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    // 第二行分辨率（对齐 YMBox，不再重复集名/线路名）。
                    Text(model.videoSizeLine)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
                .padding(.leading, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false)

                // 右上（对齐 YMBox PlayerTopBar）：第一行电量+电池+时间
                // 右对齐；横屏第二行动作图标，竖屏动作行在底栏（现有布局）。
                VStack(alignment: .trailing, spacing: 2) {
                    PlayerBatteryTimeView()
                        .allowsHitTesting(false)
                    if showActions {
                        actionIconsRow
                    }
                }
            }
            .padding(.leading, edge + insets.leading)
            .padding(.trailing, edge + insets.trailing)
            .padding(.top, 12 + insets.top)
            .padding(.bottom, 5)
        }
    }

    /// 右侧动作：投屏 / 字幕 / 弹幕 / 音轨 / 画面（盒 42、图标 28、间距 8）。
    private var actionIconsRow: some View {
        HStack(spacing: 8) {
            #if os(iOS)
            PlayerRoutePickerView()
                .frame(width: 48, height: 48)
                .accessibilityLabel("投屏")
            if let onTogglePictureInPicture = actions.onTogglePictureInPicture {
                Button {
                    actions.onInteract()
                    onTogglePictureInPicture()
                } label: {
                    Image(systemName: "pip.enter")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("画中画")
            }
            #endif
            if actions.onSelectSubtitleTrack != nil {
                Button {
                    actions.onInteract()
                    activePopup = .subtitle
                } label: {
                    circleTextIcon("字", on: model.selectedSubtitleTrackID != nil)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("字幕")
            } else {
                subtitleMenu()
                    .frame(width: 48, height: 48)
            }
            if let onShowDanmakuSettings = actions.onShowDanmakuSettings {
                // 点按即出弹幕设置液态玻璃弹窗（对齐 Android），
                // 开关在弹窗内；图标仍按开关态着色/填充。
                Button {
                    actions.onInteract()
                    onShowDanmakuSettings()
                } label: {
                    circleTextIcon("弹", on: model.danmakuOn)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("弹幕")
                .accessibilityValue(model.danmakuOn ? "开" : "关")
                .accessibilityHint("点按打开弹幕设置，开关在弹窗内")
            }
            audioTrackMenu
            videoTrackMenu
        }
    }

    private func topActionButton(icon: String, label: String, tinted: Bool = false,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(tinted ? AppTheme.primary : .white)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var audioTrackMenu: some View {
        if actions.onSelectAudioTrack != nil {
            Button {
                actions.onInteract()
                activePopup = .audio
            } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("音轨")
        }
    }

    @ViewBuilder
    private var videoTrackMenu: some View {
        if actions.onSelectVideoTrack != nil || actions.onSelectPlayScale != nil
            || actions.onSelectPlayAspectRatio != nil
            || (context?.qualityOptions.count ?? 0) > 1 {
            Button {
                actions.onInteract()
                activePopup = .video
            } label: {
                Image(systemName: "aspectratio")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("画面")
        }
    }

    /// 左下片名 Logo：TMDB Logo 高 60（用户 2026-12-14 要求
    /// 整体放大 1/3，宽上限同比例，左下锚点不变）；取不到
    /// 退回白 92% 半粗片名文字单行省略（对齐 YMBox
    /// PlayerResourceLogo，字号同步放大 1/3）。
    @ViewBuilder
    private func logoView(context: PlayerChromeContext, width: CGFloat) -> some View {
        if let logoURL = context.logoURL {
            CachedAsyncImage(url: logoURL, maxPixelSize: 800) { image in
                image.resizable().aspectRatio(contentMode: .fit)
            } placeholder: {
                logoFallbackText(context: context, width: width)
            }
            .frame(maxWidth: min(width * 0.833, max(width - 140, 0)),
                   maxHeight: 60, alignment: .leading)
        } else if !context.showName.isEmpty {
            logoFallbackText(context: context, width: width)
        }
    }

    /// 徽章匹配候选（对齐 Android playerBadgeSources：片源元数据
    /// + 标题 + 质量档（无运行时候选时兜底）+ 尺寸 + 原始地址
    /// + 运行时事实，去空去重）。
    private func badgeSources(context: PlayerChromeContext) -> [String] {
        var out = context.badgeSources
        out.append(context.title)
        if model.badgeRuntimeSources.isEmpty {
            out.append(model.badgeVideoQualityText)
        }
        out.append(model.badgeVideoSizeText)
        out.append(model.badgeMediaURL)
        out.append(contentsOf: model.badgeRuntimeSources)
        var seen = Set<String>()
        return out.filter {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && seen.insert(trimmed).inserted
        }
    }

    private func logoFallbackText(context: PlayerChromeContext,
                                  width: CGFloat) -> some View {
        Text(context.showName)
            .font(.system(size: 23, weight: .semibold))
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: width * 0.667, alignment: .leading)
    }

    // MARK: 底栏

    private func bottomBar(width: CGFloat, portraitActions: Bool, insets: EdgeInsets) -> some View {
        let edge: CGFloat = width >= 600 ? 48 : 16
        let timeWidth: CGFloat = model.duration >= 3600 ? 66 : 48
        return VStack(spacing: 0) {
            // 左下 Logo + 徽章行 + 右侧预载百分比/网速文字
            // （Logo 下徽章行、百分比与网速同行右侧）；
            // 显隐跟控制栏同步（整底栏同隐）。无宿主（下载页）时
            // 只显徽章行（标题/地址候选在 context.badgeSources）。
            if isFullScreen, let context {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .bottom, spacing: 12) {
                        logoView(context: context, width: width)
                            .allowsHitTesting(false)
                        Spacer(minLength: 0)
                        if let fraction = preloadProgress.visibleFraction {
                            HStack(spacing: 3) {
                                Image(systemName: "bolt.fill")
                                Text(PreloadProgressMath.text(
                                    fraction: fraction))
                            }
                            .font(.system(size: 13, weight: .medium,
                                          design: .monospaced))
                            .foregroundStyle(
                                fraction >= 1 ? Color.green : .white)
                            .lineLimit(1)
                            .allowsHitTesting(false)
                            .accessibilityLabel(
                                "预载\(PreloadProgressMath.text(fraction: fraction))")
                        }
                        if let netSpeedText = model.netSpeedText {
                            // 无黑胶囊：与前面预载百分比同字号/
                            // 同基线（HStack .bottom），右缘锚定，
                            // 无百分比时位置不跳（用户 2026-12-19）。
                            Text(netSpeedText)
                                .font(.system(size: 13, weight: .medium,
                                              design: .monospaced))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .shadow(color: .black.opacity(0.45),
                                        radius: 2, y: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    BadgeRowView(sources: badgeSources(context: context))
                        .allowsHitTesting(false)
                }
                .padding(.bottom, 6)
            }
            if portraitActions {
                HStack(spacing: 8) {
                    actionIconsRow
                    Spacer(minLength: 0)
                }
                .padding(.bottom, 8)
            }

            HStack(spacing: 10) {
                Text(model.currentTime.durationString)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(width: timeWidth, alignment: .leading)
                    .allowsHitTesting(false)
                PlayerSeekBar(
                    currentTime: model.currentTime,
                    duration: model.duration,
                    bufferedSeconds: model.bufferedSeconds,
                    cachedFractions: model.cachedFractions,
                    skipMarkFractions: SkipMarkMath.fractions(
                        introSeconds: skipIntroSeconds,
                        outroSeconds: skipOutroSeconds,
                        duration: model.duration),
                    previewImage: model.seekPreviewImage,
                    previewEnabled: model.seekPreviewEnabled,
                    onScrubbing: { seconds in
                        actions.onInteract()
                        actions.onScrubbing?(seconds)
                    },
                    onCommit: { seconds in
                        actions.onInteract()
                        actions.onSeekTo(seconds)
                    }
                )
                Text(model.duration > 0 ? model.duration.durationString : "--:--")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(width: timeWidth, alignment: .trailing)
                    .allowsHitTesting(false)
            }

            if width >= 700 || !isFullScreen {
                HStack(spacing: 12) {
                    transportCapsule
                    Spacer(minLength: 8)
                    functionButtons
                }
                .padding(.top, 6)
            } else {
                // 窄屏（竖屏全屏）两行排布，不溢出：传输行 + 功能行横滚。
                HStack(spacing: 12) {
                    transportCapsule
                    Spacer(minLength: 0)
                }
                .padding(.top, 6)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) { functionButtons }
                }
                .padding(.top, 2)
            }
        }
        .padding(.leading, edge + insets.leading)
        .padding(.trailing, edge + insets.trailing)
        .padding(.top, 10)
        .padding(.bottom, isFullScreen ? 14 + insets.bottom : 6)
        .background(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.35), location: 0.5),
                    .init(color: .black.opacity(0.7), location: 1)
                ],
                startPoint: .top, endPoint: .bottom
            )
            // 渐变底不吞点：底栏空白区点按要穿到手势层隐藏
            // 控制栏（顶栏渐变早已关命中，底栏漏了，用户
            // 2026-12-14 报告点下半屏不隐藏）。
            .allowsHitTesting(false)
        )
        .foregroundStyle(.white)
    }

    /// 传输行：无底胶囊（用户删灰色阴影胶囊），
    /// 顺序对齐 Android：后退10 / 播放暂停 / 前进10 / 上一集 / 下一集。
    private var transportCapsule: some View {
        HStack(spacing: 4) {
            transportButton(icon: "gobackward.10", label: "后退10秒") {
                actions.onSeekBy(-10)
            }
            transportButton(icon: model.isPlaying ? "pause.fill" : "play.fill",
                            label: model.isPlaying ? "暂停" : "播放", size: 26) {
                actions.onTogglePlayPause()
            }
            transportButton(icon: "goforward.10", label: "前进10秒") {
                actions.onSeekBy(10)
            }
            if let context, isFullScreen, context.onPlayPrevious != nil {
                transportButton(icon: "backward.end.fill", label: "上一集") {
                    context.onPlayPrevious?()
                }
                .disabled(!context.canPlayPrevious)
                .opacity(context.canPlayPrevious ? 1 : 0.4)
            }
            if let onPlayNext = nextEpisodeAction {
                transportButton(icon: "forward.end.fill", label: "下一集") {
                    onPlayNext()
                }
                .disabled(!canPlayNext)
                .opacity(canPlayNext ? 1 : 0.4)
            }
        }
        .padding(.vertical, 2)
    }

    // 上下集经 context 注入下一集动作（与上一集同源），见 PlayerChromeNextEpisode 环境值。
    @Environment(\.playerChromeNextEpisode) private var nextEpisode
    private var nextEpisodeAction: (() -> Void)? { nextEpisode?.action }
    private var canPlayNext: Bool { nextEpisode?.canPlayNext ?? false }

    private func transportButton(icon: String, label: String, size: CGFloat = 20,
                                 action: @escaping () -> Void) -> some View {
        Button {
            actions.onInteract()
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// 功能行文字按钮：倍速 / 选集 / 清晰度 / 音频 / 截图 / 全屏。
    @ViewBuilder
    private var functionButtons: some View {
        if !isFullScreen {
            // 内联形态无顶栏，字幕入口保留在功能行（胶囊形态）。
            if actions.onSelectSubtitleTrack != nil {
                Button {
                    actions.onInteract()
                    activePopup = .subtitle
                } label: {
                    functionLabel("字幕")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("字幕")
            } else {
                subtitleMenu()
            }
        }
        rateMenu
            if let onShowEpisodes = context?.onShowEpisodes {
                functionButton("选集") { onShowEpisodes() }
            }
        if let context, isFullScreen {
        Button {
            actions.onInteract()
            activePopup = .skipMark
        } label: {
            Image(systemName: "movieclapper")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("片头片尾标记")
            if context.qualityOptions.count > 1, context.onSelectQuality != nil {
                Button {
                    actions.onInteract()
                    activePopup = .quality
                } label: {
                    functionLabel(qualityLabel(context: context))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清晰度")
            }
        }
        if isFullScreen, let onShowAudioMode = actions.onShowAudioMode {
            Button {
                actions.onInteract()
                onShowAudioMode()
            } label: {
                Image(systemName: "headphones")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("音频")
        }
        if model.screenshotAvailable, let onScreenshot = actions.onScreenshot {
            functionButton("截图") { onScreenshot() }
        }
        if let onToggleFullScreen = actions.onToggleFullScreen {
            Button {
                actions.onInteract()
                onToggleFullScreen()
            } label: {
                Image(systemName: isFullScreen
                      ? "arrow.down.right.and.arrow.up.left"
                      : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isFullScreen ? "退出全屏" : "全屏")
        }
    }

    private func qualityLabel(context: PlayerChromeContext) -> String {
        let name = context.qualityOptions.first(where: { $0.id == context.selectedQualityID })?.name
        return name.map { "清晰度 \($0)" } ?? "清晰度"
    }

    private var rateMenu: some View {
        Button {
            actions.onInteract()
            activePopup = .rate
        } label: {
            functionLabel(Self.rateLabel(model.rate))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("倍速")
    }

    static func rateLabel(_ rate: Float) -> String {
        if rate.rounded() == rate { return "\(Int(rate))x" }
        if (rate * 10).rounded() == rate * 10 { return String(format: "%.1fx", rate) }
        return String(format: "%.2fx", rate)
    }

    /// 圆圈汉字图标（对齐 Rex：弹幕「弹」/字幕「字」；
    /// 关时灰色 + 右下禁止角标，用户 2026-12-16）。
    private func circleTextIcon(_ text: String, on: Bool) -> some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Circle().strokeBorder(Color.white.opacity(on ? 1 : 0.45), lineWidth: 1.8)
                Text(text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(on ? 1 : 0.45))
            }
            .frame(width: 26, height: 26)
            if !on {
                Image(systemName: "nosign")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.7))
                    .background(Circle().fill(Color.black.opacity(0.6)))
                    .offset(x: 4, y: 4)
            }
        }
        .frame(width: 48, height: 48)
        .contentShape(Rectangle())
    }

    private func functionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            actions.onInteract()
            action()
        } label: {
            functionLabel(title)
        }
        .buttonStyle(.plain)
    }

    private func functionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }

    // MARK: 倍速/画面弹窗（自绘面板，选项整行命中）

    private func popupLayer(_ popup: PlayerChromePopup, width: CGFloat,
                            height: CGFloat, insets: EdgeInsets) -> some View {
        ZStack {
            Color.black.opacity(0.18)
                .contentShape(Rectangle())
                .onTapGesture { activePopup = nil }
                .accessibilityLabel("关闭弹窗")
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(popupTitle(popup))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                    Spacer(minLength: 0)
                    Button {
                        activePopup = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }
                .padding(.leading, 16)
                .padding(.trailing, 4)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        switch popup {
                        case .rate: ratePopupRows
                        case .video: videoPopupRows
                        case .audio: audioPopupRows
                        case .subtitle: subtitlePopupRows
                        case .quality: qualityPopupRows
                        case .skipMark: skipMarkPopupRows
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
            .frame(width: min(320, max(width - 48, 240)),
                   height: min(popupContentHeight(popup),
                               max(min(height - insets.top - insets.bottom - 32, 480), 120)))
            // 真液态玻璃：iOS 26 glassEffect + 灰雾 tint 降透明，
            // 低版本 ultraThinMaterial + 灰雾兜底（trueGlass 分流）。
            .trueGlass(in: RoundedRectangle(cornerRadius: 24,
                                            style: .continuous),
                       tint: Color(white: 0.18, opacity: 0.55))
        }
        .transition(.opacity)
    }

    /// 面板内容估高（标题 44 + 底距 8 + 行 46/节头 32），
    /// 超出可用高时 ScrollView 滚动，少行时不撑空面板。
    private func popupContentHeight(_ popup: PlayerChromePopup) -> CGFloat {
        let row: CGFloat = 46
        let header: CGFloat = 32
        var content: CGFloat = 44 + 8
        switch popup {
        case .rate:
            content += CGFloat(model.rates.count) * row
        case .audio:
            content += CGFloat(max(model.audioTracks.count, 1)) * row
        case .subtitle:
            content += CGFloat(model.subtitleTracks.count + 8) * row
        case .quality:
            content += CGFloat(max(context?.qualityOptions.count ?? 1, 1)) * row
        case .skipMark:
            // 标记行+时长行 ×2 + 分隔线。
            content += 4 * row + 12
        case .video:
            if model.playScale != nil, actions.onSelectPlayScale != nil {
                content += header + CGFloat(PlayScaleMode.allCases.count) * row
            }
            if model.playAspectRatio != nil, actions.onSelectPlayAspectRatio != nil {
                content += header + CGFloat(PlayAspectRatioMode.allCases.count) * row
            }
            if actions.onSelectVideoTrack != nil {
                content += header + CGFloat(max(model.videoTracks.count, 1)) * row
            }
            if let context, context.qualityOptions.count > 1,
               context.onSelectQuality != nil {
                content += header + CGFloat(context.qualityOptions.count) * row
            }
        }
        return content
    }

    private func popupTitle(_ popup: PlayerChromePopup) -> String {
        switch popup {
        case .rate: return "倍速"
        case .video: return "画面"
        case .audio: return "音轨"
        case .subtitle: return "字幕"
        case .quality: return "清晰度"
        case .skipMark: return "片头/片尾"
        }
    }

    @ViewBuilder
    private var audioPopupRows: some View {
        if model.audioTracks.isEmpty {
            Text("暂无可选音轨")
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.6))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
        } else if let onSelect = actions.onSelectAudioTrack {
            ForEach(model.audioTracks) { track in
                popupRow(title: track.name,
                         selected: track.id == model.selectedAudioTrackID) {
                    onSelect(track.id)
                }
            }
        }
    }

    @ViewBuilder
    private var subtitlePopupRows: some View {
        if let onSelect = actions.onSelectSubtitleTrack {
            popupRow(title: "关闭字幕",
                     selected: model.selectedSubtitleTrackID == nil) {
                onSelect(nil)
            }
            if model.subtitleTracks.isEmpty {
                Text("暂无可选字幕轨")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
            } else {
                ForEach(model.subtitleTracks) { track in
                    popupRow(title: track.name,
                             selected: track.id == model.selectedSubtitleTrackID) {
                        onSelect(track.id)
                    }
                }
            }
            Divider().overlay(Color.white.opacity(0.15))
            if let onImport = actions.onImportSubtitle {
                popupRow(title: "导入外挂字幕", selected: false) {
                    onImport(false)
                }
                popupRow(title: "导入第二字幕", selected: false) {
                    onImport(true)
                }
            }
            if let onSearch = actions.onSearchOnlineSubtitle {
                popupRow(title: "在线搜索字幕", selected: false) {
                    onSearch()
                }
            }
            // 五项数值改 − 值 ＋ 步进（与片头/片尾
            // 同形态），不关窗、实时生效、AppStorage
            // 持久化不变；到界钳住不再循环回绕。
            subtitleStepperRow(
                label: "字号",
                valueText: "\(Int(subtitleSize.rounded()))",
                canDecrease: subtitleSize > 14,
                canIncrease: subtitleSize < 24,
                decrease: {
                    subtitleSize = max(14, subtitleSize - 1)
                },
                increase: {
                    subtitleSize = min(24, subtitleSize + 1)
                })
            subtitleStepperRow(
                label: "位置",
                valueText: "\(Int(subtitleBottom.rounded()))",
                canDecrease: subtitleBottom > 48,
                canIncrease: subtitleBottom < 140,
                decrease: {
                    subtitleBottom = max(48, subtitleBottom - 2)
                },
                increase: {
                    subtitleBottom = min(140, subtitleBottom + 2)
                })
            subtitleStepperRow(
                label: "背景",
                valueText: "\(Int((subtitleBG * 100).rounded()))%",
                canDecrease: subtitleBG > 0,
                canIncrease: subtitleBG < 0.7,
                decrease: {
                    subtitleBG = max(0, subtitleBG - 0.1)
                },
                increase: {
                    subtitleBG = min(0.7, subtitleBG + 0.1)
                })
            subtitleStepperRow(
                label: "主字幕偏移",
                valueText: String(format: "%+.1fs",
                                  subtitleMainDelay),
                canDecrease: subtitleMainDelay > -10,
                canIncrease: subtitleMainDelay < 10,
                decrease: {
                    subtitleMainDelay = max(-10,
                                            subtitleMainDelay - 0.5)
                },
                increase: {
                    subtitleMainDelay = min(10,
                                            subtitleMainDelay + 0.5)
                })
            subtitleStepperRow(
                label: "第二字幕延迟",
                valueText: String(format: "%+.1fs", subtitleDelay),
                canDecrease: subtitleDelay > -10,
                canIncrease: subtitleDelay < 10,
                decrease: {
                    subtitleDelay = max(-10, subtitleDelay - 0.5)
                },
                increase: {
                    subtitleDelay = min(10, subtitleDelay + 0.5)
                })
        }
    }

    /// 字幕数值行：标签 − 值 ＋，与片头/片尾时长行
    /// 同形态同钮；步进不关窗，重置自动隐藏计时。
    private func subtitleStepperRow(
        label: String, valueText: String,
        canDecrease: Bool, canIncrease: Bool,
        decrease: @escaping () -> Void,
        increase: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 15))
                .foregroundStyle(.white)
                .lineLimit(1)
            Spacer(minLength: 0)
            popupStepButton(
                icon: "minus", label: label + "减少",
                enabled: canDecrease) {
                decrease()
                actions.onInteract()
            }
            Text(valueText)
                .font(.system(size: 15, weight: .medium)
                    .monospacedDigit())
                .foregroundStyle(.white)
                .frame(minWidth: 56)
                .multilineTextAlignment(.center)
                .accessibilityLabel(label + valueText)
            popupStepButton(
                icon: "plus", label: label + "增加",
                enabled: canIncrease) {
                increase()
                actions.onInteract()
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private var qualityPopupRows: some View {
        if let context, let onSelect = context.onSelectQuality {
            ForEach(context.qualityOptions) { option in
                popupRow(title: option.name,
                         selected: option.id == context.selectedQualityID) {
                    onSelect(option.id)
                }
            }
        }
    }

    /// 片头/片尾弹窗（用户截图口径）：标记片头 /
    /// 片头时长 − 0s ＋ ×，分隔线，标记片尾 /
    /// 片尾时长 − 0s ＋ ×。标记与步进都不关窗，
    /// 标记后可直接 ±1s 微调，成功提示胶囊挂在
    /// 弹窗之上确认；× 单独清除该项（旧版整行
    /// 「清空片头/片尾」退役）。片尾值是距尾秒数，
    /// 与存储/自动切集口径一致。
    @ViewBuilder
    private var skipMarkPopupRows: some View {
        skipMarkSection(isIntro: true)
        Divider().overlay(Color.white.opacity(0.15))
            .padding(.vertical, 6)
        skipMarkSection(isIntro: false)
    }

    @ViewBuilder
    private func skipMarkSection(isIntro: Bool) -> some View {
        let seconds = isIntro ? skipIntroSeconds : skipOutroSeconds
        // 标记行：整行按钮按当前播放点标记。
        Button {
            markSkip(isIntro: isIntro)
        } label: {
            HStack(spacing: 8) {
                Text(isIntro ? "标记片头" : "标记片尾")
                    .font(.system(size: 15,
                                  weight: seconds > 0
                                      ? .semibold : .regular))
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                if seconds > 0 {
                    Text(Self.clockText(Double(seconds)))
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(AppTheme.primary)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                seconds > 0
                    ? Color.white.opacity(0.10) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10,
                                     style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isIntro ? "标记片头" : "标记片尾")
        // 时长行：− 值 ＋ ×，每点 ±1s，× 清除。
        HStack(spacing: 4) {
            Text(isIntro ? "片头时长" : "片尾时长")
                .font(.system(size: 15))
                .foregroundStyle(.white)
            Spacer(minLength: 0)
            popupStepButton(
                icon: "minus",
                label: (isIntro ? "片头" : "片尾") + "时长减少1秒",
                enabled: seconds > 0) {
                adjustSkip(isIntro: isIntro, delta: -1)
            }
            Text("\(seconds)s")
                .font(.system(size: 15, weight: .medium)
                    .monospacedDigit())
                .foregroundStyle(.white)
                .frame(minWidth: 48)
                .multilineTextAlignment(.center)
                .accessibilityLabel(
                    (isIntro ? "片头" : "片尾")
                        + "时长\(seconds)秒")
            popupStepButton(
                icon: "plus",
                label: (isIntro ? "片头" : "片尾") + "时长增加1秒",
                enabled: seconds < 300) {
                adjustSkip(isIntro: isIntro, delta: 1)
            }
            popupStepButton(
                icon: "xmark",
                label: "清除" + (isIntro ? "片头" : "片尾"),
                enabled: seconds > 0) {
                setSkip(isIntro: isIntro, seconds: 0,
                        showToast: false)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(minHeight: 44)
    }

    private func popupStepButton(
        icon: String, label: String, enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.3)
        .accessibilityLabel(label)
    }

    /// 按当前播放点标记：片头取已播秒数、片尾取距尾
    /// 秒数，均钳 0...300。片尾时长未知/已到尾不
    /// 标记、不提示（旧版静默关窗，用户无从知晓）。
    private func markSkip(isIntro: Bool) {
        if isIntro {
            setSkip(isIntro: true,
                    seconds: min(max(Int(model.currentTime), 0),
                                 300),
                    showToast: true)
        } else if model.duration > model.currentTime {
            setSkip(isIntro: false,
                    seconds: min(
                        max(Int(model.duration
                                - model.currentTime), 0),
                        300),
                    showToast: true)
        } else {
            actions.onInteract()
        }
    }

    private func adjustSkip(isIntro: Bool, delta: Int) {
        let current = isIntro ? skipIntroSeconds
            : skipOutroSeconds
        let next = min(max(current + delta, 0), 300)
        // 步进到 0 等同清除，不弹「已设为 00:00」。
        setSkip(isIntro: isIntro, seconds: next,
                showToast: next > 0)
    }

    private func setSkip(isIntro: Bool, seconds: Int,
                         showToast: Bool) {
        if isIntro {
            skipIntroSeconds = seconds
        } else {
            skipOutroSeconds = seconds
        }
        actions.onInteract()
        guard showToast else { return }
        skipMarkToastText = (isIntro ? "片头已设为 " : "片尾已设为 ")
            + Self.clockText(Double(seconds))
        skipMarkToastGeneration += 1
    }

    private static func clockText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d",
                      total / 60, total % 60)
    }

    @ViewBuilder
    private var ratePopupRows: some View {
        ForEach(model.rates, id: \.self) { rate in
            popupRow(title: Self.rateLabel(rate), selected: rate == model.rate) {
                actions.onSelectRate(rate)
            }
        }
    }

    @ViewBuilder
    private var videoPopupRows: some View {
        if let playScale = model.playScale,
           let onSelectPlayScale = actions.onSelectPlayScale {
            popupSectionHeader("画面适配方式")
            ForEach(PlayScaleMode.allCases, id: \.rawValue) { mode in
                popupRow(title: mode.title, selected: mode == playScale) {
                    onSelectPlayScale(mode)
                }
            }
        }
        if let playAspectRatio = model.playAspectRatio,
           let onSelectPlayAspectRatio = actions.onSelectPlayAspectRatio {
            popupSectionHeader("画面比例")
            ForEach(PlayAspectRatioMode.allCases, id: \.rawValue) { mode in
                popupRow(title: mode.title, selected: mode == playAspectRatio) {
                    onSelectPlayAspectRatio(mode)
                }
            }
        }
        if let onSelect = actions.onSelectVideoTrack {
            popupSectionHeader("视频轨")
            if model.videoTracks.isEmpty {
                Text("暂无可选视频轨")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
            } else {
                ForEach(model.videoTracks) { track in
                    popupRow(title: track.name,
                             selected: track.id == model.selectedVideoTrackID) {
                        onSelect(track.id)
                    }
                }
            }
        }
        if let context, context.qualityOptions.count > 1,
           let onSelectQuality = context.onSelectQuality {
            popupSectionHeader("清晰度")
            ForEach(context.qualityOptions) { option in
                popupRow(title: option.name,
                         selected: option.id == context.selectedQualityID) {
                    onSelectQuality(option.id)
                }
            }
        }
    }

    private func popupSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.6))
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }

    /// 选项整行按钮：全宽 44 高命中区，点按先关弹窗再执行
    /// 选择并重置自动隐藏计时，一遍选中。
    private func popupRow(title: String, selected: Bool,
                          action: @escaping () -> Void) -> some View {
        Button {
            activePopup = nil
            actions.onInteract()
            action()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(AppTheme.primary)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                selected ? Color.white.opacity(0.10) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: 侧边按钮（左旋转 / 右锁，对齐 Android PlayerSideButtons）

    // 侧钮拆左右 overlay 各占钮本身尺寸：旧版 HStack+Spacer
    // +全高 frame 横贯整屏中带，空白命中被吞（同顶/底栏
    // 全屏 frame 问题，2026-12-19 iPad 点空白不隐藏）。
    @ViewBuilder
    private func rotateSideButton(width: CGFloat, insets: EdgeInsets) -> some View {
        // iPad 隐藏旋转钮：保留分屏时多任务模式忽略方向
        // 掩码，钮点了也不转；横竖屏随重力感应即可
        // （用户 2026-12-21）。手机保留手动旋转。
        if isFullScreen, let onRotate = actions.onRotate,
           !isPadDevice,
           state.showControls, !state.locked {
            let edge: CGFloat = width >= 600 ? 48 : 16
            sideButton(icon: "rectangle.portrait.rotate", label: "旋转屏幕") {
                actions.onInteract()
                onRotate()
            }
            .padding(.leading, edge + insets.leading)
        }
    }

    private var isPadDevice: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }

    @ViewBuilder
    private func lockSideButton(width: CGFloat, insets: EdgeInsets) -> some View {
        if isFullScreen {
            let edge: CGFloat = width >= 600 ? 48 : 16
            Group {
                if state.locked {
                    if state.lockButtonVisible {
                        sideButton(icon: "lock.fill", label: "解锁") {
                            state.unlock()
                        }
                    }
                } else if state.showControls {
                    sideButton(icon: "lock.open.fill", label: "锁定") {
                        state.lock()
                    }
                }
            }
            .padding(.trailing, edge + insets.trailing)
        }
    }

    private func sideButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(Color.black.opacity(0.35), in: Circle())
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: OSD / 缓冲 / 错误

    @ViewBuilder
    private func osdLayer(topInset: CGFloat) -> some View {
        ZStack {
            // 暂停常驻播放圆钮（用户 2026-12-15）：双击
            // 暂停后不消失，点圆钮续播；续播后淡出。
            // 锁定/报错时不抢画面（解锁/重试走各自入口），
            // 圆钮外区域不吞点，单击显隐/双击手势照常。
            if state.centerPlayButtonVisible, !model.isPlaying,
               !state.locked, model.errorMessage == nil {
                Button {
                    actions.onTogglePlayPause()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: 2)
                        .frame(width: 76, height: 76)
                        .glassCircle(interactive: true, clear: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放")
                .transition(.opacity)
            }
            // 双击续播闪现：系统液态玻璃圆钮居中
            // （用户 2026-12-14），1 秒后按原逻辑淡出。
            if state.osdText == nil,
               let icon = state.osdIcon,
               icon == "play.fill" || icon == "pause.fill" {
                Image(systemName: icon)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 76, height: 76)
                    .glassCircle(interactive: false, clear: true)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            } else if state.osdIcon != nil || state.osdText != nil {
                VStack {
                    HStack(spacing: 10) {
                        if let icon = state.osdIcon {
                            Image(systemName: icon)
                                .font(.system(size: 20, weight: .semibold))
                        }
                        if let text = state.osdText {
                            Text(text)
                                .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .padding(.top, isFullScreen ? 64 + topInset : 12)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        // 不设全屏 frame：中心圆钮靠父 ZStack 居中，
        // 空白命中穿透到下层手势层。
    }

    @ViewBuilder
    private var bufferingLayer: some View {
        if showBufferingPetal, model.isPreparing,
           !petalGate.resolveActive,
           model.errorMessage == nil {
            VStack(spacing: 14) {
                YimiPetalLoadingView(size: 48)
                if let text = model.bufferingText, !text.isEmpty {
                    Text(text)
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white)
                }
            }
            .allowsHitTesting(false)
        }
        Color.clear
            .frame(width: 0, height: 0)
            // id 含互斥门：解析结束门放行时任务重启，缓冲
            // 花瓣重走 1.2 秒宽限，不与解析花瓣交接闪现。
            .task(id: "\(model.isPreparing)-\(petalGate.resolveActive)") {
                if model.isPreparing, !petalGate.resolveActive {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled, model.isPreparing,
                          !petalGate.resolveActive
                    else { return }
                    showBufferingPetal = true
                    AppDiagnosticStore.shared.appendPreloadNote(
                        "缓冲花瓣显示（宽限1.2s已过）")
                } else {
                    showBufferingPetal = false
                }
            }
    }

    /// 播放失败简化层（用户 2026-12-19）：只显三角
    /// 叹号、播放失败、重试、关闭。错误详情不再上屏
    /// （诊断入口在设置/我的「诊断导出」），换线路/
    /// 切换内核/复制分享诊断按钮一并去掉。
    private var errorLayer: some View {
        PlaybackFailureView(
            detail: delayedErrorMessage,
            onRetry: actions.onRetry.map { retry in
                { actions.onInteract(); retry() }
            },
            onClose: context?.onClose.map { close in
                { actions.onInteract(); close() }
            })
    }
}

// MARK: - 下一集环境值（避免 context 与既有 onPlayNext 参数重复）

struct PlayerChromeNextEpisode {
    var canPlayNext: Bool
    var action: () -> Void
}

private struct PlayerChromeNextEpisodeKey: EnvironmentKey {
    static let defaultValue: PlayerChromeNextEpisode? = nil
}

extension EnvironmentValues {
    var playerChromeNextEpisode: PlayerChromeNextEpisode? {
        get { self[PlayerChromeNextEpisodeKey.self] }
        set { self[PlayerChromeNextEpisodeKey.self] = newValue }
    }
}

// MARK: - 自定义进度条

/// 进度条档位判定（真统一）：有缓存区间只两档
/// （已播/缓存），无缓存才画引擎缓冲档。
enum SeekBarTierMath {
    static func showsBufferedTier(cachedCount: Int) -> Bool {
        cachedCount == 0
    }
}

/// Rex 玻璃进度条：7pt 半透明玻璃轨道（trueGlass clear，
/// iOS 26 Liquid Glass/低版本材质兜底）+ 已播/缓存两档
/// + 片头片尾标记；拇指半径 6→9 与拖动手势不变。
struct PlayerSeekBar: View {
    var currentTime: Double
    var duration: Double
    var bufferedSeconds: Double?
    /// 连续已缓存区间（0...1，从播放点起整条连起画，
    /// 散段不画；2G/5GB 约 40% 长）。
    var cachedFractions: [ClosedRange<Double>] = []
    /// 片头结束/片尾开始小标记位置（0...1，对齐 Rex）；
    /// 空不画，不吃触摸不挡拖动。
    var skipMarkFractions: [Double] = []
    /// 拖动预览画面；nil 只显时间气泡。
    var previewImage: PlatformImage? = nil
    /// 拖动预览开关：关时连预览小窗一起不显。
    var previewEnabled: Bool = true
    var onScrubbing: (Double?) -> Void
    var onCommit: (Double) -> Void

    @State private var dragging = false
    @State private var dragSeconds: Double = 0
    /// 手势是否仍在触摸中：SwiftUI DragGesture 被系统
    /// 取消（控制栏自动隐藏关命中、第二指、弹窗抢占）
    /// 时不走 onEnded，只靠 dragging 会把拖动秒数冻结
    /// 在进度条和时间数字上（画面继续播，2026-12-21
    /// 卡 35 分钟）。GestureState 取消时自动复位，
    /// 用它识别取消并清状态。
    @GestureState private var gestureTouching = false

    private var displaySeconds: Double { dragging ? dragSeconds : currentTime }
    private var progress: CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(min(max(displaySeconds / duration, 0), 1))
    }
    private var bufferedProgress: CGFloat {
        guard duration > 0, let bufferedSeconds else { return 0 }
        return CGFloat(min(max(bufferedSeconds / duration, 0), 1))
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let thumbRadius: CGFloat = dragging ? 9 : 6
            ZStack(alignment: .leading) {
                // 玻璃轨道本体：半透明折射面 + 高光描边，
                // 画面透过轨道可见（Rex 同款）。
                Color.clear
                    .frame(height: 7)
                    .trueGlass(in: Capsule(),
                               tint: Color.white.opacity(0.22),
                               clear: true)
                    .allowsHitTesting(false)
                // 真统一两档（Rex 模型）：有落盘缓存区间时
                // 只画缓存档，引擎缓冲是同一批缓存内容
                // 的内存段，不再单独画第三档；无缓存路径
                // （直播/系统内核/开关关）保留缓冲档。
                if bufferedProgress > 0,
                   SeekBarTierMath.showsBufferedTier(
                       cachedCount: cachedFractions.count) {
                    Capsule()
                        .fill(Color.white.opacity(0.45))
                        .frame(width: width * bufferedProgress, height: 7)
                }
                // 连续缓存区间（与 AE 缓冲同色并集）：整条
                // 连起画，拖到已缓存段秒播。
                ForEach(Array(cachedFractions.enumerated()),
                        id: \.offset) { _, range in
                    Capsule()
                        .fill(Color.white.opacity(0.45))
                        .frame(width: max(
                            width * CGFloat(range.upperBound
                                            - range.lowerBound), 2),
                               height: 7)
                        .offset(x: width * CGFloat(range.lowerBound))
                }
                if progress > 0 {
                    // 已播档：玻璃内亮芯，上亮下透渐变。
                    Capsule()
                        .fill(LinearGradient(
                            colors: [Color.white.opacity(0.98),
                                     Color.white.opacity(0.82)],
                            startPoint: .top, endPoint: .bottom))
                        .frame(width: max(width * progress, 7), height: 7)
                }
                // 片头/片尾标记与 7pt 轨道齐平，上下不冒头
                // （用户 2026-12-19）。
                ForEach(Array(skipMarkFractions.enumerated()),
                        id: \.offset) { _, fraction in
                    Capsule()
                        .fill(Color.white.opacity(0.95))
                        .frame(width: 2.5, height: 7)
                        .shadow(color: .black.opacity(0.45),
                                radius: 1)
                        .offset(x: min(max(
                            width * CGFloat(fraction) - 1.25, 0),
                            max(width - 2.5, 0)))
                        .allowsHitTesting(false)
                }
                Circle()
                    .fill(Color.white)
                    .frame(width: thumbRadius * 2, height: thumbRadius * 2)
                    .overlay(Circle().stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.9),
                                     Color.white.opacity(0.25)],
                            startPoint: .top, endPoint: .bottom),
                        lineWidth: 1))
                    .shadow(color: .black.opacity(0.30),
                            radius: 3, y: 1)
                    .offset(x: width * progress - thumbRadius)
                if dragging, previewEnabled {
                    // 开关开时预览窗口恒显（时间恒在，有图显图
                    // 无图占位），不因取帧未命中连窗口一起消失；
                    // 开关关时小窗不渲染。
                    SeekPreviewThumbnailView(
                        image: previewImage, seconds: dragSeconds)
                        .offset(x: bubbleOffset(width: width, bubbleWidth: 160),
                                y: -112)
                        .fixedSize()
                        .zIndex(10)
                }
            }
            .frame(height: 44)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($gestureTouching) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        guard duration > 0 else { return }
                        dragging = true
                        dragSeconds = min(max(Double(value.location.x / width) * duration, 0), duration)
                        onScrubbing(dragSeconds)
                    }
                    .onEnded { _ in
                        guard duration > 0, dragging else { return }
                        dragging = false
                        onScrubbing(nil)
                        onCommit(dragSeconds)
                    }
            )
            .opacity(duration > 0 ? 1 : 0.5)
        }
        .frame(height: 44)
        .onChange(of: gestureTouching) { _, touching in
            guard !touching, dragging else { return }
            // 延后一拍：正常松手 onEnded 先清 dragging，
            // 这里复查仍 dragging 才是手势被取消，只清
            // 预览不落地 seek，进度回到真实播放时钟。
            Task { @MainActor in
                guard dragging, !gestureTouching else { return }
                dragging = false
                onScrubbing(nil)
            }
        }
        .onDisappear {
            // 视图被摘掉（切集/错误层/退出）时手势不会
            // 再回调，拖动预览必须在这里释放。
            guard dragging else { return }
            dragging = false
            onScrubbing(nil)
        }
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(displaySeconds.durationString) / \(duration.durationString)")
    }

    private func bubbleOffset(width: CGFloat, bubbleWidth: CGFloat) -> CGFloat {
        let center = width * progress
        return min(max(center - bubbleWidth / 2, 0),
                   max(width - bubbleWidth, 0))
    }
}

// MARK: - 右上电量 + 时间（对齐 YMBox PlayerTopBar）

/// 电量百分比% + 电池图标（六档：≤16/≤33/≤50/≤66/≤83/>83，
/// 充电叠闪电）+ 系统时间 HH:mm，13 medium 白字，每秒刷新；
/// 电量未知时不显百分比/图标（macOS 只显时间）。
struct PlayerBatteryTimeView: View {
    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { timeline in
            HStack(spacing: 4) {
                #if os(iOS)
                if let percent = batteryPercent {
                    Text("\(percent)%")
                    batteryIcon(percent: percent)
                        .padding(.trailing, 6)
                }
                #endif
                Text(timeText(timeline.date))
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
        }
        .onAppear {
            #if os(iOS)
            UIDevice.current.isBatteryMonitoringEnabled = true
            #endif
        }
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    #if os(iOS)
    private var batteryPercent: Int? {
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return nil }
        return min(max(Int((level * 100).rounded()), 0), 100)
    }

    private var isCharging: Bool {
        UIDevice.current.batteryState == .charging
            || UIDevice.current.batteryState == .full
    }

    @ViewBuilder
    private func batteryIcon(percent: Int) -> some View {
        // 六档填充量（对齐 Android ic_battery_1...6）。
        let tier: Double = switch percent {
        case ...16: 1.0 / 6
        case ...33: 2.0 / 6
        case ...50: 3.0 / 6
        case ...66: 4.0 / 6
        case ...83: 5.0 / 6
        default: 1.0
        }
        ZStack {
            Image(systemName: "battery.100percent", variableValue: tier)
                .font(.system(size: 16))
            if isCharging {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 8, weight: .bold))
            }
        }
    }
    #endif
}

// MARK: - AirPlay 投屏按钮

#if os(iOS)
/// 系统 AirPlay 路由选择器（投屏），走系统路由。
struct PlayerRoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = UIColor(AppTheme.primary)
        view.prioritizesVideoDevices = true
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
#endif
