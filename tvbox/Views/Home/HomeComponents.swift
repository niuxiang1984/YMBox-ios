import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - 网格规格

enum HomeGrid {
    /// 网格 3 列、横距 12（macOS 窗口宽，改自适应列宽避免卡片过大）。
    static var columns: [GridItem] {
        #if os(iOS)
        Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)
        #else
        [GridItem(.adaptive(minimum: 160, maximum: 220), spacing: 12)]
        #endif
    }
    static let horizontalPadding: CGFloat = 16
    static let rowSpacing: CGFloat = 16
    /// 首页普通模式网格（用户 2026-12-21 选定）：
    /// 手机竖屏固定四列均分，卡宽随屏宽推导
    /// （440pt 屏：(440-32 边距-36 间距)/4 = 93，海报 93×139.5）；
    /// 手机横屏（宽 ≥600）保持货架 110 固定宽自适应列，
    /// 防四列均分把卡片撑得过大； iPad 144×216 固定宽
    /// 自适应列不变。间距 12、边距 16。
    /// macOS 保持原自适应列宽。分类列表页仍用 `columns`，
    /// 不在此口径内。
    static func normalModeColumns(isPad: Bool,
                                  availableWidth: CGFloat = 0) -> [GridItem] {
        #if os(iOS)
        if isPad || availableWidth >= 600 {
            let width = shelfCardWidth(isPad: isPad)
            return [GridItem(.adaptive(minimum: width, maximum: width),
                             spacing: 12)]
        }
        return Array(repeating: GridItem(.flexible(), spacing: 12),
                     count: 4)
        #else
        return columns
        #endif
    }
    /// 普通模式竖卡宽（与 `normalModeColumns` 同口径，供单测对账）：
    /// 手机竖屏四列均分推导，横屏 110，iPad 144。
    static func normalModeCardWidth(isPad: Bool,
                                    availableWidth: CGFloat) -> CGFloat {
        if isPad { return shelfCardWidth(isPad: true) }
        if availableWidth >= 600 { return shelfCardWidth(isPad: false) }
        return (availableWidth - horizontalPadding * 2 - 12 * 3) / 4
    }
    static var normalModeColumns: [GridItem] {
        normalModeColumns(isPad: isPadDevice)
    }
    /// 货架竖版小卡：手机 110×165、iPad 144×216
    /// （用户 2026-12-21 选定，手机不动）；间距 12、边距 16。
    /// 首页货架与详情页相似作品共用此规格，骨架同宽。
    static func shelfCardWidth(isPad: Bool) -> CGFloat {
        isPad ? 144 : 110
    }
    static func shelfCardHeight(isPad: Bool) -> CGFloat {
        shelfCardWidth(isPad: isPad) * 1.5
    }
    static var isPadDevice: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }
    static var shelfCardWidth: CGFloat {
        shelfCardWidth(isPad: isPadDevice)
    }
    static var shelfCardHeight: CGFloat {
        shelfCardHeight(isPad: isPadDevice)
    }
    static let shelfSpacing: CGFloat = 12
}

// MARK: - 程序化导航（首页栈）

/// 首页栈程序化 push 动作。值型 NavigationLink 在懒加载容器里、
/// 详情用自绘返回 dismiss 弹出后，链接激活态不重置，第二次点
/// 同一张卡被系统当作已选中而无反应（继续观看真机 2026-12-12）。
/// 改 Button + NavigationPath.append，每次点击都真实入栈，
/// 返回时路径自动出栈，可反复进入。
struct HomePushAction {
    var pushVideo: (Movie.Video) -> Void
    var pushRoute: (HomeCategoryRoute) -> Void
    /// iPad 继续观看标题右侧「›」进历史列表（Rex 口径，手机无此入口）。
    var pushHistory: () -> Void = {}
}

private struct HomePushActionKey: EnvironmentKey {
    static let defaultValue: HomePushAction? = nil
}

extension EnvironmentValues {
    var homePushAction: HomePushAction? {
        get { self[HomePushActionKey.self] }
        set { self[HomePushActionKey.self] = newValue }
    }
}

// MARK: - 卡片（首页推荐站点击进搜索按片名搜；资源站点击
// 直接进该资源详情。长按收藏/搜索相似保留）

struct HomeVideoCardLink: View {
    let video: Movie.Video
    var isFavorite = false
    var onToggleFavorite: ((Movie.Video) -> Void)? = nil
    var onSearchSimilar: ((Movie.Video) -> Void)? = nil
    /// true 时点击打开全屏搜索页按片名自动搜索（仅首页
    /// 推荐站，用户 2026-12-13）；资源站为 false，点击
    /// 直接进该站点资源详情页。
    var tapToSearch = false
    @Environment(\.homePushAction) private var pushAction

