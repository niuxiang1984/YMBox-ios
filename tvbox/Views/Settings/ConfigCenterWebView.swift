import SwiftUI
#if canImport(WebKit)
import WebKit
#endif

/// 接口「配置中心」识别：分类名/条目指向猫源引擎自带
/// http://127.0.0.1:9988/website 配置页。点网址分类标题或
/// 「扫码配置」卡片，App 内 WebView 打开引擎配置页（站源配置：
/// 网盘登录/站源设置/综合设置/备份数据），与其它 app 一致。
/// 引擎服务常驻监听 9988（占用顺延，分类名/卡片图由引擎按
/// 实际端口生成），手机浏览器直接输入该网址也能打开。
enum ConfigCenterLink {
    static func isConfigCenterCategory(name: String) -> Bool {
        // 分类名是引擎生成的配置网址：本接口为 127.0.0.1:9988，
        // 其它版本取局域网网卡 IP（如 172.x），都以 /website 结尾。
        let lower = name.lowercased()
            .trimmingCharacters(in: .whitespaces)
        return lower.hasPrefix("http") && lower.contains("/website")
    }

    static func isConfigCenterItem(name: String, remark: String?) -> Bool {
        if name.contains("扫码配置") { return true }
        if let remark, remark.contains("打开配置") { return true }
        return isConfigCenterCategory(name: name)
    }

    /// 分类展示名：裸配置地址显示为「配置中心」。
    static func displayName(forCategory name: String) -> String {
        isConfigCenterCategory(name: name) ? "配置中心" : name
    }

    /// 引擎配置页地址：优先用分类名里引擎给出的实际端口，
    /// 无则默认 9988。
    static func websiteURL(fromCategory name: String? = nil) -> URL {
        if let name,
           let url = URL(string: name.trimmingCharacters(in: .whitespaces)),
           url.path.hasPrefix("/website") {
            return url
        }
        return URL(string: "http://127.0.0.1:9988/website")!
    }
}

/// 站源配置：内嵌猫源引擎 /website 配置页。
/// 进页先向网关确保监听（降级会话带监听重启、失败监听原地重试），
/// 拿到实际端口再加载 WebView；失败显示具体错误，不再只有「未就绪」。
struct ConfigCenterWebView: View {
    var url: URL = ConfigCenterLink.websiteURL()
    @Environment(\.dismiss) private var dismiss
    @State private var reloadToken = 0
    @State private var loadError: String?
    @State private var resolvedURL: URL?
    @State private var checking = true
    @State private var ensuring = false
    @State private var statusError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                if let resolvedURL {
                    ConfigCenterWebRepresentable(
                        url: resolvedURL, reloadToken: reloadToken,
                        loadError: $loadError)
                }
                if checking {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在启动引擎配置服务…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if let message = statusError ?? loadError {
                    VStack(spacing: 12) {
                        Text("配置页暂时打不开")
                            .font(.headline)
                        Text(message)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") {
                            Task { await ensureListening() }
                        }
                        .buttonStyle(.glassCapsuleProminent)
                    }
                    .padding(24)
                }
            }
            .navigationTitle("站源配置")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { GlassToolbarText(title: "完成") }.buttonStyle(.plain)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await ensureListening() }
                    } label: {
                        GlassToolbarIcon(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("刷新")
                }
            }
            .task { await ensureListening() }
        }
    }

    @MainActor
    private func ensureListening() async {
        guard !ensuring else { return }
        ensuring = true
        defer { ensuring = false }
        checking = true
        statusError = nil
        loadError = nil
        defer { checking = false }
        guard let bundle = Self.currentBundleURL() else {
            // 无猫源接口地址时仍尝试默认地址，失败由 WebView 报错。
            resolvedURL = url
            reloadToken += 1
            return
        }
        do {
            let status = try await SpiderGatewayService.shared
                .ensureConfigCenterListening(bundleURL: bundle)
            AppDiagnosticStore.shared.configSection =
                "监听 \(status.listening) · 端口 \(status.port.map(String.init) ?? "无") · 错误 \(status.error ?? "无")"
            if status.listening {
                let port = status.port ?? url.port ?? 9988
                resolvedURL = URL(string: "http://127.0.0.1:\(port)/website") ?? url
                reloadToken += 1
                // 触发本地网络权限弹窗（回环不触发）：向本机局域网
                // 地址发一次请求，用户允许后扫码/LAN 浏览器也能开；
                // 拒绝不影响本机回环打开。
                Self.triggerLocalNetworkPermission(port: port)
            } else {
                resolvedURL = nil
                let detail = status.error?.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                statusError = "引擎配置服务监听失败"
                    + (detail?.isEmpty == false ? "：\(detail!)" : "")
                    + "。请确认接口已加载后重试；若刚拒绝过本地网络权限，请到系统设置里为本 App 打开。"
            }
        } catch {
            resolvedURL = nil
            statusError = "引擎配置服务启动失败：\(error.localizedDescription)"
        }
    }

    /// 当前猫源接口包地址：首页源 jar 优先，其次配置地址/任一源 jar。
    @MainActor
    private static func currentBundleURL() -> String? {
        let api = ApiConfig.shared
        var candidates: [String?] = [api.configUrl, api.homeSourceBean?.jar]
        // 内置网盘聚合包不是接口引擎，排除以免顶掉配置会话。
        candidates += api.sourceBeanList.map { $0.jar }
            .filter { $0 != SourceBean.cloudPanBundleURL }
        return candidates.compactMap { $0 }.first {
            SpiderGatewayService.isCatVodBundleURL($0)
        }
    }

    private static func triggerLocalNetworkPermission(port: Int) {
        guard let lanIP = lanIPv4Address(),
              let probe = URL(string: "http://\(lanIP):\(port)/website") else { return }
        var request = URLRequest(url: probe)
        request.timeoutInterval = 3
        URLSession.shared.dataTask(with: request) { _, _, _ in }.resume()
    }

    private static func lanIPv4Address() -> String? {
        var address: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            if flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                               &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    address = String(cString: host)
                    break
                }
            }
            cursor = current.pointee.ifa_next
        }
        return address
    }
}

#if canImport(WebKit)
#if os(macOS)
private typealias ConfigCenterRepresentable = NSViewRepresentable
#else
private typealias ConfigCenterRepresentable = UIViewRepresentable
#endif

private struct ConfigCenterWebRepresentable: ConfigCenterRepresentable {
    let url: URL
    let reloadToken: Int
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator { Coordinator(loadError: $loadError) }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ webView: WKWebView, context: Context) {
        update(webView, context: context)
    }
    #else
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ webView: WKWebView, context: Context) {
        update(webView, context: context)
    }
    #endif

    private func makeWebView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        context.coordinator.loadedToken = reloadToken
        webView.load(URLRequest(url: url))
        return webView
    }

    private func update(_ webView: WKWebView, context: Context) {
        if context.coordinator.loadedToken != reloadToken {
            context.coordinator.loadedToken = reloadToken
            webView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        @Binding var loadError: String?
        var loadedToken = 0

        init(loadError: Binding<String?>) { _loadError = loadError }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            let nsError = error as NSError
            loadError = "配置页加载失败（\(nsError.domain) \(nsError.code)）：\(error.localizedDescription)"
        }

        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            loadError = nil
        }
    }
}
#endif
