import SwiftUI
import Foundation

// MARK: - Animated Mist Background

/// 动画渐变 + 游走红雾背景（对齐 Android 首页背景，18 秒周期）。
///
/// - 底色随明暗模式变化；纯黑深色开启且处于深色模式时为纯黑底。
/// - `heroColor` 非 nil 时，底色向该色过渡（首页 Hero 海报取色用）。
/// - 开启「减弱动态效果」时红雾静止在固定位置。
/// - 自身绑定种子色与纯黑开关的 `@AppStorage`，设置变化即时重绘。
struct AnimatedMistBackground: View {
    /// Hero 取色；非 nil 时底色向该色过渡。
    var heroColor: Color? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    @AppStorage(AppTheme.pureBlackStorageKey) private var pureBlackDark = false

    /// 红雾游走周期（秒）。
    private static let mistPeriod: Double = 18

    init(heroColor: Color? = nil) {
        self.heroColor = heroColor
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                baseColor

                if let heroColor {
                    // Hero 取色层：颜色变化时平滑过渡。
                    heroColor
                        .opacity(colorScheme == .dark ? 0.45 : 0.30)
                        .animation(.easeInOut(duration: 0.6), value: heroColorKey)
                }

                mistLayer(size: geometry.size)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 底色：纯黑深色优先，其次按明暗取种子色微染的底。
    private var baseColor: Color {
        if colorScheme == .dark {
            return pureBlackDark ? .black : AppTheme.shadedPrimary(0.16)
        }
        return AppTheme.lightenedPrimary(0.94)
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
            mistBlob(color: AppTheme.primary, diameter: diameter)
                .opacity(mistOpacity)
                .position(
                    x: size.width * (0.22 + 0.20 * sin(angle)),
                    y: size.height * (0.16 + 0.14 * cos(angle * 0.9))
                )
            mistBlob(color: AppTheme.lightenedPrimary(0.35), diameter: diameter * 0.85)
                .opacity(mistOpacity * 0.8)
                .position(
                    x: size.width * (0.82 + 0.16 * cos(angle * 1.1)),
                    y: size.height * (0.34 + 0.18 * sin(angle * 0.8))
                )
            mistBlob(color: AppTheme.shadedPrimary(0.7), diameter: diameter * 0.95)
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

// MARK: - Glass Capsule

extension View {
    /// 玻璃胶囊：超薄材质底 + 细描边，供浮动按钮、筛选条等使用。
    func glassCapsule() -> some View {
        background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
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
