import SwiftUI
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Animated Mist Background

/// 主题背景：竖向渐变打底 + 一团羽化红雾缓慢游走（对齐 Android
/// `ThemeGradientBackground.drawThemeFlow`，18 秒周期）。
///
/// 深色配比（用户真机口径 2026-12-12）：底是深灰带点深蓝的
/// 五档竖向渐变（#2B3442→#10151D，非深酒红），红雾只有
/// **一团**、固定暗红 #8E2A3E
/// （不随种子色变）、峰值 alpha 0.26×呼吸且中心档再乘 0.85、
/// 半径 0.78×短边、多档羽化。红雾是点缀，不是满屏红——
/// 旧实现误把 Hero 的三团柔光放大铺到所有页（满饱和种子色、
/// 三团叠加 alpha 0.34 起、半径按长边），深色整屏发红。
///
/// - `heroColor` 非 nil（首页沉浸 Hero）：Rex 双主题机制——整页
///   单层底色为海报取色深色版，随上滑连续渐变（浅色到近白、
///   深色到深蓝黑，即 Yimi Music 原色），文字同步变色
///   （浅色白→黑、深色一直白），进度由
///   `HeroCarouselView.scrollTransitionProgress` 统一驱动。
///   原叠三团同色柔光 2026-12-22 删除（用户拍板）：停顶
///   与取色底同色叠同色零像素差，Rex 亦无此层；上滑
///   红绿雾（scrollMists）保留。
/// - 开启「减弱动态效果」时红雾静止。
/// keep-alive 页是否当前选中：未选中页 opacity 0 仍在
/// 视图树，雾效 CA 动画与 TimelineView 不会自动停，
/// iPad 多页常驻时合成器白跑。背景层读此值暂停。
private struct PageIsActiveKey: EnvironmentKey {
    static let defaultValue = true
}
extension EnvironmentValues {
    var pageIsActive: Bool {
        get { self[PageIsActiveKey.self] }
        set { self[PageIsActiveKey.self] = newValue }
    }
}

struct AnimatedMistBackground: View, Equatable {
    /// Hero 海报取色底（已按 Android heroBackdropTintOf 拉亮收饱和）。
    /// 非 nil 时整页只有这一层底色：Hero 羽化尾部与下方分区同色，无硬边。
    var heroColor: Color? = nil
    /// 上滑进度 0→1：底色由海报取色插值到主题底色（Android vc120 单层机制）。
    var heroProgress: Double = 0
    /// 首页/详情（用户 2026-12-12）：上滑后的终点背景上叠
    /// YMMusic 红绿两团雾，随上滑进度淡入，停顶海报区不出现。
    var scrollMists: Bool = false
    /// 暂停雾气漂移（首页下拉/刷新/回弹期间）：大半径径向
    /// 渐变重栅格与回弹逐帧重绘抢主线程/GPU，暂停一两秒
    /// 肉眼无感，恢复时相位只前进暂停时长。
    var mistPaused: Bool = false
    /// Hero 底色切换动画时长：跟手逐帧插值回传时为 0
    /// （颜色已按滑动进度算好，不再叠时间动画滞后）；
    /// 吸附/静止换色传与滑动同步的时长。
    var heroColorAnimationDuration: Double = 0.42

    /// 只比输入值（@Environment 不参与）：首页下拉/回弹逐帧
    /// 重绘时底色/进度不变，配合 .equatable() 跳过整层重算；
    /// colorScheme/reduceMotion 变化仍由环境依赖单独失效。
    static func == (lhs: AnimatedMistBackground,
                    rhs: AnimatedMistBackground) -> Bool {
        lhs.heroColor == rhs.heroColor
            && lhs.heroProgress == rhs.heroProgress
            && lhs.scrollMists == rhs.scrollMists
            && lhs.mistPaused == rhs.mistPaused
            && lhs.heroColorAnimationDuration
                == rhs.heroColorAnimationDuration
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pageIsActive) private var pageIsActive
    @Environment(\.scenePhase) private var scenePhase

    /// 页面动画仅显示时运行（用户 2026-12-20）：被 push
    /// 盖住/切 Tab、进后台、页面未激活时雾效全停；
    /// 回显示页才恢复。不再用 onAppear 做门控
    /// （2026-12-23）：appeared 初值 false 让每次挂载都
    /// 先暂停再恢复一轮，暂停时钟算错时恢复后本地时钟
    /// 从 0 走、够不到动画 beginTime，雾延迟出现且
    /// 定格。显示与否由 pageIsActive/scenePhase/
    /// mistPaused 三处显式信号决定，进页即漂移。
    /// 红绿雾停顶不可见（opacity 0）时同样暂停，
    /// 上滑淡入即恢复，不白跑合成器。
    private var animationPaused: Bool {
        mistPaused || !pageIsActive
            || scenePhase != .active
            || (scrollMists && heroColor != nil
                && heroProgress <= 0.01)
    }

    /// 红雾游走周期（秒，Android GradientCycleMs）。
    private static let mistPeriod: Double = 18

    init(heroColor: Color? = nil, heroProgress: Double = 0,
         scrollMists: Bool = false, mistPaused: Bool = false,
         heroColorAnimationDuration: Double = 0.42) {
        self.heroColor = heroColor
        self.heroProgress = min(max(heroProgress, 0), 1)
        self.scrollMists = scrollMists
        self.mistPaused = mistPaused
        self.heroColorAnimationDuration = heroColorAnimationDuration
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if heroColor != nil {
                    // 单层底色：取色底随上滑插值到主题底，换页时颜色平滑转过去。
                    resolvedBaseColor
                        .animation(heroColorAnimationDuration > 0
                                       ? .easeOut(duration: heroColorAnimationDuration)
                                       : nil,
                                   value: heroColorKey)
                } else {
                    themeGradient
                }

                mistLayer(size: geometry.size)

                // 首页/详情上滑后终点背景上的两团雾：只在 Hero 取色
                // 机制下随上滑进度淡入（进度已是 smoothstep），
                // 停顶进度为 0 时 opacity 0 海报区不出现。
                // 进页即挂载预组装（2026-12-23）：旧版进度
                // 过 0.01 才挂载，组装+暂停恢复一轮让雾
                // 延迟几秒才显；预挂载时 animationPaused
                // 已因进度≤0.01 暂停，淡入同帧恢复漂移。
                if scrollMists, heroColor != nil {
                    FlowingLightMists(paused: animationPaused)
                        .equatable()
                        .opacity(heroProgress)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Android 配色（ThemeGradientBackground 原值）

    private static func rgb(_ hex: UInt32) -> Color {
        Color(.sRGB,
              red: Double((hex >> 16) & 0xFF) / 255,
              green: Double((hex >> 8) & 0xFF) / 255,
              blue: Double(hex & 0xFF) / 255,
              opacity: 1)
    }

    /// 深色底：深灰带点深蓝，渐到近黑蓝（用户真机口径）。
    private static let darkStops: [(Double, UInt32)] = [
        (0.00, 0x2B3442), (0.20, 0x232B37), (0.46, 0x1C232E),
        (0.72, 0x161C25), (1.00, 0x10151D),
    ]

    /// 浅色底：米白打底，顶上一层淡玫瑰。
    private static let lightStops: [(Double, UInt32)] = [
        (0.00, 0xFDEDEF), (0.20, 0xF8EDF3), (0.46, 0xF1ECF8),
        (0.72, 0xF7F1F5), (1.00, 0xFBF8FA),
    ]

    /// 红雾色：固定暗红/淡红，不随种子色变（Android DarkAccent/LightAccent）。
    private var mistAccent: Color {
        Self.rgb(colorScheme == .dark ? 0x8E2A3E : 0xEF6C74)
    }

    private var themeGradient: LinearGradient {
        let stops = (colorScheme == .dark ? Self.darkStops : Self.lightStops)
            .map { Gradient.Stop(color: Self.rgb($0.1), location: $0.0) }
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }

    /// Hero 上滑插值终点（用户 2026-12-12 拍板）：与流光壁纸
    /// 同为 Yimi Music 原色——浅色渐变到近白、深色渐变到深蓝黑，
    /// 共用 `FlowingLightBackground` 底色常量避免分叉。HomeView
    /// 算 dock tint 时共用此终点，详情页经本视图同路。
    static func heroEndpointColor(dark: Bool) -> Color {
        dark ? FlowingLightBackground.darkBaseColor
            : FlowingLightBackground.lightBaseColor
    }

    private var themeBaseColor: Color {
        Self.heroEndpointColor(dark: colorScheme == .dark)
    }

    /// 实际底色：有 Hero 取色时由取色底按上滑进度插值到主题底。
    private var resolvedBaseColor: Color {
        guard let heroColor else { return themeBaseColor }
        return Self.blend(heroColor, themeBaseColor, fraction: heroProgress)
    }

    /// sRGB 线性插值（跨 iOS/macOS，不依赖 UIColor/NSColor 动态色解析）。
    static func blend(_ from: Color, _ to: Color, fraction: Double) -> Color {
        let a = components(of: from), b = components(of: to)
        let t = min(max(fraction, 0), 1)
        return Color(.sRGB,
                     red: a.0 + (b.0 - a.0) * t,
                     green: a.1 + (b.1 - a.1) * t,
                     blue: a.2 + (b.2 - a.2) * t,
                     opacity: 1)
    }

    static func components(of color: Color) -> (Double, Double, Double) {
        #if os(macOS)
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        return (Double(ns.redComponent), Double(ns.greenComponent), Double(ns.blueComponent))
        #else
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b))
        #endif
    }

