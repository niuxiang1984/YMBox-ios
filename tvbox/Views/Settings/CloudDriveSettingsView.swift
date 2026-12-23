import SwiftUI

/// 网盘设置：入口按当前接口实际用到的网盘动态生成（识别不到时全部兜底），
/// 切换接口随之更新，已填凭据保留。
struct CloudDriveSettingsView: View {
    @ObservedObject private var apiConfig = ApiConfig.shared
    @State private var showConfigCenter = false
    @State private var refreshToken = 0

    private var providers: [CloudDriveProvider] {
        CloudDriveProvider.detected(from: apiConfig.sourceBeanList)
    }

    private var isFallbackAll: Bool {
        providers.count == CloudDriveProvider.allCases.count
            && !apiConfig.sourceBeanList.contains {
                $0.key == SourceBean.cloudPanKey || $0.isCloudShareCatalog
            }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                configCenterEntry

                SectionCard(title: "网盘凭据") {
                    ForEach(Array(providers.enumerated()), id: \.element.id) { index, provider in
                        if index > 0 {
                            Divider().background(Color.primary.opacity(0.1))
                        }
                        credentialRow(provider)
                    }
                }

                Text(isFallbackAll
                     ? "当前接口未声明网盘类型，已列出全部支持的网盘。凭据以配置中心（引擎）为准，这里只读展示状态；登录/更新请进配置中心。"
                     : "已按当前接口用到的网盘列出状态。凭据以配置中心（引擎）为准，这里只读展示；登录/更新请进配置中心。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                // 脱钩落点提示：凭据在配置中心、只是落在旧
                // 位置（cwd 根 db.json），打开一次接口后网关
                // 自动合并入仓并封存旧文件，无需重新登录。
                if !CloudDriveCredentialStore
                    .detachedCredentialKeys.isEmpty {
                    Text("检测到凭据落在旧位置（配置中心一直有、只是落点脱钩），打开一次接口后会自动合并，无需重新登录。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(24)
            .padding(.bottom, DockLayout.settingsContentBottomPadding)
            .settingsDockScroll()
        }
        .themedPageBackground(paused: showConfigCenter)
        .settingsDockAutoHide()
        .navigationTitle("网盘设置")
        .onAppear { refreshToken += 1 }
        .sheet(isPresented: $showConfigCenter,
               onDismiss: { refreshToken += 1 }) {
            ConfigCenterWebView()
        }
    }

    /// 站源配置：猫源引擎自带 /website 配置页（网盘登录/站源
    /// 设置/综合设置/备份数据），引擎常驻监听 9988。配置中心
    /// 是凭据单一事实源（引擎 db.json），接口站源与内置网盘
    /// 聚合共用；本页只读展示状态，不再另存一份。
    private var configCenterEntry: some View {
        SectionCard(title: "站源配置") {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    showConfigCenter = true
                } label: {
                    Label("打开配置中心", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.primary)
            }
            .padding(16)
        }
    }

    /// 只读状态行：生效凭据来自配置中心（引擎 db.json）单一
    /// 事实源，原生页不再编辑/保存，避免双轨凭据互相顶替。
    private func credentialRow(_ provider: CloudDriveProvider) -> some View {
        let _ = refreshToken
        // 单源口径：含 123 在内都以配置中心引擎 db 为准
        // 展示（此前 123 因无原生凭据字段恒报无需登录，
        // 配置中心配了也看不见，与诊断口径不一致）。
        let presence = CloudDriveCredentialStore.presence(
            for: provider)
        return HStack {
            Text(provider.title)
                .foregroundColor(.primary)
            Spacer()
            Text(presence.configured
                 ? "已配置 · \(presence.source)" : presence.source)
                .font(.caption)
                .foregroundColor(presence.configured
                                 ? AppTheme.primary : .secondary)
        }
        .padding(16)
    }
}
