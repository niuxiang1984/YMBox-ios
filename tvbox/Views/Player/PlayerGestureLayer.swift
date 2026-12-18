#if os(iOS)
import SwiftUI
import UIKit

// MARK: - Gesture Mode Enum

/// 手势模式枚举 - 表示当前激活的手势类型
enum PlayerGestureMode: Equatable {
    case none
    case seeking(offset: Double)
    case adjustingBrightness(delta: CGFloat)
    case adjustingVolume(delta: CGFloat)
}

/// 双击区域：左/右快退快进，中间暂停/播放。
enum PlayerDoubleTapZone {
    case left, center, right
}

// MARK: - PlayerGestureLayer

/// 播放器手势交互层（对齐 Android player/gesture/VideoGestureHandler）：
/// - 单击显隐控制栏（等双击窗口 300ms 后确认，与 Android doubleTapTimeoutMs 一致）
/// - 双击左/右区快退/快进、中间暂停；长按 500ms 起长按倍速（默认 3x，最高 4 倍），松开恢复
/// - 横滑进度预览（松开落地）；左半竖滑真写 UIScreen.brightness，
///   右半竖滑真改系统音量（MPVolumeView 滑杆，见 PlayerSystemVolume）
/// - 捏合缩放 1~3；锁定态只响应单击（闪现解锁钮）
///
/// 挂载方式（2026-12-18 iPad 手势全灭修复）：不再作独立
/// overlay 层压在控制栏之下——控制栏可见时其覆盖层
/// （GeometryReader/VStack 全屏容器）在 iPad 上拦截命中，
/// 单击隐藏/双击/滑动全无反应，隐藏时关命中又能呼出。
/// 改 ViewModifier 以 simultaneousGesture 挂播放器根容器：
/// 无论命中落在哪个子层手势都识别，按钮区靠
/// isInChromeZone 守卫让给按钮，中间播放圆钮靠
/// centerPlayButtonVisible 守卫让给圆钮。
/// 单击/双击也必须 simultaneous（2026-12-18 回归修复）：
/// 祖先 .gesture 独占识别会取消子层 Button 按压，守卫只挡
/// 回调挡不住手势消费，表现为手机控制栏很多按钮点不了；
/// simultaneous 与按钮并行识别，按钮照常触发，空白区
/// 点按仍由本层处理，按钮区回调被守卫吞掉不误切控制栏。
struct PlayerGestureLayer: ViewModifier {
    // MARK: - Callbacks
    /// 横滑预览目标秒数；nil 表示预览结束。
    var onSeekPreview: (Double?) -> Void = { _ in }
    /// 横滑松开落地（目标秒数）。
    let onSeekCommit: (Double) -> Void
    let onDoubleTap: (PlayerDoubleTapZone) -> Void
    let onToggleControls: () -> Void
    let onZoomChanged: (CGFloat) -> Void
    var onLongPressStart: () -> Void = {}
    var onLongPressEnd: () -> Void = {}
    var isLocked: Bool = false
    /// 横滑拖动预览画面；nil 只显时间指示。
    var seekPreviewImage: PlatformImage? = nil
    /// 拖动预览开关：关时连预览小窗一起不显，只留
    /// 快进/快退图标与时间指示。
    var seekPreviewEnabled: Bool = true
    /// 控制栏可见时手势层避开顶/底/侧按钮区：simultaneous 手势
    /// 在按钮上方也会抢（点图标同时触发单击显隐/拖动取消按钮），
    /// 表现为图标要点好几次。控制栏隐藏时全屏可点唤出。
    var controlsVisible: Bool = false
    /// 倍速/画面弹窗打开期间整层停用：弹窗选项伸进手势区，
    /// 单击手势识别会抢点（回调守卫 chrome 区没用，选项在
    /// 区外，单击直接切掉控制栏、弹窗随之关闭），表现为
    /// 选项要点多次。scrim 盖在上层也挡不住 SwiftUI 手势
    /// 图里下层手势的竞争，必须显式停用。
    var popupPresented: Bool = false
    var isFullScreen: Bool = false
    /// 整层开关（音频模式/不可交互时关）：关时手势全停用、
    /// 指示器不显。修饰器常驻挂载，靠此开关而非条件挂载，
    /// 避免切音频模式重建手势状态。
    var enabled: Bool = true
    /// 暂停常驻中间播放圆钮可见：圆钮区点按让给圆钮，
    /// 根容器 simultaneous 手势不抢（旧 overlay 层级下
    /// 圆钮在手势层之上天然消费点按，改挂根容器后
    /// 必须显式守卫，否则点圆钮续播同时切控制栏）。
    var centerPlayButtonVisible: Bool = false
    /// 锁定态解锁钮可见：侧边解锁钮区点按让给解锁钮，
    /// 不同时触发单击闪现（锁定态 controlsVisible=false，
    /// chrome 区守卫原本不生效）。
    var lockButtonVisible: Bool = false
    /// 报错层可见：重试/换线路/复制诊断等按钮在画面中央
    /// chrome 区外，整层停用同弹窗口径，按钮与诊断滚动
    /// 不被手势抢。
    var errorPresented: Bool = false