    private var heroColorKey: String {
        heroColor.map { String(describing: $0) } ?? ""
    }

    // MARK: 红雾（Hero 取色底无柔光层）

    @ViewBuilder
    private func mistLayer(size: CGSize) -> some View {
        #if os(iOS)
        // 原生图层（2026-12-17）：雾团预渲染羽化纹理，
        // 轨迹采样成 CAKeyframeAnimation 交合成器逐帧，
        // 主线程不再 20fps 重建渐变层。轨迹/周期/alpha
        // 与旧 TimelineView 公式逐项一致。
        if heroColor != nil {
            // 取色底之上不再叠三团同色柔光（2026-12-22
            // 删除）：停顶同色叠同色零差，上滑微光晕
            // 一并去掉；红绿雾在 body 的 scrollMists 层。
            EmptyView()
        } else {
            NativeMistView(kind: .theme(dark: colorScheme == .dark),
                           alphaScale: 1, paused: animationPaused,
                           reduceMotion: reduceMotion)
                .frame(width: size.width, height: size.height)
        }
        #else
        if heroColor != nil {
            EmptyView()
        } else if reduceMotion {
            mistContent(size: size, phase: 0.18)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 20.0,
                                    paused: animationPaused)) { timeline in
                let elapsed = timeline.date.timeIntervalSinceReferenceDate
                let phase = elapsed.truncatingRemainder(
                    dividingBy: Self.mistPeriod) / Self.mistPeriod
                mistContent(size: size, phase: phase)
            }
        }
        #endif
    }

    @ViewBuilder
    private func mistContent(size: CGSize, phase: Double) -> some View {
        themeMist(size: size, phase: phase)
    }

    /// 普通页红雾：单团、多档羽化、整数倍频率正弦轨迹（Android drawThemeFlow 原式）。
    private func themeMist(size: CGSize, phase: Double) -> some View {
        let t = phase * 2 * Double.pi
        let nx = 0.60 * sin(t) + 0.28 * sin(2 * t + 0.9) + 0.12 * sin(3 * t + 2.2)
        let ny = 0.55 * sin(t + 1.4) + 0.30 * sin(3 * t + 0.3) + 0.15 * sin(2 * t + 2.5)
        let radius = min(size.width, size.height) * (0.78 + 0.06 * sin(2 * t + 0.6))
        let breathe = 0.78 + 0.22 * sin(t + 0.2)
        let peak = (colorScheme == .dark ? 0.26 : 0.14) * breathe
        let accent = mistAccent
        let stops: [Gradient.Stop] = [
            .init(color: accent.opacity(peak * 0.85), location: 0.00),
            .init(color: accent.opacity(peak * 0.66), location: 0.22),
            .init(color: accent.opacity(peak * 0.40), location: 0.45),
            .init(color: accent.opacity(peak * 0.20), location: 0.68),
            .init(color: accent.opacity(peak * 0.07), location: 0.86),
            .init(color: accent.opacity(0), location: 1.00),
        ]
        return RadialGradient(stops: stops, center: .center, startRadius: 0, endRadius: radius)
            .frame(width: radius * 2, height: radius * 2)
            .position(x: size.width * (0.5 + 0.30 * nx),
                      y: size.height * (0.5 + 0.30 * ny))
    }

}

// MARK: - YMMusic 流光背景（其它页）

/// YMMusic `FlowingLightBackground` 原样移植（用户 2026-12-12
/// 「直接搬过来」）：深/浅底色 + 红绿两团大雾（直径 1.4×屏宽、
/// blur 90）全屏不规则游走、互不重叠，TimelineView 30fps 驱动，
/// Reduce Motion 时静止。设置/记录/追剧/收藏/历史/下载/搜索等
/// 非首页详情页统一用它；首页/详情海报取色上滑机制不动。
struct FlowingLightBackground: View {
    /// 暂停雾气漂移（弹窗半屏/交叉淡化期间）：不可见或正
    /// 淡入时 30fps 大模糊重栅格与 detent 改高抢帧。
    var paused: Bool = false
    /// 雾层离屏栅格缓存（弹窗背景）：detent 改高逐帧只
    /// 缩放缓存图，不逐帧重算 blur 90。
    var rasterized: Bool = false
    /// 显式主题（弹窗 presentationBackground 环境可能不继承
    /// App 主题，传入口径保证壁纸跟随主题）；nil 用环境。
    var scheme: ColorScheme? = nil
    @Environment(\.colorScheme) private var colorScheme

    /// Yimi Music 原色底（共享常量，用户 2026-12-12 拍板）：
    /// 浅色近白、深色深蓝黑。流光壁纸底色与首页/详情上滑
    /// 终点（`AnimatedMistBackground.heroEndpointColor`）共用
    /// 同一份定义，避免两处口径再分叉。
    static let lightBaseColor = Color(red: 0.97, green: 0.97, blue: 0.99)
    static let darkBaseColor = Color(red: 0.04, green: 0.05, blue: 0.09)

    var body: some View {
        ZStack {
            baseColor
            FlowingLightMists(paused: paused, rasterized: rasterized, scheme: scheme)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 底色用 Yimi Music 原色共享常量（见上）；首页/详情
    /// 上滑终点同值。设置/其它页与详情弹窗全屏档共用。
    private var baseColor: Color {
        (scheme ?? colorScheme) == .dark ? Self.darkBaseColor : Self.lightBaseColor
    }
}

private struct RasterizedIfNeeded: ViewModifier {
    let enabled: Bool
    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.drawingGroup(opaque: false)
        } else {
            content
        }
    }
}

/// YMMusic 红绿两团雾本体（无底色）：直径 1.4×屏宽、blur 90，
/// 全屏不规则游走互不重叠，30fps 驱动，Reduce Motion 静止。
/// 其它页经 FlowingLightBackground 带底色用；首页/详情上滑后
/// 终点背景上单独叠它并随进度淡入。
struct FlowingLightMists: View, Equatable {
    static func == (lhs: FlowingLightMists, rhs: FlowingLightMists) -> Bool {
        lhs.paused == rhs.paused && lhs.rasterized == rhs.rasterized
            && lhs.scheme == rhs.scheme
    }
    var paused: Bool = false
    var rasterized: Bool = false
    var scheme: ColorScheme? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pageIsActive) private var pageIsActive
    @Environment(\.scenePhase) private var scenePhase

    /// 同 AnimatedMistBackground：不用 onAppear 门控，
    /// 进页即显示漂移，离页靠 pageIsActive/scenePhase/
    /// 调用点 paused 停（2026-12-23 定格修复）。
    private var animationPaused: Bool {
        paused || !pageIsActive
            || scenePhase != .active
    }

    var body: some View {
        Group {
        #if os(iOS)
        // 原生图层（2026-12-17）：两团雾预渲染羽化纹理，
        // 含互斥推开的轨迹采样成 CAKeyframeAnimation 交
        // 合成器逐帧，主线程不再 30fps 重算位置/重建渐变。
        // rasterized 不再需要（纹理本身即离屏栅格）。
        GeometryReader { geo in
            NativeMistView(kind: .flowing(dark: (scheme ?? colorScheme) == .dark),
                           alphaScale: 1, paused: animationPaused,
                           reduceMotion: reduceMotion)
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        #else
        TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                paused: reduceMotion || animationPaused)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                ForEach(Array(glows.enumerated()), id: \.offset) { _, glow in
                    // 径向渐变羽化代替 blur 90：detent 改高/
                    // 交叉淡化逐帧只合成渐变，不现算大模糊
                    // 也不依赖离屏栅格缓存（半屏预热尺寸与
                    // 全屏不同，缓存失效首帧现算即间歇卡顿，
                    // 栅格还可能把雾缓存成不可见）。
                    Circle()
                        .fill(RadialGradient(
                            colors: [glow.color.opacity(glow.opacity),
                                     glow.color.opacity(glow.opacity * 0.55),
                                     glow.color.opacity(0)],
                            center: .center, startRadius: 0,
                            endRadius: geo.size.width * glow.diameter / 2))
                        .frame(width: geo.size.width * glow.diameter,
                               height: geo.size.width * glow.diameter)
                        .position(positions(t: t, size: geo.size)[glow.index])
                }
            }
            // 弹窗背景常开栅格缓存：改高逐帧缩放缓存图，
            // 不逐帧重算两团 blur 90；普通页不走离屏。
            .modifier(RasterizedIfNeeded(enabled: rasterized))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        #endif
        }
    }

    private struct Glow {
        let index: Int
        let diameter: Double
        let speed: Double
        let phase: Double
        let speed2: Double
        let phase2: Double
        let opacity: Double
        let color: Color
    }

    /// 两团雾全屏不规则游走；路径相遇时互相推开，永不重叠。
    private func positions(t: Double, size: CGSize) -> [CGPoint] {
        var points = glows.map { glow in
            CGPoint(
                x: size.width * (0.5 + 0.40 * (0.7 * sin(t * glow.speed + glow.phase)
                    + 0.3 * sin(t * glow.speed2 + glow.phase2))),
                y: size.height * (0.5 + 0.40 * (0.7 * cos(t * glow.speed * 0.83 + glow.phase)
                    + 0.3 * cos(t * glow.speed2 * 1.13 + glow.phase2)))
            )
        }
        guard points.count == 2 else { return points }
        let minDistance = size.width * glows[0].diameter
        let dx = points[1].x - points[0].x
        let dy = points[1].y - points[0].y
        let distance = hypot(dx, dy)
        if distance < minDistance {
            let ux = distance > 0.001 ? dx / distance : 1
            let uy = distance > 0.001 ? dy / distance : 0
            let push = (minDistance - distance) / 2
            points[0].x -= ux * push
            points[0].y -= uy * push
            points[1].x += ux * push
            points[1].y += uy * push
            for index in points.indices {
                points[index].x = min(max(points[index].x, 0), size.width)
                points[index].y = min(max(points[index].y, 0), size.height)
            }
        }
        return points
    }

    private var glows: [Glow] {
        // 红绿两团雾；深色略淡于浅色（YMMusic 原值）。
        if (scheme ?? colorScheme) == .dark {
            return [
                Glow(index: 0, diameter: 1.4, speed: 0.17, phase: 0.0, speed2: 0.29, phase2: 1.9, opacity: 0.16, color: Color(red: 0.96, green: 0.34, blue: 0.38)),
                Glow(index: 1, diameter: 1.4, speed: 0.15, phase: 2.4, speed2: 0.26, phase2: 4.1, opacity: 0.15, color: Color(red: 0.58, green: 0.94, blue: 0.74)),
            ]
        }
        return [
            Glow(index: 0, diameter: 1.4, speed: 0.17, phase: 0.0, speed2: 0.29, phase2: 1.9, opacity: 0.22, color: Color(red: 1.00, green: 0.42, blue: 0.45)),
            Glow(index: 1, diameter: 1.4, speed: 0.15, phase: 2.4, speed2: 0.26, phase2: 4.1, opacity: 0.20, color: Color(red: 0.68, green: 0.95, blue: 0.80)),
        ]
    }
}

