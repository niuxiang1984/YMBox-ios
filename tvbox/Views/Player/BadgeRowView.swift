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
    @State private var finishedLoading = false

    private var taskKey: String {
        sources.joined(separator: "\u{1}") + "|\(store.revision)"
    }

    var body: some View {
        Group {
            if !badges.isEmpty, !(finishedLoading && images.isEmpty) {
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
            }
        }
        .task(id: taskKey) {
            await reload()
        }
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

    private func reload() async {
        finishedLoading = false
        let matched = await BadgeStore.shared.match(candidates: sources)
        guard !Task.isCancelled else { return }
        badges = matched
        // 已缓存图先出，缺的逐枚渲染补上（渲染器内部串行）。
        var loaded: [String: PlatformImage] = [:]
        for badge in matched {
            if let image = images[badge.id] {
                loaded[badge.id] = image
            }
        }
        images = loaded
        for badge in matched where loaded[badge.id] == nil {
            guard !Task.isCancelled else { return }
            if let image = await BadgeSVGRenderer.shared.image(for: badge.imageURL) {
                guard !Task.isCancelled else { return }
                images[badge.id] = image
            }
        }
        finishedLoading = true
        // 渲染结果进诊断：命中几枚、图标来源本地/网络、成败。
        let localCount = matched.filter { badge in
            BadgeSVGRenderer.localIconFileName(from: badge.imageURL)
                .map { BadgeSVGRenderer.bundledIconData(fileName: $0) != nil }
                ?? false
        }.count
        AppDiagnosticStore.shared.badgeSection +=
            "\n渲染 \(images.count)/\(matched.count) · 本地图标 \(localCount)"
            + " · 网络图标 \(matched.count - localCount)"
            + (images.count < matched.count
               ? " · 失败 \(matched.filter { images[$0.id] == nil }.map(\.name).joined(separator: ","))"
               : "")
    }
}
