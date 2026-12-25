import SwiftUI

/// 记录页：历史 / 收藏 / 追剧 / 下载四段（追剧 2026-12-13 自 dock 移入，顺序收藏→追剧→下载），内嵌现有三个页面。
/// 三个子页均不自带 NavigationStack（只有 navigationTitle/toolbar），
/// 由本页统一提供导航栈，避免嵌套；标题随分段显示子页自身标题。
/// 分段控件对齐 Android CapsuleSegmentedButton（Track 形态）：
/// 无外层轨道，四项各自独立胶囊（间距 4、等宽、高 40），
/// 选中项种子色底白字，未选玻璃胶囊底。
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

    /// 四个独立胶囊（同 Android Track：去掉外层轨道底，只保留独立选项）：
    /// 间距 4、等宽、高 40；选中种子色底白字，未选玻璃胶囊底。
    private var capsuleSegment: some View {
        HStack(spacing: 4) {
            ForEach(Segment.allCases) { item in
                segmentButton(item)
            }
        }
    }

    private func segmentButton(_ item: Segment) -> some View {
        let selected = segment == item
        return Button {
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
                    Capsule().fill(AppTheme.primary)
                } else {
                    Color.clear.glassCapsule()
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(RecordsSegmentButtonStyle())
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 按压缩放同 Android CapsuleToggleButton（0.94 + 弹簧回弹）。
private struct RecordsSegmentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(
                .spring(response: 0.3, dampingFraction: 0.55),
                value: configuration.isPressed
            )
    }
}