    var body: some View {
        // contextMenu 挂卡内层而非链接/按钮本体：挂本体上会与
        // 长按/点击手势仲裁冲突，出现点按无反应。
        Group {
            if ConfigCenterLink.isConfigCenterItem(name: video.name,
                                                    remark: video.note) {
                // 扫码配置卡（货架/网格/分类列表）：点击进配置页，
                // 经 onSearchSimilar 回调由首页拦截打开引擎配置页，
                // 不进详情/不按片名搜索。
                Button {
                    onSearchSimilar?(video)
                } label: {
                    card
                }
            } else if tapToSearch {
                Button {
                    onSearchSimilar?(video)
                } label: {
                    card
                }
            } else if let pushAction {
                Button {
                    pushAction.pushVideo(video)
                } label: {
                    card
                }
            } else {
                NavigationLink(value: video) {
                    card
                }
            }
        }
        #if os(iOS)
        .buttonStyle(VodCardPressStyle())
        #else
        .buttonStyle(.plain)
        #endif
    }

    private var card: some View {
        VodCardView(video: video)
            .contextMenu {
                // 扫码配置卡无收藏/搜索相似菜单（长按不弹空菜单项）。
                if !ConfigCenterLink.isConfigCenterItem(name: video.name,
                                                         remark: video.note) {
                Button {
                    onToggleFavorite?(video)
                } label: {
                    Label(isFavorite ? "取消收藏" : "加入收藏",
                          systemImage: isFavorite ? "heart.slash" : "heart")
                }
                Button {
                    onSearchSimilar?(video)
                } label: {
                    Label("搜索相似内容", systemImage: "magnifyingglass")
                }
                }
            }
    }
}

// MARK: - 分区标题

struct HomeSectionHeader: View {
    @Environment(\.homeHeroTextColor) private var heroTextColor
    @Environment(\.homePushAction) private var pushAction
    let title: String
    var onAll: (() -> Void)? = nil
    /// 只显「›」不显「全部」文字（Rex 继续观看标题口径）。
    var chevronOnly = false
    /// 标题点按（如配置中心分类标题点进配置页）；nil 时标题不可点。
    var onTitleTap: (() -> Void)? = nil
    /// 「全部 ›」导航目标（独立分类列表页），优先于 onAll。
    var allRoute: HomeCategoryRoute? = nil

    var body: some View {
        HStack(alignment: .center) {
            if let onTitleTap {
                Button(action: onTitleTap) { titleLabel }
                    .buttonStyle(.plain)
            } else {
                titleLabel
            }
            Spacer(minLength: 12)
            if let allRoute, let pushAction {
                Button { pushAction.pushRoute(allRoute) } label: { allLabel }
                    .buttonStyle(.plain)
                    .accessibilityLabel("全部\(title)")
            } else if let allRoute {
                NavigationLink(value: allRoute) { allLabel }
                    .buttonStyle(.plain)
                    .accessibilityLabel("全部\(title)")
            } else if let onAll {
                Button(action: onAll) { allLabel }
                    .buttonStyle(.plain)
                    .accessibilityLabel("全部\(title)")
            }
        }
        .padding(.leading, HomeGrid.horizontalPadding)
        .padding(.trailing, 8)
    }

    private var titleLabel: some View {
        Text(title)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(heroTextColor ?? Color.primary)
            .lineLimit(1)
            .contentShape(Rectangle())
    }

    private var allLabel: some View {
        HStack(spacing: 0) {
            if !chevronOnly {
                Text("全部")
                    .font(.system(size: 14))
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 18, height: 18)
        }
        // 次级层级：随上滑变色同进度，但恒为标题色的 75%。
        .foregroundStyle(heroTextColor?.opacity(0.75) ?? Color.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

// MARK: - 货架

struct HomeShelfRow: View {
    let videos: [Movie.Video]
    var favoriteKeys: Set<String> = []
    var onToggleFavorite: ((Movie.Video) -> Void)? = nil
    var onSearchSimilar: ((Movie.Video) -> Void)? = nil
    var tapToSearch = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: HomeGrid.shelfSpacing) {
                ForEach(videos, id: \.resourceID) { video in
                    HomeVideoCardLink(
                        video: video,
                        isFavorite: favoriteKeys.contains(HomeFavoriteKey.of(video)),
                        onToggleFavorite: onToggleFavorite,
                        onSearchSimilar: onSearchSimilar,
                        tapToSearch: tapToSearch
                    )
                    .frame(width: HomeGrid.shelfCardWidth)
                }
            }
            .padding(.horizontal, HomeGrid.horizontalPadding)
            .padding(.vertical, 2)
        }
    }
}

enum HomeFavoriteKey {
    static func of(_ video: Movie.Video) -> String { "\(video.sourceKey)::\(video.id)" }
    static func of(sourceKey: String, vodId: String) -> String { "\(sourceKey)::\(vodId)" }
}

