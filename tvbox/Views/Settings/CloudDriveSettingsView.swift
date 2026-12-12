import SwiftUI

/// 网盘设置：入口按当前接口实际用到的网盘动态生成（识别不到时全部兜底），
/// 切换接口随之更新，已填凭据保留。
struct CloudDriveSettingsView: View {
    @ObservedObject private var apiConfig = ApiConfig.shared
    @State private var showConfigCenter = false
    @State private var values: [CloudDriveProvider: String] = [:]
    @State private var message = ""
    @State private var isError = false
    @State private var loginProvider: CloudDriveLoginProvider?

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
                        if provider.credential != nil {
                            credentialField(provider)
                        } else {
                            HStack {
                                Text(provider.title)
                                    .foregroundColor(.primary)
                                Spacer()
                                Text("无需登录凭据")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(16)
                        }
                    }
                }

                Text(isFallbackAll
                     ? "当前接口未声明网盘类型，已列出全部支持的网盘。凭据只保存在本机私有目录，网盘源请求时自动使用。"
                     : "已按当前接口用到的网盘生成入口，切换接口后自动更新。凭据只保存在本机私有目录，网盘源请求时自动使用。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if !message.isEmpty {
                    Text(message)
                        .font(.subheadline)
                        .foregroundColor(AppTheme.primary)
                }

                Button(action: save) {
                    Label("保存网盘凭据", systemImage: "key.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.primary)
            }
            .padding(24)
        }
        .themedPageBackground()
        .navigationTitle("网盘设置")
        .onAppear { loadValues() }
        .sheet(isPresented: $showConfigCenter) {
            ConfigCenterWebView()
        }
        .sheet(item: $loginProvider) { provider in
            CloudDriveWebLoginView(provider: provider) { credential in
                saveScannedCredential(credential, for: provider)
            }
        }
    }

    /// 站源配置：猫源引擎自带 /website 配置页（网盘登录/站源
    /// 设置/综合设置/备份数据），引擎常驻监听 9988，浏览器输入
    /// http://127.0.0.1:9988/website 也能打开。引擎页凭据存引擎
    /// 本地配置、供接口站源使用；下方原生凭据供内置网盘聚合
    /// 使用，两处分工不同、互不同步。
    private var configCenterEntry: some View {
        SectionCard(title: "站源配置") {
            VStack(alignment: .leading, spacing: 12) {
                Text("打开接口的配置中心（网盘登录、站源设置、综合设置、备份数据）。需先在首页加载过该接口，引擎服务才会常驻。")
                    .font(.caption)
                    .foregroundColor(.secondary)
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

    private func credentialField(_ provider: CloudDriveProvider) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(provider.credentialTitle)
                    .foregroundColor(.primary)
                Spacer()
                if let login = CloudDriveLoginProvider(provider) {
                    Button {
                        loginProvider = login
                    } label: {
                        Label("扫码登录", systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(.bordered)
                    .tint(AppTheme.primary)
                }
            }
            SecureField(provider.placeholder, text: binding(for: provider))
                .textFieldStyle(.plain)
                .padding(12)
                .background(Color.primary.opacity(0.08))
                .cornerRadius(10)
        }
        .padding(16)
    }

    private func binding(for provider: CloudDriveProvider) -> Binding<String> {
        Binding(
            get: { values[provider] ?? "" },
            set: { values[provider] = $0 }
        )
    }

    private func loadValues() {
        for provider in CloudDriveProvider.allCases {
            guard let credential = provider.credential else { continue }
            values[provider] = CloudDriveCredentialStore.value(for: credential)
        }
    }

    private func saveScannedCredential(_ credential: String, for login: CloudDriveLoginProvider) {
        let provider = login.provider
        guard let target = provider.credential else { return }
        do {
            values[provider] = credential
            try CloudDriveCredentialStore.save(credential, for: target)
            #if os(macOS)
            EmbeddedSpiderGateway.shared.stop()
            #endif
            isError = false
            message = "\(provider.title)扫码登录成功，凭据已保存"
            loginProvider = nil
        } catch {
            isError = true
            message = error.localizedDescription
        }
    }

    private func save() {
        do {
            for provider in CloudDriveProvider.allCases {
                guard let credential = provider.credential else { continue }
                try CloudDriveCredentialStore.save(values[provider] ?? "", for: credential)
            }
            #if os(macOS)
            EmbeddedSpiderGateway.shared.stop()
            #endif
            isError = false
            message = "已安全保存；下次网盘请求会自动使用新凭据"
        } catch {
            isError = true
            message = error.localizedDescription
        }
    }
}