extension View {
    /// 整页背景（其它页）：YMMusic 流光背景——深/浅底色 + 红绿
    /// 两团雾。设置/记录/追剧/收藏/历史/下载/搜索等页面统一用它。
    func themedPageBackground(paused: Bool = false) -> some View {
        background { FlowingLightBackground(paused: paused) }
    }
}

// MARK: - 详情弹窗背景（半屏玻璃 → 全屏流光壁纸）

/// 详情页系统弹窗统一背景（用户 2026-12-12 拍板）：半屏档
/// 玻璃材质透出海报（iOS 26 系统 Liquid Glass，低版本
/// ultraThinMaterial），上滑到全屏档（.large）后交叉淡入
/// 我们的系统壁纸 FlowingLightBackground（流光底 + 红绿
/// 两团雾），不再是系统白/黑底。selectedDetent 变化时
/// 0.35 秒 crossfade；拖拽中途系统不回报中间高度，故
/// 不是随手指连续插值，松手落档时淡入掩盖跳变。
struct DetailSheetStyleModifier: ViewModifier {
    let detents: [PresentationDetent]
    @State private var selectedDetent: PresentationDetent
    /// 落全屏档且交叉淡化结束才启动雾气漂移、卸载玻璃层：
    /// 淡化+改高期间雾静止栅格缓存、玻璃只参与淡出，
    /// 避免三者同帧抢 GPU 卡一下（雾速慢，延迟启动无感）。
    @State private var settledLarge = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    init(detents: [PresentationDetent]) {
        self.detents = detents
        _selectedDetent = State(initialValue: detents.first ?? .large)
    }

    private var isLarge: Bool { selectedDetent == .large }

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .presentationDetents(Set(detents), selection: $selectedDetent)
            .presentationDragIndicator(.visible)
            .presentationBackground {
                ZStack {
                    // 壁纸显式传 App 主题（presentationBackground
                    // 环境不保证继承，全屏壁纸曾不跟主题/无雾）；
                    // 半屏 0.001 预热，雾为径向渐变无大模糊
                    // 现算，淡入首帧不卡。
                    FlowingLightBackground(paused: !settledLarge,
                                           scheme: colorScheme)
                        .environment(\.pageIsActive, true)
                        .opacity(isLarge ? 1 : 0.001)
                    // 玻璃层常驻只淡出不卸载：卸载与雾启动同帧
                    // 曾间歇卡一下；opacity 0 不参与合成成本。
                    glassLayer
                        .opacity(isLarge ? 0 : 1)
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.45),
                           value: isLarge)
            }
            .task(id: isLarge) {
                if isLarge {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    if !Task.isCancelled { settledLarge = true }
                } else {
                    settledLarge = false
                }
            }
        #else
        content
        #endif
    }

    /// 半屏玻璃层：不强制深色环境，材质随真实主题解析，
    /// 弹窗内主题字色（浅黑/深白）两档都可读。
    @ViewBuilder
    private var glassLayer: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            Color.clear
                .glassEffect(.regular, in: Rectangle())
        } else {
            Rectangle().fill(.ultraThinMaterial)
        }
    }
}

extension View {
    /// 详情弹窗样式：detents + 拖拽柄 + 半屏玻璃/全屏流光
    /// 壁纸背景（见 DetailSheetStyleModifier）。macOS 无
    /// detent 概念，原样返回，尺寸由调用点 frame 决定。
    func detailSheetStyle(detents: [PresentationDetent]) -> some View {
        modifier(DetailSheetStyleModifier(detents: detents))
    }
}


/// 按需强制深色环境（玻璃固定深色口径）；关时跟随真实主题。
struct ForceDarkIfModifier: ViewModifier {
    let enabled: Bool
    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.environment(\.colorScheme, .dark)
        } else {
            content
        }
    }
}

// MARK: - True Glass（真玻璃，参考 Rex / iOS 26 Liquid Glass）