    // MARK: - Properties
    let currentTime: Double
    let duration: Double

    /// 禁用手势控制（偏好设置）：开启后亮度/音量竖滑失效，横滑进度保留。
    @AppStorage(HawkConfig.PREF_DISABLE_GESTURES) private var disableGestures = false
    /// 双击两侧快进快退（播放设置，默认开）：关则双击任意
    /// 位置都按中间区暂停/播放。
    @AppStorage(HawkConfig.PLAY_DOUBLE_TAP_SEEK) private var doubleTapSeek = true

    // MARK: - State
    @State private var gestureMode: PlayerGestureMode = .none
    @State private var zoomScale: CGFloat = 1.0
    @State private var dragStartX: CGFloat = 0
    @State private var dragStartTime: Double = 0
    @State private var startBrightness: CGFloat = 0.5
    @State private var startVolume: CGFloat = 0.5
    @State private var longPressing = false
    /// 音量指示值：outputVolume 异步更新，指示器用拖动目标值。
    @State private var volumeValue: CGFloat = 0.5
    @State private var dragMoved = false
    /// 根容器尺寸/安全区（background GeometryReader 量取，
    /// 手势回调里算 chrome 区与双击分区；首帧为零时
    /// 守卫按无 chrome 区处理，不误吞点按）。
    @State private var containerSize: CGSize = .zero
    @State private var containerInsets: EdgeInsets = EdgeInsets()

    /// 手势总开关：弹窗/报错层打开或整层停用时全停，
    /// 选项与报错按钮不被手势抢。
    private var gesturesActive: Bool {
        enabled && !popupPresented && !errorPresented
    }

    // MARK: - Pure Computation Functions（既有单测覆盖，勿改签名）

    /// 根据起始位置和滑动方向确定手势类型
    static func classifyGesture(
        startX: CGFloat,
        containerWidth: CGFloat,
        translation: CGSize,
        threshold: CGFloat = 10
    ) -> PlayerGestureMode {
        let absH = abs(translation.width)
        let absV = abs(translation.height)

        // 水平优先判定（快进快退）
        if absH > absV && absH > threshold {
            // 根据滑动距离动态调整快进幅度，短距离精细，长距离快速
            let normalizedOffset = translation.width / containerWidth
            let offset = Double(normalizedOffset) * 120.0 // 滑满屏幕 = 120秒
            return .seeking(offset: offset)
        }

        // 垂直判定：左半区域 = 亮度，右半区域 = 音量
        if absV > threshold {
            let isLeftHalf = startX < containerWidth / 2
            let delta = -translation.height / 300.0 // 向上为正
            if isLeftHalf {
                return .adjustingBrightness(delta: delta)
            } else {
                return .adjustingVolume(delta: delta)
            }
        }

        return .none
    }

