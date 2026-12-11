import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Hero 轮播：全宽、高 = 屏高×0.58 钳制 360–560，10s 自动无限循环，
/// 上滑模糊+视差，海报取色回传给首页背景，点击进详情。
struct HeroCarouselView: View {
    let videos: [Movie.Video]
    /// 容器（屏）高度，用于算 Hero 高。
    let containerHeight: CGFloat
    /// 首页滚动偏移（>0 为上滑），驱动模糊与视差。
    var scrollOffset: CGFloat = 0
    var onColorChange: (Color?) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 当前页在克隆数组中的位置（首尾各克隆一页实现无限循环）。
    @State private var position: Int?
    @State private var colorCache: [String: Color] = [:]

    private var height: CGFloat { min(560, max(360, containerHeight * 0.58)) }
    private var pages: [Movie.Video] {
        guard videos.count > 1, let first = videos.first, let last = videos.last else { return videos }
        return [last] + videos + [first]
    }
    private var currentIndex: Int {
        guard !videos.isEmpty else { return 0 }
        let pos = position ?? 1
        return min(max(pos - 1, 0), videos.count - 1)
    }
    private var currentVideo: Movie.Video? {
        videos.indices.contains(currentIndex) ? videos[currentIndex] : nil
    }
    private var blurRadius: CGFloat { min(18, max(0, scrollOffset) / 14) }
    private var parallax: CGFloat { min(max(scrollOffset, -80), 240) * 0.35 }

    var body: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 0) {
                    ForEach(Array(pages.enumerated()), id: \.offset) { _, video in
                        NavigationLink(value: video) {
                            page(video, width: geometry.size.width)
                        }
                        .buttonStyle(.plain)
                        .frame(width: geometry.size.width, height: height)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $position)
            .scrollDisabled(videos.count <= 1)
        }
        .frame(height: height)
        .clipped()
        .overlay(alignment: .bottomLeading) {
            if videos.count > 1 {
                HStack(spacing: 5) {
                    ForEach(videos.indices, id: \.self) { index in
                        Capsule()
                            .fill(index == currentIndex ? Color.white : Color.white.opacity(0.4))
                            .frame(width: index == currentIndex ? 18 : 6, height: 6)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 18)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: currentIndex)
                .allowsHitTesting(false)
            }
        }
        .onAppear {
            if position == nil { position = videos.count > 1 ? 1 : 0 }
            reportColor()
        }
        .onChange(of: position) { _, newValue in
            guard videos.count > 1, let newValue else { return }
            // 落到克隆页时无动画跳回真实页，形成无限循环。
            if newValue == 0 {
                DispatchQueue.main.async { position = videos.count }
            } else if newValue == videos.count + 1 {
                DispatchQueue.main.async { position = 1 }
            }
            reportColor()
        }
        .onChange(of: videos.map(\.resourceID)) { _, _ in
            position = videos.count > 1 ? 1 : 0
            reportColor()
        }
        // 10s 自动轮播；手动滑动改变 position 会重启计时。Reduce Motion 不自动播。
        .task(id: position) {
            guard videos.count > 1, !reduceMotion else { return }
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.6)) {
                position = (position ?? 1) + 1
            }
        }
    }

    private func page(_ video: Movie.Video, width: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            CachedAsyncImage(url: URL.posterURL(from: video.pic)) { image in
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

            LinearGradient(
                colors: [.clear, .black.opacity(0.35), .black.opacity(0.82)],
                startPoint: .center, endPoint: .bottom
            )
            LinearGradient(
                colors: [.black.opacity(0.35), .clear],
                startPoint: .top, endPoint: .center
            )

            VStack(alignment: .leading, spacing: 6) {
                Text(video.name)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                ratingRow(video)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, videos.count > 1 ? 36 : 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: width, height: height)
        .clipped()
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func ratingRow(_ video: Movie.Video) -> some View {
        let rating = Self.rating(from: video.note)
        let parts = [video.year, video.type, video.area]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if rating != nil || !parts.isEmpty || !video.note.isEmpty {
            HStack(spacing: 8) {
                if let rating {
                    HStack(spacing: 3) {
                        Image(systemName: "star.fill").font(.system(size: 12))
                        Text(String(format: "%.1f", rating))
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.yellow)
                }
                Text(parts.isEmpty ? video.note : parts.joined(separator: " · "))
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
            }
        }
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

    // MARK: - 海报取色（平均色近似，失败回退种子红）

    private func reportColor() {
        guard let video = currentVideo else { onColorChange(nil); return }
        if let cached = colorCache[video.resourceID] {
            onColorChange(cached)
            return
        }
        onColorChange(AppTheme.primary)
        guard let url = URL.posterURL(from: video.pic) else { return }
        Task { @MainActor in
            let image: PlatformImage?
            if let cached = ImageCache.shared.get(for: url) {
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
        // 压暗作背景底色，避免过亮抢内容。
        let darken = 0.62
        return Color(.sRGB,
                     red: Double(pixel[0]) / 255 * darken,
                     green: Double(pixel[1]) / 255 * darken,
                     blue: Double(pixel[2]) / 255 * darken,
                     opacity: 1)
    }
}
