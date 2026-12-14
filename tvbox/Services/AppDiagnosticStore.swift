import Foundation
#if os(iOS)
import UIKit
#endif

/// 诊断导出：播放失败/设置页一键复制分享。只含打码信息：
/// scheme/域名打码/后缀/query 键名、header 键与有无、引擎
/// 梯队、探活状态、KSOptions 关键字段、配置监听、弹幕、
/// 徽章、版本。不含完整 token/Cookie/凭据。
@MainActor
final class AppDiagnosticStore: ObservableObject {
    static let shared = AppDiagnosticStore()
    @Published var playbackSection = "（暂无播放失败记录）"
    /// 解析侧诊断（百度直链探活形态/胜出/本地代理转发）：
    /// 独立字段拼进播放段，播放器首帧/失败覆写 playbackSection
    /// 时不被冲掉。
    @Published var resolveNote = ""
    /// 起播分段计时（详情页写解析/净化代理段，播放器首帧/
    /// 失败时拼 load/首帧段）：定位起播慢在解析、探活
    /// （探活耗时在 resolveNote）、净化/代理还是引擎 load。
    @Published var startupTimingNote = ""
    @Published var configSection = "（未查询）"
    @Published var danmakuSection = "（未请求）"
    @Published var audioInsetNote = ""
    /// 画中画独立段：PiP 每步（点按/possible/start 结果/
    /// delegate 回调）追加记录，首帧/失败覆写 playbackSection
    /// 时不被冲掉——PiP 三轮无日志全靠猜，此段定性。
    @Published var pipNote = ""
    func appendPiPNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        pipNote += "\n[\(stamp)] \(line)"
        if pipNote.count > 4000 { pipNote = String(pipNote.suffix(4000)) }
    }
    /// 预载独立段：预载下一集/详情预载的触发、解析、片头
    /// 预拉字节、命中/过期/未命中原因逐条记录，定位
    /// 「开了预载切集仍等几秒」卡在哪一段。
    @Published var preloadNote = ""
    func appendPreloadNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        preloadNote += "\n[\(stamp)] \(line)"
        if preloadNote.count > 4000 { preloadNote = String(preloadNote.suffix(4000)) }
    }
    /// 拖动预览独立段：开关、AE 缓存帧支持/命中、AVAsset
    /// 兜底资格/命中逐条记录，定位预览不出图卡在哪路。
    @Published var seekPreviewNote = ""
    func appendSeekPreviewNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        seekPreviewNote += "\n[\(stamp)] \(line)"
        if seekPreviewNote.count > 4000 {
            seekPreviewNote = String(seekPreviewNote.suffix(4000))
        }
    }
    /// 回前台恢复独立段：长后台暂停后引擎/管线健康检查、
    /// 探活播放、超时同地址重载/失败换线逐条记录。
    @Published var foregroundNote = ""
    func appendForegroundNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        foregroundNote += "\n[\(stamp)] \(line)"
        if foregroundNote.count > 4000 {
            foregroundNote = String(foregroundNote.suffix(4000))
        }
    }
    /// 缓存独立段：落盘量/命中率/预拉状态/退出删除动作。
    @Published var cacheNote = ""
    func appendCacheNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        cacheNote += "\n[\(stamp)] \(line)"
        if cacheNote.count > 4000 {
            cacheNote = String(cacheNote.suffix(4000))
        }
    }
    @Published var badgeSection = "（未匹配：徽章匹配未被调用，播放页未挂载或未进全屏）"

    private init() {}

    /// 打码必须如实保留 scheme/host/端口/路径首段，省略处
    /// 一律用「…」标记，绝不把路径尾段直接拼到 host 后面
    /// （旧版 host+path.suffix(32) 把引擎代理
    /// http://localhost:9988/proxy/player/wexYueYue/3/proxy/
    /// yueyue/m3u8 打码成 http://localhoster/wexYueYue/...，
    /// 看起来像代理把域名截断拼到了 localhost 后）。
    nonisolated static func maskedURL(_ urlString: String) -> String {
        guard let components = URLComponents(string: urlString),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty else {
            return "无法解析的地址（长\(urlString.count)）"
        }
        // data:/blob: 等无 host 地址只报 scheme+长度，不拼假路径。
        guard scheme == "http" || scheme == "https" || scheme == "file" else {
            return "\(scheme):（长\(urlString.count)）"
        }
        let rawHost = components.host ?? ""
        if (scheme == "http" || scheme == "https"), rawHost.isEmpty {
            return "无法解析的地址（长\(urlString.count)）"
        }
        let maskedHost: String
        if rawHost.isEmpty {
            maskedHost = ""
        } else if PrebufferCacheService.isLoopbackHost(rawHost) {
            // 本机地址不是秘密且是定位关键（127 预缓冲代理 vs
            // localhost 引擎代理），原样保留不打码。
            maskedHost = rawHost.contains(":") ? "[\(rawHost)]" : rawHost
        } else {
            let labels = rawHost.split(separator: ".").map(String.init)
            maskedHost = labels.enumerated().map { index, label in
                index == labels.count - 1 || label.count <= 2
                    ? label : String(label.prefix(1)) + "***"
            }.joined(separator: ".")
        }
        let port = components.port.map { ":\($0)" } ?? ""
        // 用 percentEncodedPath 切段，避免 %2F 解码造出假段。
        let segments = components.percentEncodedPath
            .split(separator: "/").map(String.init)
        let pathNote: String
        if segments.isEmpty {
            pathNote = components.percentEncodedPath.isEmpty ? "" : "/"
        } else if segments.count == 1 {
            let first = segments[0]
            pathNote = "/" + (first.count > 24
                ? String(first.prefix(24)) + "…" : first)
        } else {
            let first = segments[0]
            let firstNote = first.count > 24
                ? String(first.prefix(24)) + "…" : first
            let last = segments[segments.count - 1]
            let lastNote = last.count > 12
                ? "…" + String(last.suffix(12)) : last
            pathNote = "/\(firstNote)/…/\(lastNote)"
        }
        let queryKeys = components.queryItems?
            .map(\.name).joined(separator: ",") ?? ""
        var result = maskedHost.isEmpty
            ? "\(scheme):\(pathNote)"
            : "\(scheme)://\(maskedHost)\(port)\(pathNote)"
        if !queryKeys.isEmpty {
            result += "?键:\(queryKeys)"
        }
        if components.user != nil {
            result += "·含用户信息"
        }
        if let portValue = components.port,
           !(1...65535).contains(portValue) {
            result += "·端口无效"
        }
        return result
    }

    func report() -> String {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        #if os(iOS)
        let system = "iOS \(UIDevice.current.systemVersion) \(UIDevice.current.model)"
        #else
        let system = "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #endif
        return """
        YMBox-ios 诊断
        App \(version) (\(build)) · \(system)
        时间 \(ISO8601DateFormatter().string(from: Date()))

        [播放]
        \(playbackSection)\(resolveNote.isEmpty ? "" : "\n解析 \(resolveNote)")

        [配置服务]
        \(configSection)
        凭据 \(CloudDriveCredentialStore.presenceSummary)

        [弹幕]
        \(danmakuSection)

        [回前台恢复]\(foregroundNote.isEmpty ? "\n（无记录）" : foregroundNote)

        [画中画]\(pipNote.isEmpty ? "\n（无记录）" : pipNote)

        [缓存]
        \(SparseMediaCache.shared.diagnosticSummary())\(cacheNote)

        [预载]\(preloadNote.isEmpty ? "\n（无记录：未触发预载或开关关）" : preloadNote)

        [拖动预览]\(seekPreviewNote.isEmpty ? "\n（无记录：未拖动或开关关）" : seekPreviewNote)

        [徽章]
        \(badgeSection)\n\(audioInsetNote)

        [崩溃]
        \(CrashLogStore.diagnosticSection())
        """
    }

    func copyToPasteboard() {
        #if os(iOS)
        UIPasteboard.general.string = report()
        #endif
    }
}
