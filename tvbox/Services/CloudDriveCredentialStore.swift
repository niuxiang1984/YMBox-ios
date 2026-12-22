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

    /// 当前接口隔离标识（cookie 不跨接口共享）。
    static var currentConfigId: String {
        ApiConfig.mirroredCurrentConfigId
    }

    static func value(for credential: Credential) -> String {
        fileStore.values(configId: currentConfigId)[credential.rawValue] ?? ""
    }

    static func save(_ value: String, for credential: Credential) throws {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.lengthOfBytes(using: .utf8) <= maximumCredentialBytes else {
            throw CloudDriveCredentialError.tooLarge(maximumCredentialBytes)
        }
        do {
            try fileStore.save(normalized, forKey: credential.rawValue,
                               configId: currentConfigId)
        } catch {
            throw CloudDriveCredentialError.file(error.localizedDescription)
        }
    }

    /// 已配置数以单一事实源（引擎 db.json，见 gatewayValues）为准，
    /// 不再只数原生存储——配置中心登录后原生长度为 0 曾误报未配置。
    static var configuredCount: Int {
        gatewayValues.count
    }

    /// 仅传给 App 内置信任的执行组件，不进入用户的影视接口配置。
    /// 单一事实源（对齐 Arcane/ReelFlow/UZN/MiraPlay）：引擎
    /// /website 配置中心落盘的 db.json 是唯一权威凭据；原生存储
    /// 只作只读展示与历史兜底——引擎有可用值时绝不被原生旧值
    /// 按长度/评分顶替（双轨合并正是「登录了却没凭据/凭据
    /// 过期复活」的来源）。仅当引擎缺项、占位或缺关键键而
    /// 原生值完整时，才用原生兜底（旧版本原生填的凭据不丢）。
    static var gatewayValues: [String: String] {
        gatewayValues(for: currentConfigId)
    }

    /// 按指定接口取凭据：请求采样 configId 后用同一 id
    /// 取值，切换瞬间不拼出混合包。
    static func gatewayValues(for configId: String) -> [String: String] {
        let storedValues = fileStore.values(configId: configId)
        let scanned = engineConfigValues(configId: configId)
        var values: [String: String] = [:]
        for provider in CloudDriveProvider.allCases {
            let native = provider.credential
                .flatMap { storedValues[$0.rawValue] }
            let engine = scanned[provider.gatewayKey]
            if let engine, !engine.isEmpty,
               !isPlaceholderCredential(engine),
               missingEssentialKeys(in: engine,
                                    for: provider.gatewayKey).isEmpty {
                values[provider.gatewayKey] = engine
            } else if let native, !native.isEmpty,
                      !isPlaceholderCredential(native) {
                values[provider.gatewayKey] = native
            } else if let engine, !engine.isEmpty,
                      !isPlaceholderCredential(engine) {
                // 引擎值缺关键键且无原生兜底：仍以引擎为准透传，
                // 诊断会报缺关键键，引导去配置中心重新登录。
                values[provider.gatewayKey] = engine
            }
        }
        for (key, value) in scanned where values[key] == nil
            && !isPlaceholderCredential(value) {
            values[key] = value
        }
        return values
    }

    /// 只读展示用：某网盘当前生效凭据来源（不含值）。
    static func presence(for provider: CloudDriveProvider)
        -> (configured: Bool, source: String) {
        let engine = engineConfigValues()[provider.gatewayKey]
        let value = gatewayValues[provider.gatewayKey]
        guard let value, !value.isEmpty else { return (false, "未配置") }
        if value == engine { return (true, "配置中心") }
        return (true, "本机兜底")
    }

    /// 各网盘 Cookie 的关键键：缺了必判未登录。扫描/原生值
    /// 完整性按此评分，诊断只报键名与长度、不报值。
    static let essentialCookieKeys: [String: [String]] = [
        "quarkCookie": ["__pus", "__puus"],
        "ucCookie": ["__pus", "__puus"],
        "baiduCookie": ["BDUSS"],
        "pan115Cookie": ["UID", "CID"],
        "tianyiCookie": ["COOKIE_LOGIN_USER"],
        "pan123Cookie": ["session", "token"]
    ]

    static func cookieKeys(in value: String) -> [String] {
        value.split(separator: ";").compactMap { part in
            let key = part.split(separator: "=", maxSplits: 1).first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return key.isEmpty ? nil : key
        }
    }

    static func missingEssentialKeys(
        in value: String, for gatewayKey: String
    ) -> [String] {
        guard let essential = essentialCookieKeys[gatewayKey] else { return [] }
        let keys = Set(cookieKeys(in: value))
        // 关键键任一存在即可（夸克 __pus/__puus 二选一）。
        if essential.contains(where: keys.contains) { return [] }
        return essential
    }

    static func isPlaceholderCredential(_ value: String) -> Bool {
        let lower = value.lowercased()
        let markers = ["your_cookie", "your-cookie", "请填写", "请输入",
                       "占位", "placeholder", "xxxxxx", "cookie_here",
                       "填入", "示例"]
        return markers.contains(where: lower.contains)
    }

    private static func credentialScore(
        _ value: String, for gatewayKey: String
    ) -> Int {
        var score = min(value.count, 4000)
        if missingEssentialKeys(in: value, for: gatewayKey).isEmpty {
            score += 100_000
        }
        score += cookieKeys(in: value).count * 10
        return score
    }

    /// 诊断用凭据有无+来源（不含值）：区分原生设置保存与
    /// 引擎配置页扫描补齐，定位「配了却读不到」卡在哪一层。
    static var presenceSummary: String {
        let stored = fileStore.values(configId: currentConfigId)
        let engine = engineConfigValues()
        let merged = gatewayValues
        return CloudDriveProvider.allCases.map { provider in
            let native = provider.credential
                .flatMap { stored[$0.rawValue] }
            let scanned = engine[provider.gatewayKey]
            guard let value = merged[provider.gatewayKey],
                  !value.isEmpty else {
                // =无带层级信息判层：原生桶键数/扫描候选/
                // 旧池待认领数/超限跳过数，不含任何值。
                let stats = engineScanStats
                return "\(provider.title)=无(原生桶键\(stored.count)"
                    + ",扫描候选\(stats.candidates)"
                    + ",旧池\(stats.legacyPool)"
                    + ",超限跳过\(stats.oversized)"
                    + ",committed\(currentConfigId == ApiConfig.mirroredCommittedConfigId ? "合" : "未合"))"
            }
            // 报实际选用来源（按完整度评分选出的那个），不是
            // 「原生有值就报原生」；两候选长度一并报，便于与
            // gateway 报错里的凭据长/键数对位。
            let source = value == scanned ? "引擎db"
                : (value == native ? "原生兜底" : "合并")
            let missing = missingEssentialKeys(
                in: value, for: provider.gatewayKey)
            let keys = cookieKeys(in: value)
            return "\(provider.title)=有(\(source),长\(value.count)"
                + ",键\(keys.count)"
                + ",原生长\(native?.count ?? 0),扫描长\(scanned?.count ?? 0)"
                + (missing.isEmpty ? "" : ",缺关键键\(missing.joined(separator: "/"))")
                + ")"
        }.joined(separator: " ")
    }

    /// 引擎配置键别名（归一化后比较：小写、去 _/-/空格）。
    /// 猫源 /website 落盘 db.json 的键名各包不一：夸克有
    /// quarkCookie/quark_cookie/cookie_quark/quarkCookies 等
    /// 形态，值也可能是 {cookie:...} 对象或 [{name,value}]
    /// 数组；只认单一键名+字符串值正是夸克读不到的原因之一。
    private static let engineKeyAliases: [String: [String]] = [
        "quarkCookie": ["quarkCookie", "quark_cookie", "cookie_quark",
                        "quarkCookies", "夸克Cookie", "quark"],
        "baiduCookie": ["baiduCookie", "baidu_cookie", "cookie_baidu",
                        "baiduCookies", "百度Cookie", "baidu"],
        "ucCookie": ["ucCookie", "uc_cookie", "cookie_uc",
                     "ucCookies", "UC Cookie", "uc"],
        "pan115Cookie": ["pan115Cookie", "115Cookie", "115_cookie",
                         "cookie115", "cookie_115", "pan115"],
        "tianyiCookie": ["tianyiCookie", "tianyi_cookie", "189Cookie",
                         "cookie_189", "tianyi"],
        "xunleiToken": ["xunleiToken", "xunlei_token", "thunderToken",
                        "xunleiCookie", "xunlei"],
        "aliToken": ["aliToken", "ali_token", "aliRefreshToken",
                     "aliyunToken", "alipanToken", "ali"],
        "pan123Cookie": ["pan123Cookie", "123Cookie", "123_cookie",
                         "cookie_123", "pan123"]
    ]

    private static func normalizedKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static let normalizedAliases: [String: Set<String>] = {
        engineKeyAliases.mapValues { Set($0.map(normalizedKey)) }
    }()

    /// 扫描缓存：按候选文件路径+大小+修改时间签名失效，
    /// 避免每次 invoke 全量解析 db.json（可达数 MB）。
    struct EngineScanStats {
        var candidates = 0
        var legacyPool = 0
        var oversized = 0
    }

    private static var scanCache: (signature: String,
                                   values: [String: String],
                                   stats: EngineScanStats)?
    /// 最近一次引擎扫描层级统计（诊断判层用，无值）。
    private(set) static var engineScanStats = EngineScanStats()
    private static let scanLock = NSLock()

    /// 扫描引擎配置目录。真实结构（catvod-manager/mobile-entry）：
    /// Application Support/TVBox/MobileSpiderConfig/runtime/
    /// <bundle digest>/<configId>/db.json（引擎 /website
    /// 凭据落盘处，按接口隔离：只扫当前接口子目录，别的
    /// 接口 db.json 绝不合并进来，cookie 不共享）。旧版
    /// 无接口子目录的 db.json 由网关迁移认领到当前接口
    /// 子目录后才会被扫到。
    /// 旧扫描三处硬伤：db.json 上限 2MB（首页缓存+配置常
    /// 超过，整文件跳过）、200 文件上限按枚举序可能先耗在
    /// 缓存文件上、多 digest 目录旧文件先命中顶替新配置。
    /// 现口径：db.json/config* 优先、db.json 上限 64MB（与网关认领同口径）、
    /// 同键取修改时间最新文件的值。
    static func engineConfigValues() -> [String: String] {
        engineConfigValues(configId: currentConfigId)
    }

    static func engineConfigValues(configId: String) -> [String: String] {
        guard !configId.isEmpty else { return [:] }
        let fm = FileManager.default
        let roots = [
            fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("TVBox/MobileSpiderConfig"),
            fm.urls(for: .cachesDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("TVBox/MobileSpider"),
            fm.urls(for: .cachesDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("TVBox/SpiderGateway/runtime")
        ].compactMap { $0 }
        var candidates: [(url: URL, size: Int, modified: Date, priority: Int)] = []
        var stats = EngineScanStats()
        for root in roots {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.fileSizeKey,
                                            .contentModificationDateKey,
                                            .isDirectoryKey],
                options: [.skipsHiddenFiles]) else { continue }
            for case let file as URL in enumerator {
                let rawName = file.lastPathComponent.lowercased()
                // 诊断层级：无主旧池（digest 目录下无接口子
                // 目录的 db.json/旧封存）待网关认领计数；
                // 接口子目录名是 32 位 hex，digest 是 64 位。
                if rawName == "db.json"
                    || rawName == "db.json.legacy-claimed" {
                    let parent = file.deletingLastPathComponent()
                        .lastPathComponent
                    let isHex = parent.allSatisfy {
                        $0.isHexDigit && !$0.isUppercase }
                    if parent == ".config-backup"
                        || (isHex && parent.count == 64) {
                        stats.legacyPool += 1
                    }
                }
                // 接口隔离：路径必须含当前接口子目录段。
                guard file.pathComponents.contains(configId) else { continue }
                let name = rawName
                let ext = file.pathExtension.lowercased()
                let isDB = name == "db.json"
                guard isDB || name.hasPrefix("config")
                        || ["json", "db", "txt"].contains(ext),
                      let values = try? file.resourceValues(
                          forKeys: [.fileSizeKey,
                                    .contentModificationDateKey,
                                    .isDirectoryKey]),
                      values.isDirectory != true,
                      let size = values.fileSize, size > 0
                else { continue }
                if size > (isDB ? 64 : 2) * 1024 * 1024 {
                    if isDB { stats.oversized += 1 }
                    continue
                }
                candidates.append((file, size,
                                   values.contentModificationDate ?? .distantPast,
                                   isDB ? 0 : (name.hasPrefix("config") ? 1 : 2)))
            }
        }
        // db.json 优先、同级新文件优先；上限 60 个候选防卡。
        candidates.sort {
            ($0.priority, -$0.modified.timeIntervalSince1970)
                < ($1.priority, -$1.modified.timeIntervalSince1970)
        }
        candidates = Array(candidates.prefix(60))
        stats.candidates = candidates.count
        let signature = configId + "|池\(stats.legacyPool)超\(stats.oversized)|"
            + candidates.map {
            "\($0.url.path)|\($0.size)|\($0.modified.timeIntervalSince1970)"
        }.joined(separator: ";")
        scanLock.lock()
        if let cache = scanCache, cache.signature == signature {
            let values = cache.values
            engineScanStats = cache.stats
            scanLock.unlock()
            return values
        }
        scanLock.unlock()
        var found: [String: String] = [:]
        // 从旧到新收集，新文件的值覆盖旧 digest 目录的残留。
        for candidate in candidates.reversed() {
            guard let data = try? Data(contentsOf: candidate.url),
                  let text = String(data: data, encoding: .utf8)
            else { continue }
            collectEngineValues(from: text, into: &found)
        }
        scanLock.lock()
        scanCache = (signature, found, stats)
        engineScanStats = stats
        scanLock.unlock()
        return found
    }

    private static func collectEngineValues(
        from text: String, into found: inout [String: String]
    ) {
        if let data = text.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) {
            collectEngineValues(fromJSON: root, into: &found, depth: 0)
            return
        }
        // 非 JSON 文本兜底："key":"value" 正则形态。
        for (canonical, aliases) in engineKeyAliases {
            for alias in aliases {
                let pattern = "\"\(NSRegularExpression.escapedPattern(for: alias))\""
                    + "\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)\""
                guard let regex = try? NSRegularExpression(
                    pattern: pattern, options: [.caseInsensitive]),
                      let match = regex.firstMatch(
                          in: text, range: NSRange(text.startIndex..., in: text)),
                      let range = Range(match.range(at: 1), in: text)
                else { continue }
                let value = unescapeJSONString(String(text[range]))
                if isPlausibleCredential(value, for: canonical) {
                    keepBest(value, for: canonical, into: &found)
                    break
                }
            }
        }
    }

    private static func unescapeJSONString(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 裸键名（quark/uc/baidu 等）只在值确像凭据时采信，
    /// 避免把站点名/开关值误当 Cookie。
    private static func isPlausibleCredential(
        _ value: String, for canonical: String
    ) -> Bool {
        guard !value.isEmpty, value.count <= 32 * 1024,
              !isPlaceholderCredential(value) else { return false }
        if value.contains("=") { return true }
        // token 形态（阿里/迅雷 refresh token 无等号）。
        return ["aliToken", "xunleiToken"].contains(canonical)
            && value.count >= 16 && !value.contains(" ")
    }

    /// 同键多候选（新旧 digest/嵌套配置）保留完整性评分最高者，
    /// 不让后遍历到的短值/错键值顶替完整 Cookie。
    private static func keepBest(
        _ value: String, for canonical: String,
        into found: inout [String: String]
    ) {
        if let existing = found[canonical],
           credentialScore(existing, for: canonical)
               >= credentialScore(value, for: canonical) {
            return
        }
        found[canonical] = value
    }

    private static func collectEngineValues(
        fromJSON node: Any, into found: inout [String: String], depth: Int
    ) {
        guard depth <= 8 else { return }
        if let object = node as? [String: Any] {
            for (key, raw) in object {
                let normalized = normalizedKey(key)
                for (canonical, aliases) in normalizedAliases
                where aliases.contains(normalized) {
                    if let value = credentialString(from: raw),
                       isPlausibleCredential(value, for: canonical) {
                        keepBest(value, for: canonical, into: &found)
                    }
                }
                collectEngineValues(fromJSON: raw, into: &found,
                                    depth: depth + 1)
            }
        } else if let array = node as? [Any] {
            for item in array {
                collectEngineValues(fromJSON: item, into: &found,
                                    depth: depth + 1)
            }
        }
    }

    /// 凭据值形态：字符串 / {cookie|token|value:...} 对象 /
    /// [{name,value}] 或 {名:值} 的 Cookie 键值集合。
    private static func credentialString(from raw: Any) -> String? {
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let object = raw as? [String: Any] {
            for key in ["cookie", "token", "value", "refreshToken",
                        "refresh_token"] {
                if let value = object[key] as? String,
                   !value.trimmingCharacters(
                       in: .whitespacesAndNewlines).isEmpty {
                    return value.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                }
            }
            // 猫源轮换存储形态 {"/quark/<md5>": "<完整Cookie>"}
            // 落盘为 {md5: cookie}：值本身已是完整 Cookie 时
            // 取最长者，绝不能拼成 "<md5>=__pus=...; ..."——
            // 拼出的值更长、评分更高，会顶替真 Cookie 且首键
            // 被污染，夸克判未登录。
            let cookieLikeValues = object.values.compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.contains("=") && $0.contains(";") }
            if let longest = cookieLikeValues.max(by: { $0.count < $1.count }) {
                return longest
            }
            // 键值集合形态只认全字符串、键名像 Cookie 名的
            // 小对象，防把站点配置对象误拼成 Cookie。
            guard object.count <= 24,
                  object.values.allSatisfy({ $0 is String }) else { return nil }
            let pairs = object.compactMap { key, value -> String? in
                guard let text = value as? String, !text.isEmpty,
                      key.range(of: "^[A-Za-z0-9_.-]+$",
                                options: .regularExpression) != nil
                else { return nil }
                return "\(key)=\(text)"
            }
            guard pairs.count == object.count else { return nil }
            return pairs.isEmpty ? nil : pairs.sorted().joined(separator: "; ")
        }
        if let array = raw as? [Any] {
            let pairs = array.compactMap { item -> String? in
                guard let object = item as? [String: Any],
                      let name = object["name"] as? String,
                      let value = object["value"] as? String,
                      !name.isEmpty, !value.isEmpty else { return nil }
                return "\(name)=\(value)"
            }
            return pairs.isEmpty ? nil : pairs.joined(separator: "; ")
        }
        return nil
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

    /// 按接口分仓：文件结构 {configId: {key: value}}。
    /// 旧版扁平 {key: value} 首次按接口读取时整体认领到
    /// 当前接口（旧凭据归当前接口，不丢已配 cookie，
    /// 认领后别的接口读不到）。
    func values(configId: String) -> [String: String] {
        guard !configId.isEmpty else { return [:] }
        var all = loadAll()
        // 旧扁平仓只在该接口已成功加载后认领，失败/路过
        // 接口读不到也不拿走；认领时合并缺项不丢弃。
        if configId == ApiConfig.mirroredCommittedConfigId,
           let legacy = all.removeValue(forKey: Self.legacyBucket) {
            var bucket = all[configId] ?? [:]
            for (key, value) in legacy where bucket[key] == nil {
                bucket[key] = value
            }
            all[configId] = bucket
            try? persist(all)
        }
        return all[configId] ?? [:]
    }

    func save(_ value: String, forKey key: String,
              configId: String) throws {
        guard !configId.isEmpty else {
            throw CloudDriveCredentialError.file("接口未加载")
        }
        var all = loadAll()
        if configId == ApiConfig.mirroredCommittedConfigId,
           let legacy = all.removeValue(forKey: Self.legacyBucket) {
            var bucket = all[configId] ?? [:]
            for (key, value) in legacy where bucket[key] == nil {
                bucket[key] = value
            }
            all[configId] = bucket
        }
        var storedValues = all[configId] ?? [:]
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty {
            storedValues.removeValue(forKey: key)
        } else {
            storedValues[key] = normalized
        }
        all[configId] = storedValues
        try persist(all)
    }

    private static let legacyBucket = "__legacy__"

    private func loadAll() -> [String: [String: String]] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        if let nested = try? JSONDecoder().decode(
            [String: [String: String]].self, from: data) {
            return nested
        }
        if let flat = try? JSONDecoder().decode(
            [String: String].self, from: data), !flat.isEmpty {
            return [Self.legacyBucket: flat]
        }
        return [:]
    }

    private func persist(_ all: [String: [String: String]]) throws {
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
        let data = try JSONEncoder().encode(all)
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
            // 内置网盘聚合搜索覆盖夸克/阿里/123/百度/UC（cloud-pan.mjs cloud_types，与 JS provider 表一致）。
            if source.key == SourceBean.cloudPanKey || source.isCloudShareCatalog {
                found.formUnion([.quark, .ali, .pan123, .baidu, .uc])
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
