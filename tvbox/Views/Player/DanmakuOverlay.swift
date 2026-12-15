import SwiftUI
import QuartzCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 弹幕渲染层：滚动弹幕按播放时间定位（暂停即冻结、拖动即跳位），
/// 顶部/底部弹幕居中停留。轨道贪心分配，溢出丢弃防糊屏。
/// 设置（透明度/字号/速度/行数/行距/间距/随机颜色/花式/图标）读 HawkConfig
/// 弹幕键，与设置页、播放器弹幕设置弹窗同键同步。
/// 速度口径对齐 Android：speed 为时长因子（超慢 2.4/慢 1.8/
/// 适中 1.5/快 1.0），值越大越慢；默认 1.5 时与旧版同速。
///
/// 性能架构（14463 条真机卡顿修复）：旧版 TimelineView 60fps 每帧
/// 重建全部可见弹幕的 SwiftUI 视图树（每条 ZStack+2×Canvas+Image+
/// Text+shadow），且每条挂 drawingGroup、elapsed 每帧变化使离屏
/// 栅格化缓存失效——等于每帧最多 60 次离屏渲染+路径重绘+文本排版，
/// 上轮 30→60fps 又把成本翻倍，故越改越卡。新版每条弹幕只在进场
/// 前预渲染一次为图片图层，位移/粒子/果冻描边全部由 Core
/// Animation 在 GPU 上驱动；容器图层本地时间恒等于播放时间
/// （speed=播放/暂停、timeOffset/beginTime 对齐），暂停冻结、seek
/// 跳位、动画相位都自动跟随。弹幕移动速度不随播放倍速：动画
/// 时长按倍速放大（本地时长=墙钟时长×倍速），墙钟 px/s 恒为
/// 弹窗速度设置的 speedPx，进场时刻仍按播放进度对齐；倍速
/// 变化时在播弹幕保位置重锚剩余行程。CPU 只在 0.2s 调度 tick 里做可见
/// 窗口的增删层，总条数不进逐帧路径。
struct DanmakuOverlay: View {
    let items: [DanmakuItem]
    /// 当前播放时间（秒）。
    let currentTime: Double
    let isPlaying: Bool
    /// 播放倍速：只用于进场对齐与时长换算，移动速度不随之变。
    var playbackRate: Double = 1

    @AppStorage(HawkConfig.DANMAKU_ALPHA) private var alpha = 1.0
    @AppStorage(HawkConfig.DANMAKU_SIZE) private var sizeScale = 0.8
    @AppStorage("player_danmaku_speed_value") private var speed = 1.0
    @AppStorage(HawkConfig.DANMAKU_MAX_LINE) private var maxLine = 3
    @AppStorage(HawkConfig.DANMAKU_RANDOM_COLOR) private var randomColor = false
    @AppStorage(HawkConfig.DANMAKU_FANCY) private var fancy = true
    @AppStorage(HawkConfig.DANMAKU_FANCY_RATIO) private var fancyRatio = 30.0
    @AppStorage(HawkConfig.DANMAKU_ICON) private var icon = true
    @AppStorage(HawkConfig.DANMAKU_LINE_SPACING) private var lineSpacing = 1.0
    @AppStorage(HawkConfig.DANMAKU_SPACING) private var spacing = 24.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            DanmakuRepresentable(
                items: items, currentTime: currentTime, isPlaying: isPlaying,
                playbackRate: playbackRate,
                config: DanmakuConfig(
                    width: geometry.size.width, height: geometry.size.height,
                    alpha: min(max(alpha, 0.1), 1), sizeScale: sizeScale,
                    speed: speed, maxLine: maxLine, randomColor: randomColor,
                    fancy: fancy, fancyRatio: fancyRatio, icon: icon,
                    lineSpacing: lineSpacing, spacing: spacing,
                    reduceMotion: reduceMotion))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .clipped()
    }
}

struct DanmakuConfig {
    var width: CGFloat
    var height: CGFloat
    var alpha: Double
    var sizeScale: Double
    var speed: Double
    var maxLine: Int
    var randomColor: Bool
    var fancy: Bool
    var fancyRatio: Double
    var icon: Bool
    var lineSpacing: Double
    /// 同轨前后间隔（pt）：前条尾部再走 spacing 才放下一条。
    var spacing: Double
    var reduceMotion: Bool

    var fontSize: CGFloat {
        min(24, max(13, height * 0.052)) *
            CGFloat(min(max(sizeScale, 0.6), 2.0)) / 0.8
    }
    /// 默认 1.5 与旧版 width/12*1.5 同速；因子越大越慢（Android 口径）。
    var speedPx: CGFloat {
        // 数字速度 0.5–3.0：1.0=适中，0.5 比超慢再慢一点，
        // 3.0=原最快 3 倍。
        let v = min(max(speed, 0.5), 3.0)
        let factor = v <= 1 ? 1.5 + (1 - v) * 2.2 : 1.5 / pow(v, 1.37)
        return max(width, 1) / 8 * CGFloat(1.5 / factor)
    }
    var lineCount: Int { min(max(maxLine, 1), 15) }
    /// 轨道高：字号×1.35×行距倍率（默认 1 与旧版一致）。
    var lineHeight: CGFloat {
        fontSize * 1.35 * CGFloat(min(max(lineSpacing, 0.8), 2.0))
    }
    /// 同轨间隔钳制 0...120pt（默认 24 与旧版固定值一致）。
    var laneSpacing: CGFloat {
        CGFloat(min(max(spacing, 0), 120))
    }

