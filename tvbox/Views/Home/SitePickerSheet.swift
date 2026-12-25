import SwiftUI

/// 站点底部弹层：搜索框、多订阅切换（已保存点播配置，含多仓库候选）、
/// 站点列表（选中态、自动滚到当前）、底部配置管理入口。
struct SitePickerSheet: View {
    /// 切换站点后回调（首页刷新）。
    let onSelectSite: (SourceBean) -> Void
    /// 切换订阅/多仓库后回调（首页刷新）。
    let onSwitchSubscription: () -> Void
    /// 打开配置管理（设置页）。
    let onOpenConfigManagement: () -> Void

    @StateObject private var settingsVM = SettingsViewModel.shared
    @StateObject private var apiConfig = ApiConfig.shared
    @State private var searchText = ""
    @Environment(\.dismiss) private var dismiss

    private var sites: [SourceBean] {
        // 对齐 Android switchSourceBeanList：站点不因种类隐藏，只排除
        // 配置 hide=1 的站点，当前首页源即使 hide 也保留在列表。
        let homeKey = apiConfig.homeSourceBean?.key
        let all = apiConfig.sourceBeanList.filter { !$0.isHidden || $0.key == homeKey }
        let keyword = searchText.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(keyword) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            searchField
            ScrollViewReader { proxy in
                ScrollView {
                    // Lazy：站点可达数百，detent 上滑逐帧改高时
                    // 非懒 VStack 全量重排是卡一下主因；懒加载只排
                    // 可见行，视觉不变。
                    LazyVStack(alignment: .leading, spacing: 18) {
                        subscriptionSection
                        if let pending = settingsVM.pendingMultiRepoSelection {
                            multiRepoSection(pending)
                        }
                        siteSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .onAppear {
                    if let key = apiConfig.homeSourceBean?.key {
                        proxy.scrollTo(key, anchor: .center)
                    }
                }
            }
            Divider()
            Button {
                onOpenConfigManagement()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "gearshape")
                    Text("配置管理")
                        .font(.system(size: 15, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppTheme.primary)
        }
        .background { FlowingLightBackground(paused: true) }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground { FlowingLightBackground().environment(\.pageIsActive, true) }
        #else
        .frame(minWidth: 460, minHeight: 560)
        #endif
    }

    private var header: some View {
        HStack {
            Text("选择站点").font(.system(size: 17, weight: .semibold))
            Spacer()
            if settingsVM.isLoadingConfig {
                YimiPetalLoadingView(size: 20)
            }
            Button { dismiss() } label: { Text("完成").font(.system(size: 15, weight: .semibold)).lineLimit(1).fixedSize(horizontal: true, vertical: false).padding(.horizontal, 14).frame(height: 40).glassCapsule(interactive: true, clear: true, forceDark: false) }.buttonStyle(.plain)
                .foregroundStyle(AppTheme.primary)
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索站点", text: $searchText)
                .textFieldStyle(.plain)
                #if os(iOS)
                .autocorrectionDisabled()
                #endif
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    // MARK: - 多订阅（已保存点播配置）

    @ViewBuilder
    private var subscriptionSection: some View {
        if !settingsVM.savedVodConfigs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("订阅接口")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(settingsVM.savedVodConfigs) { config in
                            let isCurrent = ApiConfig.normalizeConfigUrl(config.url)
                                == ApiConfig.normalizeConfigUrl(apiConfig.configUrl)
                            Button {
                                guard !isCurrent, !settingsVM.isLoadingConfig else { return }
                                Task {
                                    await settingsVM.loadSavedVodConfig(config)
                                    if settingsVM.configSuccess {
                                        onSwitchSubscription()
                                        dismiss()
                                    }
                                }
                            } label: {
                                BrowseChip(title: config.name, isSelected: isCurrent)
                            }
                            .buttonStyle(.plain)
                            .disabled(settingsVM.isLoadingConfig)
                        }
                    }
                }
                if let error = settingsVM.configError {
                    Text(error).font(.system(size: 12)).foregroundStyle(AppTheme.primary)
                }
            }
        }
    }

    // MARK: - 多仓库候选（订阅为多仓入口时）

    private func multiRepoSection(_ pending: SettingsViewModel.PendingMultiRepoSelection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("选择\(pending.target.title)仓库")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            ForEach(pending.options) { option in
                Button {
                    Task {
                        await settingsVM.selectPendingMultiRepoOption(option)
                        if settingsVM.configSuccess {
                            onSwitchSubscription()
                            dismiss()
                        }
                    }
                } label: {
                    HStack {
                        Image(systemName: "shippingbox").foregroundStyle(AppTheme.primary)
                        Text(option.name).foregroundStyle(.primary).lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 46)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(settingsVM.isLoadingConfig)
            }
            Button { settingsVM.cancelPendingMultiRepoSelection() } label: { Text("取消").font(.system(size: 15, weight: .semibold)).lineLimit(1).fixedSize(horizontal: true, vertical: false).padding(.horizontal, 14).frame(height: 40).glassCapsule(interactive: true, clear: true, forceDark: false) }.buttonStyle(.plain)
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .buttonStyle(.plain)
        }
    }

    // MARK: - 站点列表

    private var siteSection: some View {
        // 内层同样 Lazy，否则外层懒加载救不了全量站点行。
        // 派生只算一次：旧写法 sites 过滤两遍、每行查当前站。
        let list = sites
        let currentKey = apiConfig.homeSourceBean?.key
        return LazyVStack(alignment: .leading, spacing: 4) {
            Text("站点")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
            if list.isEmpty {
                Text(searchText.isEmpty ? "暂无可用站点" : "未找到匹配站点")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            }
            ForEach(list) { site in
                let isCurrent = site.key == currentKey
                Button {
                    onSelectSite(site)
                    dismiss()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isCurrent ? AppTheme.primary : Color.secondary.opacity(0.5))
                        Text(site.name)
                            .font(.system(size: 15, weight: isCurrent ? .semibold : .regular))
                            .foregroundStyle(isCurrent ? AppTheme.primary : .primary)
                            .lineLimit(1)
                        Spacer()
                        Text(site.typeDescription)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 48)
                    .background(isCurrent ? AppTheme.primary.opacity(0.10) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!site.isSelectableAsHome)
                .opacity(site.isSelectableAsHome ? 1 : 0.45)
                .id(site.key)
            }
        }
    }
}
