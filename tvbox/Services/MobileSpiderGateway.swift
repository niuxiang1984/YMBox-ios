#if os(iOS)
import Foundation
import MediaPlayer
import TVBoxNodeRuntime
import UIKit

/// Owns the in-process iOS engine; no external server or saved gateway is needed.
@MainActor
final class MobileSpiderGateway {
    static let shared = MobileSpiderGateway()

    private let resourcesDirectory: URL
    private let entryPoint: URL
    private let cacheDirectory: URL
    private let authenticationToken = UUID().uuidString + UUID().uuidString
    private var activeAllowedURLs: Set<String> = []
    private var lifecycleObserversInstalled = false
    private var suspendBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    init(resourcesDirectory: URL? = nil, entryPoint: URL? = nil, cacheDirectory: URL? = nil) {
        let resources = resourcesDirectory
            ?? Bundle.main.bundleURL.appendingPathComponent("SpiderGateway", isDirectory: true)
        self.resourcesDirectory = resources
        self.entryPoint = entryPoint ?? resources.appendingPathComponent("mobile-entry.mjs")
        self.cacheDirectory = cacheDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("TVBox/MobileSpider", isDirectory: true)
    }

    func ensureStarted(allowedBundleURL: String? = nil, replacingAllowlist: Bool = false) async throws -> String {
        guard FileManager.default.fileExists(atPath: entryPoint.path) else {
            throw MobileSpiderError.missingResources
        }
        installLifecycleObserversIfNeeded()
        let requestedURLs = Set(Self.allowedBundleURLs(for: allowedBundleURL))
        activeAllowedURLs = replacingAllowlist ? requestedURLs : activeAllowedURLs.union(requestedURLs)
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        // 引擎配置数据库（/website 网盘凭据）放 Application Support
        // 持久保存，不随 Caches 清理丢失。
        let configDirectory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TVBox/MobileSpiderConfig", isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        // LocalBundles 随网关启动建好，本地导入/已保存本地接口
        // 不因目录不存在 ENOENT（2026-12-17）。
        try FileManager.default.createDirectory(
            at: configDirectory.appendingPathComponent("LocalBundles/.sha256", isDirectory: true),
            withIntermediateDirectories: true)
        let config = try JSONSerialization.data(withJSONObject: [
            "token": authenticationToken,
            "cloudConfig": CloudDriveCredentialStore.gatewayValues,
            "cacheRoot": cacheDirectory.path,
            "configRoot": configDirectory.path,
            "nodeBundleAllowedURLs": activeAllowedURLs.sorted(),
            "nodeBundleAllowChecksumRedirects": true
        ], options: [.sortedKeys])
        guard config.count <= 64 * 1024, let json = String(data: config, encoding: .utf8) else {
            throw MobileSpiderError.invalidConfiguration
        }
        TVBoxNodeRuntime.start(script: entryPoint.path, assetsDirectory: resourcesDirectory.path,
                              runtimeDirectory: cacheDirectory.path,
                              configDirectory: configDirectory.path, configuration: json)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let error = TVBoxNodeRuntime.startupError() {
                throw MobileSpiderError.startupFailed(error)
            }
            if let url = TVBoxNodeRuntime.listeningURL() {
                SpiderGatewaySettings.useEmbeddedGateway(at: url, token: authenticationToken)
                return url
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw MobileSpiderError.startupTimedOut
    }

    /// 隔夜挂起后监听 socket 已死但引擎线程还活着，
    /// ensureStarted 只会回陈旧端口；通知 JS 只重建监听
    /// socket（会话/接口包状态保留，不重加载），ready
    /// 回调会更新 listeningURL。
    nonisolated func requestEngineRestart() {
        TVBoxNodeRuntime.requestLifecycle("repair")
    }

    nonisolated func requestLifecycle(_ command: String) {
        TVBoxNodeRuntime.requestLifecycle(command)
    }

    // MARK: - 后台轻量停服 / 回前台同对象恢复
    //
    // Arcane 式息屏恢复 + ReelFlow 式监听修复的自有实现：
    // 空闲进后台（无保活任务、未播放）只关网关与接口包的
    // 监听 socket，模块对象/站点状态/凭据全保留；回前台
    // 同对象同端口重监听，不重新加载接口包。保活期间
    // （预载/检测进行中）绝不拆服务——静音保活本就是为
    // 让这些任务在后台跑完；播放中同理（本地代理流可能
    // 正被播放器拉取）。任务在后台开始则恢复服务，全部
    // 结束且仍在后台则再轻量停服。
    private func installLifecycleObserversIfNeeded() {
        guard !lifecycleObserversInstalled else { return }
        lifecycleObserversInstalled = true
        let center = NotificationCenter.default
        center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.suspendIfIdle() }
        }
        center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.endSuspendBackgroundTask()
                self?.requestLifecycle("resume")
                CrashLogStore.breadcrumb("网关回前台恢复监听")
            }
        }
        BackgroundKeepAlive.shared.onActivityChanged = { [weak self] active in
            Task { @MainActor in
                guard let self,
                      UIApplication.shared.applicationState == .background
                else { return }
                if active {
                    self.requestLifecycle("resume")
                } else {
                    self.suspendIfIdle()
                }
            }
        }
    }

    private var isPlayingNow: Bool {
        MPNowPlayingInfoCenter.default().playbackState == .playing
    }

    private func suspendIfIdle() {
        guard UIApplication.shared.applicationState == .background,
              !BackgroundKeepAlive.shared.hasActiveReason,
              !isPlayingNow else { return }
        // 给 JS 线程留出关监听的时间：无后台任务时进程
        // 可能立刻被挂起，命令要等回前台才被轮询到，那时
        // 又会被 resume 覆盖（队列只保留最新意图），等于
        // 没停——无害但省电落空。beginBackgroundTask 争取
        // 数秒完成 socket 关闭。
        endSuspendBackgroundTask()
        suspendBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "ymbox-gateway-suspend"
        ) { [weak self] in
            Task { @MainActor in self?.endSuspendBackgroundTask() }
        }
        requestLifecycle("suspend")
        CrashLogStore.breadcrumb("网关后台轻量停服")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            Task { @MainActor in self?.endSuspendBackgroundTask() }
        }
    }

    private func endSuspendBackgroundTask() {
        guard suspendBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(suspendBackgroundTask)
        suspendBackgroundTask = .invalid
    }

    nonisolated static func allowedBundleURLs(for reference: String?) -> [String] {
        var values = [SourceBean.cloudPanBundleURL, SourceBean.cloudPanBundleURL + ".md5"]
        guard let reference, var url = URLComponents(
            string: reference.trimmingCharacters(in: .whitespacesAndNewlines)
        ), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return values }
        // Download credentials stay in the reference, outside the allowlist.
        url.user = nil
        url.password = nil
        url.fragment = nil
        if let value = url.url?.absoluteString { values.append(value) }
        if url.percentEncodedPath.lowercased().hasSuffix(".js.md5") {
            url.percentEncodedPath = String(url.percentEncodedPath.dropLast(4))
            if let value = url.url?.absoluteString { values.append(value) }
        }
        return Array(Set(values)).sorted()
    }
}

enum MobileSpiderError: LocalizedError {
    case missingResources
    case invalidConfiguration
    case startupFailed(String)
    case startupTimedOut

    var errorDescription: String? {
        switch self {
        case .missingResources: return "手机内置脚本组件不完整，请安装新版 IPA"
        case .invalidConfiguration: return "手机内置脚本配置过大或无效"
        case .startupFailed(let message): return message
        case .startupTimedOut: return "手机内置脚本引擎启动超时，请重新启动 App"
        }
    }
}
#endif
