import SwiftUI
import SwiftData

/// 追剧页：关注列表（备注变化标记「有更新」）+ 从收藏一键加入。
/// 打开页面时对已关注项用站源详情接口轻量检查最新备注，失败静默。
struct FollowView: View {
    /// 是否为当前选中页；底栏保活挂载时只在真正进入页面后才跑更新检查。
    var isActive: Bool = true
    /// 嵌在记录页分段内时不自带 NavigationStack/标题（记录页统一提供）。
    var embeddedInRecords: Bool = false

    @StateObject private var store = FollowStore.shared
    /// 收藏列表，用于「从收藏加入」区（与记录页收藏段同一数据源）。
    @Query(sort: \VodCollect.updateTime, order: .reverse)
    private var favorites: [VodCollect]
    @State private var selectedItem: FollowItem?
    @State private var isChecking = false

    /// 尚未加入追剧的收藏，可一键导入（对应 Android 管理追剧的「可导入的剧」）。
    private var importableFavorites: [VodCollect] {
        favorites.filter { !store.isFollowing(vodId: $0.vodId, sourceKey: $0.sourceKey) }
    }

    var body: some View {
        Group {
            if embeddedInRecords {
                content
            } else {
                NavigationStack { content }
            }
        }
        .task(id: isActive) {
            guard isActive else { return }
            await checkUpdates()
        }
    }

    private var content: some View {
            Group {
                if store.items.isEmpty && importableFavorites.isEmpty {
                    EmptyStateView(
                        icon: "calendar.badge.clock",
                        title: "暂无追剧",
                        message: "收藏喜欢的剧集后，可在这里一键加入追剧，有更新时会提醒你。"
                    )
                    .padding(40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    listContent
                }
            }
            .themedPageBackground()
            .enableSwipeBack()
            .navigationTitle(embeddedInRecords ? "记录" : "追剧")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if isChecking {
                    ToolbarItem(placement: .automatic) {
                        YimiPetalLoadingView(size: 20)
                    }
                }
            }
            .navigationDestination(item: $selectedItem) { item in
                DetailView(video: item.video)
            }
            // 底栏悬浮胶囊占位，避免最后一行被遮挡（iOS）。
            #if os(iOS)
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: DockLayout.bottomInset(legacy: 84))
            }
            #endif
    }

    private var listContent: some View {
        List {
            if !store.items.isEmpty {
                Section("我的追剧") {
                    ForEach(store.items) { item in
                        Button {
                            store.markSeen(id: item.id)
                            selectedItem = item
                        } label: {
                            followRow(item)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.remove(id: item.id)
                            } label: {
                                Label("移除", systemImage: "trash")
                            }
                            if item.hasUpdate {
                                Button {
                                    store.markSeen(id: item.id)
                                } label: {
                                    Label("标记已看", systemImage: "checkmark.circle")
                                }
                                .tint(AppTheme.primary)
                            }
                        }
                    }
                }
            }

            if !importableFavorites.isEmpty {
                Section("从收藏加入") {
                    ForEach(importableFavorites) { favorite in
                        HStack(spacing: 12) {
                            poster(url: favorite.vodPic, width: 40)
                            Text(favorite.vodName)
                                .font(.subheadline)
                                .lineLimit(2)
                            Spacer()
                            Button {
                                store.add(vodId: favorite.vodId, sourceKey: favorite.sourceKey,
                                          name: favorite.vodName, pic: favorite.vodPic)
                            } label: {
                                Label("加入追剧", systemImage: "plus.circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(AppTheme.primary)
                            }
                            .buttonStyle(.plain)
                        }
                        .listRowBackground(Color.clear)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable {
            await checkUpdates()
        }
    }

    private func followRow(_ item: FollowItem) -> some View {
        HStack(spacing: 12) {
            poster(url: item.pic, width: 52)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(item.name)
                        .font(.headline)
                        .lineLimit(1)
                    if item.hasUpdate {
                        Text("有更新")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(AppTheme.primary))
                    }
                }
                Text(item.latestNote.isEmpty ? "暂无更新备注" : item.latestNote)
                    .font(.subheadline)
                    .foregroundStyle(item.hasUpdate ? AppTheme.primary : Color.secondary)
                    .lineLimit(1)
                if let checkedAt = item.lastCheckedAt {
                    Text("上次检查 \(checkedAt.displayString)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func poster(url: String, width: CGFloat) -> some View {
        CachedAsyncImage(url: URL.posterURL(from: url)) { image in
            image.resizable().aspectRatio(2 / 3, contentMode: .fill)
        } placeholder: {
            Rectangle().fill(Color.gray.opacity(0.3))
                .aspectRatio(2 / 3, contentMode: .fill)
                .overlay(Image(systemName: "film").foregroundColor(.gray))
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - 更新检查

    /// 逐项查站源详情的最新备注并对比；最多 4 路并发，单项失败静默跳过。
    /// 成本：每项一次详情请求（type=3 走 Spider 网关），无排期/TMDB 数据。
    @MainActor
    private func checkUpdates() async {
        let targets = store.items
        guard !targets.isEmpty, !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        var index = 0
        while index < targets.count {
            if Task.isCancelled { return }
            let chunk = Array(targets[index..<min(index + 4, targets.count)])
            index += chunk.count
            await withTaskGroup(of: (String, String, String)?.self) { group in
                for item in chunk {
                    group.addTask {
                        guard let source = await ApiConfig.shared.getSource(key: item.sourceKey) else {
                            return nil
                        }
                        do {
                            let info = try await SourceService.shared.getDetail(
                                sourceBean: source, vodId: item.vodId)
                            guard let info else { return nil }
                            return (item.id, info.note, info.pic)
                        } catch {
                            return nil
                        }
                    }
                }
                for await result in group {
                    if let (id, note, pic) = result {
                        store.applyCheck(id: id, newNote: note, newPic: pic)
                    }
                }
            }
        }
    }
}
