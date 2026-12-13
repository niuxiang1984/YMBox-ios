import SwiftUI

/// 左下媒体徽章行（对齐 YMBox Android PlayerBadges.PlayerBadgeRow）：
/// Logo 下方一排，高度 22（字号量级 ×1.5 的 iOS 适配），间距 4，
/// 图标只约束高度、宽度按自身比例、上限高 ×6。
/// 图标为 SVG 真渲染图（BadgeSVGRenderer）；渲染失败的徽章隐藏，
/// 不显文字徽章；全部失败整行不占高。
struct BadgeRowView: View {
    /// 匹配候选串（片源元数据 + 标题 + 分辨率 + 原始地址 + 运行时事实）。
    let sources: [String]

    @ObservedObject private var store = BadgeStore.shared
    @State private var badges: [MediaBadge] = []
    @State private var images: [String: PlatformImage] = [:]

    private var taskKey: String {
        Self.stableTaskKey(sources: sources, revision: store.revision)
    }

    /// 稳定键：抹掉候选里的易变数值（遥测码率/帧率/音频码率
    /// 逐秒抖动）。旧版候选一变就重启 .task，匹配+串行渲染
    /// 被反复取消，徽章永远落不了地、诊断永远「匹配中」。
    /// 真正的事实变化（分辨率/编码/声道/标题）仍触发重匹配，
    /// 匹配本身仍用完整候选。
    /// 易变数值正则只编译一次：taskKey 在 body 求值时算，
    /// 播放中 body 随进度 tick 高频重算，逐次编译正则
    /// 是纯主线程浪费（起播期尤甚）。
    private static let volatileRegex = try? NSRegularExpression(
        pattern: #"[0-9]+(\.[0-9]+)?\s*(Mbps|kbps|fps)"#,
        options: [.caseInsensitive])

    static func stableTaskKey(sources: [String], revision: Int) -> String {
        let volatile = volatileRegex
        let normalized = sources.map { source -> String in
            guard let volatile else { return source }
            return volatile.stringByReplacingMatches(
                in: source,
                range: NSRange(source.startIndex..., in: source),
                withTemplate: "")
        }
        return normalized.joined(separator: "\u{1}") + "|\(revision)"
    }

    var body: some View {
        // 后台 match → 逐枚取图（本地预渲染 PNG / 远程 SVG
        // 渲染转 PNG 缓存 / 远程位图直解，BadgeSVGRenderer）。
        // 旧版只显本地 PNG 命中的徽章，其他包图标全被过滤；
        // 且 frame(maxWidth:132) 让每枚占满 132 宽、间距看似
        // 很开。现按图片真实宽高比定宽，间距恒 4。
        // 恒占高 22 保证 .task 挂载。
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(badges) { badge in
                if let image = images[badge.id] {
                    badgeImage(image, name: badge.name)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(height: 22, alignment: .bottomLeading)
        .clipped()
        .task(id: taskKey) {
            let matched = await BadgeStore.shared.matchBadges(candidates: sources)
            badges = matched
            // 逐枚取图上屏：本地 PNG 立即命中，远程 SVG
            // 下载+渲染转 PNG 后补上（渲染器内有内存/磁盘缓存）。
            for badge in matched {
                if Task.isCancelled { return }
                if let image = await BadgeSVGRenderer.shared.image(for: badge.imageURL) {
                    images[badge.id] = image
                }
            }
        }
    }

    /// 显示宽按真实宽高比（高 22，上限 132=高×6 同 Android）。
    private static func displayWidth(for image: PlatformImage) -> CGFloat {
        guard image.size.height > 0 else { return 22 }
        return min(132, max(8, 22 * image.size.width / image.size.height))
    }

    @ViewBuilder
    private func badgeImage(_ image: PlatformImage, name: String) -> some View {
        #if os(macOS)
        Image(nsImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(height: 22)
            .frame(maxWidth: 132, alignment: .leading)
            .accessibilityLabel(name)
        #else
        Image(uiImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(height: 22)
            .frame(maxWidth: 132, alignment: .leading)
            .accessibilityLabel(name)
        #endif
    }

}
