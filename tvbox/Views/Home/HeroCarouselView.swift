import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Hero 轮播（对齐 Android HeroSpotlight，切换参考 YMBox-TV HeroImageView）：
/// 全宽、高 = 屏高×0.58 钳制 360–560 + 116 底部信息块，16s 自动无限循环；
/// 切换为交叉淡入淡出——旧图静止垫底，新图 450ms 减速 alpha 0→1、
/// scale 1.03→1 叠上（TV 版 FADE_MS/DecelerateInterpolator 口径），
/// Logo/标题/评分/圆点/取色底同步过渡；左右滑手势切张，点击进详情。
/// 海报长羽化淡入取色底，标题/评分/圆点居中落在羽化带上；
/// 上滑模糊+视差+图淡出，海报取色回传首页作单层底色。
struct HeroCarouselView: View {
    let videos: [Movie.Video]
    /// 容器（屏）高度，用于算 Hero 高。
    let containerHeight: CGFloat
    /// 首页滚动偏移（>0 为上滑），驱动模糊与视差。
    var scrollOffset: CGFloat = 0
    var onColorChange: (Color?) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    /// 当前展示下标（淡入淡出无限循环，取模回绕，无克隆页）。
    @State private var currentIndex: Int = 0
    /// 淡入期间垫底的旧图下标（TV 版 heroBgUnder 静止垫底），动画结束清除。
    @State private var underlayIndex: Int?
    /// 新图淡入进度（alpha 0→1、scale 1.03→1 同步）。
    @State private var incomingOpacity: Double = 1
    @State private var incomingScale: CGFloat = 1
    /// 切换代次：快速连滑时作废上一轮的垫底清除。
    @State private var fadeGeneration: Int = 0
    @State private var colorCache: [String: Color] = [:]
    /// TMDB 匹配缓存（resourceID → 结果），背景/Logo/评分增强，失败回退站点数据。
    @State private var tmdbCache: [String: TmdbMatch] = [:]

