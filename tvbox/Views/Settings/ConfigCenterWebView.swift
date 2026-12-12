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
struct ConfigCenterWebView: View {
    var url: URL = ConfigCenterLink.websiteURL()
    @Environment(\.dismiss) private var dismiss
    @State private var reloadToken = 0
    @State private var loadFailed = false

    var body: some View {
        NavigationStack {
            ZStack {
                ConfigCenterWebRepresentable(
                    url: url, reloadToken: reloadToken,
                    loadFailed: $loadFailed)
                if loadFailed {
                    VStack(spacing: 12) {
                        Text("配置页暂时打不开")
                            .font(.headline)
                        Text("引擎配置服务未就绪：请先在首页打开「配置|中心」站一次，再回到这里；或确认接口已加载。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") {
                            loadFailed = false
                            reloadToken += 1
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.primary)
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
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        loadFailed = false
                        reloadToken += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新")
                }
            }
        }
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
    @Binding var loadFailed: Bool

    func makeCoordinator() -> Coordinator { Coordinator(loadFailed: $loadFailed) }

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
        @Binding var loadFailed: Bool
        var loadedToken = 0

        init(loadFailed: Binding<Bool>) { _loadFailed = loadFailed }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            loadFailed = true
        }

        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            loadFailed = false
        }
    }
}
#endif
