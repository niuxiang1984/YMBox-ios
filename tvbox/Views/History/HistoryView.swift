import SwiftUI
import SwiftData

/// 历史记录页 - 对应 Android 版 HistoryActivity
struct HistoryView: View {
    /// 记录页内嵌时标题由记录页左上角大标题承担，导航标题留空防重复。
    var embeddedInRecords = false
    /// 按最近播放时间倒序展示历史记录。
    @Query(sort: \VodRecord.updateTime, order: .reverse)
    private var allRecords: [VodRecord]
    @StateObject private var apiConfig = ApiConfig.shared
    /// 接口隔离：只显示当前接口的历史（旧全局记录迁移认领后同口径）。
    private var records: [VodRecord] {
        allRecords.filter {
            $0.configId == apiConfig.currentConfigId
        }
    }
    /// SwiftData 上下文，用于删除单条记录或清空历史。
    @Environment(\.modelContext) private var modelContext
    @Environment(\.recordsSegmentActive) private var segmentActive
    
    #if os(iOS)
    /// iOS 网格配置。
    private let columns = [
        GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 12)
    ]
    #else
    /// macOS 网格配置。
    private let columns = [
        GridItem(.adaptive(minimum: 140, maximum: 180), spacing: 16)
    ]
    #endif
    
    var body: some View {
        historyContent
    }
    
    /// 历史记录内容视图（不含 NavigationStack 包裹）。
    /// iOS 下由外层 ProfileView/SettingsView 的 NavigationStack 管理导航；
    /// macOS 下由 ContentView 的 NavigationSplitView detail 区域使用独立 NavigationStack。
    private var historyContent: some View {
        Group {
            if records.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 16) {
                        // 记录卡片支持跳转详情与右键删除。
                        ForEach(records) { item in
                            NavigationLink(destination: DetailView(video: movieVideo(from: item))) {
                                recordCard(item)
                                    .contextMenu {
                                        Button(role: .destructive) {
                                            modelContext.delete(item)
                                            do {
                                                try modelContext.save()
                                            } catch {
                                                print("删除历史记录失败: \(error)")
                                            }
                                        } label: {
                                            Label("删除记录", systemImage: "trash")
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }
        }
        .themedPageBackground()
        .navigationTitle(segmentActive && !embeddedInRecords ? "历史记录" : "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if segmentActive && !records.isEmpty {
                ToolbarItem(placement: .automatic) {
                    // 清空历史使用统一缓存服务，确保行为与其他入口一致。
                    Button {
                        Task {
                            CacheStore.shared.clearHistory(context: modelContext)
                        }
                    } label: {
                        GlassToolbarText(title: "清空")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
    
    /// 无历史时的占位视图。
    private var emptyState: some View {
        EmptyStateView(
            icon: "clock.arrow.circlepath",
            title: "暂无播放记录",
            message: "您还没有看任何视频，赶快去首页探索吧！"
        )
        .padding(40)
    }
    
    /// 历史卡片。
    /// 除海报和标题外，额外显示播放进度与更新时间，便于快速续播。
    private func recordCard(_ item: VodRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                CachedAsyncImage(url: URL.posterURL(from: item.vodPic)) { image in
                    image.resizable().aspectRatio(2/3, contentMode: .fill)
                } placeholder: {
                    Rectangle().fill(Color.gray.opacity(0.3))
                        .aspectRatio(2/3, contentMode: .fill)
                        .overlay(Image(systemName: "film").foregroundColor(.gray))
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                
                // 播放进度标签
                if !item.playNote.isEmpty {
                    Text(item.playNote)
                        .font(.system(size: 9))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.7))
                        .cornerRadius(4)
                        .padding(4)
                }
            }
            
            Text(item.vodName)
                .font(.caption)
                .foregroundColor(.primary)
                .lineLimit(2)
            
            Text(item.updateTime.displayString)
                .font(.system(size: 10))
                .foregroundColor(.gray)
        }
    }
    
    /// 将历史记录转换为详情页的入参模型。
    private func movieVideo(from item: VodRecord) -> Movie.Video {
        Movie.Video(id: item.vodId, name: item.vodName, pic: item.vodPic, sourceKey: item.sourceKey)
    }
}
