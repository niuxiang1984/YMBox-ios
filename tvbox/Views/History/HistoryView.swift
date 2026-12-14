import SwiftUI
import SwiftData

/// 历史记录页 - 对应 Android 版 HistoryActivity
/// 长按卡片（或右上角「多选」）进多选模式勾选批量删除，口径对齐下载页批量删除；
/// 删除 VodRecord 即连带首页「继续观看」一并消失（同一份数据）。
struct HistoryView: View {
    /// 按最近播放时间倒序展示历史记录。
    @Query(sort: \VodRecord.updateTime, order: .reverse)
    private var records: [VodRecord]
    /// SwiftData 上下文，用于删除单条记录或清空历史。
    @Environment(\.modelContext) private var modelContext
    /// 批量删除多选态。
    @State private var selecting = false
    @State private var selection: Set<PersistentIdentifier> = []
    @State private var confirmBatchRemoval = false
    /// 长按进多选后松手会再触发一次 Button 点击，吞掉这一次。
    @State private var suppressNextTap = false
    /// 点卡片程序化入栈（多选态点卡片只勾选，不跳转）。
    @State private var pendingVideo: Movie.Video?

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
                        ForEach(records) { item in
                            recordCell(item)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }
        }
        .themedPageBackground()
        .navigationTitle(selecting ? "已选 \(selection.count) 项" : "历史记录")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationDestination(item: $pendingVideo) { video in
            DetailView(video: video)
        }
        .toolbar {
            if !records.isEmpty {
                ToolbarItem(placement: .automatic) {
                    Button(selecting ? "取消" : "多选") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selecting.toggle()
                            if !selecting { selection.removeAll() }
                        }
                    }
                }
                if !selecting {
                    ToolbarItem(placement: .automatic) {
                        // 清空历史使用统一缓存服务，确保行为与其他入口一致。
                        Button {
                            Task {
                                CacheStore.shared.clearHistory(context: modelContext)
                            }
                        } label: {
                            Text("清空")
                                .foregroundColor(AppTheme.primary)
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                HStack {
                    Button(selection.count == records.count ? "全不选" : "全选") {
                        selection = selection.count == records.count
                            ? [] : Set(records.map(\.persistentModelID))
                    }
                    Spacer()
                    Button("删除 \(selection.count) 项", role: .destructive) {
                        confirmBatchRemoval = true
                    }
                    .disabled(selection.isEmpty)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
        .confirmationDialog("删除选中的 \(selection.count) 条历史记录？",
                            isPresented: $confirmBatchRemoval, titleVisibility: .visible) {
            Button("删除 \(selection.count) 项", role: .destructive) {
                deleteSelected()
            }
        }
        .onChange(of: records.map(\.persistentModelID)) { _, ids in
            // 记录被别处删掉（首页长按删/清空）时同步修剪选中集，删空退出多选。
            selection.formIntersection(ids)
            if ids.isEmpty {
                selecting = false
                selection.removeAll()
            }
        }
    }

    /// 单张历史卡：普通态点按进详情、长按进多选并勾选本条；
    /// 多选态点按勾选/取消勾选。
    private func recordCell(_ item: VodRecord) -> some View {
        let id = item.persistentModelID
        let isSelected = selection.contains(id)
        return Button {
            if suppressNextTap {
                suppressNextTap = false
                return
            }
            if selecting {
                if isSelected { selection.remove(id) } else { selection.insert(id) }
            } else {
                pendingVideo = movieVideo(from: item)
            }
        } label: {
            recordCard(item, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .onLongPressGesture(minimumDuration: 0.45) {
            guard !selecting else { return }
            suppressNextTap = true
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            #endif
            withAnimation(.easeInOut(duration: 0.2)) {
                selecting = true
                selection = [id]
            }
        }
        .accessibilityLabel(item.vodName)
        .accessibilityAddTraits(selecting && isSelected ? .isSelected : [])
    }

    /// 批量删除选中记录（连带首页继续观看，同一份 VodRecord）。
    private func deleteSelected() {
        let ids = selection
        selection.removeAll()
        selecting = false
        for item in records where ids.contains(item.persistentModelID) {
            modelContext.delete(item)
        }
        do {
            try modelContext.save()
        } catch {
            print("批量删除历史记录失败: \(error)")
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
    /// 除海报和标题外，额外显示播放进度与更新时间，便于快速续播；
    /// 多选态右上角勾选圈、选中种子色描边，未选轻微压暗。
    private func recordCard(_ item: VodRecord, isSelected: Bool) -> some View {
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
                .overlay {
                    if selecting {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(isSelected ? AppTheme.primary : Color.white.opacity(0.35),
                                          lineWidth: isSelected ? 2.5 : 1)
                    }
                }
                .opacity(selecting && !isSelected ? 0.75 : 1)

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

                if selecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundStyle(isSelected ? AppTheme.primary : Color.white.opacity(0.9))
                        .background(Circle().fill(Color.black.opacity(isSelected ? 0 : 0.35)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(6)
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
        .contentShape(Rectangle())
    }

    /// 将历史记录转换为详情页的入参模型。
    private func movieVideo(from item: VodRecord) -> Movie.Video {
        Movie.Video(id: item.vodId, name: item.vodName, pic: item.vodPic, sourceKey: item.sourceKey)
    }
}
