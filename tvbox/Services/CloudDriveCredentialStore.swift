import Foundation

/// 网盘凭据保存在用户 Application Support 私有目录，不进入项目配置或系统钥匙串。
enum CloudDriveCredentialStore {
    static let maximumCredentialBytes = 32 * 1024

    enum Credential: String, CaseIterable {
        case quarkCookie = "quark-cookie"
        case aliToken = "ali-refresh-token"
        case ucCookie = "uc-cookie"
        case pan115Cookie = "115-cookie"
        case baiduCookie = "baidu-cookie"
        case tianyiCookie = "tianyi-cookie"
        case xunleiToken = "xunlei-token"
    }

    private static let fileStore = CloudDriveCredentialFileStore(fileURL: defaultFileURL)

    static func value(for credential: Credential) -> String {
        fileStore.values()[credential.rawValue] ?? ""
    }

    static func save(_ value: String, for credential: Credential) throws {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.lengthOfBytes(using: .utf8) <= maximumCredentialBytes else {
            throw CloudDriveCredentialError.tooLarge(maximumCredentialBytes)
        }
        do {
            try fileStore.save(normalized, forKey: credential.rawValue)
        } catch {
            throw CloudDriveCredentialError.file(error.localizedDescription)
        }
    }

    static var configuredCount: Int {
        let values = fileStore.values()
        return Credential.allCases.reduce(0) {
            $0 + ((values[$1.rawValue] ?? "").isEmpty ? 0 : 1)
        }
    }

    /// 仅传给 App 内置信任的执行组件，不进入用户的影视接口配置。
    static var gatewayValues: [String: String] {
        let storedValues = fileStore.values()
        var values: [String: String] = [:]
        for provider in CloudDriveProvider.allCases {
            guard let credential = provider.credential,
                  let value = storedValues[credential.rawValue],
                  !value.isEmpty else { continue }
            values[provider.gatewayKey] = value
        }
        return values
    }

    private static var defaultFileURL: URL {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return applicationSupport
            .appendingPathComponent("TVBox", isDirectory: true)
            .appendingPathComponent("PrivateConfig", isDirectory: true)
            .appendingPathComponent("cloud-drive-credentials.json")
    }
}

struct CloudDriveCredentialFileStore {
    let fileURL: URL

    func values() -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
              let values = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return values
    }

    func save(_ value: String, forKey key: String) throws {
        var storedValues = values()
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty {
            storedValues.removeValue(forKey: key)
        } else {
            storedValues[key] = normalized
        }

        let directoryURL = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directoryURL.path
        )

        let data = try JSONEncoder().encode(storedValues)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }
}

enum CloudDriveCredentialError: LocalizedError {
    case file(String)
    case tooLarge(Int)

    var errorDescription: String? {
        switch self {
        case .file(let message):
            return "无法保存本机网盘凭据：\(message)"
        case .tooLarge(let maximumBytes):
            return "网盘凭据过大（上限 \(maximumBytes / 1024) KB）"
        }
    }
}


/// 网盘类型：凭据形态与传给猫源引擎 cloudConfig 的键名。
/// 证据口径：内置网关实际消费 quarkCookie（spider-gateway server.mjs），
/// 猫源 index.js init 读取 aliToken/quarkCookie（gateway 测试夹具）；
/// 其余为猫源生态惯例键名，引擎不认时忽略、无副作用。
enum CloudDriveProvider: String, CaseIterable, Identifiable {
    case quark, ali, uc, pan115, baidu, tianyi, xunlei, pan123

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quark: return "夸克网盘"
        case .ali: return "阿里云盘"
        case .uc: return "UC 网盘"
        case .pan115: return "115 网盘"
        case .baidu: return "百度网盘"
        case .tianyi: return "天翼云盘"
        case .xunlei: return "迅雷云盘"
        case .pan123: return "123 网盘"
        }
    }

    var credential: CloudDriveCredentialStore.Credential? {
        switch self {
        case .quark: return .quarkCookie
        case .ali: return .aliToken
        case .uc: return .ucCookie
        case .pan115: return .pan115Cookie
        case .baidu: return .baiduCookie
        case .tianyi: return .tianyiCookie
        case .xunlei: return .xunleiToken
        case .pan123: return nil
        }
    }

    var gatewayKey: String {
        switch self {
        case .quark: return "quarkCookie"
        case .ali: return "aliToken"
        case .uc: return "ucCookie"
        case .pan115: return "pan115Cookie"
        case .baidu: return "baiduCookie"
        case .tianyi: return "tianyiCookie"
        case .xunlei: return "xunleiToken"
        case .pan123: return "pan123Cookie"
        }
    }

    var credentialTitle: String {
        switch self {
        case .ali: return "阿里云盘 Token"
        case .xunlei: return "迅雷云盘 Token"
        default: return "\(title) Cookie"
        }
    }

    var placeholder: String {
        switch self {
        case .ali: return "请输入阿里云盘 refresh token"
        case .xunlei: return "请输入迅雷云盘 token"
        default: return "从已登录\(title)的浏览器请求中复制 Cookie"
        }
    }

    /// 站点 key/name/api/ext 中声明该网盘的关键词。
    var detectionKeywords: [String] {
        switch self {
        case .quark: return ["quark", "夸克"]
        case .ali: return ["alipan", "aliyun", "阿里"]
        case .uc: return ["drive.uc", "uc网盘", "ucpan", "/uc/", "uc_"]
        case .pan115: return ["115网盘", "115pan", "pan115", "115.com"]
        case .baidu: return ["baidu", "百度"]
        case .tianyi: return ["天翼", "cloud.189", "189网盘", "tianyi"]
        case .xunlei: return ["迅雷", "xunlei", "thunder"]
        case .pan123: return ["123网盘", "pan123", "123pan", "123865", "123684"]
        }
    }

    /// 按当前接口站点动态识别用到的网盘；识别不到时返回全部（兜底不让用户无处填）。
    static func detected(from sources: [SourceBean]) -> [CloudDriveProvider] {
        var found: Set<CloudDriveProvider> = []
        for source in sources {
            // 内置网盘聚合搜索覆盖夸克/阿里/123（cloud-pan.mjs cloud_types）。
            if source.key == SourceBean.cloudPanKey || source.isCloudShareCatalog {
                found.formUnion([.quark, .ali, .pan123])
            }
            let haystack = "\(source.key) \(source.name) \(source.api) \(source.ext ?? "")"
                .lowercased()
            for provider in allCases
            where provider.detectionKeywords.contains(where: haystack.contains) {
                found.insert(provider)
            }
        }
        if found.isEmpty { return allCases }
        return allCases.filter(found.contains)
    }
}
