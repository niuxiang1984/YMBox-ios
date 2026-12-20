import SwiftUI

/// 记录页：历史 / 收藏 / 追剧 / 下载四段（追剧 2026-12-13 自 dock 移入，顺序收藏→追剧→下载），内嵌现有三个页面。
/// 三个子页均不自带 NavigationStack（只有 navigationTitle/toolbar），
/// 由本页统一提供导航栈，避免嵌套；标题随分段显示子页自身标题。
/// 分段控件对齐 Android CapsuleSegmentedButton（Track 形态）：
/// 胶囊轨道 + 图标文字，选中项种子色胶囊滑动。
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
    /// 种子色键：选中胶囊随种子色即时重绘。
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    @Namespace private var segmentNamespace

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                capsuleSegment
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                switch segment {
                case .history:
                    HistoryView()
                case .favorites:
                    FavoritesView(embeddedInRecords: true)
                case .follow:
                    FollowView(isActive: true, embeddedInRecords: true)
                case .downloads:
                    DownloadsView(manager: .shared)
                }
            }
            .themedPageBackground(paused: true)
            .enableSwipeBack()
            .navigationTitle(segment == .downloads ? "下载管理" : "记录")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            // 底栏悬浮胶囊占位，避免最后一行被遮挡。
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: DockLayout.bottomInset(legacy: 84))
            }
            #endif
        }
    }

    /// 胶囊分段：轨道玻璃底（统一深色外观），选中项种子色胶囊 + 白字，未选白字。
    private var capsuleSegment: some View {
        HStack(spacing: 4) {
            ForEach(Segment.allCases) { item in
                let selected = segment == item
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        segment = item
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.icon)
                            .font(.system(size: 14, weight: .medium))
                        Text(item.title)
                            .font(.system(size: 15, weight: selected ? .semibold : .regular))
                    }
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background {
                        if selected {
                            Capsule()
                                .fill(AppTheme.primary)
                                .matchedGeometryEffect(id: "recordsSegment", in: segmentNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .glassCapsule()
    }
}
