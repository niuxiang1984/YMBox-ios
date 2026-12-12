import SwiftUI
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Animated Mist Background

/// 动画渐变 + 游走红雾背景（对齐 Android 首页背景，18 秒周期）。
///
/// - 底色随明暗模式变化；纯黑深色开启且处于深色模式时为纯黑底。
/// - `heroColor` 非 nil 时，底色向该色过渡（首页 Hero 海报取色用）。
/// - 开启「减弱动态效果」时红雾静止在固定位置。
/// - 自身绑定种子色与纯黑开关的 `@AppStorage`，设置变化即时重绘。
struct AnimatedMistBackground: View {
    /// Hero 海报取色底（已按 Android heroBackdropTintOf 拉亮收饱和）。
    /// 非 nil 时整页只有这一层底色：Hero 羽化尾部与下方分区同色，无硬边。
    var heroColor: Color? = nil
    /// 上滑进度 0→1：底色由海报取色插值到主题底色（Android vc120 单层机制）。
    var heroProgress: Double = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    @AppStorage(AppTheme.pureBlackStorageKey) private var pureBlackDark = false

    /// 红雾游走周期（秒）。
    private static let mistPeriod: Double = 18

    init(heroColor: Color? = nil, heroProgress: Double = 0) {
        self.heroColor = heroColor
        self.heroProgress = min(max(heroProgress, 0), 1)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // 单层底色：取色底随上滑插值到主题底，换页时颜色平滑转过去。
                resolvedBaseColor
                    .animation(.easeInOut(duration: 0.42), value: heroColorKey)

                mistLayer(size: geometry.size)
                    .opacity(heroColor == nil ? 1 : 0.55 * (1 - heroProgress))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 主题底色：纯黑深色优先，其次按明暗取种子色微染的底。
    private var themeBaseColor: Color {
        if colorScheme == .dark {
            return pureBlackDark ? .black : Color(.sRGB, red: 0.13, green: 0.094, blue: 0.125, opacity: 1)
        }
        return Color(.sRGB, red: 0.99, green: 0.985, blue: 0.99, opacity: 1)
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

    /// 红雾层：三团径向渐变雾气按李萨如轨迹游走，周期 18 秒。
    @ViewBuilder
    private func mistLayer(size: CGSize) -> some View {
        if reduceMotion {
            mistBlobs(size: size, phase: 0.18)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { timeline in
                let elapsed = timeline.date.timeIntervalSinceReferenceDate
                let phase = elapsed.truncatingRemainder(dividingBy: Self.mistPeriod) / Self.mistPeriod
                mistBlobs(size: size, phase: phase)
            }
        }
    }

    private func mistBlobs(size: CGSize, phase: Double) -> some View {
        let angle = phase * 2 * Double.pi
        let diameter = max(size.width, size.height) * 1.15
        let mistOpacity = colorScheme == .dark ? 0.34 : 0.20
        // 引用 seedColorHex 使种子色变化时本视图重绘（AppTheme.primary 本身非响应式）。
        _ = seedColorHex
        return ZStack {
            mistBlob(color: heroColor ?? AppTheme.primary, diameter: diameter)
                .opacity(mistOpacity)
                .position(
                    x: size.width * (0.22 + 0.20 * sin(angle)),
                    y: size.height * (0.16 + 0.14 * cos(angle * 0.9))
                )
            mistBlob(color: heroColor.map { Self.blend($0, .white, fraction: 0.35) } ?? AppTheme.lightenedPrimary(0.35), diameter: diameter * 0.85)
                .opacity(mistOpacity * 0.8)
                .position(
                    x: size.width * (0.82 + 0.16 * cos(angle * 1.1)),
                    y: size.height * (0.34 + 0.18 * sin(angle * 0.8))
                )
            mistBlob(color: heroColor.map { Self.blend($0, .black, fraction: 0.25) } ?? AppTheme.shadedPrimary(0.7), diameter: diameter * 0.95)
                .opacity(mistOpacity * 0.65)
                .position(
                    x: size.width * (0.45 + 0.26 * sin(angle * 0.7 + 1.7)),
                    y: size.height * (0.88 + 0.10 * cos(angle * 1.3))
                )
        }
    }

    private func mistBlob(color: Color, diameter: CGFloat) -> some View {
        RadialGradient(
            colors: [color, color.opacity(0)],
            center: .center,
            startRadius: 0,
            endRadius: diameter / 2
        )
        .frame(width: diameter, height: diameter)
    }
}

extension View {
    /// 整页主题背景：动画渐变 + 红雾，深/浅/纯黑三态与首页一致
    /// （对齐 Android 各页背景）。设置/记录/追剧/收藏/历史/下载等
    /// 页面统一用它，不再用满饱和种子色渐变或静态底色。
    func themedPageBackground() -> some View {
        background { AnimatedMistBackground().ignoresSafeArea() }
    }
}

// MARK: - True Glass（真玻璃，参考 Rex / iOS 26 Liquid Glass）

extension View {
    /// 真玻璃表面：iOS/macOS 26 用系统 Liquid Glass（折射+高光+交互形变），
    /// 低版本回退超薄材质 + 顶部高光描边 + 内阴影 + 柔和投影，模拟玻璃厚度。
    /// 部署目标 iOS 17，故必须运行时分流，不能直接写死 glassEffect。
    @ViewBuilder
    func trueGlass<S: InsettableShape>(in shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            // Rex 同款：系统 Liquid Glass + tint 着色（其二进制含
            // GlassEffectContainer / Glass.tint / UIGlassContainerEffect）。
            if interactive {
                glassEffect(.regular.tint(tint).interactive(), in: shape)
            } else {
                glassEffect(.regular.tint(tint), in: shape)
            }
        } else {
            background {
                shape.fill(.ultraThinMaterial)
                    .overlay {
                        // 玻璃体微染：上亮下透，压住材质的灰感。
                        shape.fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.22), Color.white.opacity(0.05), Color.black.opacity(0.04)],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                        if let tint {
                            shape.fill(tint.opacity(0.55))
                        }
                    }
                    .overlay {
                        // 顶部高光边：光从上沿打进玻璃的亮线，向下渐隐。
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.85), Color.white.opacity(0.18), Color.white.opacity(0.35)],
                                startPoint: .top, endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                    }
                    .overlay {
                        // 内阴影：下沿暗线，做出玻璃厚度与悬浮感。
                        shape.strokeBorder(Color.black.opacity(0.16), lineWidth: 2)
                            .blur(radius: 2)
                            .offset(y: 1.5)
                            .clipShape(shape)
                    }
                    .shadow(color: .black.opacity(0.16), radius: 14, y: 5)
                    .allowsHitTesting(false)
            }
        }
    }

    /// 真玻璃胶囊：站点胶囊、右上角按钮组、dock 底栏共用。
    func glassCapsule(interactive: Bool = false, tint: Color? = nil) -> some View {
        trueGlass(in: Capsule(), interactive: interactive, tint: tint)
    }

    /// 玻璃容器（Rex 同款 GlassEffectContainer）：容器内多块玻璃
    /// 共享折射采样、靠近时液态融合；低版本无此概念，原样返回。
    @ViewBuilder
    func glassContainer(spacing: CGFloat? = nil) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { self }
        } else {
            self
        }
    }

    /// 真玻璃圆形按钮。
    func glassCircle(interactive: Bool = true) -> some View {
        trueGlass(in: Circle(), interactive: interactive)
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
