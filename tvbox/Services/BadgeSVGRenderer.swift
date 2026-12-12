import Foundation
import WebKit
import CryptoKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 徽章 SVG 真渲染（用户明确不要文字兜底）：徽章图全是 .svg，
/// iOS 原生不支持，用共享 WKWebView 离屏串行渲染成透明底高清图，
/// 内存 + 磁盘（Caches/BadgeSVG）缓存。下载/渲染失败重试一次，
/// 仍失败返回 nil，调用方隐藏该枚（不显文字徽章）。
@MainActor
final class BadgeSVGRenderer {
    static let shared = BadgeSVGRenderer()

    /// 渲染目标高度（pt）：显示高 22 的 3 倍图。
    private static let renderHeight: CGFloat = 66
    /// 宽度上限（对齐 Android widthIn max = height * 6，显示口径）。
    private static let maxAspect: CGFloat = 6

    private var memoryCache: [String: PlatformImage] = [:]
    private var failedAt: [String: Date] = [:]
    /// 串行链：渲染逐个进行，不阻塞播放、不并发抢 WebView。
    private var chain: Task<PlatformImage?, Never>?
    private var webView: WKWebView?
    private var idleReleaseTask: Task<Void, Never>?
    private let navDelegate = BadgeSVGNavDelegate()

    private init() {}

    /// 取徽章图（缓存命中直出；失败重试一次后 nil）。
    func image(for urlString: String) async -> PlatformImage? {
        let key = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, URL(string: key) != nil else { return nil }
        if let cached = memoryCache[key] { return cached }
        if let disk = Self.readDiskCache(key: key) {
            memoryCache[key] = disk
            return disk
        }
        if let failed = failedAt[key],
           Date().timeIntervalSince(failed) < 60 {
            return nil
        }
        let previous = chain
        let task = Task<PlatformImage?, Never> { @MainActor [weak self] in
            _ = await previous?.value
            guard let self else { return nil }
            if let cached = self.memoryCache[key] { return cached }
            for _ in 0..<2 {
                if let image = await self.renderOnce(urlString: key) {
                    self.memoryCache[key] = image
                    self.failedAt[key] = nil
                    Self.writeDiskCache(key: key, image: image)
                    return image
                }
            }
            self.failedAt[key] = Date()
            return nil
        }
        chain = task
        let result = await task.value
        scheduleIdleRelease()
        return result
    }

