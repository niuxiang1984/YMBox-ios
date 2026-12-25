import SwiftUI
import SwiftData

/// 收藏分段 - 对齐 Android 记录页 CollectTab（收藏不独立成页，
/// 与历史/下载同在记录页分段内，底栏五槽不变）。
///
/// 对齐要点（量值核自 Android CollectPage/RecordsPage/PageActions）：
/// - 按 updateTime 倒序（最近收藏在前），无名称排序入口；
/// - 网格列数走偏好设置（双/三列，默认三列），边距 16、横纵间距 12、顶距 12；
/// - 卡片复用首页 VodCardView：海报 2:3 圆角 16、标题居中 14 单行、无图中性骨架占位；
/// - 当前配置里找不到站源的收藏，左上角挂红色「当前源不可用」角标；
/// - 顶栏管理动作：编辑 / 清空收藏；编辑态为完成 / 删除选中，
///   卡片右上角 24 选中圈（选中种子色底白勾，未选黑 35%）；
/// - 长按单条取消收藏、删除选中、清空收藏均先弹确认框（文案同 Android）。
/// 与追剧的关系同 Android：收藏与追剧是两套独立数据，追剧页可从收藏加入，
/// 收藏卡不挂更新角标。
struct FavoritesView: View {
    /// 嵌入记录页分段时标题由记录页统一显示「记录」；
    /// 独立入口（个人中心/macOS）显示「收藏」。
    var embeddedInRecords = false
    @Environment(\.recordsSegmentActive) private var segmentActive

    /// 按更新时间倒序展示收藏，最近收藏/更新的内容靠前。
    @Query(sort: \VodCollect.updateTime, order: .reverse)
    private var allFavorites: [VodCollect]
    /// 接口隔离：只显示当前接口的收藏（旧全局记录迁移认领后同口径）。
    private var favorites: [VodCollect] {
        allFavorites.filter {
            $0.configId == apiConfig.currentConfigId
        }
    }
    /// SwiftData 上下文，用于删除收藏并持久化。
    @Environment(\.modelContext) private var modelContext
    /// 当前接口配置，用于判断收藏站源是否还存在（源不可用角标）。
    @StateObject private var apiConfig = ApiConfig.shared
    /// 种子色键：选中圈/空态随种子色即时重绘。
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex

    /// 收藏页布局（偏好设置）：双列 / 三列，默认三列对齐 Android。
    @AppStorage(HawkConfig.PREF_FAVORITES_COLUMNS) private var favoritesColumns = 3

    /// 编辑（多选）模式。
    @State private var editMode = false
    /// 已选收藏的业务键集合。
    @State private var selectedKeys: Set<String> = []
    /// 待确认的删除动作。
    @State private var pendingDialog: FavoritesDialog?

    private enum FavoritesDialog: Identifiable {
        case clearAll
        case deleteSelected
        case deleteItem(VodCollect)

        var id: String {
            switch self {
            case .clearAll: return "clearAll"
            case .deleteSelected: return "deleteSelected"
            case .deleteItem(let item): return "delete-\(item.bizKey)-\(item.vodId)"
            }
        }

        var title: String {
            switch self {
            case .clearAll: return "清空收藏"
            case .deleteSelected: return "删除选中"
            case .deleteItem: return "取消收藏"
            }
        }
    }

    private var columns: [GridItem] {
        #if os(macOS)
        // macOS 窗口宽：自适应列宽，避免双/三列把卡片拉得过大。
        return [GridItem(.adaptive(minimum: 160, maximum: 220), spacing: 12)]
        #else
        let count = favoritesColumns == 2 ? 2 : 3
        return Array(repeating: GridItem(.flexible(), spacing: 12), count: count)
        #endif
    }

    var body: some View {
        favoritesContent
    }

