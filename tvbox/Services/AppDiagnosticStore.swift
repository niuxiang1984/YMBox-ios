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
    @Published var configSection = "（未查询）"
    @Published var danmakuSection = "（未请求）"
    @Published var badgeSection = "（未匹配）"

    private init() {}

    static func maskedURL(_ urlString: String) -> String {
        guard let url = URL(string: urlString) else {
            return "无法解析的地址（长\(urlString.count)）"
        }
        let host = url.host ?? "本地"
        let labels = host.split(separator: ".").map(String.init)
        let maskedHost = labels.enumerated().map { index, label in
            index == labels.count - 1 || label.count <= 2
                ? label : String(label.prefix(1)) + "***"
        }.joined(separator: ".")
        let queryKeys = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.map(\.name).joined(separator: ",") ?? ""
        // 端口与路径首段必须保留：旧版只拼 host+路径尾 32 字，
        // 引擎代理 http://localhost:9988/proxy/<uuid> 被打码成
        // http://localhost<uuid 尾>，看起来像地址拼接丢了端口。
        let port = url.port.map { ":\($0)" } ?? ""
        let segments = url.path.split(separator: "/").map(String.init)
        let pathNote: String
        if segments.isEmpty {
            pathNote = url.path.isEmpty ? "" : "/"
        } else if segments.count == 1 {
            pathNote = "/\(segments[0].prefix(24))"
        } else {
            pathNote = "/\(segments[0])/…\(segments.last!.suffix(12))"
        }
        return "\(url.scheme ?? "?")://\(maskedHost)\(port)\(pathNote)"
            + (queryKeys.isEmpty ? "" : "?键:\(queryKeys)")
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
        \(playbackSection)

        [配置服务]
        \(configSection)
        凭据 \(CloudDriveCredentialStore.presenceSummary)

        [弹幕]
        \(danmakuSection)

        [徽章]
        \(badgeSection)
        """
    }

    func copyToPasteboard() {
        #if os(iOS)
        UIPasteboard.general.string = report()
        #endif
    }
}