    /// 除透明度外任一变化都要重排轨道/重渲染（透明度只改图层 opacity）。
    func sameRender(as other: DanmakuConfig) -> Bool {
        width == other.width && height == other.height &&
            sizeScale == other.sizeScale && speed == other.speed &&
            maxLine == other.maxLine && randomColor == other.randomColor &&
            fancy == other.fancy && fancyRatio == other.fancyRatio &&
            icon == other.icon &&
            lineSpacing == other.lineSpacing && spacing == other.spacing &&
            reduceMotion == other.reduceMotion
    }
}

// MARK: - 平台宿主视图

#if os(iOS)
private struct DanmakuRepresentable: UIViewRepresentable {
    let items: [DanmakuItem]
    let currentTime: Double
    let isPlaying: Bool
    let playbackRate: Double
    let config: DanmakuConfig

    func makeUIView(context: Context) -> DanmakuHostView { DanmakuHostView() }

    func updateUIView(_ view: DanmakuHostView, context: Context) {
        let scale = view.traitCollection.displayScale > 0
            ? view.traitCollection.displayScale : UIScreen.main.scale
        view.engine.attach(to: view.layer)
        view.engine.update(items: items, currentTime: currentTime,
                           isPlaying: isPlaying, playbackRate: playbackRate,
                           config: config, scale: scale)
    }

    static func dismantleUIView(_ view: DanmakuHostView, coordinator: ()) {
        view.engine.stop()
    }
}

private final class DanmakuHostView: UIView {
    let engine = DanmakuEngine()

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.masksToBounds = true
        engine.attach(to: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
}
#else
private struct DanmakuRepresentable: NSViewRepresentable {
    let items: [DanmakuItem]
    let currentTime: Double
    let isPlaying: Bool
    let playbackRate: Double
    let config: DanmakuConfig

    func makeNSView(context: Context) -> DanmakuHostView { DanmakuHostView() }

    func updateNSView(_ view: DanmakuHostView, context: Context) {
        let scale = view.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2
        if let layer = view.layer { view.engine.attach(to: layer) }
        view.engine.update(items: items, currentTime: currentTime,
                           isPlaying: isPlaying, playbackRate: playbackRate,
                           config: config, scale: scale)
    }

    static func dismantleNSView(_ view: DanmakuHostView, coordinator: ()) {
        view.engine.stop()
    }
}

private final class DanmakuHostView: NSView {
    let engine = DanmakuEngine()

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        if let layer { engine.attach(to: layer) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
}
#endif

// MARK: - 图层引擎

/// 容器图层本地时间 = 播放时间；每条可见弹幕一个图层组
/// （静态图片层 + 图标层 + 动画装饰层），位移动画 beginTime=
/// item.time、时长=穿越时长，全部由 Core Animation 推进。
/// 调度 tick（0.2s，仅播放时）只处理可见窗口：提前 2.5s 预渲染
/// 进场、过期删层；轨道贪心按需增量推进，seek/切集/改设置时从
/// 当前窗口前重起一轮，不再全量测 14463 条。
final class DanmakuEngine {
    /// 最近活跃弹幕数（耗电诊断采样读，tick 诊断节流更新）。
    static var lastActiveCount = 0
    /// 同屏上限（对齐旧版 60；默认 3 行时实际远低于此）。
    private static let maxActive = 60
    /// 进场预渲染提前量（秒），把栅格化摊到进场前。
    private static let lookahead = 2.5
    private static let imageCacheLimit = 96

    private let container = CALayer()
    private weak var hostLayer: CALayer?
    private var timer: Timer?

    private var items: [DanmakuItem] = []
    private var fingerprint = ""
    private var config: DanmakuConfig?
    private var scale: CGFloat = 2
    private var playing = false
    private var playbackRate: Double = 1
    private var alpha: Float = 1
    private var diagnosedFingerprint = ""
    private var lastDiagnosticAt: Date?
    /// 最近一次 seek 重建结果（拼进渲染诊断行，不被
    /// 2 秒渲染快照冲掉）。
    private var lastSeekNote = "seek重建 未发生"

    // 轨道分配（增量游标 + 当前轮次起点）
    private var lanes: [Int: Int] = [:]
    private var layouts: [Int: DanmakuLayout] = [:]
    private var cursor = 0
    private var epochStart = Double.infinity
    private var processedUntil = -Double.infinity
    private var laneFreeAt: [Double] = []
    private var fixedFreeAt: [Double] = []
    private var epochValid = false

    /// 文字宽实测缓存（id → 宽+当时字号），跨设置变更按字号比缩放复用。
    private var widthCache: [Int: (width: CGFloat, fontSize: CGFloat)] = [:]
    private var imageCache: [Int: CGImage] = [:]
    private var imageOrder: [Int] = []
    private var dropped: Set<Int> = []

