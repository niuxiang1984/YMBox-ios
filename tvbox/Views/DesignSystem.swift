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
///   `HeroCarouselView.scrollTransitionProgress` 统一驱动；
///   叠三团同色柔光（alpha 0.22/0.16/0.12，深色全量、
///   浅色 0.55 倍，随上滑淡出，90 秒线性漂移）。
/// - 开启「减弱动态效果」时红雾静止。
struct AnimatedMistBackground: View, Equatable {
    /// Hero 海报取色底（已按 Android heroBackdropTintOf 拉亮收饱和）。
    /// 非 nil 时整页只有这一层底色：Hero 羽化尾部与下方分区同色，无硬边。
    var heroColor: Color? = nil
    /// 上滑进度 0→1：底色由海报取色插值到主题底色（Android vc120 单层机制）。
    var heroProgress: Double = 0
    /// 首页/详情（用户 2026-12-12）：上滑后的终点背景上叠
    /// YMMusic 红绿两团雾，随上滑进度淡入，停顶海报区不出现。
    var scrollMists: Bool = false
    /// 暂停雾气漂移（首页下拉/刷新/回弹期间）：三团大半径径向
    /// 渐变 20fps 重栅格与回弹逐帧重绘抢主线程/ GPU，90 秒
    /// 漂移周期暂停一两秒肉眼无感，恢复时相位只前进暂停时长。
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