    /// 计算快进快退目标时间（带边界钳制）
    static func computeSeekTarget(
        currentTime: Double,
        offset: Double,
        duration: Double
    ) -> Double {
        let target = currentTime + offset
        return max(0, min(target, duration))
    }

    /// 钳制调节值到 [0, 1] 范围
    static func clampAdjustment(
        currentValue: CGFloat,
        delta: CGFloat
    ) -> CGFloat {
        return max(0.0, min(1.0, currentValue + delta))
    }

    /// 钳制缩放值到 [minZoom, maxZoom] 范围
    static func clampZoom(
        scale: CGFloat,
        minZoom: CGFloat = 1.0,
        maxZoom: CGFloat = 3.0
    ) -> CGFloat {
        return max(minZoom, min(maxZoom, scale))
    }

    // MARK: - Body

    func body(content: Content) -> some View {
        content
            // 单击/双击：simultaneousGesture 挂根容器，控制栏
            // 覆盖层拦截命中也不影响识别（祖先手势在识别链
            // 上），且不取消子层 Button 按压——.gesture 独占
            // 识别会吞按钮点击（守卫只挡回调），已证伪。
            // 按钮区另有 isInChromeZone 守卫吞回调不误切。
            // 弹窗/报错层/停用时全停。
            .simultaneousGesture(tapGestures,
                                 including: gesturesActive ? .all : .none)
            // 拖动（横滑进度/左亮度/右音量）控制栏显隐都可用：
            // minimumDistance 12，按钮点按无位移不识别、不吞点；
            // 起手在按钮区由 isInChromeZone 守卫让给按钮。
            .simultaneousGesture(dragGesture,
                                 including: gesturesActive ? .all : .none)
            // 长按串联 DragGesture(minimumDistance: 0) 落指即识别，
            // 会取消按钮按压，控制栏可见时仍停用。
            .simultaneousGesture(longPressGesture,
                                 including: gesturesActive && !controlsVisible ? .all : .none)
            .simultaneousGesture(pinchGesture,
                                 including: gesturesActive ? .all : .none)
            .overlay {
                if enabled {
                    gestureIndicatorOverlay
                }
            }
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear {
                            containerSize = geometry.size
                            containerInsets = geometry.safeAreaInsets
                        }
                        .onChange(of: geometry.size) { _, size in
                            containerSize = size
                            containerInsets = geometry.safeAreaInsets
                        }
                }
                .allowsHitTesting(false)
            }
            .onDisappear {
                // 按住倍速时切集/退页：手势层消失也要恢复倍速，
                // 不能把倍速带进下一集。
                if longPressing {
                    longPressing = false
                    onLongPressEnd()
                }
            }
    }

    /// 控制栏按钮区判定（顶栏/底栏/侧边旋转锁钮），区内手势让给按钮。
    /// 点按只避让真按钮/进度条行：旧版底避让横屏 156pt 把
    /// Logo/徽章行右侧空白也算按钮区，控制栏显示时点下半屏
    /// 空白不隐藏、只有点上半屏才隐藏（用户 2026-12-14 报告）。
    /// 拖动/长按保留宽避让，起手在底栏区不抢进度条与按钮。
    private func isInChromeZone(_ location: CGPoint,
                                forTap: Bool = false) -> Bool {
        // 中间播放圆钮（76pt）区：点按/拖动起手让给圆钮。
        if centerPlayButtonVisible, containerSize.width > 0,
           abs(location.x - containerSize.width / 2) < 48,
           abs(location.y - containerSize.height / 2) < 48 {
            return true
        }
        let size = containerSize
        guard size.width > 0, size.height > 0 else { return false }
        // 锁定态解锁钮（右边缘垂直居中）区让给解锁钮。
        if isLocked, lockButtonVisible, isFullScreen,
           location.x > size.width - 120,
           abs(location.y - size.height / 2) < 44 {
            return true
        }
        guard controlsVisible, !isLocked else { return false }
        if isFullScreen {
            let portrait = size.width < size.height
            // 顶/底栏已避安全区下移/上抬，避让区同步跟随，
            // 否则竖屏返回钮落在手势区内被抢点。
            let insets = containerInsets
            let topZone: CGFloat = portrait ? 72 : (forTap ? 64 : 84)
            if location.y < insets.top + topZone { return true }
            // 横屏点按底避让只含进度条行+按钮行（约 112pt），
            // Logo/徽章行空白可点隐藏；竖屏控件行数多，保持原值。
            let bottomZone: CGFloat = portrait ? 220 : (forTap ? 112 : 156)
            if location.y > size.height - insets.bottom - bottomZone { return true }
            // 侧边按钮：左右边缘、垂直居中。iPad 边距 48 +
            // 钮宽 52 = 100，旧值 88 盖不住钮外侧，点钮外侧
            // 会同时切控制栏；取 120 两端同口径。
            if (location.x < 120 || location.x > size.width - 120),
               abs(location.y - size.height / 2) < 44 { return true }
            return false
        }
        // 内联形态只有底栏。
        return location.y > size.height - 116
    }

    // MARK: - Tap Gestures

    private var tapGestures: some Gesture {
        let single = SpatialTapGesture(count: 1).onEnded { value in
            guard !isInChromeZone(value.location, forTap: true) else { return }
            onToggleControls()
        }
        let double = SpatialTapGesture(count: 2).onEnded { value in
            guard !isInChromeZone(value.location, forTap: true) else { return }
            guard !isLocked else {
                onToggleControls()
                return
            }
            HapticManager.shared.lightImpact()
            guard doubleTapSeek else {
                onDoubleTap(.center)
                return
            }
            let x = value.location.x
            let width = containerSize.width
            if x < width / 3 {
                onDoubleTap(.left)
            } else if x > width * 2 / 3 {
                onDoubleTap(.right)
            } else {
                onDoubleTap(.center)
            }
        }
        // 双击优先：exclusively(before:) 是前者优先、后者等前者
        // 失败才触发。旧写法 single 在前，单击落指即成功、双击
        // 永不触发，表现为双击不能暂停/快进（用户 2026-12-13
        // 报告）。双击在前则单击等双击窗口失败后才显隐控制栏
        // （Android tapPending + 300ms 窗口的等价行为）。
        return double.exclusively(before: single)
    }

    // MARK: - Long Press（长按倍速）

    /// 必须用 sequenced 串 DragGesture：LongPressGesture 单独的
    /// onChanged 在手指刚落下时就回调（pressing=true），并非满
    /// 0.5 秒才回调；旧写法单击即弹倍速，且快速松手时手势
    /// 失败、onEnded 永不回调，倍速永不恢复——倍速一路播到
    /// 片尾跳下一集（或播完停播）。串联后 .second 阶段才是
    /// 「已满 0.5 秒且手指仍按住」，松手走 onEnded 恢复倍速；
    /// 未满 0.5 秒松手手势失败，倍速从未启动，单击只显隐控制层。
    private var longPressGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.5)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onChanged { value in
                guard case .second(true, let drag?) = value,
                      !isInChromeZone(drag.startLocation),
                      !longPressing, !isLocked, !dragMoved, gestureMode == .none
                else { return }
                longPressing = true
                HapticManager.shared.lightImpact()
                onLongPressStart()
            }
            .onEnded { _ in
                guard longPressing else { return }
                longPressing = false
                onLongPressEnd()
            }
    }

    // MARK: - Drag Gesture

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !isLocked, !longPressing,
                      !isInChromeZone(value.startLocation) else { return }
                if !dragMoved {
                    dragMoved = true
                    dragStartX = value.startLocation.x
                    dragStartTime = currentTime
                    startBrightness = UIScreen.main.brightness
                    startVolume = CGFloat(PlayerSystemVolume.current)
                }
                // 边缘起手交给系统手势（Android edge IGNORE）。
                if dragStartX < 16 || dragStartX > containerSize.width - 16 {
                    return
                }
                let mode = Self.classifyGesture(
                    startX: dragStartX,
                    containerWidth: containerSize.width,
                    translation: value.translation
                )
                guard mode != .none else { return }
                if disableGestures {
                    switch mode {
                    case .adjustingBrightness, .adjustingVolume:
                        return
                    case .none, .seeking:
                        break
                    }
                }
                gestureMode = mode
                switch mode {
                case .seeking(let offset):
                    let target = Self.computeSeekTarget(
                        currentTime: dragStartTime, offset: offset, duration: max(duration, dragStartTime))
                    onSeekPreview(target)
                case .adjustingBrightness(let delta):
                    UIScreen.main.brightness = Self.clampAdjustment(
                        currentValue: startBrightness, delta: delta)
                case .adjustingVolume(let delta):
                    let target = Self.clampAdjustment(currentValue: startVolume, delta: delta)
                    volumeValue = target
                    PlayerSystemVolume.set(Float(target))
                case .none:
                    break
                }
            }
            .onEnded { _ in
                if case .seeking(let offset) = gestureMode {
                    let target = Self.computeSeekTarget(
                        currentTime: dragStartTime, offset: offset, duration: max(duration, dragStartTime))
                    onSeekPreview(nil)
                    onSeekCommit(target)
                }
                gestureMode = .none
                dragMoved = false
            }
    }

    // MARK: - Pinch Gesture

    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard !isLocked else { return }
                let newScale = Self.clampZoom(scale: value.magnification * zoomScale)
                onZoomChanged(newScale)
            }
            .onEnded { value in
                guard !isLocked else { return }
                zoomScale = Self.clampZoom(scale: value.magnification * zoomScale)
                onZoomChanged(zoomScale)
            }
    }

    // MARK: - Gesture Indicator Overlay

    @ViewBuilder
    private var gestureIndicatorOverlay: some View {
        if gestureMode != .none {
            VStack(spacing: 8) {
                if seekPreviewEnabled,
                   case .seeking(let offset) = gestureMode {
                    SeekPreviewThumbnailView(
                        image: seekPreviewImage,
                        seconds: Self.computeSeekTarget(
                            currentTime: dragStartTime, offset: offset,
                            duration: max(duration, dragStartTime)))
                }
                indicatorIcon
                indicatorText
                if case .adjustingBrightness = gestureMode {
                    adjustmentBar(value: UIScreen.main.brightness)
                }
                if case .adjustingVolume = gestureMode {
                    adjustmentBar(value: volumeValue)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            .allowsHitTesting(false)
        }
    }

    private func adjustmentBar(value: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.3)).frame(width: 120, height: 4)
            Capsule().fill(Color.white).frame(width: 120 * min(max(value, 0), 1), height: 4)
        }
    }

    @ViewBuilder
    private var indicatorIcon: some View {
        switch gestureMode {
        case .seeking(let offset):
            Image(systemName: offset >= 0 ? "forward.fill" : "backward.fill")
                .font(.title2)
                .foregroundColor(.white)
        case .adjustingBrightness:
            Image(systemName: "sun.max.fill")
                .font(.title2)
                .foregroundColor(AppTheme.primary)
        case .adjustingVolume:
            Image(systemName: volumeValue <= 0
                  ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.title2)
                .foregroundColor(.white)
        case .none:
            EmptyView()
        }
    }

    @ViewBuilder
    private var indicatorText: some View {
        switch gestureMode {
        case .seeking(let offset):
            let target = Self.computeSeekTarget(
                currentTime: dragStartTime, offset: offset, duration: max(duration, dragStartTime))
            Text("\(formatTime(target))  \(offset >= 0 ? "+" : "")\(Int(offset))s")
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundColor(.white)
        case .adjustingBrightness:
            Text("\(Int(UIScreen.main.brightness * 100))%")
                .font(.caption)
                .foregroundColor(.white)
        case .adjustingVolume:
            Text("\(Int(volumeValue * 100))%")
                .font(.caption)
                .foregroundColor(.white)
        case .none:
            EmptyView()
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        Int(max(0, seconds)).durationString
    }
}
#endif