// MARK: - 分区（源分类直出货架，含骨架/错误一行+重试）

struct HomeRecommendationSectionView: View {
    let section: HomeRecommendationSection
    let more: () -> Void
    let retry: () -> Void
    var favoriteKeys: Set<String> = []
    var onToggleFavorite: ((Movie.Video) -> Void)? = nil
    var onSearchSimilar: ((Movie.Video) -> Void)? = nil
    var tapToSearch = false
    var allRoute: HomeCategoryRoute? = nil
    var onTitleTap: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HomeSectionHeader(
                title: ConfigCenterLink.displayName(forCategory: section.title),
                onAll: more, onTitleTap: onTitleTap, allRoute: allRoute)
            if !section.videos.isEmpty {
                HomeShelfRow(videos: section.videos, favoriteKeys: favoriteKeys,
                             onToggleFavorite: onToggleFavorite, onSearchSimilar: onSearchSimilar,
                             tapToSearch: tapToSearch)
            } else if section.isLoading || !section.hasLoaded {
                // 分区骨架：3 张扫光卡。
                HStack(alignment: .top, spacing: HomeGrid.shelfSpacing) {
                    ForEach(0..<3, id: \.self) { _ in
                        VodCardSkeleton().frame(width: HomeGrid.shelfCardWidth)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, HomeGrid.horizontalPadding)
                .accessibilityHidden(true)
            } else if section.errorMessage == nil {
                Text("暂无内容")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .padding(.horizontal, HomeGrid.horizontalPadding)
            }
            if let error = section.errorMessage, section.videos.isEmpty {
                HStack(spacing: 12) {
                    Text(error).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("重试", action: retry)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AppTheme.primary)
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, HomeGrid.horizontalPadding)
            }
        }
        .padding(.vertical, 8)
    }
}

// MARK: - 网格骨架（18 张）

struct HomeGridSkeleton: View {
    var columns: [GridItem] = HomeGrid.columns
    var body: some View {
        LazyVGrid(columns: columns, spacing: HomeGrid.rowSpacing) {
            ForEach(0..<18, id: \.self) { _ in VodCardSkeleton() }
        }
        .padding(.horizontal, HomeGrid.horizontalPadding)
        .accessibilityHidden(true)
    }
}

// MARK: - 整页加载动画（种子红脉冲圆点组，Reduce Motion 静态）

struct HomeLoadingDots: View {
    var body: some View {
        YimiPetalLoadingView(size: 36)
    }
}

// MARK: - 筛选：网格顶部第一组内联胶囊行

struct HomeInlineFilterRow: View {
    let filter: MovieSort.SortFilter
    let selectedValue: String
    let select: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(title: "全部", value: "")
                ForEach(filter.values, id: \.v) { option in
                    chip(title: option.n, value: option.v)
                }
            }
            .padding(.horizontal, HomeGrid.horizontalPadding)
        }
    }

    private func chip(title: String, value: String) -> some View {
        Button { select(value) } label: {
            BrowseChip(title: title, isSelected: selectedValue == value)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 筛选弹层（分组芯片 + 清除/确定，仅源声明 filters）

struct HomeFilterSheet: View {
    let filters: [MovieSort.SortFilter]
    let onApply: ([String: String]) -> Void
    @State private var draft: [String: String]
    @Environment(\.dismiss) private var dismiss

    init(filters: [MovieSort.SortFilter], selections: [String: String],
         onApply: @escaping ([String: String]) -> Void) {
        self.filters = filters
        self.onApply = onApply
        _draft = State(initialValue: selections)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("筛选").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("清除") { draft = [:] }
                    .foregroundStyle(AppTheme.primary)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(filters, id: \.key) { filter in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(filter.name)
                                .font(.system(size: 15, weight: .semibold))
                            HomeFlowLayout(spacing: 8) {
                                chip(filter: filter, title: "全部", value: "")
                                ForEach(filter.values, id: \.v) { option in
                                    chip(filter: filter, title: option.n, value: option.v)
                                }
                            }
                        }
                    }
                    if filters.isEmpty {
                        Text("当前分类未声明筛选项")
                            .font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }

            Button {
                onApply(draft)
                dismiss()
            } label: {
                Text("确定")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(AppTheme.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 440, minHeight: 480)
        #endif
    }

    private func chip(filter: MovieSort.SortFilter, title: String, value: String) -> some View {
        Button {
            draft[filter.key] = value.isEmpty ? nil : value
        } label: {
            BrowseChip(title: title, isSelected: (draft[filter.key] ?? "") == value)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 简单流式布局（芯片换行）

struct HomeFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX; y += rowHeight + spacing; rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