    /// 海报盒高（不含底部信息块）。
    private var heroHeight: CGFloat { min(560, max(360, containerHeight * 0.58)) }
    /// Android HeroSpotlightBottomBlockHeight：标题/评分/圆点所在的底部块。
    static let bottomBlockHeight: CGFloat = 116
    /// 总高 = 海报盒 + 底部块，羽化带贯穿到盒底与下方分区同色衔接。
    private var height: CGFloat { heroHeight + Self.bottomBlockHeight }
    /// 上滑进度（0 停顶，1 海报盒整体滑出）。
    private var scrollFraction: CGFloat { min(max(scrollOffset / max(height, 1), 0), 1) }
    /// 文字白→主色切换点：圆点越过屏幕中线（Android homeTextSwitchFraction）。
    private var textSwitchFraction: CGFloat {
        let heroPx = height
        guard heroPx > 0, containerHeight > 0 else { return 0.30 }
        return min(max((heroPx * 0.95 - containerHeight * 0.5) / heroPx, 0.02), 0.90)
    }
    /// 上滑变色（Rex 连续口径）：切换点前后各 12% 窗口 smoothstep
    /// 插值白→主色（浅黑/深白），与首页顶栏/分区文字同进度。
    private var captionColor: Color {
        let t = min(max((Double(scrollFraction) - (Double(textSwitchFraction) - 0.12)) / 0.24, 0), 1)
        let smooth = t * t * (3 - 2 * t)
        let target: Color = colorScheme == .dark ? .white : .black
        return AnimatedMistBackground.blend(.white, target, fraction: smooth)
    }
    /// 海报图淡出：与底色插值同一终点（圆点到屏高 1/12），起淡 0.08 铺满窗口。
    private var imageAlpha: Double {
        let end = min(max((height * 0.95 - containerHeight / 12) / max(height, 1), 0.02), 0.90)
        let mix = min(max(scrollFraction / end, 0), 1)
        let fade = min(max((mix - 0.08) / 0.92, 0), 1)
        return 1 - Double(fade)
    }
    private var underlayVideo: Movie.Video? {
        guard let underlayIndex, videos.indices.contains(underlayIndex) else { return nil }
        return videos[underlayIndex]
    }
    private var currentVideo: Movie.Video? {
        videos.indices.contains(currentIndex) ? videos[currentIndex] : nil
    }
    /// 圆点最多显示 10 个：20 张轮播时每 2 张映射到同一个圆点。
    private var indicatorCount: Int { min(10, videos.count) }
    private var selectedIndicatorIndex: Int {
        guard indicatorCount > 0, !videos.isEmpty else { return 0 }
        return min(indicatorCount - 1, currentIndex * indicatorCount / videos.count)
    }
    private var blurRadius: CGFloat { min(18, max(0, scrollOffset) / 14) }
    private var parallax: CGFloat { min(max(scrollOffset, -80), 240) * 0.35 }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // 旧图静止垫底（TV 版 heroBgUnder），新图在其上淡入。
                if let underlayVideo {
                    page(underlayVideo, width: geometry.size.width)
                }
                if let currentVideo {
                    NavigationLink(value: currentVideo) {
                        page(currentVideo, width: geometry.size.width)
                    }
                    .buttonStyle(.plain)
                    .opacity(incomingOpacity)
                    .scaleEffect(incomingScale)
                }
            }
            .frame(width: geometry.size.width, height: height)
            .clipped()
            .contentShape(Rectangle())
        }
        .frame(height: height)
        .clipped()
        .overlay(alignment: .bottom) {
            caption
                // 字幕层不吃触摸，否则底部区域横滑被它吞掉（真机反馈滑不动）。
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        // 左右滑切张：挂在含字幕层的整块上 simultaneous 并行识别，
        // 横向占优才切张、不抢纵向滚动；旧版挂内层 ZStack 且字幕层
        // 盖住底部，NavigationLink 按压+滚动取消后 onEnded 收不到。
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onEnded { value in
                    guard videos.count > 1 else { return }
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard abs(dx) > 30, abs(dx) > abs(dy) * 1.2 else { return }
                    advance(by: dx < 0 ? 1 : -1)
                }
        )
        .onAppear {
            reportColor()
            loadTmdb()
        }
        .onChange(of: videos.map(\.resourceID)) { _, _ in
            currentIndex = 0
            underlayIndex = nil
            incomingOpacity = 1
            incomingScale = 1
            reportColor()
            loadTmdb()
        }
        .task { loadTmdb() }
        // 16s 自动轮播；手动切张改变 currentIndex 会重启计时。Reduce Motion 不自动播。
        .task(id: currentIndex) {
            guard videos.count > 1, !reduceMotion else { return }
            try? await Task.sleep(nanoseconds: 16_000_000_000)
            guard !Task.isCancelled else { return }
            advance(by: 1)
        }
    }

    /// 交叉淡入淡出切张（TV 版 HeroImageView.setHeroBitmap）：
    /// 旧图垫底静止，新图 450ms 减速 alpha 0→1、scale 1.03→1。
    private func advance(by step: Int) {
        guard videos.count > 1 else { return }
        let next = (currentIndex + step + videos.count) % videos.count
        guard next != currentIndex else { return }
        fadeGeneration += 1
        let generation = fadeGeneration
        if reduceMotion {
            underlayIndex = nil
            currentIndex = next
            incomingOpacity = 1
            incomingScale = 1
        } else {
            underlayIndex = currentIndex
            incomingOpacity = 0
            incomingScale = 1.03
            // 同一动画事务内换下标+淡入：海报、Logo/标题/评分/圆点同步过渡。
            withAnimation(.easeOut(duration: 0.45)) {
                currentIndex = next
                incomingOpacity = 1
                incomingScale = 1
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 490_000_000)
                guard fadeGeneration == generation else { return }
                underlayIndex = nil
            }
        }
        reportColor()
        loadTmdb()
    }

    /// Hero 图源：横宽盒用 backdrop，竖屏用海报 original（Android heroPosterSize）。
    private func heroImageURL(_ video: Movie.Video, width: CGFloat) -> URL? {
        let match = tmdbCache[video.resourceID]
        if width > height {
            return match?.backdropURL ?? match?.fullPosterURL ?? URL.posterURL(from: video.pic)
        }
        return match?.fullPosterURL ?? match?.backdropURL ?? URL.posterURL(from: video.pic)
    }

    private func page(_ video: Movie.Video, width: CGFloat) -> some View {
        ZStack {
            // Android 口径：竖屏 Hero 用竖版海报 FULL(original)，横屏才用
            // backdrop w1280；旧版竖屏裁 backdrop 横图必然糊。解码 1600。
            CachedAsyncImage(url: heroImageURL(video, width: width), maxPixelSize: 1600) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle().fill(AppTheme.primary.opacity(0.35))
                    .overlay(Image(systemName: "film.fill")
                        .font(.system(size: 44)).foregroundStyle(.white.opacity(0.5)))
            }
            .frame(width: width, height: height + 80)
            .clipped()
            .offset(y: parallax - 40)
            .blur(radius: blurRadius)
            .opacity(imageAlpha)
            // 长羽化蒙版：海报细节自盒高约 55–60% 起缓入缓出淡进取色底，
            // 盒底完全透明，下方分区与羽化尾部同色，不露硬边（Android vc117）。
            .mask(featherMask)

            // 顶栏可读性：仅顶部一层极淡暗渐变，不压海报主体。
            LinearGradient(
                colors: [.black.opacity(0.22), .clear],
                startPoint: .top, endPoint: .center
            )
            .allowsHitTesting(false)
        }
        .frame(width: width, height: height)
        .clipped()
        .contentShape(Rectangle())
    }

    /// 羽化曲线（Android HeroLongFadeProfile）：alpha 为底色覆盖度，蒙版取
    /// 1-alpha。羽化带延长到 320 且 alpha 在 88% 处先到 1、尾部整段完全
    /// 透明——底部露出与下方分区完全相同的取色底+红雾，不留硬切分割线
    /// （真机反馈：原 200 带在圆点下硬切到米色底）。
    private var featherMask: LinearGradient {
        let start = min(max(1 - 320 / max(height, 1), 0.28), 0.55)
        let profile: [(CGFloat, CGFloat)] = [
            (0, 0.02), (0.14, 0.07), (0.30, 0.18), (0.46, 0.34),
            (0.62, 0.55), (0.76, 0.78), (0.88, 1), (1, 1),
        ]
        var stops: [Gradient.Stop] = [Gradient.Stop(color: .white, location: 0)]
        for (position, alpha) in profile {
            let location = start + (1 - start) * position
            stops.append(Gradient.Stop(color: .white.opacity(1 - alpha), location: location))
        }
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }

    /// 底部信息块：标题（84 高占位居中）→ 评分行 → 圆点，底距 10。
    @ViewBuilder
    private var caption: some View {
        if let video = currentVideo {
            VStack(spacing: 0) {
                // TMDB Logo 优先，无 Logo 回退文字标题（84 高占位不变）。
                if let logoURL = tmdbCache[video.resourceID]?.logoURL {
                    CachedAsyncImage(url: logoURL, maxPixelSize: 800) { image in
                        image.resizable().aspectRatio(contentMode: .fit)
                    } placeholder: {
                        // Logo 加载中/失败先显文字标题，不留空白（真机反馈时有时无）。
                        Text(video.name)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(captionColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: 260, maxHeight: 64)
                    // 白 Logo 在浅色羽化底上靠暗投影保可读（内容仍 YMBox 规格）。
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.28),
                            radius: 6, y: 1)
                    .frame(maxWidth: .infinity)
                    .frame(height: 84)
                    .padding(.horizontal, 24)
                } else {
                    Text(video.name)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(captionColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .frame(maxWidth: .infinity)
                        .frame(height: 84)
                }
                ratingRow(video)
                    .padding(.top, 2)
                if videos.count > 1 {
                    HStack(spacing: 6) {
                        ForEach(0..<indicatorCount, id: \.self) { index in
                            Capsule()
                                .fill(captionColor.opacity(index == selectedIndicatorIndex ? 1 : 0.24))
                                .frame(width: index == selectedIndicatorIndex ? 18 : 6, height: 6)
                        }
                    }
                    .padding(.top, 8)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: selectedIndicatorIndex)
                }
            }
            .padding(.bottom, 10)
            .id(currentIndex)
            .transition(.opacity)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.45), value: currentIndex)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(video.name)
        }
    }

    /// 评分行（Android ScoreBadges）：豆瓣 + TMDB 双徽标，图标高 11、字 12 medium；
    /// iOS 无 TMDB 数据，TMDB 只显徽标（同 Android 无分时形态），豆瓣分取备注解析。
    @ViewBuilder
    private func ratingRow(_ video: Movie.Video) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                Text("豆")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 11, height: 11)
                    .background(RoundedRectangle(cornerRadius: 2.5).fill(Color(.sRGB, red: 0, green: 0.71, blue: 0.11, opacity: 1)))
                if let rating = Self.rating(from: video.note) {
                    Text(String(format: "%.1f", rating))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(captionColor)
                }
            }
            HStack(spacing: 3) {
                Text("TMDB")
                    .font(.system(size: 7, weight: .heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 3)
                    .frame(height: 11)
                    .background(RoundedRectangle(cornerRadius: 2.5).fill(Color(.sRGB, red: 0.05, green: 0.72, blue: 0.65, opacity: 1)))
                if let tmdbRating = tmdbCache[video.resourceID]?.ratingText {
                    Text(tmdbRating)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(captionColor)
                }
            }
        }
        .frame(height: 13)
    }

    /// 从 note 解析评分数字（如 "8.5分"、"豆瓣 8.5"）；无合理数字返回 nil。
    static func rating(from note: String) -> Double? {
        let pattern = #"(?<![0-9.])(10(?:\.0)?|[0-9]\.[0-9])(?![0-9])"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: note, range: NSRange(note.startIndex..., in: note)),
              let range = Range(match.range(at: 1), in: note),
              let value = Double(note[range]), value > 0, value <= 10 else { return nil }
        return value
    }

    // MARK: - TMDB 增强（当前页 + 下一页预取，失败静默回退）

    private func loadTmdb() {
        guard TmdbSettings.isActive, !videos.isEmpty else { return }
        let indices = [currentIndex, (currentIndex + 1) % videos.count]
        for index in Set(indices) {
            let video = videos[index]
            guard tmdbCache[video.resourceID] == nil else { continue }
            Task { @MainActor in
                if let match = await TmdbService.shared.match(name: video.name, year: video.year) {
                    tmdbCache[video.resourceID] = match
                    if currentVideo?.resourceID == video.resourceID {
                        reportColor()
                    }
                }
            }
        }
    }

    // MARK: - 海报取色（平均色近似，失败回退种子红）

    private func reportColor() {
        guard let video = currentVideo else { onColorChange(nil); return }
        if let cached = colorCache[video.resourceID] {
            onColorChange(cached)
            return
        }
        onColorChange(Self.backdropTint(of: AppTheme.primary))
        guard let url = tmdbCache[video.resourceID]?.backdropURL
            ?? URL.posterURL(from: video.pic) else { return }
        Task { @MainActor in
            let image: PlatformImage?
            if let cached = ImageCache.shared.get(forKey: url.absoluteString + "|420") {
                image = cached
            } else {
                image = try? await ImageLoader.shared.load(url: url)
            }
            guard let image, let color = Self.averageColor(of: image) else { return }
            colorCache[video.resourceID] = color
            if currentVideo?.resourceID == video.resourceID {
                onColorChange(color)
            }
        }
    }

    /// 海报主色 → 底色（Android heroBackdropTintOf）：抬明度、收饱和、保色相，
    /// 明度钳制 0.30–0.80、饱和上限 0.26，暗海报保留暗、亮海报成淡雾色。
    static func backdropTint(of color: Color) -> Color {
        let (r, g, b) = AnimatedMistBackground.components(of: color)
        return backdropTint(red: r, green: g, blue: b)
    }

    static func backdropTint(red r: Double, green g: Double, blue b: Double) -> Color {
        let maxC = max(r, g, b), minC = min(r, g, b), delta = maxC - minC
        var hue = 0.0
        if delta > 0 {
            if maxC == r { hue = 60 * ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
            else if maxC == g { hue = 60 * ((b - r) / delta + 2) }
            else { hue = 60 * ((r - g) / delta + 4) }
            if hue < 0 { hue += 360 }
        }
        let saturation = maxC == 0 ? 0 : delta / maxC
        let value = min(max(maxC * 1.75, 0.30), 0.80)
        let sat = min(saturation, 0.26)
        let c = value * sat
        let x = c * (1 - abs((hue / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = value - c
        let (rr, gg, bb): (Double, Double, Double)
        switch hue {
        case ..<60: (rr, gg, bb) = (c, x, 0)
        case ..<120: (rr, gg, bb) = (x, c, 0)
        case ..<180: (rr, gg, bb) = (0, c, x)
        case ..<240: (rr, gg, bb) = (0, x, c)
        case ..<300: (rr, gg, bb) = (x, 0, c)
        default: (rr, gg, bb) = (c, 0, x)
        }
        return Color(.sRGB, red: rr + m, green: gg + m, blue: bb + m, opacity: 1)
    }

    private static func averageColor(of image: PlatformImage) -> Color? {
        #if os(macOS)
        var rect = CGRect(x: 0, y: 0, width: image.size.width, height: image.size.height)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        #else
        guard let cgImage = image.cgImage else { return nil }
        #endif
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return backdropTint(red: Double(pixel[0]) / 255,
                            green: Double(pixel[1]) / 255,
                            blue: Double(pixel[2]) / 255)
    }
}
