import SwiftUI

/// 记录页：历史 / 收藏 / 下载三段，内嵌现有三个页面。
/// 三个子页均不自带 NavigationStack（只有 navigationTitle/toolbar），
/// 由本页统一提供导航栈，避免嵌套；标题随分段显示子页自身标题。
struct RecordsView: View {
    private enum Segment: Int, CaseIterable, Identifiable {
        case history
        case favorites
        case downloads

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .history: return "历史"
            case .favorites: return "收藏"
            case .downloads: return "下载"
            }
        }
    }

    @State private var segment: Segment = .history

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("记录类型", selection: $segment) {
                    ForEach(Segment.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 6)

                switch segment {
                case .history:
                    HistoryView()
                case .favorites:
                    FavoritesView()
                case .downloads:
                    DownloadsView(manager: .shared)
                }
            }
            .background(AppTheme.background)
            .navigationTitle("记录")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            // 底栏悬浮胶囊占位，避免最后一行被遮挡。
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: 84)
            }
            #endif
        }
    }
}
