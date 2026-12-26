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
/// 挂载方式（2026-12-21 手势/按键再修）：UIKit 手势面
/// 在控制栏之下，控制栏按钮/进度条/侧钮/中间圆钮先
/// 命中，空白区穿透到手势面。旧版 SwiftUI 手势层
/// iPad 上呼出后单击不隐藏、双击不暂停（区守卫靠
/// @State 量取尺寸，旋转/分屏下 stale 把空白误判成
/// 按钮区）；手势面压到控制栏之上后，按钮区靠
/// hitTest 转发命中又吞掉 SwiftUI 按钮（转发到的
/// 不是按钮的命中链，手机按键全失效）。UIKit 识别器
/// （单击等双击失败/双击分区/拖动/长按/捏合）尺寸/
/// 安全区取手势面实际 bounds，不 stale；按钮区/
/// 弹窗/报错/停用时 hitTest 返回 nil 不吃命中，
/// 选项与报错按钮在上层先命中；选集抽屉/弹幕面板
/// 在更上层，天然挡住本层。
struct PlayerGestureLayer: View {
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
    /// 控制栏可见时手势面避开顶/底/侧按钮区：按钮在上层
    /// 先命中，区内空白点按也不切控制栏。控制栏隐藏时
    /// 全屏可点唤出。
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
    /// 暂停常驻中间播放圆钮可见：圆钮在上层先命中，
    /// 圆钮区空白也不切控制栏（显式守卫）。
    var centerPlayButtonVisible: Bool = false
    /// 锁定态解锁钮可见：侧边解锁钮区点按让给解锁钮，
    /// 不同时触发单击闪现（锁定态 controlsVisible=false，
    /// chrome 区守卫原本不生效）。
    var lockButtonVisible: Bool = false
    /// 报错层可见：重试/关闭按钮在画面中央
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

    // MARK: - State（指示器镜像，识别状态在 UIKit coordinator）
    @State private var gestureMode: PlayerGestureMode = .none
    @State private var dragStartTime: Double = 0
    @State private var longPressing = false
    /// 音量指示值：outputVolume 异步更新，指示器用拖动目标值。
    @State private var volumeValue: CGFloat = 0.5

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

    /// 拖动手势种类：一次触摸首次分类即锁定，整段
    /// 触摸只归一种。旧版每次 changed 重分类，横滑
    /// scrub 斜走/回程时竖直分量反超即翻成亮度/音量
    /// （预览卡在屏同时弹音量/亮度 HUD，2026-12-26
    /// 视频实锤），反之竖滑也会翻成 scrub。
    enum PlayerDragKind: Equatable {
        case seeking, brightness, volume
    }

    static func kind(of mode: PlayerGestureMode) -> PlayerDragKind? {
        switch mode {
        case .seeking: return .seeking
        case .adjustingBrightness: return .brightness
        case .adjustingVolume: return .volume
        case .none: return nil
        }
    }