    /// 红雾游走周期（秒，Android GradientCycleMs）。
    private static let mistPeriod: Double = 18
    /// Hero 柔光漂移周期（秒，Android HeroBackdropGlow 90 秒）。
    private static let heroGlowPeriod: Double = 90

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
                // 停顶进度为 0 时不渲染，海报区不出现。
                if scrollMists, heroColor != nil, heroProgress > 0.01 {
                    FlowingLightMists(paused: mistPaused)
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

    // MARK: 红雾 / Hero 柔光

    @ViewBuilder
    private func mistLayer(size: CGSize) -> some View {
        let period = heroColor == nil ? Self.mistPeriod : Self.heroGlowPeriod
        if reduceMotion {
            mistContent(size: size, phase: 0.18)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 20.0,
                                    paused: mistPaused)) { timeline in
                let elapsed = timeline.date.timeIntervalSinceReferenceDate
                let phase = elapsed.truncatingRemainder(dividingBy: period) / period
                mistContent(size: size, phase: phase)
            }
        }
    }

    @ViewBuilder
    private func mistContent(size: CGSize, phase: Double) -> some View {
        if let heroColor {
            heroGlow(size: size, phase: phase, color: heroColor)
        } else {
            themeMist(size: size, phase: phase)
        }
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

    /// Hero 柔光：三团同色（取色本身，不加白/压黑），线性漂移，
    /// alpha 随上滑淡出（Android HeroBackdropGlow 原式）。
    private func heroGlow(size: CGSize, phase: Double, color: Color) -> some View {
        let alphaScale = (colorScheme == .dark ? 1.0 : 0.55) * (1 - heroProgress)
        let d = max(size.width, size.height)
        return ZStack {
            glowBlob(color: color, alpha: 0.22 * alphaScale, radius: d * 0.62)
                .position(x: size.width * (0.22 + 0.18 * phase),
                          y: size.height * (0.06 + 0.10 * phase))
            glowBlob(color: color, alpha: 0.16 * alphaScale, radius: d * 0.55)
                .position(x: size.width * (0.86 - 0.16 * phase),
                          y: size.height * (0.28 + 0.14 * phase))
            glowBlob(color: color, alpha: 0.12 * alphaScale, radius: d * 0.45)
                .position(x: size.width * (0.50 + 0.10 * phase),
                          y: size.height * (0.55 - 0.08 * phase))
        }
    }

    private func glowBlob(color: Color, alpha: Double, radius: CGFloat) -> some View {
        RadialGradient(
            colors: [color.opacity(alpha), color.opacity(0)],
            center: .center,
            startRadius: 0,
            endRadius: radius
        )
        .frame(width: radius * 2, height: radius * 2)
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
struct FlowingLightMists: View {
    var paused: Bool = false
    var rasterized: Bool = false
    var scheme: ColorScheme? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                paused: reduceMotion || paused)) { context in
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
    func themedPageBackground() -> some View {
        background { FlowingLightBackground() }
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

// MARK: - Rex 表面色（资产实测）

/// Rex 深/浅主题表面色板（RexDesign Assets.car 实测）：
/// pageBackground 浅 #F2F2F7 / 深 #000000，groupedFill 浅 #F2F2F7 /
/// 深 #1C1C1E，canvasFill 浅 #FFFFFF / 深 #222222，
/// washFill 浅 P3(0.929,0.929,0.984) α0.5 / 深 #3D3D41，
/// hairline 浅黑 α0.05 / 深白 α0.10。首页壳层（顶栏/dock/背景）
/// 按此对齐 Rex；内容区卡片/标题/评分仍按 YMBox。
enum RexSurface {
    static func pageBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .black
            : Color(.sRGB, red: 0.949, green: 0.949, blue: 0.969, opacity: 1)
    }
    static func groupedFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(.sRGB, red: 0.110, green: 0.110, blue: 0.118, opacity: 1)
            : Color(.sRGB, red: 0.949, green: 0.949, blue: 0.969, opacity: 1)
    }
    static func canvasFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(.sRGB, red: 0.133, green: 0.133, blue: 0.133, opacity: 1)
            : .white
    }
    static func washFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(.sRGB, red: 0.239, green: 0.239, blue: 0.255, opacity: 1)
            : Color(.displayP3, red: 0.929, green: 0.929, blue: 0.984, opacity: 0.5)
    }
    /// dock 选中 pill tint（用户 2026-12-12 纠正口径，例外于玻璃深色
    /// 固定）：纯透明灰色玻璃，Rex 口径——不带淡蓝（不用 washFill
    /// 浅值的蓝紫偏色），中性灰低透明度，真玻璃折射为主；深/浅主题
    /// 下都用这一档，不随主题翻转、不用深色 washFill 的不透明灰。
    static let selectionPillTint = Color(white: 0.82, opacity: 0.18)
    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.05)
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
    func trueGlass<S: InsettableShape>(in shape: S, interactive: Bool = false, tint: Color? = nil, clear: Bool = false) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            // Rex 同款：系统 Liquid Glass + tint 着色（其二进制含
            // GlassEffectContainer / Glass.tint / UIGlassContainerEffect）。
            let glass = (clear ? Glass.clear : Glass.regular).tint(tint)
            if interactive {
                glassEffect(glass.interactive(), in: shape)
                    .environment(\.colorScheme, .dark)
            } else {
                glassEffect(glass, in: shape)
                    .environment(\.colorScheme, .dark)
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
            .environment(\.colorScheme, .dark)
        }
    }

    /// 真玻璃胶囊：站点胶囊、右上角按钮组、dock 底栏共用。
    func glassCapsule(interactive: Bool = false, tint: Color? = nil, clear: Bool = false) -> some View {
        trueGlass(in: Capsule(), interactive: interactive, tint: tint, clear: clear)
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

    /// 玻璃形变身份（iOS 26 glassEffectID）：同一容器内同 id 的玻璃
    /// 在位置/尺寸变化时液态拉伸融合过渡（Rex dock 选中 pill 同款），
    /// 配合 matchedGeometryEffect + 弹性 spring 实现滑动形变；
    /// 低版本无此 API，原样返回，靠 matchedGeometry 滑动。
    @ViewBuilder
    func glassMorph<ID: Hashable>(id: ID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            glassEffectID(id, in: namespace)
        } else {
            self
        }
    }

    /// 真玻璃圆形按钮。`clear` 与 dock 同款透明玻璃。
    func glassCircle(interactive: Bool = true, clear: Bool = false) -> some View {
        trueGlass(in: Circle(), interactive: interactive, clear: clear)
    }
}

/// dock 底部留白分档：iOS 26 原生 TabView 栏占系统安全区、
/// 滚动内容自动避让，只留小间距；低版本悬浮自绘 dock 不占
/// 安全区，沿用各页原留白（legacy 参数）。
enum DockLayout {
    static func bottomInset(legacy: CGFloat) -> CGFloat {
        #if os(iOS)
        if #available(iOS 26.0, *) { return 12 }
        #endif
        return legacy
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
    }

    /// 扫光层：高光带横向扫过；减弱动态效果时不渲染。
    @ViewBuilder
    private var shimmer: some View {
        if !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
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
        }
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
    @State private var appeared = false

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
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { timeline in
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
            if let label {
                Text(label)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
        .scaleEffect(appeared ? 1 : 0.55)
        .onAppear {
            withAnimation(.spring(response: 0.55, dampingFraction: 0.55)) {
                appeared = true
            }
        }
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