    /// 收藏内容视图（不含 NavigationStack 包裹）。
    /// iOS 下由外层 RecordsView/ProfileView 的 NavigationStack 管理导航；
    /// macOS 下由 ContentView 的 NavigationSplitView detail 区域使用独立 NavigationStack。
    private var favoritesContent: some View {
        Group {
            if favorites.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(favorites) { item in
                            favoriteCell(item)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: favorites.count)
                }
            }
        }
        .themedPageBackground()
        .navigationTitle(segmentActive && !embeddedInRecords ? "收藏" : "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { if segmentActive { manageToolbar } }
        .alert(
            pendingDialog?.title ?? "",
            isPresented: Binding(
                get: { pendingDialog != nil },
                set: { if !$0 { pendingDialog = nil } }
            ),
            presenting: pendingDialog
        ) { dialog in
            Button("删除", role: .destructive) { confirm(dialog) }
            Button("取消", role: .cancel) {}
        } message: { dialog in
            Text(dialogMessage(dialog))
        }
        .onChange(of: favorites.count) { _, count in
            // 删空后自动退出编辑态；选择集只保留仍存在的条目。
            let alive = Set(favorites.map { key(of: $0) })
            selectedKeys.formIntersection(alive)
            if count == 0 { exitEdit() }
        }
    }

    // MARK: - 顶栏管理动作（Android ManageActionIcon：40 玻璃圆钮、图标 22）

    /// 单独玻璃按钮（用户 2026-12-25：右上角灰色按钮改单独
    /// 玻璃按钮）：不用 ToolbarItemGroup——系统给组加共享
    /// 灰底；逐个 ToolbarItem 且 iOS 26 隐藏系统共享底，
    /// 只留自绘玻璃圆钮。
    @ToolbarContentBuilder
    private var manageToolbar: some ToolbarContent {
        if editMode {
            glassToolbarItem {
                manageButton(icon: "checkmark", label: "完成") { exitEdit() }
            }
            glassToolbarItem {
                manageButton(icon: "trash", label: "删除选中", enabled: !selectedKeys.isEmpty) {
                    pendingDialog = .deleteSelected
                }
            }
        } else {
            if !favorites.isEmpty {
                glassToolbarItem {
                    manageButton(icon: "pencil", label: "编辑") { editMode = true }
                }
            }
            glassToolbarItem {
                manageButton(icon: "trash", label: "清空收藏") { pendingDialog = .clearAll }
            }
        }
    }

    @ToolbarContentBuilder
    private func glassToolbarItem<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some ToolbarContent {
        if #available(iOS 26.0, macOS 26.0, *) {
            ToolbarItem(placement: .automatic) { content() }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .automatic) { content() }
        }
    }

    private func manageButton(
        icon: String,
        label: String,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .glassCircle()
                .opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    // MARK: - 卡片

    @ViewBuilder
    private func favoriteCell(_ item: VodCollect) -> some View {
        let selected = selectedKeys.contains(key(of: item))
        Group {
            if editMode {
                Button {
                    toggleSelected(item)
                } label: {
                    card(item, selected: selected)
                        .contextMenu { favoriteMenu(item, selected: selected) }
                }
                #if os(iOS)
                .buttonStyle(VodCardPressStyle())
                #else
                .buttonStyle(.plain)
                #endif
            } else {
                NavigationLink(destination: DetailView(video: movieVideo(from: item))) {
                    card(item, selected: false)
                        .contextMenu { favoriteMenu(item, selected: false) }
                }
                #if os(iOS)
                .buttonStyle(VodCardPressStyle())
                #else
                .buttonStyle(.plain)
                #endif
            }
        }
    }

    /// 长按菜单挂卡内层，不挂 NavigationLink 本体，避免手势仲裁吞点按。
    @ViewBuilder
    private func favoriteMenu(_ item: VodCollect, selected: Bool) -> some View {
        if editMode {
            Button {
                toggleSelected(item)
            } label: {
                Label(selected ? "取消选择" : "选择",
                      systemImage: selected ? "circle" : "checkmark.circle")
            }
        } else {
            // 长按单条：先确认再取消收藏（Android 长按弹确认框）。
            Button(role: .destructive) {
                pendingDialog = .deleteItem(item)
            } label: {
                Label("取消收藏", systemImage: "heart.slash")
            }
        }
    }

    /// 收藏卡：首页卡规格 + 源不可用角标（左上）+ 编辑选中圈（右上）。
    private func card(_ item: VodCollect, selected: Bool) -> some View {
        VodCardView(video: movieVideo(from: item))
            .overlay(alignment: .topLeading) {
                if isSourceUnavailable(item) {
                    Text("当前源不可用")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(AppTheme.primary.opacity(0.85))
                        )
                        .padding(8)
                }
            }
            .overlay(alignment: .topTrailing) {
                if editMode {
                    ZStack {
                        Circle()
                            .fill(selected ? AppTheme.primary : Color.black.opacity(0.35))
                            .frame(width: 24, height: 24)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(8)
                }
            }
            .accessibilityLabel(item.vodName)
    }

    /// 空列表占位：Android 仅图标 +「暂无收藏」，无副文案。
    private var emptyState: some View {
        EmptyStateView(icon: "heart.text.square", title: "暂无收藏")
    }

    // MARK: - 数据与动作

    /// 收藏业务键（旧数据 bizKey 为空时按接口+站源+影片拼）。
    private func key(of item: VodCollect) -> String {
        item.bizKey.isEmpty
            ? "\(item.configId)::\(item.sourceKey)::\(item.vodId)"
            : item.bizKey
    }

    /// 当前配置已加载且站源不存在 → 源不可用（收藏已按
    /// 接口隔离，站源不存在多为接口更新删站）。
    private func isSourceUnavailable(_ item: VodCollect) -> Bool {
        apiConfig.isLoaded && apiConfig.getSource(key: item.sourceKey) == nil
    }

    private func toggleSelected(_ item: VodCollect) {
        let itemKey = key(of: item)
        if selectedKeys.contains(itemKey) {
            selectedKeys.remove(itemKey)
        } else {
            selectedKeys.insert(itemKey)
        }
    }

    private func exitEdit() {
        editMode = false
        selectedKeys = []
    }

    private func dialogMessage(_ dialog: FavoritesDialog) -> String {
        switch dialog {
        case .clearAll:
            return "将删除全部收藏，此操作不可恢复"
        case .deleteSelected:
            return "确定取消收藏选中的 \(selectedKeys.count) 部影片吗？"
        case .deleteItem(let item):
            return "取消收藏「\(item.vodName.isEmpty ? "未命名" : item.vodName)」？"
        }
    }

    private func confirm(_ dialog: FavoritesDialog) {
        switch dialog {
        case .clearAll:
            delete(favorites)
            exitEdit()
        case .deleteSelected:
            delete(favorites.filter { selectedKeys.contains(key(of: $0)) })
            exitEdit()
        case .deleteItem(let item):
            delete([item])
        }
    }

    private func delete(_ items: [VodCollect]) {
        guard !items.isEmpty else { return }
        for item in items {
            modelContext.delete(item)
        }
        do {
            try modelContext.save()
        } catch {
            print("删除收藏失败: \(error)")
        }
    }

    /// 将收藏记录映射成详情页可识别的视频对象。
    private func movieVideo(from item: VodCollect) -> Movie.Video {
        Movie.Video(id: item.vodId, name: item.vodName, pic: item.vodPic, sourceKey: item.sourceKey)
    }
}
