import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Hero 轮播（对齐 Android HeroSpotlight，切换参考 YMBox-TV HeroImageView）：
/// 全宽、高 = 屏高×0.58 钳制 360–560 + 178 底部信息块，16s 自动无限循环；
/// 切换为交叉淡入淡出——旧图静止垫底，新图 450ms 减速 alpha 0→1、
/// scale 1.03→1 叠上（TV 版 FADE_MS/DecelerateInterpolator 口径），
/// Logo/标题/评分/圆点/取色底同步过渡；左右滑手势切张，点击进
/// 搜索页按片名搜索（用户 2026-12-12 纠正：热门推荐条目无详情
/// id，不进详情/跨源兜底，直接取片名聚合搜索）。
/// 海报长羽化淡入取色底，标题/评分/圆点居中落在羽化带上；
/// 上滑模糊+视差+图淡出，海报取色回传首页作单层底色。
struct HeroCarouselView: View {
    let videos: [Movie.Video]
    /// 容器（屏）高度，用于算 Hero 高。
    let containerHeight: CGFloat
    /// 容器（屏）宽度，用于算 Logo 宽上限（Rex：屏宽 70%）。
    let containerWidth: CGFloat
    /// 首页滚动偏移（>0 为上滑），驱动模糊与视差。
    var scrollOffset: CGFloat = 0
    var onColorChange: (Color?) -> Void = { _ in }
    /// 点击当前大海报：由首页打开全屏搜索页并按片名自动搜索。
    var onTap: (Movie.Video) -> Void = { _ in }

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
    /// 底部信息块高：Logo（110）+ 年份行 + 评分行 + 圆点
    /// （Rex 规格，用户 2026-12-12 选定第 3/4/5 条）。
    static let bottomBlockHeight: CGFloat = 178
    /// 总高 = 海报盒 + 底部块，羽化带贯穿到盒底与下方分区同色衔接。
    private var height: CGFloat { heroHeight + Self.bottomBlockHeight }
    /// 上滑过渡进度（Rex 双主题，用户 2026-12-12 选定第 6/12 条）：
    /// 整页底色、文字色、海报淡出、dock tint 共用同一进度，连续无跳变。
    /// 停顶为 0（海报取色深色底 + 白字），圆点上移到屏高 1/12
    /// 处为 1（浅色底渐变到白、文字变黑；深色底渐变到深灰、
    /// 文字一直白色）。终点口径对齐 YMBox Android
    /// backdropEndFraction（vc126：0.95×heroPx − 屏高/12，
    /// YMBox 当时按 Rex 改的机制）：底色/海报淡出/文字共用
    /// 同一 mix，羽化尾部与纯白底无硬边。smoothstep 缓入缓出。
    static func scrollTransitionProgress(scrollOffset: CGFloat,
                                         containerHeight: CGFloat) -> Double {
        let heroPx = min(560, max(360, containerHeight * 0.58)) + bottomBlockHeight
        guard heroPx > 0, containerHeight > 0 else { return 0 }
        let endScroll = max(heroPx * 0.95 - containerHeight / 12, heroPx * 0.4)
        let t = min(max(Double(scrollOffset / endScroll), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private var transitionProgress: Double {
        Self.scrollTransitionProgress(scrollOffset: scrollOffset,
                                      containerHeight: containerHeight)
    }

    /// 上滑变色（Rex 双主题）：浅色白→黑，深色一直白色不变。
    /// 与首页分区文字同进度（HomeView heroBackdropProgress 同源）。
    private var captionColor: Color {
        guard colorScheme != .dark else { return .white }
        return AnimatedMistBackground.blend(.white, .black,
                                            fraction: transitionProgress)
    }
    /// 海报图淡出：与底色/文字同一过渡进度，上滑视差中连续淡出。
    private var imageAlpha: Double {
        1 - transitionProgress * 0.9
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
                    Button {
                        onTap(currentVideo)
                    } label: {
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
        // 左右滑切张：SwiftUI DragGesture 在纵向 ScrollView +
        // NavigationLink 内会被滚动手势取消（simultaneous 版真机
        // 仍滑不动，2026-12-12 第二次报告），改 UIKit pan 直接挂
        // 祖先 UIScrollView 并行识别，触摸不拦截、点击照常进搜索。
        #if os(iOS)
        .overlay {
            HeroSwipeProbe { step in advance(by: step) }
                .allowsHitTesting(false)
        }
        #else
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
        #endif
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

    /// Hero 图源（Rex 封面样式）：iPhone 按首页封面样式（海报/横向
    /// 背景图），iPad 横宽（宽 ≥700）用横向背景图适配宽屏；海报取
    /// 与详情同图口径的选图（selectedPosterPath），无 TMDB 回退站点图。
    private func heroImageURL(_ video: Movie.Video, width: CGFloat) -> URL? {
        let match = tmdbCache[video.resourceID]
        let poster = match?.selectedPosterURL(name: video.name, size: "original")
        if width >= 700 || TmdbSettings.homeCoverStyle == 1 {
            return match?.backdropURL ?? poster ?? URL.posterURL(from: video.pic)
        }
        return poster ?? match?.backdropURL ?? URL.posterURL(from: video.pic)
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

    /// 底部信息块：Logo/标题（110 高占位居中）→ 年份 → 评分行 → 圆点，底距 10。
    @ViewBuilder
    private var caption: some View {
        if let video = currentVideo {
            VStack(spacing: 0) {
                // TMDB Logo 优先，无 Logo 回退文字标题（110 高占位不变）。
                // Rex 规格：Logo 宽上限屏宽 70%、高约 110，是画面主角。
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
                    .frame(maxWidth: containerWidth * 0.70, maxHeight: 110)
                    // 白 Logo 在浅色羽化底上靠暗投影保可读（内容仍 YMBox 规格）。
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.28),
                            radius: 6, y: 1)
                    .frame(maxWidth: .infinity)
                    .frame(height: 110)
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
                        .frame(height: 110)
                }
                // 年份行（Rex 元信息，用户选定第 4 条只加年份，
                // 不加引号标题）：无年份时留空占位，轮播时圆点不跳。
                Text(Self.yearText(from: video.year))
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(captionColor)
                    .lineLimit(1)
                    .frame(height: 22)
                    .padding(.top, 2)
                ratingRow(video)
                    .padding(.top, 4)
                if videos.count > 1 {
                    // Rex 圆点：10 个等大圆点直径 5、圆心距约 14，
                    // 选中纯白（随上滑变色同 captionColor）、未选
                    // 35% 透明，不拉长变形。
                    HStack(spacing: 9) {
                        ForEach(0..<indicatorCount, id: \.self) { index in
                            Circle()
                                .fill(captionColor.opacity(index == selectedIndicatorIndex ? 1 : 0.35))
                                .frame(width: 5, height: 5)
                        }
                    }
                    .padding(.top, 10)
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

    /// 年份文案：取 vod_year 中首个四位年份，无则留空占位。
    static func yearText(from year: String) -> String {
        let trimmed = year.trimmingCharacters(in: .whitespaces)
        if let range = trimmed.range(of: #"[12][0-9]{3}"#, options: .regularExpression) {
            return String(trimmed[range])
        }
        return " "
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
        let colorKey = video.resourceID + "|" + (heroImageURL(video, width: containerWidth)?.absoluteString ?? "")
        if let cached = colorCache[colorKey] {
            onColorChange(cached)
            return
        }
        onColorChange(Self.backdropTint(of: AppTheme.primary))
        // 取色源 = 当前展示的封面图本身（Rex 口径），不再取 backdrop 色。
        guard let url = heroImageURL(video, width: containerWidth) else { return }
        Task { @MainActor in
            let image: PlatformImage?
            if let cached = ImageCache.shared.get(forKey: url.absoluteString + "|420") {
                image = cached
            } else {
                image = try? await ImageLoader.shared.load(url: url)
            }
            guard let image, let color = Self.averageColor(of: image) else { return }
            colorCache[colorKey] = color
            if currentVideo?.resourceID == video.resourceID {
                onColorChange(color)
            }
        }
    }

    /// 海报主色 → 整页底色（Rex 口径）：海报取色的深色版——保色相、
    /// 明度钳制 0.30–0.52、饱和上限 0.38。停顶时整页泡在这个深色
    /// 调里（浅色主题亦然，Rex 视频实证），上滑再渐变到白/深灰；
    /// 旧 Android 口径明度可达 0.80，亮海报整页成米色淡雾，与 Rex
    /// 差距大（用户 2026-12-12 选定第 6 条）。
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
        let value = min(max(maxC * 1.15, 0.30), 0.52)
        let sat = min(saturation * 1.15, 0.38)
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

#if os(iOS)
/// Hero 横滑探针：零命中 overlay，只借其 UIView 沿父链找到祖先
/// UIScrollView，把 pan 手势挂到滚动视图上与滚动并行识别。
/// SwiftUI DragGesture 在 ScrollView 内会被滚动手势取消导致
/// onEnded 收不到（真机两次报告滑不动），UIKit pan 不受此限；
/// cancelsTouchesInView=false 保证点击按钮不受影响，
/// 起手位置须落在 Hero 区域内才切张，下方货架横滑不误触。
private struct HeroSwipeProbe: UIViewRepresentable {
    var onSwipe: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSwipe: onSwipe) }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.onSwipe = onSwipe
        uiView.coordinator = context.coordinator
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }
        func attachIfNeeded() {
            guard window != nil else { return }
            coordinator?.attach(from: self)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onSwipe: (Int) -> Void
        private weak var scrollView: UIScrollView?
        private weak var probeView: UIView?
        private var pan: UIPanGestureRecognizer?
        private var startInHero = false

        init(onSwipe: @escaping (Int) -> Void) { self.onSwipe = onSwipe }

        func attach(from probe: UIView) {
            probeView = probe
            guard pan == nil else { return }
            var node: UIView? = probe.superview
            while let current = node, !(current is UIScrollView) {
                node = current.superview
            }
            guard let scroll = node as? UIScrollView else { return }
            scrollView = scroll
            // 横滑时锁定方向，避免页面跟着上下漂。
            scroll.isDirectionalLockEnabled = true
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            recognizer.delegate = self
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            scroll.addGestureRecognizer(recognizer)
            pan = recognizer
        }

        func detach() {
            if let pan { scrollView?.removeGestureRecognizer(pan) }
            pan = nil
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let probeView else { return }
            switch recognizer.state {
            case .began:
                let location = recognizer.location(in: probeView)
                startInHero = probeView.bounds.contains(location)
            case .ended:
                guard startInHero, let scrollView else { return }
                let translation = recognizer.translation(in: scrollView)
                let dx = translation.x
                let dy = translation.y
                guard abs(dx) > 30, abs(dx) > abs(dy) * 1.2 else { return }
                onSwipe(dx < 0 ? 1 : -1)
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
#endif