extension View {
    /// 真玻璃表面：iOS/macOS 26 用系统 Liquid Glass（折射+高光+交互形变），
    /// 低版本回退超薄材质 + 顶部高光描边 + 内阴影 + 柔和投影，模拟玻璃厚度。
    /// 部署目标 iOS 17，故必须运行时分流，不能直接写死 glassEffect。
    ///
    /// 外观统一深色（用户 2026-12-12）：所有玻璃胶囊/按钮深/浅主题下
    /// 都用深色主题的样子，不随系统主题翻转。入口处强制
    /// `colorScheme = .dark` 环境——玻璃材质/tint 按深色解析，内部
    /// `.primary`/`.secondary` 文字图标同步固定为深色口径（白/白灰）。
    /// 调用点显式颜色不受环境覆盖：玻璃本体 tint 固定深色值；胶囊内
    /// 文字图标按用户口径在调用点用真实 colorScheme 解析（浅色纯黑、
    /// 深色纯白，如首页顶栏 chrome、dock 未选中色）。
    @ViewBuilder
    /// `clear`（用户 2026-12-12 透明度提高）：iOS 26 用 Glass.clear
    /// （折射为主、面色更透），低版本回退把面色/渐变/tint alpha
    /// 约减半；深色固定环境不变，玻璃仍是深色样子、只是更透。
    func trueGlass<S: InsettableShape>(in shape: S, interactive: Bool = false, tint: Color? = nil, clear: Bool = false, forceDark: Bool = true) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            // Rex 同款：系统 Liquid Glass + tint 着色（其二进制含
            // GlassEffectContainer / Glass.tint / UIGlassContainerEffect）。
            let glass = (clear ? Glass.clear : Glass.regular).tint(tint)
            if interactive {
                glassEffect(glass.interactive(), in: shape)
                    .modifier(ForceDarkIfModifier(enabled: forceDark))
            } else {
                glassEffect(glass, in: shape)
                    .modifier(ForceDarkIfModifier(enabled: forceDark))
            }
        } else {
            background {
                shape.fill(.ultraThinMaterial)
                    .overlay {
                        // 玻璃体微染：上亮下透，压住材质的灰感。
                        shape.fill(
                            LinearGradient(
                                colors: clear
                                    ? [Color.white.opacity(0.10), Color.white.opacity(0.02), Color.black.opacity(0.02)]
                                    : [Color.white.opacity(0.22), Color.white.opacity(0.05), Color.black.opacity(0.04)],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                        if let tint {
                            shape.fill(tint.opacity(clear ? 0.25 : 0.55))
                        }
                    }
                    .overlay {
                        // 顶部高光边：光从上沿打进玻璃的亮线，向下渐隐。
                        shape.strokeBorder(
                            LinearGradient(
                                colors: clear
                                    ? [Color.white.opacity(0.65), Color.white.opacity(0.12), Color.white.opacity(0.25)]
                                    : [Color.white.opacity(0.85), Color.white.opacity(0.18), Color.white.opacity(0.35)],
                                startPoint: .top, endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                    }
                    .overlay {
                        // 内阴影：下沿暗线，做出玻璃厚度与悬浮感。
                        shape.strokeBorder(Color.black.opacity(clear ? 0.10 : 0.16), lineWidth: 2)
                            .blur(radius: 2)
                            .offset(y: 1.5)
                            .clipShape(shape)
                    }
                    .shadow(color: .black.opacity(clear ? 0.12 : 0.16), radius: 14, y: 5)
                    .allowsHitTesting(false)
            }
            .modifier(ForceDarkIfModifier(enabled: forceDark))
        }
    }

    /// 真玻璃胶囊：站点胶囊、右上角按钮组、dock 底栏共用。
    func glassCapsule(interactive: Bool = false, tint: Color? = nil, clear: Bool = false, forceDark: Bool = true) -> some View {
        trueGlass(in: Capsule(), interactive: interactive, tint: tint, clear: clear, forceDark: forceDark)
    }

    /// 玻璃容器（Rex 同款 GlassEffectContainer）：容器内多块玻璃
    /// 共享折射采样、靠近时液态融合；低版本无此概念，原样返回。
    /// 不再对整容器强制深色环境：那会把容器内站点胶囊文字/右侧
    /// 图标一并按深色解析，真机浅色主题下不跟随主题变色
    /// （用户 2026-12-12 报告）；玻璃本体深色固定由 trueGlass
    /// 在每块胶囊上单独强制，标签文字图标按真实主题解析
    /// （浅色纯黑、深色纯白）。
    @ViewBuilder
    func glassContainer(spacing: CGFloat? = nil) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { self }
        } else {
            self
        }
    }


    /// 真玻璃圆形按钮。`clear` 与 dock 同款透明玻璃。
    func glassCircle(interactive: Bool = true, clear: Bool = false) -> some View {
        trueGlass(in: Circle(), interactive: interactive, clear: clear)
    }
}

/// 全 App 玻璃按钮样式（用户 2026-12-25：整个 App 不能有灰色
/// 按钮）。替代系统 .bordered（灰底）/.borderedProminent：
/// 普通档真玻璃胶囊，强调档主题色玻璃胶囊，白字。
struct GlassCapsuleButtonStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .glassCapsule(interactive: true,
                          tint: prominent ? AppTheme.primary : nil)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

extension ButtonStyle where Self == GlassCapsuleButtonStyle {
    static var glassCapsule: GlassCapsuleButtonStyle {
        GlassCapsuleButtonStyle()
    }
    static var glassCapsuleProminent: GlassCapsuleButtonStyle {
        GlassCapsuleButtonStyle(prominent: true)
    }
}

/// toolbar 文字钮玻璃标签：单独玻璃胶囊，不靠系统 toolbar
/// 灰底/共享底（收藏页右上角灰按钮根因即组共享底）。
struct GlassToolbarText: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(height: 40)
            .glassCapsule(interactive: true)
    }
}

/// toolbar 图标钮玻璃标签：单独玻璃圆钮 40。
struct GlassToolbarIcon: View {
    let systemName: String
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(.primary)
            .frame(width: 40, height: 40)
            .glassCircle()
    }
}

/// dock 底部留白分档：iOS 26 原生 TabView 栏占系统安全区、
/// 滚动内容自动避让，只留小间距；低版本悬浮自绘 dock 不占
/// 安全区，沿用各页原留白（legacy 参数）。
enum DockLayout {
    static func bottomInset(legacy: CGFloat) -> CGFloat {
        #if os(iOS)
        // iPad 导航已改顶部 dock（Rex 形态），底部无栏，
        // 只留小间距；手机 iOS 26 原生栏占安全区同理。
        if UIDevice.current.userInterfaceIdiom == .pad { return 12 }
        if #available(iOS 26.0, *) { return 12 }
        #endif
        return legacy
    }

    /// 设置页滚动内容底部额外留白（iPad 专属，用户
    /// 2026-12-17：播放设置最后一行被 dock 挡住点不到）。
    /// 系统 tabBarMinimizeBehavior 只在 iPhone 生效，iPad
    /// 上 dock 不随滑动收缩；且 iPad 屏高、设置内容常刚好
    /// 铺满一屏、滚不动，最后一行正落在 dock 下。内容内
    /// 加一截 dock 高度留白后，最后一行必然能滚到 dock
    /// 上方（低版本自绘 dock 另有随滑动收缩，见
    /// DockVisibilityStore.settingsScrolledPast）。iPhone
    /// 靠系统收缩 + 安全区已够，不加，免底部多一截空滚。
    static var settingsContentBottomPadding: CGFloat {
        // iPad 底部 dock 已取消（改顶部 dock），最后一行
        // 不再被挡，无需额外留白。
        return 0
    }
}

// MARK: - YMMusic dock 玻璃表面（整套搬运，用户 2026-12-12）

/// 仅低版本自绘 dock 使用（iOS 26 已走系统 TabView 原生栏）。
/// YMMusic `FloatingGlassSurface` + `LegacyGlassBackground` 配方
/// 搬运，透明度按用户 2026-12-12 提高：iOS 26 用 Glass.clear
/// （YMMusic 系统 TabView 同款折射为主、面色更透，非
/// interactive），低版本超薄材质 + 面色（浅 0.05 白 / 深 0.07
/// 黑，原 0.10/0.14）+ 对角渐变（alpha 约减半）+ 方向高光
/// 描边；外加投影（深 0.16 / 浅 0.07，半径 12，y 4）。与
/// trueGlass 的区别：不强制深色环境，材质随真实主题解析
/// （YMMusic 口径），仅 dock 使用。
struct YMMusicDockSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(.clear, in: Capsule())
                .clipShape(Capsule())
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.16 : 0.07),
                        radius: 12, y: 4)
        } else {
            let dark = colorScheme == .dark
            content
                .background {
                    Capsule().fill(.ultraThinMaterial)
                        .overlay {
                            Capsule().fill((dark ? Color.black : .white)
                                .opacity(dark ? 0.07 : 0.05))
                        }
                        .overlay {
                            Capsule().fill(LinearGradient(
                                colors: [.white.opacity(dark ? 0.04 : 0.09),
                                         .white.opacity(0.01),
                                         .black.opacity(dark ? 0.03 : 0.01)],
                                startPoint: .topLeading, endPoint: .bottomTrailing))
                        }
                        .overlay {
                            Capsule().stroke(LinearGradient(
                                colors: [.white.opacity(dark ? 0.22 : 0.45),
                                         .white.opacity(dark ? 0.03 : 0.08),
                                         .white.opacity(dark ? 0.11 : 0.24)],
                                startPoint: .topLeading, endPoint: .bottomTrailing),
                                lineWidth: 1)
                                .clipShape(Capsule())
                        }
                        .allowsHitTesting(false)
                }
                .clipShape(Capsule())
                .shadow(color: .black.opacity(dark ? 0.16 : 0.07),
                        radius: 12, y: 4)
        }
    }
}

// MARK: - Hero 文字色环境（沉浸首页白→黑切换，Android vc118）

private struct HomeHeroTextColorKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

extension EnvironmentValues {
    /// 沉浸首页当前文字色（Hero 与下方分区标题/卡片标题共用，保证整页同时切换）。
    var homeHeroTextColor: Color? {
        get { self[HomeHeroTextColorKey.self] }
        set { self[HomeHeroTextColorKey.self] = newValue }
    }
}

// MARK: - 首页 Hero 底色上行（dock tint 同步海报色）

/// 首页当前整页底色（海报取色随上滑插值后的实际颜色）经
/// preference 上行到 ContentView，dock 玻璃 tint 跟着海报色走
/// （Rex 口径）。用 RGB 分量承载，PreferenceKey 值可 Equatable。
struct HomeHeroTint: Equatable {
    var red: Double
    var green: Double
    var blue: Double

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }
}

