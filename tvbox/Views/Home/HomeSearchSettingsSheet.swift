import SwiftUI

/// 搜索设置弹层（顶栏 ⋮）：首页布局切换、精准搜索、搜索站点多选。
/// 持久化键：home_layout_mode（immersive/normal）、search_precise、
/// search_selected_source_keys（逗号分隔 source key，空 = 全部）。
/// 搜索页批次读取后两个键真正生效。
struct HomeSearchSettingsSheet: View {
    var onCloudDrivePush: () -> Void = {}
    var onLocalVideo: () -> Void = {}
    @AppStorage("home_layout_mode") private var layoutMode = "immersive"
    @AppStorage("search_precise") private var preciseSearch = false
    @AppStorage("search_selected_source_keys") private var selectedKeysRaw = ""
    @StateObject private var apiConfig = ApiConfig.shared
    @State private var searchText = ""
    @Environment(\.dismiss) private var dismiss

    private var selectedKeys: Set<String> {
        Set(selectedKeysRaw.split(separator: ",").map(String.init).filter { !$0.isEmpty })
    }

    private var searchableSites: [SourceBean] {
        let all = apiConfig.getSearchableSources()
        let keyword = searchText.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(keyword) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("搜索设置").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Text("完成").font(.system(size: 15, weight: .semibold)).lineLimit(1).fixedSize(horizontal: true, vertical: false).padding(.horizontal, 14).frame(height: 40).glassCapsule(interactive: true, clear: true, forceDark: false) }.buttonStyle(.plain)
                    .foregroundStyle(AppTheme.primary)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)

            ScrollView {
                // Lazy：站点列表长，detent 上滑逐帧改高时非懒
                // VStack 全量重排卡帧；只排可见行，视觉不变。
                LazyVStack(alignment: .leading, spacing: 22) {
                    layoutSection
                    quickActionSection
                    preciseSection
                    sitesSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 460, minHeight: 560)
        #endif
    }

    private var layoutSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("首页布局")
            HStack(spacing: 8) {
                layoutChip(title: "沉浸", value: "immersive", icon: "rectangle.on.rectangle")
                layoutChip(title: "普通", value: "normal", icon: "list.bullet")
            }
        }
    }

    private func layoutChip(title: String, value: String, icon: String) -> some View {
        Button { layoutMode = value } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 14, weight: layoutMode == value ? .semibold : .regular))
            .foregroundStyle(layoutMode == value ? .white : .primary)
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(layoutMode == value ? AppTheme.primary : Color.primary.opacity(0.06),
                        in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// 精准搜索上一排双胶囊：网盘推送左、本地视频右，
    /// 等宽并排、文字居中（用户 2026-12-24 定版）。
    private var quickActionSection: some View {
        HStack(spacing: 8) {
            actionCapsule(title: "网盘推送", action: onCloudDrivePush)
            actionCapsule(title: "本地视频", action: onLocalVideo)
        }
    }

    private func actionCapsule(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
                .frame(height: 42)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var preciseSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("精准搜索").font(.system(size: 15, weight: .semibold))
                Text("只保留片名与关键词匹配的结果")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: $preciseSearch)
                .labelsHidden()
                .tint(AppTheme.primary)
        }
    }

    private var sitesSection: some View {
        // 内层同样 Lazy，否则外层懒加载救不了全量站点行。
        // 派生只算一次：旧写法每行重解析已选集合、列表过滤两遍。
        let keys = selectedKeys
        let list = searchableSites
        return LazyVStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("搜索站点")
                Spacer()
                Text(keys.isEmpty ? "全部站点" : "已选 \(keys.count) 个")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                if !keys.isEmpty {
                    Button("清空") { selectedKeysRaw = "" }
                        .font(.system(size: 13)).foregroundStyle(AppTheme.primary)
                        .buttonStyle(.plain)
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索站点", text: $searchText)
                    .textFieldStyle(.plain)
                    #if os(iOS)
                    .autocorrectionDisabled()
                    #endif
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Color.primary.opacity(0.06), in: Capsule())

            if list.isEmpty {
                Text("暂无可搜索站点")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            ForEach(list) { site in
                let isSelected = keys.contains(site.key)
                Button { toggle(site.key) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                            .foregroundStyle(isSelected ? AppTheme.primary : Color.secondary.opacity(0.5))
                        Text(site.name)
                            .font(.system(size: 15))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 46)
                    .background(isSelected ? AppTheme.primary.opacity(0.08) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Text("不选择时搜索全部站点。")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    private func toggle(_ key: String) {
        var keys = selectedKeys
        if keys.contains(key) { keys.remove(key) } else { keys.insert(key) }
        // 按站点列表顺序稳定输出，避免集合顺序抖动。
        let ordered = apiConfig.getSearchableSources().map(\.key).filter { keys.contains($0) }
        selectedKeysRaw = ordered.joined(separator: ",")
    }
}