    /// 锁定种类后只按该种类算量：位移回小/斜走不
    /// 换种类，scrub 预览不消失、亮度音量不串台。
    static func lockedMode(
        kind: PlayerDragKind,
        containerWidth: CGFloat,
        translation: CGSize
    ) -> PlayerGestureMode {
        switch kind {
        case .seeking:
            let offset = Double(translation.width / containerWidth) * 120.0
            return .seeking(offset: offset)
        case .brightness:
            return .adjustingBrightness(delta: -translation.height / 300.0)
        case .volume:
            return .adjustingVolume(delta: -translation.height / 300.0)
        }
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

    var body: some View {
        PlayerGestureSurfaceView(
            config: PlayerGestureSurfaceConfig(
                gesturesActive: gesturesActive,
                controlsVisible: controlsVisible,
                isLocked: isLocked,
                isFullScreen: isFullScreen,
                centerPlayButtonVisible: centerPlayButtonVisible,
                lockButtonVisible: lockButtonVisible,
                doubleTapSeek: doubleTapSeek,
                disableGestures: disableGestures,
                currentTime: currentTime,
                duration: duration),
            callbacks: PlayerGestureSurfaceCallbacks(
                onSeekPreview: onSeekPreview,
                onSeekCommit: onSeekCommit,
                onDoubleTap: onDoubleTap,
                onToggleControls: onToggleControls,
                onZoomChanged: onZoomChanged,
                onLongPressStart: onLongPressStart,
                onLongPressEnd: onLongPressEnd,
                onIndicatorChange: { mode, startTime, volume in
                    gestureMode = mode
                    dragStartTime = startTime
                    volumeValue = volume
                },
                onLongPressingChange: { pressing in
                    longPressing = pressing
                }))
            .overlay {
                if enabled {
                    gestureIndicatorOverlay
                }
            }
            .onDisappear {
                // 按住倍速时切集/退页：手势层消失也要恢复倍速，
                // 不能把倍速带进下一集。
                if longPressing {
                    longPressing = false
                    onLongPressEnd()
                }
            }
            // 停用（音频模式/弹窗/报错）时整层不吃命中：
            // hitTest 返回 nil 只挡 UIKit 面本身，iPad 上
            // SwiftUI overlay 容器仍可能吞掉下层按钮命中
            // （2026-12-21 iPad 音频返回钮失效）。指示器
            // 本就不吃命中，关整层无副作用。
            .allowsHitTesting(gesturesActive)
    }

    /// 控制栏按钮区判定（顶栏/底栏/侧边旋转锁钮），区内
    /// hitTest 穿透给按钮。点按只避让真按钮/进度条行：
    /// 旧版底避让横屏 156pt 把 Logo/徽章行右侧空白也算
    /// 按钮区，控制栏显示时点下半屏空白不隐藏、只有点
    /// 上半屏才隐藏（用户 2026-12-14 报告）。拖动/长按
    /// 保留宽避让，起手在底栏区不抢进度条与按钮。
    /// size/insets 取手势面实际 bounds/safeAreaInsets。
    static func isInChromeZone(
        location: CGPoint,
        size: CGSize,
        insets: EdgeInsets,
        controlsVisible: Bool,
        isLocked: Bool,
        isFullScreen: Bool,
        centerPlayButtonVisible: Bool,
        lockButtonVisible: Bool,
        forTap: Bool = false,
        showsRotateButton: Bool = true
    ) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        // 中间播放圆钮（76pt）区：点按/拖动起手让给圆钮。
        if centerPlayButtonVisible,
           abs(location.x - size.width / 2) < 48,
           abs(location.y - size.height / 2) < 48 {
            return true
        }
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
            let topZone: CGFloat = portrait ? 72 : (forTap ? 64 : 84)
            if location.y < insets.top + topZone { return true }
            // 横屏点按底避让只含进度条行+按钮行（约 112pt），
            // Logo/徽章行空白可点隐藏；竖屏控件行数多，保持原值。
            let bottomZone: CGFloat = portrait ? 220 : (forTap ? 112 : 156)
            if location.y > size.height - insets.bottom - bottomZone { return true }
            // 侧边按钮：左右边缘、垂直居中。边距 48 +
            // 钮宽 52 = 100，旧值 88 盖不住钮外侧，点钮外侧
            // 会同时切控制栏；取 120。iPad 旋转钮已隐藏，
            // 左侧不留死区（点按照常显隐控制栏），右侧
            // 锁钮区不变。
            let inRotateZone = showsRotateButton && location.x < 120
            if (inRotateZone || location.x > size.width - 120),
               abs(location.y - size.height / 2) < 44 { return true }
            return false
        }
        // 内联形态只有底栏。
        return location.y > size.height - 116
    }

    /// 双击分区：两侧快退/快进、中间暂停；关双击快进
    /// 设置时任意位置都按中间区。width 取实际 bounds。
    static func doubleTapZone(x: CGFloat, width: CGFloat,
                              doubleTapSeek: Bool) -> PlayerDoubleTapZone {
        guard doubleTapSeek, width > 0 else { return .center }
        if x < width / 3 { return .left }
        if x > width * 2 / 3 { return .right }
        return .center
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

// MARK: - UIKit 手势面

/// 手势面配置快照：SwiftUI 每次更新刷新，识别器回调
/// 读最新值（控制栏显隐/锁定/弹窗/当前时间）。
struct PlayerGestureSurfaceConfig {
    var gesturesActive: Bool
    var controlsVisible: Bool
    var isLocked: Bool
    var isFullScreen: Bool
    var centerPlayButtonVisible: Bool
    var lockButtonVisible: Bool
    var doubleTapSeek: Bool
    var disableGestures: Bool
    var currentTime: Double
    var duration: Double
}

struct PlayerGestureSurfaceCallbacks {
    var onSeekPreview: (Double?) -> Void
    var onSeekCommit: (Double) -> Void
    var onDoubleTap: (PlayerDoubleTapZone) -> Void
    var onToggleControls: () -> Void
    var onZoomChanged: (CGFloat) -> Void
    var onLongPressStart: () -> Void
    var onLongPressEnd: () -> Void
    var onIndicatorChange: (PlayerGestureMode, Double, CGFloat) -> Void
    var onLongPressingChange: (Bool) -> Void
}

/// 透明手势面：挂在控制栏之下，只吃穿透下来的空白区
/// 命中。控制栏按钮区/弹窗/报错/停用时 hitTest 返回
/// nil 不吃命中（按钮在上层已先命中，区内空白点按
/// 也不切控制栏）；空白区触摸归本层识别器（单击
/// 显隐/双击/拖动/长按/捏合）。
final class PlayerGestureHitView: UIView {
    var config: PlayerGestureSurfaceConfig?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard bounds.contains(point) else { return nil }
        if let config, config.gesturesActive {
            let insets = EdgeInsets(
                top: safeAreaInsets.top, leading: safeAreaInsets.left,
                bottom: safeAreaInsets.bottom, trailing: safeAreaInsets.right)
            let inChrome = PlayerGestureLayer.isInChromeZone(
                location: point, size: bounds.size, insets: insets,
                controlsVisible: config.controlsVisible,
                isLocked: config.isLocked,
                isFullScreen: config.isFullScreen,
                centerPlayButtonVisible: config.centerPlayButtonVisible,
                lockButtonVisible: config.lockButtonVisible,
                forTap: true,
                showsRotateButton: UIDevice.current.userInterfaceIdiom != .pad)
            if !inChrome { return self }
        }
        // 按钮区/弹窗/报错/停用：不吃命中。手势面在
        // 控制栏之下，按钮已在上层先命中；不要手动转发
        // 命中给下层兄弟视图——转发到的不是 SwiftUI
        // 按钮的命中链，按键会全失效（2026-12-21）。
        return nil
    }
}