/// iPad 底部白条修复（2026-12-18）：白条不是页面底色，
/// 是详情页隐藏系统 tab bar、返回恢复后，系统给底边补的
/// scroll edge 材质/栏背景，压在取色底上成贴底白条。
/// b0ff985 把 scrollEdgeEffectHidden 挂在 TabView 容器上
/// 未生效——该修饰符作用于具体滚动视图的边缘效果，容器层
/// 挂载传不到 NavigationStack 内的首页 ScrollView。须直接
/// 挂到滚动视图本体。仅 iPad 门控，手机路径零变化。
extension View {
    @ViewBuilder
    func padBottomScrollEdgeHidden(isPad: Bool) -> some View {
        #if compiler(>=6.2) && os(iOS)
        if isPad, #available(iOS 26.0, *) {
            self.scrollEdgeEffectHidden(true, for: .bottom)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

struct HomeHeroTintPreferenceKey: PreferenceKey {
    static var defaultValue: HomeHeroTint? { nil }
    static func reduce(value: inout HomeHeroTint?, nextValue: () -> HomeHeroTint?) {
        value = nextValue() ?? value
    }
}

// MARK: - Vod Card Skeleton

/// 卡片骨架屏：2:3 海报块 + 居中标题条，带扫光动画。
/// 宽度由外部布局决定（货架 110 / 网格列宽），与 `VodCardView` 规格一致。
struct VodCardSkeleton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pageIsActive) private var pageIsActive
    @Environment(\.scenePhase) private var scenePhase
    @State private var appeared = false

    private var animationPaused: Bool {
        !pageIsActive || !appeared || scenePhase != .active
    }

    var body: some View {
        VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: AppTheme.cardRadius)
                .fill(Color.primary.opacity(0.08))
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay(shimmer)
                .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius))

            Capsule()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 14)
                .frame(maxWidth: .infinity)
                .overlay(shimmer)
                .clipShape(Capsule())
                .padding(.horizontal, 14)
        }
        .accessibilityHidden(true)
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
    }

    /// 扫光层：高光带横向扫过；减弱动态效果时不渲染。
    @ViewBuilder
    private var shimmer: some View {
        if !reduceMotion {
            #if os(iOS)
            // 原生图层（2026-12-17）：扫光带是 CAGradientLayer
            // 的 position 关键帧，合成器逐帧；一屏 18 张骨架
            // 不再是 18 个 30fps TimelineView。周期 1.4s、
            // 带宽 0.6×宽、行程与旧公式一致，全屏同相位。
            NativeShimmerView(paused: animationPaused)
                .allowsHitTesting(false)
            #else
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: animationPaused)) { timeline in
                GeometryReader { geometry in
                    let period: Double = 1.4
                    let elapsed = timeline.date.timeIntervalSinceReferenceDate
                    let phase = elapsed.truncatingRemainder(dividingBy: period) / period
                    LinearGradient(
                        colors: [.clear, Color.white.opacity(0.35), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: geometry.size.width * 0.6)
                    .offset(x: -geometry.size.width * 0.6 + geometry.size.width * 1.6 * phase)
                }
            }
            .allowsHitTesting(false)
            #endif
        }
    }
}

/// 中性图片占位（全局口径 2026-12-19）：无图/加载中/失败
/// 只显浅灰骨架底 + 淡图标，禁止首字占位图。
struct NeutralImagePlaceholder: View {
    var systemImage: String = "film.fill"
    var iconSize: CGFloat = 22

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .overlay(
                Image(systemName: systemImage)
                    .font(.system(size: iconSize))
                    .foregroundStyle(.secondary.opacity(0.6))
            )
            .accessibilityHidden(true)
    }
}

// MARK: - YMBox 花瓣加载动画

/// YMBox Android `YimiLoadingIndicator` 原样移植（用户
/// 2026-12-12：所有缓冲图标改花瓣动画）：极坐标花瓣团块
/// r = R(1 + a·cos4θ + b·cos8θ)，四叶↔八叶偏圆周期变形
/// （morph 4.2s 往返），呼吸 a 0.20↔0.34（1.7s 往返），
/// 团块旋转 7.2s/圈，彩虹环形渐变旋转 3.6s/圈，出现时
/// 弹性放大。颜色为 Android 原彩虹色标（非种子色）。
/// `progress` 非 nil 时按下拉进度放大形变（下拉刷新用）。
struct YimiPetalLoadingView: View {
    var size: CGFloat = 36
    var label: String? = nil
    var progress: Double? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pageIsActive) private var pageIsActive
    @Environment(\.scenePhase) private var scenePhase
    @State private var appeared = false
    @State private var visible = false

    private var animationPaused: Bool {
        !pageIsActive || !visible || scenePhase != .active
    }

    private static let gradientColors: [Color] = [
        Color(red: 0x2F / 255, green: 0x6B / 255, blue: 1),
        Color(red: 0, green: 0xC2 / 255, blue: 1),
        Color(red: 0x21 / 255, green: 0xD0 / 255, blue: 0x7A / 255),
        Color(red: 0xB8 / 255, green: 0xE6 / 255, blue: 0x3C / 255),
        Color(red: 1, green: 0xD2 / 255, blue: 0x3F / 255),
        Color(red: 1, green: 0x7A / 255, blue: 0x3D / 255),
        Color(red: 1, green: 0x3D / 255, blue: 0x6E / 255),
        Color(red: 0xB4 / 255, green: 0x4D / 255, blue: 1),
        Color(red: 0x2F / 255, green: 0x6B / 255, blue: 1),
    ]

    var body: some View {
        VStack(spacing: 10) {
            #if os(iOS)
            // 原生图层（2026-12-17）：花瓣形变采样成
            // CAShapeLayer path 关键帧作蒙版，彩虹 conic
            // 渐变层与团块旋转各走 transform 关键帧，全部
            // 合成器逐帧，主线程不再 60fps Canvas 画 360 点。
            // 形变/呼吸/旋转/色相周期与旧公式逐项一致。
            NativePetalView(size: size, progress: progress,
                            reduceMotion: reduceMotion,
                            paused: animationPaused)
                .frame(width: size, height: size)
            #else
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion || animationPaused)) { timeline in
                // 四叶峰值半径 = 0.5·size·0.80·(1+0.34+0.05)
                // ≈ 0.556·size，超出 size 画布半宽，SwiftUI
                // Canvas 按 frame 裁剪会切掉四角（Android
                // Compose Canvas 不裁溢出，故原规格无此问题）。
                // 画布放大 1.18 倍绘制、布局仍占 size，
                // 视觉大小不变且全周期不裁角。
                Canvas { context, canvasSize in
                    draw(context: &context, canvasSize: canvasSize,
                         nominalSize: size,
                         time: timeline.date.timeIntervalSinceReferenceDate)
                }
                .frame(width: size * 1.18, height: size * 1.18)
                .frame(width: size, height: size)
            }
            #endif
            if let label {
                Text(label)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
        .scaleEffect(appeared ? 1 : 0.55)
        .onAppear {
            visible = true
            withAnimation(.spring(response: 0.55, dampingFraction: 0.55)) {
                appeared = true
            }
        }
        .onDisappear { visible = false }
        .accessibilityLabel(label ?? "正在加载")
    }

    private func draw(context: inout GraphicsContext, canvasSize: CGSize,
                      nominalSize: CGFloat, time: TimeInterval) {
        let twoPi = Double.pi * 2
        let spin = reduceMotion ? 0 : (time.truncatingRemainder(dividingBy: 7.2) / 7.2) * twoPi
        let hue = reduceMotion ? 0 : (time.truncatingRemainder(dividingBy: 3.6) / 3.6) * 360
        let breath = 0.27 + 0.07 * triangle(time: time, period: 3.4)
        let morph = 0.5 + 0.5 * triangle(time: time, period: 8.4)
        let fraction = progress ?? 1
        let scale = 0.72 + 0.28 * min(max(fraction, 0), 1)
        let extraSpin = fraction > 1 ? (fraction - 1) * Double.pi : 0
        let totalSpin = spin + extraSpin
        let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
        let baseRadius = nominalSize / 2 * 0.80 * scale * (1 + 0.03 * morph)

        var path = Path()
        let steps = 360
        for step in 0...steps {
            let angle = Double(step) / Double(steps) * twoPi
            let lobe = angle - totalSpin
            let radius = baseRadius * (
                1 + (1 - morph) * breath * cos(4 * lobe)
                    + (0.05 * (1 - morph) + 0.115 * morph) * cos(8 * lobe)
            )
            let point = CGPoint(x: center.x + radius * cos(angle),
                                y: center.y + radius * sin(angle))
            if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        context.fill(
            path,
            with: .conicGradient(
                Gradient(colors: Self.gradientColors),
                center: center,
                angle: .degrees(hue)
            )
        )
    }

    /// -1↔1 三角波（Android FastOutSlowIn 往返的近似）。
    private func triangle(time: TimeInterval, period: Double) -> Double {
        let phase = time.truncatingRemainder(dividingBy: period) / period
        let raw = phase < 0.5 ? phase * 4 - 1 : 3 - phase * 4
        return sin(raw * Double.pi / 2)
    }
}

// MARK: - 原生图层动画（雾效 / 花瓣 / 骨架扫光，2026-12-17）
//
// 三处旧实现都是 SwiftUI TimelineView 在主线程逐帧重算
// （雾 20/30fps、花瓣 60fps Canvas、骨架每卡一个 30fps），
// 主线程一忙就掉帧且常驻耗电。照光碟 Rex 路线搬原生：
// 羽化纹理/花瓣路径预渲染预采样，轨迹/形变/旋转全部
// CAKeyframeAnimation 交合成器逐帧，主线程只在组装时
// 算一次。外观公式与周期与旧实现逐项一致；macOS 保留
// 旧 TimelineView 路径。