    private struct Active {
        let root: CALayer
        let base: CALayer
        let animated: [CALayer]
        let start: Double
        var end: Double
        let mode: Int
        let spanWidth: CGFloat
    }
    private var active: [Int: Active] = [:]
    private var lastTickNow: Double?
    private var lastResetAt: Date?
    private var pendingReset: DispatchWorkItem?
    /// 预渲染代次：重置/切集/改设置后旧代次完成结果直接丢弃。
    private var generation = 0
    private var pending: Set<Int> = []
    /// 栅格化移出主线程（并发 2）：旧版每 tick 在主线程同步渲染
    /// 最多 8 条（3x 位图+双遍文字+花式路径）且 update 每帧
    /// tick(force:) 使限量失效，渲染突发与视频合成抢主线程即
    /// 卡帧。后台渲染完成回主线程只做图层挂载，相位由
    /// beginTime=item.time 保证，迟到也落在正确位置。
    private let renderQueue = DispatchQueue(
        label: "danmaku.render", qos: .userInitiated, attributes: .concurrent)
    private let renderGate = DispatchSemaphore(value: 2)
    private var lastTickWall: Date?
    /// 暂停冻结的花式/阴影装饰层原 speed（恢复时还原）。
    private var frozenSpeeds: [ObjectIdentifier: Float] = [:]
    private var lastReported: (time: Double, wall: Date)?
    /// syncTime 检出的 seek 跳变（拖动落点）：update 据此强制
    /// 重建 epoch/活跃池，不靠 epoch 失效条件猜（小幅前跳
    /// 不触发失效、后跳撞已修剪轨道时旧版弹幕整段消失）。
    private var seekDetected = false
    private var heldTime: Double?
    private var sameTimeSince: Date?
    private var pruneIndex = 0

