import SwiftUI

/// 搜索聚合站目录项（vod_tag=folder，如盘搜按网盘
/// 分组的搜索结果）下一层：以 type_id 走 category
/// 列资源，点资源再进详情。detail 对目录项只回
/// 无集占位，不能直达详情（2026-12-24 本地包实证）。
struct FolderListView: View {
    let video: Movie.Video
    @State private var videos: [Movie.Video] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var page = 1
    @State private var hasMore = true

    var body: some View {
        Group {
            if isLoading && videos.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, videos.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle).foregroundStyle(AppTheme.primary)
                    Text(errorMessage)
                        .font(.system(size: 14)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.glassCapsuleProminent)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if videos.isEmpty {
                Text("暂无内容")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(videos, id: \.resourceID) { item in
                    NavigationLink {
                        if item.isFolder {
                            FolderListView(video: item)
                        } else {
                            DetailView(video: item)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.name)
                                .font(.system(size: 15, weight: .semibold))
                                .lineLimit(2)
                            if !item.note.isEmpty {
                                Text(item.note)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onAppear {
                        if item.resourceID == videos.last?.resourceID {
                            Task { await loadMore() }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .background(FlowingLightBackground())
        .navigationTitle(video.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        guard let source = ApiConfig.shared.getSource(key: video.sourceKey) else {
            errorMessage = "该来源已移除，请重新搜索"
            return
        }
        do {
            let sort = MovieSort.SortData(id: video.folderTid, name: video.name)
            videos = try await SourceService.shared.getList(
                sourceBean: source, sortData: sort, page: 1)
            errorMessage = nil
            CrashLogStore.breadcrumb(
                "folder下一层 站\(source.name) 列表\(videos.count)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // ReelFlow/UZN 二级分类均 category 分页触底续页
    // （pagecount 判尾）；宿主 getList 只回 list，
    // 以空页/无新增判尾。
    private func loadMore() async {
        guard hasMore, !isLoading,
              let source = ApiConfig.shared.getSource(key: video.sourceKey)
        else { return }
        isLoading = true
        defer { isLoading = false }
        let sort = MovieSort.SortData(id: video.folderTid, name: video.name)
        guard let more = try? await SourceService.shared.getList(
            sourceBean: source, sortData: sort, page: page + 1),
            !more.isEmpty else {
            hasMore = false
            return
        }
        let known = Set(videos.map(\.resourceID))
        let fresh = more.filter { !known.contains($0.resourceID) }
        guard !fresh.isEmpty else { hasMore = false; return }
        page += 1
        videos.append(contentsOf: fresh)
        CrashLogStore.breadcrumb(
            "folder下一层分页 站\(source.name) 页\(page) 列表\(videos.count)")
    }
}