#if os(iOS)

/// CA 图层冻结/续播（雾效/扫光/花瓣共用）。
/// 顺序不可换（2026-12-23 两团雾定格根因）：必须先
/// convertTime 取当前本地时刻再 speed=0；旧写法先
/// speed=0 再 convert，本地时刻被算成旧 timeOffset
/// （初值 0），恢复后本地时钟从 0 走，而子层动画
/// beginTime 是媒体时钟量级，永远够不到，fillMode
/// both 钉死首帧——雾延迟显形后定格不动。
extension CALayer {
    func freezeClock() {
        let frozen = convertTime(CACurrentMediaTime(), from: nil)
        speed = 0
        timeOffset = frozen
    }

    /// 从冻结帧续走：beginTime 回拨到本地时钟恰为
    /// timeOffset 处，相位与冻结帧连续（光碟退场
    /// 快照交棒不跳位）。冻结值异常（≤0 或超媒体
    /// 时钟，如离窗时 convert 失真）返回 false，
    /// 调用方重置时钟并重组装动画自愈。
    @discardableResult
    func resumeClock() -> Bool {
        let pausedTime = timeOffset
        let now = CACurrentMediaTime()
        speed = 1
        timeOffset = 0
        guard pausedTime > 0, pausedTime <= now else {
            beginTime = 0
            return false
        }
        beginTime = now - pausedTime
        return true
    }
}

/// 雾效种类：普通页单团红雾 / 红绿两团雾。
enum NativeMistKind: Equatable {
    case theme(dark: Bool)
    case flowing(dark: Bool)
}

struct NativeMistView: UIViewRepresentable {
    let kind: NativeMistKind
    var alphaScale: Double
    var paused: Bool
    var reduceMotion: Bool

    func makeUIView(context: Context) -> NativeMistUIView {
        NativeMistUIView()
    }

    func updateUIView(_ view: NativeMistUIView, context: Context) {
        view.configure(kind: kind, alphaScale: alphaScale,
                       paused: paused, reduceMotion: reduceMotion)
    }
}