    func attach(to layer: CALayer) {
        hostLayer = layer
        if container.superlayer !== layer {
            container.removeFromSuperlayer()
            container.masksToBounds = true
            layer.addSublayer(container)
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pendingReset?.cancel()
        pendingReset = nil
        generation += 1
        pending.removeAll()
    }

    func update(items: [DanmakuItem], currentTime: Double, isPlaying: Bool,
                playbackRate: Double, config: DanmakuConfig, scale: CGFloat) {
        let oldRate = self.playbackRate
        self.playbackRate = max(playbackRate, 0.1)
        let rateChanged = abs(self.playbackRate - oldRate) > 0.01
        var reset = false
        var itemsChanged = false
        let fp = Self.fingerprint(of: items)
        if fp != fingerprint {
            itemsChanged = true
            fingerprint = fp
            self.items = items
            widthCache.removeAll()
            imageCache.removeAll()
            imageOrder.removeAll()
            reset = true
        }
        if let old = self.config {
            if !config.sameRender(as: old) || scale != self.scale {
                imageCache.removeAll()
                imageOrder.removeAll()
                reset = true
            }
        } else {
            reset = true
        }
        self.config = config
        self.scale = scale
        if Float(config.alpha) != alpha {
            alpha = Float(config.alpha)
            applyAlpha()
        }
        let frame = CGRect(x: 0, y: 0, width: config.width,
                           height: config.height)
        if container.frame != frame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            container.frame = frame
            CATransaction.commit()
        }
        let reanchored = syncTime(currentTime: currentTime,
                                  isPlaying: isPlaying)
        if seekDetected {
            seekDetected = false
            // seek 落点立即重建：旧活跃层/冻结记录/丢弃集全清，
            // epoch 从新窗口重起，tick 按新播放时间重排活跃
            // 弹幕；旧代次在途渲染在 attach 时丢弃并重调度。
            epochValid = false
            generation += 1
            pending.removeAll()
            dropped.removeAll()
            frozenSpeeds.removeAll()
            clearActive()
            noteSeekDiagnostic(target: currentTime)
        }
        if rateChanged, !reset {
            // 倍速变化（含暂停中改）：保位置重锚在播弹幕剩余
            // 行程，移动速度恒定不跳位；未进场的按新倍速换算。
            reanchorForRateChange(oldRate: oldRate)
        }
        if reset {
            // 旧配置的在途预渲染立即作废，不等合并重置落地。
            generation += 1
            pending.removeAll()
            // 旋转/拖滑杆会连续触发重建：150ms 内合并，单次改动仍即时，
            // 连续改动在停下后 ≤150ms 落地，避免逐帧重渲染可见弹幕。
            let now = Date()
            if itemsChanged || lastResetAt == nil ||
                now.timeIntervalSince(lastResetAt!) > 0.15 {
                performReset()
            } else if pendingReset == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingReset = nil
                    self.performReset()
                    self.tick(force: true)
                }
                pendingReset = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15,
                                              execute: work)
            }
        }
        // 暂停冻结全部装饰层（花式粒子/果冻描边/阴影感层）：
        // 容器 speed=0 理论上冻结子层，但倍速重锚 scaleTiming
        // 改过装饰层 beginTime/speed 后个别层仍继续走（用户
        // 2026-12-13 暂停后阴影层继续动）；逐层显式冻结，
        // 恢复播放按原 speed 还原相位。
        if isPlaying {
            resumeAnimatedLayers()
        }
        updateTimer()
        // 播放时钟可能逐帧发布（AE clock 阈值 0.01s）：update
        // 逐帧全量 tick 会扫描整个可见窗口并使每 tick 限量
        // 失效。调度只需 0.2s timer 节奏；暂停/seek/重置即时。
        let due = lastTickWall.map {
            Date().timeIntervalSince($0) >= 0.12
        } ?? true
        if reset || !isPlaying || reanchored || due {
            tick(force: true)
        }
        if !isPlaying {
            // 容器本身每帧显式钉死：syncTime 暂停分支只在
            // 漂移 >0.01 时 setLocalTime，倍速重锚/装饰层
            // 改过容器 timing 后暂停弹幕仍跑（用户
            // 2026-12-15）。speed=0 + timeOffset=播放时间
            // 无条件重申，子层逐层冻结兜底。
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            container.speed = 0
            container.timeOffset = currentTime
            container.beginTime = 0
            CATransaction.commit()
            freezeAnimatedLayers()
        }
    }

    private func freezeAnimatedLayers() {
        // 冻结容器下全部图层（root 位移/base 阴影/icon/花式
        // 粒子/果冻描边）：旧版只冻结 animated 装饰层，暂停
        // 后阴影残影仍走——base/root 不在 animated 名单里，
        // 倍速重锚改过其 beginTime/speed 后容器 speed=0
        // 压不住个别层。整树逐层 speed=0 才真冻结。
        container.sublayers?.forEach(freeze)
    }

    private func freeze(_ layer: CALayer) {
        let id = ObjectIdentifier(layer)
        // 已释放图层的冻结记录若残留，新图层复用同一
        // ObjectIdentifier 时旧版跳过冻结、resume 又按残留
        // 记录改 beginTime，新弹幕相位被推到屏外消失。
        // 图层 speed≠0 说明没真冻结，记录一律覆写。
        if frozenSpeeds[id] == nil || layer.speed != 0 {
            frozenSpeeds[id] = layer.speed
            layer.timeOffset = layer.convertTime(
                CACurrentMediaTime(), from: nil)
            layer.speed = 0
        }
        layer.sublayers?.forEach(freeze)
    }

    /// 图层移除时连带清冻结记录，防 ObjectIdentifier 复用串扰。
    private func purgeFrozen(_ layer: CALayer) {
        frozenSpeeds[ObjectIdentifier(layer)] = nil
        layer.sublayers?.forEach(purgeFrozen)
    }

    private func resumeAnimatedLayers() {
        guard !frozenSpeeds.isEmpty else { return }
        container.sublayers?.forEach(resume)
        frozenSpeeds.removeAll()
    }

    private func resume(_ layer: CALayer) {
        if let saved = frozenSpeeds[ObjectIdentifier(layer)], saved > 0 {
            let paused = layer.timeOffset
            // beginTime 须按父层本地时间反解：本地时间=
            // (父本地-beginTime)×speed。旧版改完 speed/timeOffset
            // 再 convertTime，seek 后父本地已跳到落点、paused
            // 还是旧相位，beginTime 被推偏整个 seek 距离，
            // 在播弹幕相位落回旧时间、视觉上整段消失。
            let parentLocal = layer.superlayer?
                .convertTime(CACurrentMediaTime(), from: nil)
                ?? CACurrentMediaTime()
            layer.speed = saved
            layer.timeOffset = 0
            layer.beginTime = parentLocal - paused / Double(saved)
        }
        layer.sublayers?.forEach(resume)
    }

    // MARK: 时间映射（容器本地时间 = 播放时间）

    private func localTime() -> Double {
        container.convertTime(CACurrentMediaTime(), from: nil)
    }

    /// 返回是否重锚。播放中区分 seek 与漂移：上报时间与
    /// 「上次上报+墙钟×倍速」差 >0.6s 才判 seek/卡顿跳变重锚；
    /// 纯漂移（时钟量化/稀疏发布）容忍到 1.5s 让容器自由跑，
    /// 旧版漂移 >0.35s 即回拉，稀疏时钟下会周期性倒跳卡帧。
    /// 上报时间长时间不变（缓冲卡顿）则冻结容器，恢复再续，
    /// 不让弹幕先跑远再被拽回。
    @discardableResult
    private func syncTime(currentTime: Double, isPlaying: Bool) -> Bool {
        let wall = Date()
        defer { lastReported = (currentTime, wall) }
        if isPlaying != playing {
            // 暂停拖动松手播放/播放中拖动暂停：状态切换同时
            // 时间大跳即 seek，活跃池按落点重建。
            if let last = lastReported,
               abs(currentTime - last.time) > 2 {
                seekDetected = true
            }
            playing = isPlaying
            heldTime = nil
            sameTimeSince = nil
            setLocalTime(currentTime, playing: isPlaying)
            return true
        }
        if !isPlaying {
            if abs(localTime() - currentTime) > 0.01 {
                if abs(localTime() - currentTime) > 0.5 {
                    seekDetected = true
                }
                setLocalTime(currentTime, playing: false)
                return true
            }
            return false
        }
        if let held = heldTime {
            if abs(currentTime - held) > 0.02 {
                if abs(currentTime - held) > 2 {
                    seekDetected = true
                }
                heldTime = nil
                sameTimeSince = nil
                setLocalTime(currentTime, playing: true)
                return true
            }
            return false
        }
        if let last = lastReported,
           abs(currentTime - last.time) < 0.001 {
            if sameTimeSince == nil { sameTimeSince = last.wall }
            if wall.timeIntervalSince(sameTimeSince!) > 1.2 {
                heldTime = currentTime
                setLocalTime(currentTime, playing: false)
                return true
            }
        } else {
            sameTimeSince = nil
        }
        if abs(container.speed - Float(playbackRate)) > 0.01 {
            setLocalTime(currentTime, playing: true)
            return true
        }
        if let last = lastReported {
            let expected = last.time
                + wall.timeIntervalSince(last.wall) * playbackRate
            if abs(currentTime - expected) > 0.6 {
                if abs(currentTime - expected) > 2 {
                    seekDetected = true
                }
                setLocalTime(currentTime, playing: true)
                return true
            }
        }
        if abs(localTime() - currentTime) > 1.5 {
            if abs(localTime() - currentTime) > 2 {
                seekDetected = true
            }
            setLocalTime(currentTime, playing: true)
            return true
        }
        return false
    }

    private func setLocalTime(_ time: Double, playing: Bool) {
        let parentNow = hostLayer?.convertTime(CACurrentMediaTime(), from: nil)
            ?? CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if playing {
            container.speed = Float(playbackRate)
            container.timeOffset = 0
            // 本地时间=(父时间-beginTime)×speed，要等于播放
            // 时间 time，beginTime 必须减 time/speed。旧版减
            // time，2x 时本地时间=2×播放时间，弹幕整体跑偏
            // 并被漂移重锚反复拽，表现为跟随倍速变速。
            container.beginTime = parentNow - time / playbackRate
        } else {
            container.speed = 0
            container.timeOffset = time
            container.beginTime = 0
        }
        CATransaction.commit()
    }

    /// seek 诊断：落点 + 0.6s 后活跃/待渲染数，验证拖动后
    /// 弹幕是否按新时间重建（活跃应 >0 或待渲染在途）。
    private func noteSeekDiagnostic(target: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.lastSeekNote = "seek重建 落点\(Int(target))s"
                + " 活跃\(self.active.count) 待渲染\(self.pending.count)"
                + " 本地时\(String(format: "%.1f", self.localTime()))"
                + " 播放中\(self.playing)"
            self.lastDiagnosticAt = nil
        }
    }

    private func performReset() {
        pendingReset?.cancel()
        pendingReset = nil
        lastResetAt = Date()
        epochValid = false
        generation += 1
        pending.removeAll()
        heldTime = nil
        sameTimeSince = nil
        lastReported = nil
        frozenSpeeds.removeAll()
        clearActive()
    }

    private func updateTimer() {
        if playing, timer == nil {
            let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                self?.tick(force: false)
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else if !playing {
            // 只停 timer：旧版调 stop() 每次暂停 update 都
            // generation+1 并清 pending，在途预渲染被反复
            // 作废重投，拖动后新窗口弹幕迟迟挂不上。
            timer?.invalidate()
            timer = nil
        }
    }

    // MARK: 调度（只处理可见窗口）

    private func tick(force: Bool) {
        lastTickWall = Date()
        guard let config, config.width > 0, config.height > 0,
              !items.isEmpty else {
            if !active.isEmpty { clearActive() }
            return
        }
        let now = localTime()
        if !force, !playing, lastTickNow == now { return }
        lastTickNow = now
        // 穿越墙钟时长 × 倍速 = 在屏占用的播放秒数（移动速度恒定）。
        let traverse = Double(config.width + 1200) / Double(config.speedPx)
            * playbackRate
        let lookahead = Self.lookahead * playbackRate
        // 轮次失效（seek 出已处理范围/切集/改设置）：从当前窗口前
        // 重起贪心。只看窗口前 traverse+12s 内条目即可保持同轨
        // 不重叠不变量，不必从 0 处理全量。
        if !epochValid || now < epochStart - 2 ||
            now > processedUntil + traverse + 15 {
            resetEpoch(now: now, config: config, traverse: traverse)
            generation += 1
            pending.removeAll()
            clearActive()
        }
        // 轨道测量限量 48/tick（旧 160 条文本测量挤在一个
        // tick，弹幕刚加载出来即卡一帧）；积压时下一帧续测，
        // lookahead 2.5s 足够摊开。
        extendLanes(until: now + lookahead, config: config,
                    limit: playing ? 48 : Int.max)
        if playing, cursor < items.count,
           items[cursor].time <= now + lookahead {
            DispatchQueue.main.async { [weak self] in
                self?.tick(force: false)
            }
        }
        pruneProcessed(windowStart: now - traverse - 1)

        let windowStart = now - traverse - 1
        let windowEnd = now + lookahead
        let expired = active.filter {
            $0.value.end < now - 0.25 || $0.value.start > windowEnd + 0.5
        }
        for (id, entry) in expired {
            purgeFrozen(entry.root)
            entry.root.removeFromSuperlayer()
            active[id] = nil
        }
        var addedThisTick = 0
        var index = lowerBound(windowStart)
        while index < items.count, items[index].time <= windowEnd {
            let item = items[index]
            index += 1
            guard active[item.id] == nil, !pending.contains(item.id),
                  !dropped.contains(item.id),
                  let lane = lanes[item.id], lane >= 0,
                  let layout = layouts[item.id] else { continue }
            let end = endTime(of: item, layout: layout, config: config)
            guard end >= now - 0.25 else { continue }
            guard active.count + pending.count < Self.maxActive else {
                // 同屏已满（含在途预渲染）：整条丢弃且不回头
                // 补（防中途弹出）。
                dropped.insert(item.id)
                continue
            }
            // 每 tick 限量投递后台预渲染，剩余下个 tick 补。
            if playing, addedThisTick >= 12 { break }
            addedThisTick += 1
            schedulePrepare(item: item, layout: layout, lane: lane,
                            end: end, config: config)
        }
        // 诊断实时更新（2 秒节流）：旧版只在首次 tick 写一次，
        // 起播前本地时 0/活跃 0 的快照被当成一直不渲染。
        if !items.isEmpty,
           lastDiagnosticAt.map({ Date().timeIntervalSince($0) >= 2 }) ?? true {
            lastDiagnosticAt = Date()
            Self.lastActiveCount = active.count
            diagnosedFingerprint = fingerprint
            let layerCount = active.values.reduce(0) {
                $0 + 2 + $1.animated.reduce(0) {
                    $0 + 1 + ($1.sublayers?.count ?? 0)
                }
            }
            let note = "渲染 活跃\(active.count) 待渲染\(pending.count)"
                + " 图层\(layerCount) 容器\(Int(config.width))x\(Int(config.height))"
                + " 本地时\(String(format: "%.1f", now)) 条数\(items.count)"
                + " 播放中\(playing) 容器层\(container.sublayers?.count ?? 0)"
                + " 播放倍速\(String(format: "%.2f", playbackRate))x"
                + " 弹幕速度独立\(Int(config.speedPx))px/s(设定\(String(format: "%.1f", config.speed)))"
                + " 暂停冻结\(playing ? "否" : "是(冻结层\(frozenSpeeds.count))")"
                + " 花式\(config.fancy ? "开" : "关") 比例\(Int(config.fancyRatio))%"
                + " 图标\(config.icon ? "开" : "关") 行数\(config.lineCount)"
                + " 透明\(String(format: "%.2f", config.alpha))"
                + " 字号\(Int(config.fontSize)) 随机色\(config.randomColor ? "开" : "关")"
                + " · " + lastSeekNote
            Task { @MainActor in
                AppDiagnosticStore.shared.danmakuRenderSection = note
            }
        }
        if dropped.count > 4000 { dropped.removeAll() }
    }

    /// 后台预渲染（静态图+图标解码+动画图层构建），完成回
    /// 主线程挂载。缓存命中的静态图不重渲染。
    private func schedulePrepare(item: DanmakuItem, layout: DanmakuLayout,
                                 lane: Int, end: Double,
                                 config: DanmakuConfig) {
        pending.insert(item.id)
        let gen = generation
        let scale = self.scale
        let alpha = self.alpha
        let textColor = color(of: item, config: config)
        let cached = imageCache[item.id]
        let rate = playbackRate
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.renderGate.wait()
            let image = cached ?? DanmakuRenderer.renderBase(
                item: item, layout: layout, textColor: textColor,
                scale: scale)
            let icon = layout.tag.flatMap { tag in
                tag.iconIndex >= 0 && layout.iconSize > 0
                    ? DanmakuRenderer.iconImage(index: tag.iconIndex) : nil
            }
            let animated = DanmakuRenderer.makeAnimatedLayers(
                item: item, layout: layout, alpha: alpha,
                reduceMotion: config.reduceMotion, playbackRate: rate)
            self.renderGate.signal()
            DispatchQueue.main.async { [weak self] in
                self?.attachPrepared(
                    item: item, layout: layout, lane: lane, end: end,
                    config: config, generation: gen, image: image,
                    icon: icon, animated: animated, animatedRate: rate)
            }
        }
    }

    private func attachPrepared(item: DanmakuItem, layout: DanmakuLayout,
                                lane: Int, end: Double,
                                config: DanmakuConfig, generation gen: Int,
                                image: CGImage?, icon: CGImage?,
                                animated: [CALayer],
                                animatedRate: Double) {
        pending.remove(item.id)
        guard self.config != nil, active[item.id] == nil else { return }
        // 代次已变（seek/重置/切集）：旧窗口渲染结果丢弃，
        // 立即 tick 按当前窗口重调度。旧版无视代次直接挂载，
        // seek 前后时钟回摆时旧条目占满活跃池、新窗口条目
        // 被 maxActive 丢弃，拖动后整段没弹幕；更早版本整批
        // 丢弃不重调度同样永不挂载，故丢弃必须带重调度。
        if gen != generation {
            tick(force: true)
            return
        }
        // 预渲染期间倍速可能已变：结束时刻按当前倍速重算。
        let end = endTime(of: item, layout: layout, config: config)
        guard end >= localTime() - 0.25,
              item.time <= localTime() + Self.lookahead + 1 else { return }
        guard active.count < Self.maxActive else {
            dropped.insert(item.id)
            return
        }
        if let image { storeImage(image, id: item.id) }
        let root = CALayer()
        root.bounds = CGRect(x: 0, y: 0, width: layout.spanWidth,
                             height: layout.spanHeight)
        let base = CALayer()
        base.frame = root.bounds
        base.contents = image
        base.contentsScale = scale
        base.opacity = alpha
        root.addSublayer(base)
        if let icon, layout.iconSize > 0 {
            // 图标独立图层且不乘透明度（对齐 Android 口径）。
            let iconLayer = CALayer()
            iconLayer.frame = CGRect(
                x: layout.padX,
                y: layout.baseline + (-layout.ascent + layout.descent) / 2
                    - layout.iconSize / 2,
                width: layout.iconSize, height: layout.iconSize)
            iconLayer.contents = icon
            iconLayer.contentsGravity = .resize
            iconLayer.contentsScale = scale
            root.addSublayer(iconLayer)
        }
        for layer in animated {
            layer.opacity = alpha
            root.addSublayer(layer)
            // 装饰动画时长按投递时倍速换算；期间倍速变了用
            // 图层 speed 补偿，墙钟周期恒定。
            if abs(animatedRate - playbackRate) > 0.01 {
                scaleTiming(of: layer, factor: animatedRate / playbackRate)
            }
        }

        let y = laneY(item: item, lane: lane, layout: layout, config: config)
        let centerY = y + layout.spanHeight / 2
        if item.mode == 4 || item.mode == 5 {
            root.position = CGPoint(
                x: max((config.width - layout.spanWidth) / 2, 0)
                    + layout.spanWidth / 2,
                y: centerY)
            // 停留墙钟 4s 硬进硬出（对齐旧口径），本地时长
            // ×倍速换算，提前进场时 opacity=0。
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 1, 1, 0]
            fade.keyTimes = [0, 0.01, 0.99, 1]
            fade.duration = 4 * playbackRate
            fade.beginTime = item.time
            fade.fillMode = .both
            fade.isRemovedOnCompletion = false
            root.add(fade, forKey: "fixed")
        } else {
            let startX = config.width + layout.spanWidth / 2
            root.position = CGPoint(x: startX, y: centerY)
            let move = CABasicAnimation(keyPath: "position.x")
            move.fromValue = startX
            move.toValue = -layout.spanWidth / 2
            // 本地时长=墙钟穿越×倍速：墙钟速度恒为 speedPx，
            // 只由弹窗速度设置决定，不随播放倍速。
            move.duration = Double(config.width + layout.spanWidth)
                / Double(config.speedPx) * playbackRate
            move.beginTime = item.time
            move.fillMode = .both
            move.isRemovedOnCompletion = false
            root.add(move, forKey: "move")
        }
        container.addSublayer(root)
        if !playing {
            freeze(root)
        }
        active[item.id] = Active(root: root, base: base, animated: animated,
                                 start: item.time, end: end,
                                 mode: item.mode,
                                 spanWidth: layout.spanWidth)
    }

    /// 图片缓存淘汰：只删非活跃条目且保留其顺序记录。旧版
    /// 活跃条目被移出顺序表却留在缓存，缓存只涨不缩，长播
    /// 内存压力反过来拖累合成。
    private func storeImage(_ image: CGImage, id: Int) {
        if imageCache[id] == nil { imageOrder.append(id) }
        imageCache[id] = image
        var index = 0
        while imageCache.count > Self.imageCacheLimit,
              index < imageOrder.count {
            let candidate = imageOrder[index]
            if candidate != id, active[candidate] == nil,
               !pending.contains(candidate) {
                imageCache[candidate] = nil
                imageOrder.remove(at: index)
            } else {
                index += 1
            }
        }
    }

    /// 修剪已过窗口的轨道/布局/测宽记录（旧版整集 14463 条
    /// 全程驻留）；批量 64 条一清，避免逐 tick 扫描。
    private func pruneProcessed(windowStart: Double) {
        let cutoff = lowerBound(windowStart - 30)
        guard cutoff - pruneIndex >= 64 else { return }
        for index in pruneIndex..<cutoff {
            let id = items[index].id
            guard active[id] == nil, !pending.contains(id) else { continue }
            lanes[id] = nil
            layouts[id] = nil
            widthCache[id] = nil
            dropped.remove(id)
            imageCache[id] = nil
        }
        imageOrder.removeAll { imageCache[$0] == nil }
        pruneIndex = cutoff
    }

    private func color(of item: DanmakuItem, config: DanmakuConfig) -> CGColor {
        if config.randomColor {
            return DanmakuFancy.randomColor(text: item.text, time: item.time)
        }
        guard let rgb = item.colorRGB else { return CGColor(gray: 1, alpha: 1) }
        return CGColor(red: CGFloat((rgb >> 16) & 0xFF) / 255,
                       green: CGFloat((rgb >> 8) & 0xFF) / 255,
                       blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }

    private func applyAlpha() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for entry in active.values {
            entry.base.opacity = alpha
            for layer in entry.animated { layer.opacity = alpha }
        }
        CATransaction.commit()
    }

    private func clearActive() {
        for entry in active.values {
            purgeFrozen(entry.root)
            entry.root.removeFromSuperlayer()
        }
        active.removeAll()
    }

    // MARK: 轨道分配（增量贪心）

    private func resetEpoch(now: Double, config: DanmakuConfig,
                            traverse: Double) {
        // 起点只需覆盖最长跨度穿越窗（traverse 已按 1200 跨度
        // 算），旧版再加 12s 使首 tick 多测数百条。
        cursor = lowerBound(now - traverse - 2)
        if cursor > pruneIndex {
            for index in pruneIndex..<cursor {
                widthCache[items[index].id] = nil
            }
        }
        pruneIndex = cursor
        epochStart = cursor < items.count ? items[cursor].time : now
        processedUntil = epochStart
        laneFreeAt = [Double](repeating: -Double.infinity,
                              count: config.lineCount)
        fixedFreeAt = [Double](repeating: -Double.infinity, count: 4)
        lanes.removeAll()
        layouts.removeAll()
        dropped.removeAll()
        epochValid = true
    }

    /// 同轨上一条完全入屏（尾部离开右边缘）后才放下一条，
    /// 跨度含图标与装饰额外宽（口径同旧版）。
    private func extendLanes(until time: Double, config: DanmakuConfig,
                             limit: Int) {
        var processed = 0
        while cursor < items.count, items[cursor].time <= time,
              processed < limit {
            processed += 1
            let item = items[cursor]
            cursor += 1
            processedUntil = item.time
            let cachedWidth = widthCache[item.id].map {
                $0.width * config.fontSize / $0.fontSize
            }
            let layout = DanmakuLayout.measure(
                item: item, fontSize: config.fontSize, fancy: config.fancy,
                icon: config.icon, fancyRatio: config.fancyRatio,
                cachedTextWidth: cachedWidth)
            if cachedWidth == nil {
                widthCache[item.id] = (layout.textWidth, config.fontSize)
            }
            layouts[item.id] = layout
            if item.mode == 4 || item.mode == 5 {
                if let lane = fixedFreeAt.firstIndex(where: { $0 <= item.time }) {
                    fixedFreeAt[lane] = item.time + 4 * playbackRate
                    lanes[item.id] = lane
                } else {
                    lanes[item.id] = -1
                }
                continue
            }
            // 入屏墙钟时长换算为播放秒数占轨：跨度+同轨间距
            // （弹窗「弹幕间距」）全部离开右边缘后才放下一条，
            // 间距越大同轨越稀疏（放不下的条目按贪心丢弃）。
            let enterDuration = Double(layout.spanWidth + config.laneSpacing)
                / Double(max(config.speedPx, 1)) * playbackRate
            if let lane = laneFreeAt.firstIndex(where: { $0 <= item.time }) {
                laneFreeAt[lane] = item.time + enterDuration
                lanes[item.id] = lane
            } else {
                lanes[item.id] = -1
            }
        }
    }

    private func laneY(item: DanmakuItem, lane: Int, layout: DanmakuLayout,
                       config: DanmakuConfig) -> CGFloat {
        let lineHeight = config.lineHeight
        let y: CGFloat
        if item.mode == 4 {
            y = config.height - lineHeight * CGFloat(lane + 1) - 8
        } else if item.mode == 5 {
            y = 8 + lineHeight * CGFloat(lane)
        } else {
            y = 6 + lineHeight * CGFloat(lane)
        }
        return y - layout.extraTop
    }

    private func endTime(of item: DanmakuItem, layout: DanmakuLayout,
                         config: DanmakuConfig) -> Double {
        if item.mode == 4 || item.mode == 5 {
            return item.time + 4 * playbackRate
        }
        return item.time + Double(config.width + layout.spanWidth)
            / Double(config.speedPx) * playbackRate
    }

    // MARK: 倍速变化重锚（移动速度恒定）

    /// 图层 speed 乘 factor 并保本地时间不跳相位。
    private func scaleTiming(of layer: CALayer, factor: Double) {
        let parentNow = layer.superlayer?
            .convertTime(CACurrentMediaTime(), from: nil)
            ?? CACurrentMediaTime()
        let local = layer.convertTime(CACurrentMediaTime(), from: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.speed *= Float(factor)
        layer.beginTime = parentNow
        layer.timeOffset = local
        CATransaction.commit()
    }

    /// 倍速变化时在播弹幕保当前位置、按恒定 speedPx 重锚剩余
    /// 行程（本地时长=剩余墙钟×新倍速）；未进场的整段时长按
    /// 新倍速换算；装饰图层 speed 补偿保墙钟周期。轨道占用
    /// 沿用旧换算（保守不重叠），新条目按新倍速占轨。
    private func reanchorForRateChange(oldRate: Double) {
        guard let config, !active.isEmpty else { return }
        let now = localTime()
        for (id, entry) in active {
            var entry = entry
            for layer in entry.animated {
                scaleTiming(of: layer, factor: oldRate / playbackRate)
            }
            if entry.mode == 4 || entry.mode == 5 {
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.fillMode = .both
                fade.isRemovedOnCompletion = false
                if entry.start > now {
                    fade.values = [0, 1, 1, 0]
                    fade.keyTimes = [0, 0.01, 0.99, 1]
                    fade.duration = 4 * playbackRate
                    fade.beginTime = entry.start
                    entry.end = entry.start + fade.duration
                } else {
                    let current = entry.root.presentation()?.opacity ?? 1
                    let remainingWall = max(entry.end - now, 0) / oldRate
                    fade.values = [current, current, 0]
                    fade.keyTimes = [0, 0.99, 1]
                    fade.duration = max(remainingWall * playbackRate, 0.01)
                    fade.beginTime = now
                    entry.end = now + fade.duration
                }
                entry.root.add(fade, forKey: "fixed")
            } else {
                let startX = config.width + entry.spanWidth / 2
                let endX = -entry.spanWidth / 2
                let move = CABasicAnimation(keyPath: "position.x")
                move.fillMode = .both
                move.isRemovedOnCompletion = false
                if entry.start > now {
                    move.fromValue = startX
                    move.toValue = endX
                    move.duration = Double(config.width + entry.spanWidth)
                        / Double(config.speedPx) * playbackRate
                    move.beginTime = entry.start
                    entry.end = entry.start + move.duration
                } else {
                    let currentX = entry.root.presentation()?.position.x
                        ?? startX
                    let remainingWall = Double(max(currentX - endX, 0))
                        / Double(max(config.speedPx, 1))
                    move.fromValue = currentX
                    move.toValue = endX
                    move.duration = max(remainingWall * playbackRate, 0.01)
                    move.beginTime = now
                    entry.end = now + move.duration
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    entry.root.position = CGPoint(
                        x: endX, y: entry.root.position.y)
                    CATransaction.commit()
                }
                entry.root.add(move, forKey: "move")
            }
            active[id] = entry
        }
    }

    /// items 已按时间排序，二分找窗口起点。
    private func lowerBound(_ time: Double) -> Int {
        var low = 0
        var high = items.count
        while low < high {
            let mid = (low + high) / 2
            if items[mid].time < time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// 指纹含首尾时间与中段文本：切集后条数相同也不能复用旧轨道。
    private static func fingerprint(of items: [DanmakuItem]) -> String {
        items.isEmpty ? "empty"
            : "\(items.count)|\(items.first?.time ?? 0)|\(items.last?.time ?? 0)" +
                "|\(items[items.count / 2].text.hashValue)"
    }
}
