import SwiftUI

/// 记录页分段激活态：保活的隐藏子页据此不抢标题/工具栏。
private struct RecordsSegmentActiveKey: EnvironmentKey {
    static let defaultValue = true
}
extension EnvironmentValues {
    var recordsSegmentActive: Bool {
        get { self[RecordsSegmentActiveKey.self] }
        set { self[RecordsSegmentActiveKey.self] = newValue }
    }
}

/// 记录页：历史 / 收藏 / 追剧 / 下载四段（追剧 2026-12-13 自 dock 移入，顺序收藏→追剧→下载），内嵌现有三个页面。
/// 三个子页均不自带 NavigationStack（只有 navigationTitle/toolbar），
/// 由本页统一提供导航栈，避免嵌套；标题随分段显示子页自身标题。
/// 分段控件对齐 Android CapsuleSegmentedButton（Track 形态）：
/// 无外层轨道，四项各自独立胶囊（间距 4、等宽、高 40），
/// 选中项主题色底白字，未选白胶囊黑字，无长胶囊轨道底。
struct RecordsView: View {
    private enum Segment: Int, CaseIterable, Identifiable {
        case history
        case favorites
        case follow
        case downloads

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .history: return "历史"
            case .favorites: return "收藏"
            case .follow: return "追剧"
            case .downloads: return "下载"
            }
        }
        var icon: String {
            switch self {
            case .history: return "clock.arrow.circlepath"
            case .favorites: return "heart"
            case .follow: return "calendar.badge.clock"
            case .downloads: return "arrow.down.circle"
            }
        }
    }

    @State private var segment: Segment = .history
    /// 已访分段保活：切换只改显隐，不销毁重建子页（海报网格
    /// @Query/图片重拉是切换卡顿主因，用户 2026-12-25 视频）。
    @State private var visited: Set<Segment> = [.history]
    /// 种子色键：选中胶囊随种子色即时重绘。
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                capsuleSegment
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                ZStack {
                    ForEach(Segment.allCases.filter { visited.contains($0) }) { item in
                        segmentPage(item)
                            .environment(\.recordsSegmentActive, segment == item)
                            .opacity(segment == item ? 1 : 0)
                            .allowsHitTesting(segment == item)
                            .accessibilityHidden(segment != item)
                            .zIndex(segment == item ? 1 : 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .themedPageBackground(paused: true)
            .enableSwipeBack()
            .navigationTitle("")
            // 每段标题与右侧选项按钮同一行（用户
            // 2026-12-25 截图：标题在按钮下方一行不对）：
            // 标题进导航栏左项，与各子页右上 toolbar
            // 按钮同水平线；单个 Text 随当前段切换，
            // 不四页叠加。标题不是按钮：iOS 26 单独隐藏
            // 系统玻璃底，免标题被套胶囊；右侧按钮走
            // 系统玻璃层（用户 2026-12-25）。
            .toolbar {
                recordsTitleItem
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            // 底栏悬浮胶囊占位，避免最后一行被遮挡。
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: DockLayout.bottomInset(legacy: 84))
            }
            #endif
        }
    }

    @ToolbarContentBuilder
    private var recordsTitleItem: some ToolbarContent {
        if #available(iOS 26.0, macOS 26.0, *) {
            ToolbarItem(placement: titlePlacement) {
                recordsTitleText
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: titlePlacement) {
                recordsTitleText
            }
        }
    }

    private var recordsTitleText: some View {
        Text(segment.title)
            .font(.system(size: 24, weight: .bold))
            .foregroundStyle(.primary)
            .fixedSize()
    }

    private var titlePlacement: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarLeading
        #else
        return .navigation
        #endif
    }

    /// 四个独立胶囊（通用 UIKit 跟手组件：按住可拖、
    /// 松手吸附切页；页面保活与标题门控不变）。
    private var capsuleSegment: some View {
        CapsuleSegmentedControl(
            items: Segment.allCases.map {
                CapsuleSegmentedItem(
                    title: $0.title, icon: $0.icon,
                    iconSize: 14, fontSize: 15)
            },
            selection: Binding(
                get: { segment.rawValue },
                set: { index in
                    guard let item = Segment(
                        rawValue: index) else { return }
                    visited.insert(item)
                    segment = item
                }),
            primary: AppTheme.primary,
            accessibilityName: "记录分段")
    }

    @ViewBuilder
    private func segmentPage(_ item: Segment) -> some View {
        switch item {
        case .history:
            HistoryView(embeddedInRecords: true)
        case .favorites:
            FavoritesView(embeddedInRecords: true)
        case .follow:
            FollowView(isActive: segment == .follow, embeddedInRecords: true)
        case .downloads:
            DownloadsView(manager: .shared, embeddedInRecords: true)
        }
    }

}