final class NativeMistUIView: UIView {
    private var configKey = ""
    private var pending: (kind: NativeMistKind, alphaScale: Double,
                          paused: Bool, reduceMotion: Bool)?
    private var blobLayers: [(layer: CALayer, baseOpacity: Float)] = []
    private var isPaused = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    func configure(kind: NativeMistKind, alphaScale: Double,
                   paused: Bool, reduceMotion: Bool) {
        pending = (kind, alphaScale, paused, reduceMotion)
        let key = "\(kind)-\(reduceMotion)-\(bounds.width)x\(bounds.height)"
        if key != configKey, bounds.width > 0, bounds.height > 0 {
            configKey = key
            build()
        }
        // Hero 上滑淡出只改图层 opacity，不重组装。
        for blob in blobLayers where blob.baseOpacity >= 0 {
            blob.layer.opacity = blob.baseOpacity * Float(alphaScale)
        }
        if paused != isPaused {
            isPaused = paused
            if paused {
                layer.freezeClock()
            } else if !layer.resumeClock() {
                // 冻结值异常自愈：时钟已重置恒等，
                // 重组装动画按当前相位重新挂载。
                configKey = ""
                if bounds.width > 0, bounds.height > 0 {
                    let key = "\(kind)-\(reduceMotion)-\(bounds.width)x\(bounds.height)"
                    configKey = key
                    build()
                }
            }
            // 恢复续冻结点相位，不按绝对时钟重组装：
            // 详情雾效整段播放+出场被冻（快照拍的正是
            // 冻结点附近相位），相位跳过暂停时长会在
            // 盖层淡出后整页跳位（2026-12-21 iPad
            // 光碟退场闪一下）；resumeClock 回拨
            // beginTime 使本地时钟从冻结帧续走。
        }
        // 运行态自愈（2026-12-24 红绿雾偶发定格、
        // 重启才好）：应运行却时钟被冻、动画
        // 被系统摘掉、或动画 beginTime 落在本地时钟
        // 未来（fillMode both 钉死首帧，本地时钟要
        // 追赶暂停累计时长才动）时重组装。正常运行
        // 三项皆不成立，不触发；重组装后 beginTime
        // 锚本地时钟（见 keyframes），不会自循环。
        if !paused, !reduceMotion,
           bounds.width > 0, bounds.height > 0,
           !blobLayers.isEmpty {
            let localNow = layer.convertTime(
                CACurrentMediaTime(), from: nil)
            let broken = layer.speed == 0
                || blobLayers.contains { blob in
                    guard let anim = blob.layer
                        .animation(forKey: "position")
                    else { return true }
                    return anim.beginTime > localNow + 0.5
                }
            if broken {
                if layer.speed == 0, !layer.resumeClock() {
                    // resumeClock 失败已重置恒等时钟。
                }
                configKey = key
                build()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let pending {
            configure(kind: pending.kind, alphaScale: pending.alphaScale,
                      paused: pending.paused,
                      reduceMotion: pending.reduceMotion)
        }
    }

    // MARK: 纹理（羽化径向渐变预渲染，缓存复用）

    private static let textureCache = NSCache<NSString, UIImage>()

    private static func mistTexture(
        red: Double, green: Double, blue: Double,
        stops: [(location: CGFloat, alpha: CGFloat)]) -> CGImage? {
        let key = "\(red),\(green),\(blue)-"
            + stops.map { "\($0.location):\($0.alpha)" }.joined(separator: ",")
        if let cached = textureCache.object(forKey: key as NSString) {
            return cached.cgImage
        }
        let side: CGFloat = 256
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side)).image { ctx in
            let colors = stops.map {
                UIColor(red: CGFloat(red), green: CGFloat(green),
                        blue: CGFloat(blue), alpha: $0.alpha).cgColor
            } as CFArray
            let locations = stops.map { $0.location }
            guard let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors, locations: locations) else { return }
            ctx.cgContext.drawRadialGradient(
                gradient,
                startCenter: CGPoint(x: side / 2, y: side / 2),
                startRadius: 0,
                endCenter: CGPoint(x: side / 2, y: side / 2),
                endRadius: side / 2, options: [])
        }
        textureCache.setObject(image, forKey: key as NSString)
        return image.cgImage
    }

    // MARK: 组装

    private func keyframes(_ keyPath: String, _ values: [Any],
                           duration: Double, phaseOffset: Double,
                           cubic: Bool = true) -> CAKeyframeAnimation {
        let anim = CAKeyframeAnimation(keyPath: keyPath)
        anim.values = values
        let count = max(values.count - 1, 1)
        anim.keyTimes = (0...count).map {
            NSNumber(value: Double($0) / Double(count))
        }
        anim.duration = duration
        // beginTime 是图层本地时钟口径，不是媒体时钟
        // （2026-12-24 红绿雾偶发定格）：freeze/resume
        // 后本地时钟落后媒体时钟一个暂停累计时长，
        // 暂停中或恢复后重组装（改尺寸/深浅色/弹窗
        // detent/回前台布局）若仍按媒体时钟设
        // beginTime，begin 落在本地时钟未来，
        // fillMode both 钉死首帧，要等本地时钟追赶
        // 「暂停累计 − 相位偏移」才动，长暂停后可
        // 定格数分钟、重启才好。锚本地时钟：运行中
        // 本地此刻减偏移即当前相位；冻结中 convert
        // 回冻结值，begin 在冻结帧之前，恢复即续走。
        anim.beginTime = layer.convertTime(
            CACurrentMediaTime(), from: nil) - phaseOffset
        anim.repeatCount = .infinity
        anim.calculationMode = cubic ? .cubic : .linear
        anim.fillMode = .both
        anim.isRemovedOnCompletion = false
        return anim
    }

    private func addBlob(diameter: CGFloat, texture: CGImage?,
                         positions: [CGPoint], scales: [CGFloat]?,
                         opacities: [CGFloat]?, baseOpacity: Float,
                         duration: Double, phaseOffset: Double,
                         cubic: Bool = true) {
        let blob = CALayer()
        blob.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        blob.position = positions.first ?? .zero
        blob.contents = texture
        blob.contentsGravity = .resize
        blob.opacity = baseOpacity >= 0 ? baseOpacity : Float(opacities?.first ?? 1)
        blob.add(keyframes("position",
                           positions.map { NSValue(cgPoint: $0) },
                           duration: duration, phaseOffset: phaseOffset,
                           cubic: cubic),
                 forKey: "position")
        if let scales {
            blob.add(keyframes("transform.scale",
                               scales.map { NSNumber(value: Double($0)) },
                               duration: duration, phaseOffset: phaseOffset,
                               cubic: cubic),
                     forKey: "scale")
        }
        if let opacities {
            blob.add(keyframes("opacity",
                               opacities.map { NSNumber(value: Double($0)) },
                               duration: duration, phaseOffset: phaseOffset,
                               cubic: cubic),
                     forKey: "opacity")
        }
        layer.addSublayer(blob)
        blobLayers.append((blob, baseOpacity))
    }

    private func build() {
        guard let cfg = pending else { return }
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        blobLayers = []
        let size = bounds.size
        let now = Date().timeIntervalSinceReferenceDate

        switch cfg.kind {
        case .theme(let dark):
            // 单团红雾：18s 周期，正弦轨迹/半径/呼吸照旧公式采样。
            let period = 18.0
            let steps = 216
            let hex: UInt32 = dark ? 0x8E2A3E : 0xEF6C74
            let texture = Self.mistTexture(
                red: Double((hex >> 16) & 0xFF) / 255,
                green: Double((hex >> 8) & 0xFF) / 255,
                blue: Double(hex & 0xFF) / 255,
                stops: [(0, 0.85), (0.22, 0.66), (0.45, 0.40),
                        (0.68, 0.20), (0.86, 0.07), (1, 0)])
            let unit = min(size.width, size.height)
            var positions: [CGPoint] = []
            var scales: [CGFloat] = []
            var opacities: [CGFloat] = []
            for i in 0...steps {
                let phase = Double(i) / Double(steps)
                let t = phase * 2 * Double.pi
                let nx = 0.60 * sin(t) + 0.28 * sin(2 * t + 0.9)
                    + 0.12 * sin(3 * t + 2.2)
                let ny = 0.55 * sin(t + 1.4) + 0.30 * sin(3 * t + 0.3)
                    + 0.15 * sin(2 * t + 2.5)
                positions.append(CGPoint(
                    x: size.width * (0.5 + 0.30 * nx),
                    y: size.height * (0.5 + 0.30 * ny)))
                scales.append(CGFloat((0.78 + 0.06 * sin(2 * t + 0.6)) / 0.84))
                let breathe = 0.78 + 0.22 * sin(t + 0.2)
                opacities.append(CGFloat((dark ? 0.26 : 0.14) * breathe))
            }
            let offset = cfg.reduceMotion
                ? period * 0.18
                : now.truncatingRemainder(dividingBy: period)
            addBlob(diameter: unit * 1.68, texture: texture,
                    positions: positions, scales: scales,
                    opacities: cfg.reduceMotion ? nil : opacities,
                    baseOpacity: cfg.reduceMotion
                        ? Float(opacities[Int(0.18 * Double(steps))]) : -1,
                    duration: period, phaseOffset: offset)
            if cfg.reduceMotion {
                // 静止在 phase 0.18（旧口径）：去掉动画钉死该帧。
                let idx = Int(0.18 * Double(steps))
                blobLayers.first?.layer.removeAllAnimations()
                blobLayers.first?.layer.position = positions[idx]
                blobLayers.first?.layer.transform = CATransform3DMakeScale(
                    scales[idx], scales[idx], 1)
            }

        case .flowing(let dark):
            // 红绿两团：含互斥推开的轨迹采样 600s 一循环
            // （频率不可公约，长循环把回跳推到 10 分钟外，
            // 雾速慢回跳位置差小）；采样 0.5s 一帧 cubic 插值。
            struct Glow {
                let speed: Double, phase: Double
                let speed2: Double, phase2: Double
                let opacity: Float
                let red: Double, green: Double, blue: Double
            }
            let glows: [Glow] = dark ? [
                Glow(speed: 0.17, phase: 0.0, speed2: 0.29, phase2: 1.9,
                     opacity: 0.16, red: 0.96, green: 0.34, blue: 0.38),
                Glow(speed: 0.15, phase: 2.4, speed2: 0.26, phase2: 4.1,
                     opacity: 0.15, red: 0.58, green: 0.94, blue: 0.74),
            ] : [
                Glow(speed: 0.17, phase: 0.0, speed2: 0.29, phase2: 1.9,
                     opacity: 0.22, red: 1.00, green: 0.42, blue: 0.45),
                Glow(speed: 0.15, phase: 2.4, speed2: 0.26, phase2: 4.1,
                     opacity: 0.20, red: 0.68, green: 0.95, blue: 0.80),
            ]
            let diameter = size.width * 1.4
            func positions(t: Double) -> [CGPoint] {
                var points = glows.map { glow in
                    CGPoint(
                        x: size.width * (0.5 + 0.40 * (
                            0.7 * sin(t * glow.speed + glow.phase)
                            + 0.3 * sin(t * glow.speed2 + glow.phase2))),
                        y: size.height * (0.5 + 0.40 * (
                            0.7 * cos(t * glow.speed * 0.83 + glow.phase)
                            + 0.3 * cos(t * glow.speed2 * 1.13 + glow.phase2))))
                }
                let dx = points[1].x - points[0].x
                let dy = points[1].y - points[0].y
                let distance = hypot(dx, dy)
                if distance < diameter {
                    let ux = distance > 0.001 ? dx / distance : 1
                    let uy = distance > 0.001 ? dy / distance : 0
                    let push = (diameter - distance) / 2
                    points[0].x -= ux * push
                    points[0].y -= uy * push
                    points[1].x += ux * push
                    points[1].y += uy * push
                    for index in points.indices {
                        points[index].x = min(max(points[index].x, 0), size.width)
                        points[index].y = min(max(points[index].y, 0), size.height)
                    }
                }
                return points
            }
            if cfg.reduceMotion {
                let points = positions(t: 0)
                for (index, glow) in glows.enumerated() {
                    addBlob(diameter: diameter,
                            texture: Self.mistTexture(
                                red: glow.red, green: glow.green,
                                blue: glow.blue,
                                stops: [(0, 1), (0.5, 0.55), (1, 0)]),
                            positions: [points[index], points[index]],
                            scales: nil, opacities: nil,
                            baseOpacity: glow.opacity,
                            duration: 1, phaseOffset: 0)
                    blobLayers.last?.layer.removeAllAnimations()
                }
            } else {
                let period = 600.0
                let steps = 1200
                let offset = now.truncatingRemainder(dividingBy: period)
                let base = now - offset
                var tracks: [[CGPoint]] = [[], []]
                for i in 0...steps {
                    let points = positions(
                        t: base + period * Double(i) / Double(steps))
                    tracks[0].append(points[0])
                    tracks[1].append(points[1])
                }
                for (index, glow) in glows.enumerated() {
                    addBlob(diameter: diameter,
                            texture: Self.mistTexture(
                                red: glow.red, green: glow.green,
                                blue: glow.blue,
                                stops: [(0, 1), (0.5, 0.55), (1, 0)]),
                            positions: tracks[index],
                            scales: nil, opacities: nil,
                            baseOpacity: glow.opacity,
                            duration: period, phaseOffset: offset)
                }
            }
        }
        // 组装后立即套用当前 alphaScale / 暂停态。
        for blob in blobLayers where blob.baseOpacity >= 0 {
            blob.layer.opacity = blob.baseOpacity * Float(cfg.alphaScale)
        }
        if cfg.paused, !isPaused {
            isPaused = true
            layer.freezeClock()
        }
    }
}

// MARK: 骨架扫光原生层

struct NativeShimmerView: UIViewRepresentable {
    var paused: Bool = false

    func makeUIView(context: Context) -> NativeShimmerUIView {
        NativeShimmerUIView()
    }

    func updateUIView(_ view: NativeShimmerUIView, context: Context) {
        view.setPaused(paused)
        view.rebuildIfNeeded()
    }
}

final class NativeShimmerUIView: UIView {
    private let band = CAGradientLayer()
    private var builtSize = CGSize.zero
    private var isPaused = false

    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        if paused {
            layer.freezeClock()
        } else if !layer.resumeClock() {
            // 冻结值异常自愈：重挂扫光动画。
            builtSize = .zero
            rebuildIfNeeded()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        layer.masksToBounds = true
        band.colors = [UIColor.clear.cgColor,
                       UIColor.white.withAlphaComponent(0.35).cgColor,
                       UIColor.clear.cgColor]
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        layer.addSublayer(band)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        rebuildIfNeeded()
    }

    func rebuildIfNeeded() {
        guard bounds.width > 0, bounds.height > 0,
              bounds.size != builtSize else { return }
        builtSize = bounds.size
        let width = bounds.width
        band.bounds = CGRect(x: 0, y: 0, width: width * 0.6,
                             height: bounds.height)
        band.position = CGPoint(x: -width * 0.3, y: bounds.height / 2)
        let period = 1.4
        let offset = Date().timeIntervalSinceReferenceDate
            .truncatingRemainder(dividingBy: period)
        let anim = CAKeyframeAnimation(keyPath: "position.x")
        anim.values = [NSNumber(value: Double(-width * 0.3)),
                       NSNumber(value: Double(width * 1.3))]
        anim.keyTimes = [0, 1]
        anim.duration = period
        // 同雾效：beginTime 锚图层本地时钟，暂停/恢复
        // 后重组装不落本地时钟未来钉死首帧。
        anim.beginTime = layer.convertTime(
            CACurrentMediaTime(), from: nil) - offset
        anim.repeatCount = .infinity
        anim.calculationMode = .linear
        anim.fillMode = .both
        anim.isRemovedOnCompletion = false
        band.add(anim, forKey: "shimmer")
    }
}

