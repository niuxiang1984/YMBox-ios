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

    /// 跨仓一次性救援开关：默认关。cookie 只在配置中心配
    /// 过、诊断却全无时，先看全仓盘点（presenceSummary 末
    /// 行）确认数据在哪一桶；确属别仓且用户确认后，才打开
    /// 此开关让网关把别仓缺项复制进本仓（只复制、不删源
    /// 仓，仍须 committed 门确认）。无 UI 入口，确认后由
    /// 维护者写入此 UserDefaults 键，用完应关回。
    static var crossWarehouseRescueEnabled: Bool {
        UserDefaults.standard.bool(
            forKey: "ym_cross_warehouse_rescue")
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
    /// 脱钩落点（cwd 根 db.json 等，见 engineConfigValues）
    /// 单独标注：值在配置中心、只是落点与 runtime 仓脱钩，
    /// 网关下次建会话合并+封存后回到仓内口径。
    static func presence(for provider: CloudDriveProvider)
        -> (configured: Bool, source: String) {
        let engine = engineConfigValues()[provider.gatewayKey]
        let value = gatewayValues[provider.gatewayKey]
        guard let value, !value.isEmpty else {
            return (false, detachedInventoryNote.isEmpty
                ? "未配置" : "未入仓·疑落点脱钩")
        }
        if value == engine {
            return (true, engineDetachedKeys.contains(provider.gatewayKey)
                ? "配置中心·脱钩落点待救援合并" : "配置中心")
        }
        return (true, "本机兜底")
    }

    /// 当前生效值里来自脱钩落点的键（设置页提示用，不含值）。
    static var detachedCredentialKeys: Set<String> {
        _ = engineConfigValues()
        return engineDetachedKeys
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
        // 与 gateway 规范化同口径：JSON/转义形态里键名与值
        // 分离时，原始串含键名即不报缺关键键，避免误报
        // （9297 长形态键救援后口径一致）。
        let unescaped = value
            .replacingOccurrences(of: "\\\"", with: "\"")
        if essential.contains(where: { unescaped.contains($0) }) {
            return []
        }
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

    /// 诊断用凭据有无+来源（不含值）：单源口径——配置中心
    /// （引擎 db.json）是唯一权威，App 设置原生桶只是历史
    /// 兜底，用户没在设置里配过属正常，不必两边重复配。
    /// 两边都报无而配置中心有值时，看末行全仓盘点判层：
    /// 数据落在哪一桶（本仓/备份分仓/本仓封存/旧池/别仓/
    /// 原生别桶），只报键数不报值。
    static var presenceSummary: String {
        let stored = fileStore.values(configId: currentConfigId)
        let engine = engineConfigValues()
        let merged = gatewayValues
        let inventory = warehouseInventory()
        let providers = CloudDriveProvider.allCases.map { provider in
            let native = provider.credential
                .flatMap { stored[$0.rawValue] }
            let scanned = engine[provider.gatewayKey]
            guard let value = merged[provider.gatewayKey],
                  !value.isEmpty else {
                // runtime 树无 db 但三根有脱钩候选时报疑落点
                // 脱钩+落点层级，不报「无」吓人：数据在配置
                // 中心、只是落点脱钩，待网关救援合并。
                let stats = engineScanStats
                let layer = "原生桶键\(stored.count)"
                    + ",扫描候选\(stats.candidates)"
                    + ",旧池\(stats.legacyPool)"
                    + ",脱钩候选\(stats.detached)"
                    + ",超限跳过\(stats.oversized)"
                    + ",committed\(currentConfigId == ApiConfig.mirroredCommittedConfigId ? "合" : "未合")"
                if !inventory.runtimeHasDB, !inventory.detached.isEmpty {
                    return "\(provider.title)=未入仓(疑落点脱钩:"
                        + inventory.detached.joined(separator: " ")
                        + ",待救援合并,\(layer))"
                }
                return "\(provider.title)=无(\(layer))"
            }
            // 报实际选用来源（按完整度评分选出的那个），不是
            // 「原生有值就报原生」；脱钩落点单独标注；两候选
            // 长度一并报，便于与 gateway 报错对位。
            let source = value == scanned
                ? (engineDetachedKeys.contains(provider.gatewayKey)
                    ? "配置中心脱钩落点待救援合并" : "配置中心引擎db")
                : (value == native ? "设置原生兜底" : "合并")
            let missing = missingEssentialKeys(
                in: value, for: provider.gatewayKey)
            let keys = cookieKeys(in: value)
            return "\(provider.title)=有(\(source),长\(value.count)"
                + ",键\(keys.count)"
                + ",原生长\(native?.count ?? 0),扫描长\(scanned?.count ?? 0)"
                + (missing.isEmpty ? "" : ",缺关键键\(missing.joined(separator: "/"))")
                + ")"
        }.joined(separator: " ")
        return providers + "\n全仓盘点(只报键数) " + inventory.summary
    }

    /// 脱钩落点层级清单（只报层级+键数）；runtime 有 db
    /// 时为空串口径由调用方判，presence 未配置标注用。
    private static var detachedInventoryNote: String {
        let inventory = warehouseInventory()
        return inventory.runtimeHasDB ? ""
            : inventory.detached.joined(separator: " ")
    }

    /// 全仓只读盘点：引擎 runtime 各仓 db 文件 + 原生各桶
    /// + 三根深扫相对层级，只报文件数/键数不报值。与网关
    /// inventoryEngineConfig 同口径分类。配置中心有值而
    /// 凭据报无时，靠此行定位数据落在哪一桶/哪一层：
    /// 本仓/备份分仓/本仓封存应已被扫描或网关认领覆盖；
    /// 旧池待认领；脱钩落点（cwd 根 db.json 等）待网关
    /// 救援合并+封存；别仓/别仓备份/封存别仓需用户确认
    /// 后开跨仓救援开关；原生别桶同理不自动迁。
    private static var inventoryCache: (
        date: Date, configId: String,
        result: (summary: String, detached: [String],
                 runtimeHasDB: Bool))?
    private static let inventoryLock = NSLock()

    static func warehouseInventory()
        -> (summary: String, detached: [String], runtimeHasDB: Bool) {
        // 设置页逐行 presence + 诊断都会调盘点，深扫三根
        // 整棵不便宜：5 秒缓存，救援合并后最多滞后 5 秒。
        inventoryLock.lock()
        if let cache = inventoryCache,
           cache.configId == currentConfigId,
           Date().timeIntervalSince(cache.date) < 5 {
            let result = cache.result
            inventoryLock.unlock()
            return result
        }
        inventoryLock.unlock()
        let result = warehouseInventoryUncached()
        inventoryLock.lock()
        inventoryCache = (Date(), currentConfigId, result)
        inventoryLock.unlock()
        return result
    }

    private static func warehouseInventoryUncached()
        -> (summary: String, detached: [String], runtimeHasDB: Bool) {
        let fm = FileManager.default
        let configId = currentConfigId
        var buckets: [String: (files: Int, keys: Int)] = [:]
        var inspected = 0
        func record(_ bucket: String, file: URL) {
            var stat = buckets[bucket] ?? (0, 0)
            stat.files += 1
            if inspected < 64,
               let values = try? file.resourceValues(
                   forKeys: [.fileSizeKey]),
               let size = values.fileSize, size > 2,
               size <= 64 * 1024 * 1024,
               let data = try? Data(contentsOf: file),
               let parsed = try? JSONSerialization.jsonObject(with: data),
               let root = parsed as? [String: Any] {
                inspected += 1
                stat.keys += countJSONKeys(root)
            }
            buckets[bucket] = stat
        }
        func classify(name: String, owner: String?,
                      inBackup: Bool) -> String? {
            // *.db.json（default.db.json）与 db.json 同桶：
            // 此前盘点深扫列得出、桶分类不认，救援也不认。
            let sealedMarker = ".legacy-claimed-"
            if let range = name.range(of: sealedMarker),
               name[..<range.lowerBound] == "db.json"
                || name[..<range.lowerBound].hasSuffix(".db.json") {
                let ownerId = String(name[range.upperBound...])
                guard ownerId.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
                      (8...64).contains(ownerId.count) else {
                    return "其他db文件"
                }
                return ownerId == configId ? "封存本仓" : "封存别仓"
            }
            guard name == "db.json"
                    || name == "db.json.legacy-claimed"
                    || name.hasSuffix(".db.json")
                    || name.hasSuffix(".db.json.legacy-claimed")
                    || (isStateFileName(name)
                        && (owner != nil || inBackup)) else {
                return name.hasPrefix("db.json.") ? "其他db文件" : nil
            }
            if inBackup {
                guard let owner else { return "备份根" }
                return owner == configId ? "备份分仓" : "别仓备份"
            }
            guard let owner else { return "旧池" }
            return owner == configId ? "本仓" : "别仓"
        }
        func scanDir(_ dir: URL, owner: String?, inBackup: Bool) {
            let names = (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey]))
                ?? []
            for file in names {
                let isDir = (try? file.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory == true
                if isDir {
                    let sub = file.lastPathComponent
                    // 接口子目录名是 hex configId，其余不扫。
                    guard sub.allSatisfy({
                        $0.isHexDigit && !$0.isUppercase
                    }), (8...64).contains(sub.count) else { continue }
                    scanDir(file, owner: sub, inBackup: inBackup)
                } else if let bucket = classify(
                    name: file.lastPathComponent.lowercased(),
                    owner: owner, inBackup: inBackup) {
                    record(bucket, file: file)
                }
            }
        }
        let runtimeRoots = [
            fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first?.appendingPathComponent(
                    "TVBox/MobileSpiderConfig/runtime"),
            fm.urls(for: .cachesDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("TVBox/MobileSpider/runtime"),
            fm.urls(for: .cachesDirectory, in: .userDomainMask)
                .first?.appendingPathComponent(
                    "TVBox/SpiderGateway/runtime")
        ].compactMap { $0 }
        for root in runtimeRoots {
            let digests = (try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey]))
                ?? []
            for digest in digests {
                let isDir = (try? digest.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory == true
                guard isDir else { continue }
                scanDir(digest, owner: nil,
                        inBackup: digest.lastPathComponent
                            == ".config-backup")
            }
        }
        let order = ["本仓", "备份分仓", "封存本仓", "旧池",
                     "备份根", "别仓", "别仓备份", "封存别仓",
                     "其他db文件"]
        let engine = order.map { label in
            let stat = buckets[label] ?? (0, 0)
            return "\(label)\(stat.files)文件/键\(stat.keys)"
        }.joined(separator: " ")
        // 原生各桶：本仓键数/别桶个数与键数/旧扁平键数。
        let native = fileStore.bucketKeyCounts()
        var nativeCurrent = 0
        var nativeOtherBuckets = 0
        var nativeOtherKeys = 0
        var nativeLegacy = 0
        for (bucket, keys) in native {
            if bucket == CloudDriveCredentialFileStore.legacyBucket {
                nativeLegacy = keys
            } else if bucket == configId {
                nativeCurrent = keys
            } else {
                nativeOtherBuckets += 1
                nativeOtherKeys += keys
            }
        }
        let committed = ApiConfig.mirroredCommittedConfigId
        let deep = deepInventory(configId: configId)
        let runtimeHasDB = order.dropLast().contains {
            (buckets[$0]?.files ?? 0) > 0
        }
        let summary = "引擎[\(engine)] 原生桶[本仓键\(nativeCurrent)"
            + " 别桶\(nativeOtherBuckets)个/键\(nativeOtherKeys)"
            + " 旧扁平键\(nativeLegacy)]"
            + " 三根深扫[\(deep.entries.isEmpty ? "无" : deep.entries.joined(separator: " "))]"
            + (deep.truncated > 0 ? " 深扫截断\(deep.truncated)" : "")
            + (!runtimeHasDB && !deep.detached.isEmpty
                ? " 疑落点脱钩[\(deep.detached.joined(separator: " "))]"
                : "")
            + " 当前仓\(configId.isEmpty ? "空" : String(configId.prefix(8)))"
            + " committed\(committed.isEmpty ? "空" : String(committed.prefix(8)))"
            + " 跨仓开关\(crossWarehouseRescueEnabled ? "开" : "关")"
        return (summary, deep.detached, runtimeHasDB)
    }

    /// 三根深扫（与网关 deepScanRoots 同口径）：旧扫描三根
    /// 整棵任意深度 db/config/json，只报相对层级+键数不报
    /// 值；visited/matched/深度 cap 防爆，强匹配（db/config
    /// 落点形态）优先占 cap，弱匹配（其它 .json）限量。
    /// cwd 根排第一，防配置根大树先耗完 cap。
    private static func deepInventory(configId: String)
        -> (entries: [String], detached: [String], truncated: Int) {
        let fm = FileManager.default
        let roots: [(label: String, url: URL)] = [
            ("cwd根", fm.urls(for: .cachesDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("TVBox/MobileSpider")),
            ("SpiderGateway根",
             fm.urls(for: .cachesDirectory, in: .userDomainMask)
                .first?.appendingPathComponent(
                    "TVBox/SpiderGateway/runtime")),
            ("配置根",
             fm.urls(for: .applicationSupportDirectory,
                     in: .userDomainMask)
                .first?.appendingPathComponent(
                    "TVBox/MobileSpiderConfig"))
        ].compactMap { pair in pair.1.map { (pair.0, $0) } }
        struct Item {
            var label: String
            var rel: String
            var depth: Int
            var name: String
            var keys: Int
            var kind: String?
            var topKeys: [String] = []
            var credentialKeys: [String] = []
            var scope: String = ""
        }
        var strong: [Item] = []
        var weak: [Item] = []
        var truncated = 0
        var inspectedBytes = 0
        for root in roots {
            var visited = 0
            var queue: [(url: URL, rel: String, depth: Int)] =
                [(root.url, "", 0)]
            while !queue.isEmpty {
                let current = queue.removeFirst()
                let names = (try? fm.contentsOfDirectory(
                    at: current.url,
                    includingPropertiesForKeys: [.isDirectoryKey,
                                                .fileSizeKey])) ?? []
                for file in names {
                    if visited >= 4000 { truncated += 1; continue }
                    visited += 1
                    let rel = current.rel.isEmpty
                        ? file.lastPathComponent
                        : current.rel + "/" + file.lastPathComponent
                    let values = try? file.resourceValues(
                        forKeys: [.isDirectoryKey, .fileSizeKey])
                    if values?.isDirectory == true {
                        if current.depth < 8 {
                            queue.append((file, rel, current.depth + 1))
                        } else {
                            truncated += 1
                        }
                        continue
                    }
                    let name = file.lastPathComponent.lowercased()
                    if name.contains(".ym-claimed-") { continue }
                    let isStrong = name.hasPrefix("db.json")
                        || name.hasSuffix(".db")
                        || isStateFileName(name)
                    guard isStrong || name.hasSuffix(".json") else {
                        continue
                    }
                    if isStrong, strong.count >= 64 {
                        truncated += 1
                        continue
                    }
                    if !isStrong, weak.count >= 16 {
                        truncated += 1
                        continue
                    }
                    var keys = 0
                    var topKeys: [String] = []
                    var credentialKeys: [String] = []
                    let size = values?.fileSize ?? 0
                    if size > 2, inspectedBytes <= 128 * 1024 * 1024,
                       size <= (isStrong ? 64 : 2) * 1024 * 1024,
                       let data = try? Data(contentsOf: file),
                       let parsed = try? JSONSerialization
                           .jsonObject(with: data),
                       let object = parsed as? [String: Any] {
                        inspectedBytes += size
                        keys = countJSONKeys(object)
                        // 判层只报键名不报值：顶键形态
                        // （config/_meta/pan）+ 抽到的凭据键。
                        topKeys = object.keys.sorted().prefix(8)
                            .map { key in
                                key.count <= 32 ? key : "?"
                            }
                        var found: [String: String] = [:]
                        collectEngineValues(
                            fromJSON: object, into: &found, depth: 0)
                        credentialKeys = found.keys.sorted()
                    }
                    // runtime 树内报仓属判层：别仓
                    // default.db.json 是 cross 隔离、不是没扫到。
                    let segments = rel.split(separator: "/")
                        .dropLast().map(String.init)
                    let scope: String
                    if !file.path.contains(
                        "/MobileSpiderConfig/runtime/") {
                        scope = ""
                    } else if !configId.isEmpty,
                              segments.contains(configId) {
                        scope = "same"
                    } else if segments.contains(where: { segment in
                        (8...63).contains(segment.count)
                            && segment.allSatisfy {
                                $0.isHexDigit && !$0.isUppercase
                            }
                    }) {
                        scope = "cross"
                    } else {
                        scope = "unowned"
                    }
                    let item = Item(
                        label: root.label, rel: rel,
                        depth: current.depth + 1, name: name, keys: keys,
                        kind: detachedKind(
                            file: file, rel: rel, name: name,
                            depth: current.depth + 1, configId: configId),
                        topKeys: topKeys,
                        credentialKeys: credentialKeys, scope: scope)
                    if isStrong { strong.append(item) }
                    else { weak.append(item) }
                }
            }
        }
        let all = (strong + weak).sorted {
            ($0.name == "db.json" ? 0 : 1, $0.depth, -$0.keys)
                < ($1.name == "db.json" ? 0 : 1, $1.depth, -$1.keys)
        }
        func display(_ item: Item) -> String {
            "\(item.label)/\(shortRel(item.rel)):键\(item.keys)"
                + (item.kind.map { "/\($0)" }
                    ?? (item.scope.isEmpty ? "" : "/\(item.scope)"))
                + (item.topKeys.isEmpty ? ""
                    : "/顶键[\(item.topKeys.joined(separator: ","))]")
                + (item.credentialKeys.isEmpty ? ""
                    : "/凭据键[\(item.credentialKeys.joined(separator: ","))]")
        }
        var entries = all.prefix(20).map(display)
        if all.count > 20 { entries.append("+\(all.count - 20)") }
        let detached = all.filter { $0.kind != nil && $0.keys > 0 }
            .map(display)
        return (entries, detached, truncated)
    }

    /// 相对层级展示：长 hex 段截 8 位，封存后缀同理。
    private static func shortRel(_ rel: String) -> String {
        rel.split(separator: "/").map { segment in
            let text = String(segment)
            if (16...64).contains(text.count),
               text.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) {
                return String(text.prefix(8))
            }
            if let range = text.range(of: "legacy-claimed-") {
                let owner = text[range.upperBound...]
                if owner.count > 8 {
                    return String(text[..<range.upperBound])
                        + String(owner.prefix(8))
                }
            }
            return text
        }.joined(separator: "/")
    }

    /// 脱钩落点分类（与网关 detachedKind 同口径）：
    /// runtime 树外 db.json 形态；unowned 无归属段待认领
    /// 封存，same 同接口副本，cross 别仓只盘点。包体目录
    /// （bundles/jars/LocalBundles）内不算落点。
    private static func detachedKind(
        file: URL, rel: String, name: String, depth: Int,
        configId: String
    ) -> String? {
        guard depth <= 4 else { return nil }
        if file.path.contains("/MobileSpiderConfig/runtime/") {
            return nil
        }
        let sealedPrefix = "db.json.legacy-claimed-"
        let isSealed = name == "db.json.legacy-claimed"
            || name.hasPrefix(sealedPrefix)
            || name.hasSuffix(".db.json.legacy-claimed")
            || (name.contains(".db.json.legacy-claimed-"))
        guard name == "db.json" || isSealed
                || isStateFileName(name) else { return nil }
        let segments = rel.split(separator: "/").dropLast()
            .map(String.init)
        if segments.contains(where: {
            ["bundles", "jars", "LocalBundles"].contains($0)
        }) { return nil }
        if let range = name.range(of: ".legacy-claimed-") {
            let owner = String(name[range.upperBound...])
            return owner == configId ? "same" : "cross"
        }
        if !configId.isEmpty, segments.contains(configId) {
            return "same"
        }
        if segments.contains(where: { segment in
            (8...63).contains(segment.count)
                && segment.allSatisfy {
                    $0.isHexDigit && !$0.isUppercase
                }
        }) { return "cross" }
        return "unowned"
    }

    private static func countJSONKeys(_ object: [String: Any]) -> Int {
        object.values.reduce(object.count) { total, value in
            total + ((value as? [String: Any])
                .map(countJSONKeys) ?? 0)
        }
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
                         "cookie115", "cookie_115", "pan115", "115"],
        "tianyiCookie": ["tianyiCookie", "tianyi_cookie", "189Cookie",
                         "cookie_189", "tianyi", "189"],
        "xunleiToken": ["xunleiToken", "xunlei_token", "thunderToken",
                        "xunleiCookie", "xunlei", "thunder"],
        "aliToken": ["aliToken", "ali_token", "aliRefreshToken",
                     "aliyunToken", "alipanToken", "ali",
                     "aliyun", "alipan"],
        "pan123Cookie": ["pan123Cookie", "123Cookie", "123_cookie",
                         "cookie_123", "pan123", "123"]
    ]

    private static func normalizedKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static let normalizedAliases: [String: Set<String>] = {
        engineKeyAliases.mapValues { Set($0.map(normalizedKey)) }
    }()

    /// bundle 自有状态文件名（真身未必是 db.json，2026-12-23
    /// 15:54 诊断）：cwd 根 wexfnwconfig.json 键121
    /// （{config:{sites},_meta,pan:{provider:{config:JSON
    /// 字符串}}}，凭据藏 pan.*.config）、.guazi-auth、
    /// 别仓 default.db.json。旧口径只认 db.json：深扫列得出
    /// 却判不出脱钩、扫描读不到，凭据全无而配置中心能播。
    /// 与网关 isStateFileName 同口径；认领标记文件不算。
    static func isStateFileName(_ rawName: String) -> Bool {
        let name = rawName.lowercased()
        if name == "db.json" || name.contains(".ym-claimed-") {
            return false
        }
        if name.hasSuffix(".db.json") { return true }
        if name.contains("config"), name.hasSuffix(".json") {
            return true
        }
        return name.hasSuffix("-auth") || name.hasSuffix(".auth")
            || name.hasSuffix("_auth")
            || name.contains("-auth.") || name.contains(".auth.")
    }

    /// 扫描缓存：按候选文件路径+大小+修改时间签名失效，
    /// 避免每次 invoke 全量解析 db.json（可达数 MB）。
    struct EngineScanStats {
        var candidates = 0
        var legacyPool = 0
        var oversized = 0
        var detached = 0
    }

    private static var scanCache: (signature: String,
                                   values: [String: String],
                                   stats: EngineScanStats,
                                   detachedKeys: Set<String>)?
    /// 最近一次引擎扫描层级统计（诊断判层用，无值）。
    private(set) static var engineScanStats = EngineScanStats()
    /// 最近一次扫描中由脱钩落点填缺的键（来源标注用）。
    private(set) static var engineDetachedKeys: Set<String> = []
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
    /// 同键取修改时间最新文件的值。脱钩落点（cwd 根
    /// db.json 等 runtime 树外无主/同接口 db，与网关救援
    /// 候选同口径）只填仓内缺项、绝不覆盖仓内值：配置
    /// 中心一直有 cookie 而诊断报无正是落点脱钩，网关建
    /// 会话合并+封存后回到仓内口径；别仓段不扫（隔离）。
    static func engineConfigValues() -> [String: String] {
        engineConfigValues(configId: currentConfigId)
    }

    static func engineConfigValues(configId: String) -> [String: String] {
        guard !configId.isEmpty else { return [:] }
        let fm = FileManager.default
        // 备份分仓在隐藏目录 .config-backup 下，枚举器
        // skipsHiddenFiles 会整棵跳过——此前只写不读、扫描
        // 候选0 的盲区之一。显式把同接口备份分仓加为根，
        // 与网关认领候选同口径；别仓备份不扫（隔离）。
        let backupRoot = fm.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent(
                "TVBox/MobileSpiderConfig/runtime/.config-backup/"
                + configId)
        let roots = [
            backupRoot,
            fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("TVBox/MobileSpiderConfig"),
            fm.urls(for: .cachesDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("TVBox/MobileSpider"),
            fm.urls(for: .cachesDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("TVBox/SpiderGateway/runtime")
        ].compactMap { $0 }
        var candidates: [(url: URL, size: Int, modified: Date,
                          priority: Int, isRescueCopy: Bool)] = []
        var detached: [(url: URL, size: Int, modified: Date)] = []
        var detachedSeen: Set<String> = []
        var stats = EngineScanStats()
        for root in roots {
            // 不跳隐藏文件：.guazi-auth 是隐藏状态真身，
            // skipsHiddenFiles 时整棵 invisible。.config-backup
            // 会被配置根重复枚举，候选按路径去重（见下）。
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.fileSizeKey,
                                            .contentModificationDateKey,
                                            .isDirectoryKey],
                options: []) else { continue }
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
                // 接口隔离：路径必须含当前接口子目录段；
                // 本仓封存 db.json.legacy-claimed-<configId>
                // 在 digest 目录下、无子目录段，此前扫描与
                // 旧池计数都看不见，同接口副本纳入候选。
                let isSealedCurrent =
                    rawName == "db.json.legacy-claimed-\(configId)"
                if !file.pathComponents.contains(configId),
                   !isSealedCurrent {
                    // 脱钩落点：runtime 树外 db.json 形态、
                    // 无别仓归属段（unowned/same 同网关口径；
                    // same 已含 configId 段走仓内候选，此处
                    // 只收 unowned 与旧无后缀封存）。只填缺项
                    // 见收集段；包体目录内不算落点。
                    let relComponents = Array(file.pathComponents
                        .dropFirst(root.pathComponents.count))
                    let kind = detachedKind(
                        file: file,
                        rel: relComponents.joined(separator: "/"),
                        name: rawName, depth: relComponents.count,
                        configId: configId)
                    // 已被别接口认领标记的真身不读（cookie
                    // 不共享，与网关 claimed-other 同口径）。
                    let markerPrefix = file.lastPathComponent
                        + ".ym-claimed-"
                    let siblings = isStateFileName(rawName)
                        ? ((try? fm.contentsOfDirectory(
                            atPath: file.deletingLastPathComponent()
                                .path)) ?? [])
                        : []
                    let claimedOther = siblings.contains {
                        $0.hasPrefix(markerPrefix)
                            && String($0.dropFirst(markerPrefix.count))
                                != configId
                    } && !siblings.contains(
                        markerPrefix + configId)
                    if kind == "unowned", !claimedOther,
                       !detachedSeen.contains(file.path),
                       let values = try? file.resourceValues(
                           forKeys: [.fileSizeKey,
                                     .contentModificationDateKey,
                                     .isDirectoryKey]),
                       values.isDirectory != true,
                       let size = values.fileSize, size > 0 {
                        if size > 64 * 1024 * 1024 {
                            stats.oversized += 1
                        } else {
                            detachedSeen.insert(file.path)
                            detached.append((
                                file, size,
                                values.contentModificationDate
                                    ?? .distantPast))
                        }
                    }
                    continue
                }
                let name = rawName
                let ext = file.pathExtension.lowercased()
                let isDB = name == "db.json" || isSealedCurrent
                guard isDB || name.hasPrefix("config")
                        || isStateFileName(name)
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
                // 备份分仓/本仓封存是救援副本，与网关认领
                // 同口径受 mtime 守卫（见下），防删除复活。
                let isRescueCopy = isSealedCurrent
                    || file.pathComponents.contains(".config-backup")
                candidates.append((file, size,
                                   values.contentModificationDate ?? .distantPast,
                                   isDB ? 0 : (name.hasPrefix("config") ? 1 : 2),
                                   isRescueCopy))
            }
        }
        // 防删除复活：用户在配置中心删 cookie 后引擎落盘，
        // 本仓 db 比救援副本新，副本里的旧值不许再被扫出；
        // 本仓 db 缺失或副本不旧于本仓时才用副本救援。
        let newestWarehouseDB = candidates
            .filter { !$0.isRescueCopy && $0.priority == 0 }
            .map(\.modified).max()
        if let newestWarehouseDB {
            candidates.removeAll {
                $0.isRescueCopy && $0.modified < newestWarehouseDB
            }
        }
        // 隐藏枚举后备份分仓与配置根重复命中同文件，去重。
        var seenCandidatePaths: Set<String> = []
        candidates = candidates.filter {
            seenCandidatePaths.insert($0.url.path).inserted
        }
        // db.json 优先、同级新文件优先；上限 60 个候选防卡。
        candidates.sort {
            ($0.priority, -$0.modified.timeIntervalSince1970)
                < ($1.priority, -$1.modified.timeIntervalSince1970)
        }
        candidates = Array(candidates.prefix(60))
        detached.sort { $0.modified > $1.modified }
        detached = Array(detached.prefix(16))
        stats.candidates = candidates.count
        stats.detached = detached.count
        let signature = configId + "|池\(stats.legacyPool)超\(stats.oversized)|"
            + candidates.map {
            "\($0.url.path)|\($0.size)|\($0.modified.timeIntervalSince1970)"
        }.joined(separator: ";")
            + "|脱钩|" + detached.map {
            "\($0.url.path)|\($0.size)|\($0.modified.timeIntervalSince1970)"
        }.joined(separator: ";")
        scanLock.lock()
        if let cache = scanCache, cache.signature == signature {
            let values = cache.values
            engineScanStats = cache.stats
            engineDetachedKeys = cache.detachedKeys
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
        // 脱钩落点只填仓内缺项（当前仓非空优先，与网关
        // 深合并同口径）：仓内已有值绝不被脱钩旧值覆盖，
        // 删除复活窗口只剩未封存期，网关封存后自动关闭。
        var detachedFound: [String: String] = [:]
        for candidate in detached.reversed() {
            guard let data = try? Data(contentsOf: candidate.url),
                  let text = String(data: data, encoding: .utf8)
            else { continue }
            collectEngineValues(from: text, into: &detachedFound)
        }
        var detachedKeys: Set<String> = []
        for (key, value) in detachedFound where found[key] == nil {
            found[key] = value
            detachedKeys.insert(key)
        }
        scanLock.lock()
        scanCache = (signature, found, stats, detachedKeys)
        engineScanStats = stats
        engineDetachedKeys = detachedKeys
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
                    if let value = credentialString(from: raw, canonical: canonical),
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
        } else if let text = node as? String,
                  text.count <= 64 * 1024,
                  text.trimmingCharacters(
                      in: .whitespacesAndNewlines).hasPrefix("{"),
                  let data = text.data(using: .utf8),
                  let parsed = try? JSONSerialization
                      .jsonObject(with: data) {
            // pan.<provider>.config 等 JSON 字符串内嵌凭据。
            collectEngineValues(fromJSON: parsed, into: &found,
                                depth: depth + 1)
        }
    }

    /// 凭据值形态：字符串 / {cookie|token|value:...} 对象 /
    /// pan.<provider>.config 的 JSON 字符串（内含
    /// cookie/token 字段或本身 cookie 串）/ [{name,value}]
    /// 或 {名:值} 的 Cookie 键值集合。迅雷
    /// pan.thunder.config 是设备 JSON（deviceId/deviceSign
    /// 等、无 cookie/token）必须判无，不能拼成 token。
    private static func credentialString(
        from raw: Any, canonical: String, fromConfigString: Bool = false
    ) -> String? {
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), trimmed.count <= 64 * 1024,
               let data = trimmed.data(using: .utf8),
               let parsed = try? JSONSerialization
                   .jsonObject(with: data) {
                return credentialString(
                    from: parsed, canonical: canonical,
                    fromConfigString: true)
            }
            return trimmed.isEmpty ? nil : trimmed
        }
        if let object = raw as? [String: Any] {
            for key in ["cookie", "token", "value", "refreshToken",
                        "refresh_token", "authToken", "accessToken"] {
                if let value = object[key] as? String,
                   !value.trimmingCharacters(
                       in: .whitespacesAndNewlines).isEmpty {
                    return value.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                }
            }
            if let config = object["config"] as? String,
               let value = credentialString(
                   from: config, canonical: canonical) {
                return value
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
            // 键值集合形态只认 Cookie 类、非 config JSON
            // 解析结果、全字符串小对象，防把站点/设备配置
            // 对象误拼成 Cookie/token。
            guard !fromConfigString, canonical.hasSuffix("Cookie"),
                  object.count <= 24,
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
                if let text = item as? String, text.contains("=") {
                    return text
                }
                guard let object = item as? [String: Any] else { return nil }
                let name = (object["name"] ?? object["Name"]
                    ?? object["key"] ?? object["Key"]) as? String
                let value = (object["value"] ?? object["Value"]
                    ?? object["val"] ?? object["Val"]) as? String
                guard let name, let value,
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

    static let legacyBucket = "__legacy__"

    /// 全仓盘点用：各原生桶键数（不含值、不触发认领迁移）。
    func bucketKeyCounts() -> [(bucket: String, keys: Int)] {
        loadAll().map { (bucket: $0.key, keys: $0.value.count) }
    }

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
