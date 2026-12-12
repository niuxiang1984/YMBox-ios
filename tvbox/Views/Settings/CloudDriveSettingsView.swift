import SwiftUI
import CoreImage.CIFilterBuiltins

/// 网盘设置：入口按当前接口实际用到的网盘动态生成（识别不到时全部兜底），
/// 切换接口随之更新，已填凭据保留。
struct CloudDriveSettingsView: View {
    @ObservedObject private var apiConfig = ApiConfig.shared
    @ObservedObject private var configCenter = ConfigCenterWebService.shared
    @Environment(\.scenePhase) private var scenePhase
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
                configCenterCard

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
        .onAppear {
            loadValues()
            // 本机配置服务只在本页打开期间运行，离开即停。
            configCenter.start(providers: providers)
        }
        .onDisappear { configCenter.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                configCenter.start(providers: providers)
            } else {
                configCenter.stop()
            }
        }
        .onChange(of: providers) { _, newProviders in
            // 切换接口后表单网盘项同步更新（服务不重启）。
            configCenter.start(providers: newProviders)
        }
        .sheet(item: $loginProvider) { provider in
            CloudDriveWebLoginView(provider: provider) { credential in
                saveScannedCredential(credential, for: provider)
            }
        }
    }

    /// 扫码配置：本机 9988 配置服务（猫源 /website 的 iOS 等价），
    /// 同 Wi-Fi 设备扫码打开表单填写网盘凭据。服务只在本页
    /// 打开期间运行，扫码填写时请保持本页打开。
    private var configCenterCard: some View {
        SectionCard(title: "扫码配置") {
            VStack(spacing: 12) {
                switch configCenter.state {
                case .running:
                    if let url = configCenter.lanURLString {
                        if let qr = Self.qrImage(for: url) {
                            qr
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 180, height: 180)
                                .padding(10)
                                .background(Color.white)
                                .cornerRadius(12)
                        }
                        Text(url)
                            .font(.subheadline.monospaced())
                            .textSelection(.enabled)
                        Text("用同一 Wi-Fi 下的手机/电脑扫码或打开上面的网址填写网盘凭据。填写期间请保持本页打开，离开本页服务即停止。若扫码打不开，请在系统设置中允许本 App 的「本地网络」权限，并确认两台设备在同一 Wi-Fi。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    } else {
                        Text("未取到本机局域网 IP，请连接 Wi-Fi 后重试；若系统询问「本地网络」权限请允许。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                case .starting, .stopped:
                    Text("正在启动本机配置服务…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                case .failed(let reason):
                    Text(reason)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试启动") {
                        configCenter.start(providers: providers)
                    }
                    .buttonStyle(.bordered)
                    .tint(AppTheme.primary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(16)
        }
    }

    private static func qrImage(for text: String) -> Image? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(
            by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent)
        else { return nil }
        #if os(macOS)
        return Image(nsImage: NSImage(cgImage: cgImage,
                                      size: NSSize(width: 180, height: 180)))
        #else
        return Image(uiImage: UIImage(cgImage: cgImage))
        #endif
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