// MARK: 花瓣加载原生层

struct NativePetalView: UIViewRepresentable {
    let size: CGFloat
    var progress: Double?
    var reduceMotion: Bool
    var paused: Bool = false

    func makeUIView(context: Context) -> NativePetalUIView {
        NativePetalUIView()
    }

    func updateUIView(_ view: NativePetalUIView, context: Context) {
        view.configure(size: size, progress: progress,
                       reduceMotion: reduceMotion, paused: paused)
    }
}

final class NativePetalUIView: UIView {
    private var configKey = ""
    private var pending: (size: CGFloat, progress: Double?,
                          reduceMotion: Bool, paused: Bool)?
    private var outerLayer: CALayer?
    private var isPaused = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    func configure(size: CGFloat, progress: Double?,
                   reduceMotion: Bool, paused: Bool = false) {
        pending = (size, progress, reduceMotion, paused)
        if paused != isPaused {
            isPaused = paused
            if paused {
                layer.freezeClock()
            } else {
                layer.speed = 1
                layer.timeOffset = 0
                layer.beginTime = 0
                configKey = ""
            }
        }
        let key = "\(size)-\(reduceMotion)-\(bounds.width)x\(bounds.height)"
        if key != configKey, bounds.width > 0 {
            configKey = key
            build()
        }
        // 下拉进度逐帧变化只改外层 transform，不重组装。
        if let outerLayer {
            let fraction = progress ?? 1
            let scale = CGFloat(0.72 + 0.28 * min(max(fraction, 0), 1))
                * size / 100
            let extraSpin = fraction > 1 ? (fraction - 1) * Double.pi : 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outerLayer.transform = CATransform3DConcat(
                CATransform3DMakeScale(scale, scale, 1),
                CATransform3DMakeRotation(CGFloat(extraSpin), 0, 0, 1))
            CATransaction.commit()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let pending {
            configure(size: pending.size, progress: pending.progress,
                      reduceMotion: pending.reduceMotion,
                      paused: pending.paused)
        }
    }

    /// 形变路径缓存：呼吸 3.4s 与 morph 8.4s 的公倍周期
    /// 142.8s，0.12s 一帧采样 1190 条归一化路径（名义
    /// size=100、画布 118），全 App 共用一份，合成器
    /// 在 path 关键帧间插值。点数 120（旧 Canvas 360，
    /// 团块曲线 120 点已光滑）。
    private static var cachedPaths: [CGPath]?
    private static let morphPeriod = 142.8

    private static func petalPaths() -> [CGPath] {
        if let cachedPaths { return cachedPaths }
        func triangle(time: Double, period: Double) -> Double {
            let phase = time.truncatingRemainder(dividingBy: period) / period
            let raw = phase < 0.5 ? phase * 4 - 1 : 3 - phase * 4
            return sin(raw * Double.pi / 2)
        }
        let steps = 1190
        let points = 120
        var paths: [CGPath] = []
        paths.reserveCapacity(steps + 1)
        for i in 0...steps {
            let time = morphPeriod * Double(i) / Double(steps)
            let breath = 0.27 + 0.07 * triangle(time: time, period: 3.4)
            let morph = 0.5 + 0.5 * triangle(time: time, period: 8.4)
            let baseRadius = 40.0 * (1 + 0.03 * morph)
            let path = CGMutablePath()
            for step in 0...points {
                let angle = Double(step) / Double(points) * 2 * Double.pi
                let radius = baseRadius * (
                    1 + (1 - morph) * breath * cos(4 * angle)
                        + (0.05 * (1 - morph) + 0.115 * morph) * cos(8 * angle))
                let point = CGPoint(x: 59 + radius * cos(angle),
                                    y: 59 + radius * sin(angle))
                if step == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }
            path.closeSubpath()
            paths.append(path)
        }
        cachedPaths = paths
        return paths
    }

    private func rotation(period: Double, phaseOffset: Double)
        -> CAKeyframeAnimation {
        let anim = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        anim.values = [NSNumber(value: 0), NSNumber(value: 2 * Double.pi)]
        anim.keyTimes = [0, 1]
        anim.duration = period
        anim.beginTime = CACurrentMediaTime() - phaseOffset
        anim.repeatCount = .infinity
        anim.calculationMode = .linear
        anim.fillMode = .both
        anim.isRemovedOnCompletion = false
        return anim
    }

    private func build() {
        guard let cfg = pending else { return }
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        let size = cfg.size
        let center = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
        let fraction = cfg.progress ?? 1
        let scale = CGFloat(0.72 + 0.28 * min(max(fraction, 0), 1))
            * size / 100
        let extraSpin = fraction > 1 ? (fraction - 1) * Double.pi : 0
        let now = Date().timeIntervalSinceReferenceDate

        // 外层：下拉进度缩放 + 超额旋转（静态 transform）。
        let outer = CALayer()
        outer.bounds = CGRect(x: 0, y: 0, width: 118, height: 118)
        outer.position = center
        outer.transform = CATransform3DConcat(
            CATransform3DMakeScale(scale, scale, 1),
            CATransform3DMakeRotation(CGFloat(extraSpin), 0, 0, 1))
        layer.addSublayer(outer)
        outerLayer = outer

        // 彩虹 conic 渐变层：整层旋转 = 色相旋转 3.6s/圈。
        // 方形层半宽 59 > 花瓣峰值半径 55.6，旋转全程
        // 覆盖蒙版区域不露边。
        let gradient = CAGradientLayer()
        gradient.type = .conic
        gradient.colors = [
            UIColor(red: 0x2F / 255, green: 0x6B / 255, blue: 1, alpha: 1),
            UIColor(red: 0, green: 0xC2 / 255, blue: 1, alpha: 1),
            UIColor(red: 0x21 / 255, green: 0xD0 / 255, blue: 0x7A / 255, alpha: 1),
            UIColor(red: 0xB8 / 255, green: 0xE6 / 255, blue: 0x3C / 255, alpha: 1),
            UIColor(red: 1, green: 0xD2 / 255, blue: 0x3F / 255, alpha: 1),
            UIColor(red: 1, green: 0x7A / 255, blue: 0x3D / 255, alpha: 1),
            UIColor(red: 1, green: 0x3D / 255, blue: 0x6E / 255, alpha: 1),
            UIColor(red: 0xB4 / 255, green: 0x4D / 255, blue: 1, alpha: 1),
            UIColor(red: 0x2F / 255, green: 0x6B / 255, blue: 1, alpha: 1),
        ].map { $0.cgColor }
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        gradient.bounds = CGRect(x: 0, y: 0, width: 118, height: 118)
        gradient.position = CGPoint(x: 59, y: 59)
        outer.addSublayer(gradient)

        // 蒙版：形变 path 关键帧 + 团块旋转 7.2s/圈
        // （嵌套层分别承载，互不抢 transform）。
        let maskOuter = CALayer()
        maskOuter.bounds = CGRect(x: 0, y: 0, width: 118, height: 118)
        maskOuter.position = CGPoint(x: 59, y: 59)
        let spinLayer = CALayer()
        spinLayer.bounds = maskOuter.bounds
        spinLayer.position = CGPoint(x: 59, y: 59)
        let shape = CAShapeLayer()
        shape.bounds = maskOuter.bounds
        shape.position = CGPoint(x: 59, y: 59)
        shape.fillColor = UIColor.black.cgColor
        let paths = Self.petalPaths()
        shape.path = paths.first
        spinLayer.addSublayer(shape)
        maskOuter.addSublayer(spinLayer)
        outer.mask = maskOuter

        guard !cfg.reduceMotion else { return }
        let pathAnim = CAKeyframeAnimation(keyPath: "path")
        pathAnim.values = paths
        pathAnim.keyTimes = (0..<paths.count).map {
            NSNumber(value: Double($0) / Double(paths.count - 1))
        }
        pathAnim.duration = Self.morphPeriod
        pathAnim.beginTime = CACurrentMediaTime()
            - now.truncatingRemainder(dividingBy: Self.morphPeriod)
        pathAnim.repeatCount = .infinity
        pathAnim.calculationMode = .linear
        pathAnim.fillMode = .both
        pathAnim.isRemovedOnCompletion = false
        shape.add(pathAnim, forKey: "morph")
        spinLayer.add(rotation(
            period: 7.2,
            phaseOffset: now.truncatingRemainder(dividingBy: 7.2)),
            forKey: "spin")
        gradient.add(rotation(
            period: 3.6,
            phaseOffset: now.truncatingRemainder(dividingBy: 3.6)),
            forKey: "hue")
    }
}

#endif