struct PlayerGestureSurfaceView: UIViewRepresentable {
    let config: PlayerGestureSurfaceConfig
    let callbacks: PlayerGestureSurfaceCallbacks

    func makeCoordinator() -> Coordinator {
        Coordinator(config: config, callbacks: callbacks)
    }

    func makeUIView(context: Context) -> PlayerGestureHitView {
        let view = PlayerGestureHitView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.config = config
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ view: PlayerGestureHitView, context: Context) {
        view.config = config
        context.coordinator.config = config
        context.coordinator.callbacks = callbacks
    }

    static func dismantleUIView(_ view: PlayerGestureHitView,
                                coordinator: Coordinator) {
        coordinator.teardown()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var config: PlayerGestureSurfaceConfig
        var callbacks: PlayerGestureSurfaceCallbacks

        private var gestureMode: PlayerGestureMode = .none
        private var zoomScale: CGFloat = 1.0
        private var dragStartLocation: CGPoint = .zero
        private var dragStartTime: Double = 0
        private var startBrightness: CGFloat = 0.5
        private var startVolume: CGFloat = 0.5
        private var volumeValue: CGFloat = 0.5
        private var dragMoved = false
        private var dragLockedKind: PlayerGestureLayer.PlayerDragKind?
        private var longPressing = false
        private var pinching = false

        init(config: PlayerGestureSurfaceConfig,
             callbacks: PlayerGestureSurfaceCallbacks) {
            self.config = config
            self.callbacks = callbacks
        }

        func attach(to view: PlayerGestureHitView) {
            let single = UITapGestureRecognizer(
                target: self, action: #selector(handleSingleTap(_:)))
            single.numberOfTapsRequired = 1
            let double = UITapGestureRecognizer(
                target: self, action: #selector(handleDoubleTap(_:)))
            double.numberOfTapsRequired = 2
            // 单击等双击失败才显隐（Android 300ms 窗口等价）；
            // 双击中间暂停/两侧快进不被单击抢先切掉控制栏。
            single.require(toFail: double)
            let pan = UIPanGestureRecognizer(
                target: self, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            let longPress = UILongPressGestureRecognizer(
                target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.5
            let pinch = UIPinchGestureRecognizer(
                target: self, action: #selector(handlePinch(_:)))
            for recognizer in [single, double, pan, longPress, pinch] {
                recognizer.delegate = self
                recognizer.cancelsTouchesInView = true
                view.addGestureRecognizer(recognizer)
            }
        }

        func teardown() {
            if longPressing {
                longPressing = false
                callbacks.onLongPressEnd()
            }
            if case .seeking = gestureMode {
                callbacks.onSeekPreview(nil)
            }
            gestureMode = .none
            dragMoved = false
            dragLockedKind = nil
        }

        // 拖动/长按/捏合可同时识别（逻辑守卫互斥）；
        // 点按与它们互斥，移动/长按/捏合即取消点按。
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            let pair = [gestureRecognizer, other]
            let hasTap = pair.contains { $0 is UITapGestureRecognizer }
            return !hasTap
        }

        private func inChromeZone(_ location: CGPoint,
                                  in view: UIView,
                                  forTap: Bool) -> Bool {
            let insets = EdgeInsets(
                top: view.safeAreaInsets.top,
                leading: view.safeAreaInsets.left,
                bottom: view.safeAreaInsets.bottom,
                trailing: view.safeAreaInsets.right)
            return PlayerGestureLayer.isInChromeZone(
                location: location, size: view.bounds.size,
                insets: insets,
                controlsVisible: config.controlsVisible,
                isLocked: config.isLocked,
                isFullScreen: config.isFullScreen,
                centerPlayButtonVisible: config.centerPlayButtonVisible,
                lockButtonVisible: config.lockButtonVisible,
                forTap: forTap,
                showsRotateButton: UIDevice.current.userInterfaceIdiom != .pad)
        }

        private func publishIndicator() {
            callbacks.onIndicatorChange(gestureMode, dragStartTime, volumeValue)
        }

        @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            callbacks.onToggleControls()
        }

        @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let view = recognizer.view else { return }
            guard !config.isLocked else {
                callbacks.onToggleControls()
                return
            }
            HapticManager.shared.lightImpact()
            let x = recognizer.location(in: view).x
            callbacks.onDoubleTap(PlayerGestureLayer.doubleTapZone(
                x: x, width: view.bounds.width,
                doubleTapSeek: config.doubleTapSeek))
        }

        /// 长按倍速：满 0.5 秒且手指仍按住才启动，松开恢复；
        /// 控制栏可见时不启动（保持既有口径），拖动中不启动。
        @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard let view = recognizer.view,
                      !config.controlsVisible, !config.isLocked,
                      !longPressing, !dragMoved, gestureMode == .none,
                      !inChromeZone(recognizer.location(in: view),
                                    in: view, forTap: false)
                else { return }
                longPressing = true
                callbacks.onLongPressingChange(true)
                HapticManager.shared.lightImpact()
                callbacks.onLongPressStart()
            case .ended, .cancelled, .failed:
                guard longPressing else { return }
                longPressing = false
                callbacks.onLongPressingChange(false)
                callbacks.onLongPressEnd()
            default:
                break
            }
        }

        /// 拖动：横滑进度预览（松开落地）、左半竖滑亮度、
        /// 右半竖滑音量。位移满 12pt 才算拖动，点按不误触。
        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            switch recognizer.state {
            case .began:
                let translation = recognizer.translation(in: view)
                let location = recognizer.location(in: view)
                dragStartLocation = CGPoint(
                    x: location.x - translation.x,
                    y: location.y - translation.y)
                dragMoved = false
                dragLockedKind = nil
            case .changed:
                guard !config.isLocked, !longPressing, !pinching,
                      recognizer.numberOfTouches <= 1,
                      !inChromeZone(dragStartLocation, in: view,
                                    forTap: false) else { return }
                let translation = recognizer.translation(in: view)
                if !dragMoved {
                    guard hypot(translation.x, translation.y) >= 12
                    else { return }
                    dragMoved = true
                    dragStartTime = config.currentTime
                    startBrightness = UIScreen.main.brightness
                    startVolume = CGFloat(PlayerSystemVolume.current)
                }
                // 边缘起手交给系统手势（Android edge IGNORE）。
                if dragStartLocation.x < 16
                    || dragStartLocation.x > view.bounds.width - 16 {
                    return
                }
                let mode: PlayerGestureMode
                if let locked = dragLockedKind {
                    mode = PlayerGestureLayer.lockedMode(
                        kind: locked,
                        containerWidth: view.bounds.width,
                        translation: CGSize(width: translation.x,
                                            height: translation.y))
                } else {
                    let classified = PlayerGestureLayer.classifyGesture(
                        startX: dragStartLocation.x,
                        containerWidth: view.bounds.width,
                        translation: CGSize(width: translation.x,
                                            height: translation.y))
                    guard classified != .none else { return }
                    if config.disableGestures {
                        switch classified {
                        case .adjustingBrightness, .adjustingVolume:
                            // 禁用竖滑不锁定，横滑仍可接管。
                            return
                        case .none, .seeking:
                            break
                        }
                    }
                    dragLockedKind = PlayerGestureLayer.kind(of: classified)
                    mode = classified
                }
                gestureMode = mode
                switch mode {
                case .seeking(let offset):
                    let target = PlayerGestureLayer.computeSeekTarget(
                        currentTime: dragStartTime, offset: offset,
                        duration: max(config.duration, dragStartTime))
                    callbacks.onSeekPreview(target)
                case .adjustingBrightness(let delta):
                    UIScreen.main.brightness = PlayerGestureLayer.clampAdjustment(
                        currentValue: startBrightness, delta: delta)
                case .adjustingVolume(let delta):
                    let target = PlayerGestureLayer.clampAdjustment(
                        currentValue: startVolume, delta: delta)
                    volumeValue = target
                    PlayerSystemVolume.set(Float(target))
                case .none:
                    break
                }
                publishIndicator()
            case .ended, .cancelled, .failed:
                if case .seeking(let offset) = gestureMode {
                    let target = PlayerGestureLayer.computeSeekTarget(
                        currentTime: dragStartTime, offset: offset,
                        duration: max(config.duration, dragStartTime))
                    callbacks.onSeekPreview(nil)
                    if recognizer.state == .ended {
                        callbacks.onSeekCommit(target)
                    }
                }
                gestureMode = .none
                dragMoved = false
                dragLockedKind = nil
                publishIndicator()
            default:
                break
            }
        }

        @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            guard !config.isLocked else { return }
            switch recognizer.state {
            case .began, .changed:
                pinching = true
                callbacks.onZoomChanged(PlayerGestureLayer.clampZoom(
                    scale: recognizer.scale * zoomScale))
            case .ended, .cancelled, .failed:
                pinching = false
                zoomScale = PlayerGestureLayer.clampZoom(
                    scale: recognizer.scale * zoomScale)
                callbacks.onZoomChanged(zoomScale)
            default:
                break
            }
        }
    }
}

#endif