    /// 空闲释放渲染 WebView：常驻 WKWebView 进程占内存，
    /// 后台易被系统杀进程（切回像冷启动）。30 秒无渲染即释放，
    /// 下次渲染重建；内存缓存上限 64 枚，磁盘缓存不受影响。
    private func scheduleIdleRelease() {
        idleReleaseTask?.cancel()
        idleReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else { return }
            self?.releaseResidentResources()
        }
    }

    func releaseResidentResources() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        discardWebView()
        if memoryCache.count > 64 {
            memoryCache = Dictionary(uniqueKeysWithValues: Array(memoryCache.prefix(64)))
        }
    }

    // MARK: - 单次渲染

    private func renderOnce(urlString: String) async -> PlatformImage? {
        guard let url = URL(string: urlString),
              let data = await Self.download(url: url)
        else { return nil }
        // 个别包 imageURL 实际是位图：能直接解码就直出。
        if !Self.looksLikeSVG(data), let image = PlatformImage(data: data) {
            return image
        }
        guard Self.looksLikeSVG(data) else { return nil }
        let aspect = Self.aspectRatio(svgData: data)
        let width = min(max(Self.renderHeight * aspect, 12),
                        Self.renderHeight * Self.maxAspect)
        let webView = makeWebView(width: width)
        let loaded = await navDelegate.load(
            webView: webView, data: data,
            baseURL: url.deletingLastPathComponent())
        guard loaded else {
            discardWebView()
            return nil
        }
        // 让根 svg 铺满画布（宽高比已按 viewBox 定框，不变形）。
        _ = try? await webView.evaluateJavaScript(
            """
            (function(){var s=document.documentElement;\
            s.setAttribute('width','100%');s.setAttribute('height','100%');\
            s.style.margin='0';s.style.display='block';\
            document.body && (document.body.style.margin='0');\
            return true;})()
            """)
        // 等一帧布局/字体落定再快照。
        try? await Task.sleep(nanoseconds: 60_000_000)
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: 0, width: width,
                             height: Self.renderHeight)
        config.snapshotWidth = NSNumber(value: Double(width))
        config.afterScreenUpdates = true
        let image: PlatformImage? = await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: config) { image, _ in
                continuation.resume(returning: image)
            }
        }
        guard let image, image.size.width > 0, image.size.height > 0 else {
            discardWebView()
            return nil
        }
        return image
    }

    private func makeWebView(width: CGFloat) -> WKWebView {
        let frame = CGRect(x: -2000, y: 0, width: width,
                           height: Self.renderHeight)
        if let webView {
            webView.frame = frame
            attach(webView)
            return webView
        }
        let config = WKWebViewConfiguration()
        let created = WKWebView(frame: frame, configuration: config)
        created.isOpaque = false
        created.backgroundColor = .clear
        #if os(iOS)
        created.scrollView.backgroundColor = .clear
        created.scrollView.isScrollEnabled = false
        if #available(iOS 15.0, *) {
            created.underPageBackgroundColor = .clear
        }
        #endif
        created.navigationDelegate = navDelegate
        webView = created
        attach(created)
        return created
    }

    /// 离屏但挂进窗口层级（未挂载的 WKWebView 快照可能空白）；
    /// 位置在屏幕外，不闪现、不挡触摸。
    private func attach(_ webView: WKWebView) {
        webView.isUserInteractionEnabled = false
        #if os(iOS)
        guard webView.superview == nil else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        window?.addSubview(webView)
        #else
        guard webView.superview == nil else { return }
        (NSApp.keyWindow ?? NSApp.mainWindow)?.contentView?
            .addSubview(webView)
        #endif
    }

    private func discardWebView() {
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
    }

    // MARK: - 下载 / 解析

    private nonisolated static func download(url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(BadgeStore.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("image/svg+xml,image/*,*/*;q=0.8",
                         forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !data.isEmpty
        else { return nil }
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            return nil
        }
        return data
    }

    private nonisolated static func looksLikeSVG(_ data: Data) -> Bool {
        let head = data.prefix(2048)
        guard let text = String(data: head, encoding: .utf8) else {
            return false
        }
        return text.lowercased().contains("<svg")
    }

    /// 从 viewBox（优先）或 width/height 属性算宽高比；取不到按 3。
    private nonisolated static func aspectRatio(svgData: Data) -> CGFloat {
        guard let text = String(data: svgData.prefix(8192), encoding: .utf8)
        else { return 3 }
        if let viewBox = firstMatch(in: text,
                                    pattern: #"viewBox\s*=\s*["']([^"']+)["']"#) {
            let parts = viewBox
                .components(separatedBy: CharacterSet(charactersIn: " ,"))
                .filter { !$0.isEmpty }
                .compactMap { Double($0) }
            if parts.count == 4, parts[2] > 0, parts[3] > 0 {
                return CGFloat(parts[2] / parts[3])
            }
        }
        let width = firstMatch(in: text,
                               pattern: #"<svg[^>]*\bwidth\s*=\s*["']([0-9.]+)"#)
            .flatMap { Double($0) }
        let height = firstMatch(in: text,
                                pattern: #"<svg[^>]*\bheight\s*=\s*["']([0-9.]+)"#)
            .flatMap { Double($0) }
        if let width, let height, width > 0, height > 0 {
            return CGFloat(width / height)
        }
        return 3
    }

    private nonisolated static func firstMatch(in text: String,
                                               pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern,
                                                   options: [.caseInsensitive]),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    // MARK: - 磁盘缓存

    private nonisolated static func diskCacheURL(key: String) -> URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = caches.appendingPathComponent("BadgeSVG", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        let hash = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hash).png")
    }

    private nonisolated static func readDiskCache(key: String) -> PlatformImage? {
        guard let url = diskCacheURL(key: key),
              let data = try? Data(contentsOf: url),
              !data.isEmpty
        else { return nil }
        return PlatformImage(data: data)
    }

    private nonisolated static func writeDiskCache(key: String,
                                                   image: PlatformImage) {
        guard let url = diskCacheURL(key: key) else { return }
        #if os(macOS)
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else { return }
        try? png.write(to: url, options: .atomic)
        #else
        guard let png = image.pngData() else { return }
        try? png.write(to: url, options: .atomic)
        #endif
    }
}

/// WKWebView 加载等待（完成/失败/超时三路，只回一次）。
@MainActor
private final class BadgeSVGNavDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?

    func load(webView: WKWebView, data: Data, baseURL: URL) async -> Bool {
        finish(false)
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                self?.finish(false)
            }
            webView.load(data, mimeType: "image/svg+xml",
                         characterEncodingName: "utf-8", baseURL: baseURL)
        }
    }

    private func finish(_ ok: Bool) {
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation?.resume(returning: ok)
        continuation = nil
    }

    nonisolated func webView(_ webView: WKWebView,
                             didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.finish(true) }
    }

    nonisolated func webView(_ webView: WKWebView,
                             didFail navigation: WKNavigation!,
                             withError error: Error) {
        Task { @MainActor in self.finish(false) }
    }

    nonisolated func webView(_ webView: WKWebView,
                             didFailProvisionalNavigation navigation: WKNavigation!,
                             withError error: Error) {
        Task { @MainActor in self.finish(false) }
    }
}
