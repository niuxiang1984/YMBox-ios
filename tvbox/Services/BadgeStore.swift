import Foundation

/// 单枚媒体徽章（徽章 JSON 的一条 filter，对齐 YMBox Android
/// util/BadgeStore.kt 的 Badge）。
struct MediaBadge: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let groupId: String
    let imageURL: String
    let pattern: String
}

/// 徽章包（对齐 Android BadgeStore 三包；纯文字模式用户明确
/// 不要，不提供）。
enum BadgePack: String, CaseIterable {
    case xinyue
    case pppboom
    case custom

    var label: String {
        switch self {
        case .xinyue: return "心悦 · CapyPlayer"
        case .pppboom: return "PPPBOOM"
        case .custom: return "自定义"
        }
    }
}

enum BadgeStoreError: LocalizedError {
    case fetchFailed
    case invalidJSON
    case bundledMissing

    var errorDescription: String? {
        switch self {
        case .fetchFailed: return "拉取失败，请检查网络或地址"
        case .invalidJSON: return "不是有效的徽章 JSON（无可用徽章）"
        case .bundledMissing: return "内置徽章包缺失"
        }
    }
}

/// 一次匹配结果（带代次，渲染诊断只认最新一次，旧任务迟到
/// 完成不再覆盖新诊断）。
struct BadgeMatchResult {
    let badges: [MediaBadge]
    let generation: Int
    let ruleCount: Int
    let candidateCount: Int
}

/// 徽章库（对齐 YMBox Android BadgeStore）：
/// - 心悦包随包内置（Resources/badge_xinyue.json，离线可用）；
/// - PPPBOOM 在线拉取后落盘（raw 直连失败试 ghproxy 镜像）；
/// - 自定义 URL / 本地 JSON 导入落盘，重启保留。
/// 匹配：每条正则（CASE_INSENSITIVE）逐候选串 find，最多 8 枚，
/// 后台线程执行，规则编译一次缓存。
@MainActor
final class BadgeStore: ObservableObject {
    static let shared = BadgeStore()

    static let xinyueURL = "https://media-badges.app.workbuddy.host/xinyue4capyplayer.json"
    static let pppboomURL = "https://raw.githubusercontent.com/zxxlxj/rex-m/main/xijing-club/pppboom-adult.json"
    static let maxMatch = 8

    private static let packKey = "badge_pack_id"
    private static let urlKey = "badge_source_url"

    @Published private(set) var pack: BadgePack
    @Published private(set) var count: Int = 0
    /// 包切换/导入后递增，驱动播放器徽章行重匹配。
    @Published private(set) var revision: Int = 0
    @Published private(set) var isBusy = false

    /// 已编译规则（后台匹配读，锁保护）。
    private let entriesBox = BadgeEntriesBox()
    private var loadTask: Task<Void, Never>?
    private var compileFailed = 0
    private var matchGeneration = 0
    private var lastMatchKey = ""
    private var lastMatchResult: BadgeMatchResult?

    var sourceURL: String {
        UserDefaults.standard.string(forKey: Self.urlKey) ?? ""
    }

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.packKey) ?? ""
        pack = BadgePack(rawValue: raw) ?? .xinyue
    }

    // MARK: - 加载

    /// 首次使用时后台加载当前包并编译正则（进播放页/设置页预热）。
    func warmUp() {
        guard loadTask == nil else { return }
        loadTask = Task { [weak self] in
            guard let self else { return }
            await self.loadCurrentPack()
        }
    }

    private func loadCurrentPack() async {
        let json: String?
        switch pack {
        case .xinyue:
            json = Self.bundledXinyueJSON()
        case .pppboom, .custom:
            json = Self.readPersistedJSON() ?? Self.bundledXinyueJSON()
        }
        guard let json else { return }
        await compile(json: json)
    }

    private func compile(json: String) async {
        let box = entriesBox
        let result = await Task.detached(priority: .utility) {
            let compiled = BadgeStore.compileEntries(json: json)
            return (box.replace(with: compiled.entries), compiled.failed)
        }.value
        count = result.0
        compileFailed = result.1
        revision += 1
    }

    /// 解析 + 编译（后台线程调用）；正则编译失败跳过并计数。
    nonisolated static func compileEntries(
        json: String
    ) -> (entries: [(MediaBadge, NSRegularExpression)], failed: Int) {
        let badges = parse(json: json)
        var out: [(MediaBadge, NSRegularExpression)] = []
        out.reserveCapacity(badges.count)
        var failed = 0
        for badge in badges {
            do {
                let regex = try NSRegularExpression(pattern: badge.pattern,
                                                    options: [.caseInsensitive])
                out.append((badge, regex))
            } catch {
                failed += 1
            }
        }
        if failed > 0 {
            NSLog("[Badge] compile-skip=%d", failed)
        }
        return (out, failed)
    }

    /// 解析徽章 JSON（对齐 Android parse：isEnabled 默认 true，
    /// pattern 为空跳过）。
    nonisolated static func parse(json: String) -> [MediaBadge] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let filters = root["filters"] as? [[String: Any]]
        else { return [] }
        var out: [MediaBadge] = []
        out.reserveCapacity(filters.count)
        for (index, item) in filters.enumerated() {
            if let enabled = item["isEnabled"] as? Bool, !enabled { continue }
            if let enabled = item["isEnabled"] as? NSNumber, !enabled.boolValue { continue }
            if let enabled = item["enabled"] as? Bool, !enabled { continue }
            let pattern = (item["pattern"] as? String)
                ?? (item["regex"] as? String) ?? ""
            if pattern.isEmpty { continue }
            // 图标字段各包不一：imageURL/imageUrl/icon/image/url。
            let imageURL = ["imageURL", "imageUrl", "icon", "image", "url"]
                .compactMap { item[$0] as? String }
                .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
            out.append(MediaBadge(
                id: item["id"] as? String ?? "badge_\(index)",
                name: item["name"] as? String ?? "",
                groupId: item["groupId"] as? String ?? "",
                imageURL: imageURL.trimmingCharacters(in: .whitespaces),
                pattern: pattern))
        }
        return out
    }

    // MARK: - 匹配

    /// 用候选串匹配徽章（后台线程，最多 8 枚，对齐 Android match）。
    /// 诊断每步写明断点：候选空/规则 0/命中 0/待渲染，渲染
    /// 结果由 appendRenderDiagnostic 按代次续写。
    func match(candidates: [String]) async -> BadgeMatchResult {
        // 去重：PlayerChrome 触发与 BadgeRowView 渲染各调一次
        // match，旧版代次互增、渲染方 guard 代次失败直接返回，
        // 命中 4 枚永远待渲染。同候选同包直接回上次结果同代次。
        let dedupeKey = candidates.joined(separator: "\u{1}")
            + "|\(revision)|\(pack.rawValue)"
        if dedupeKey == lastMatchKey, let lastMatchResult {
            return lastMatchResult
        }
        lastMatchKey = dedupeKey
        matchGeneration += 1
        let generation = matchGeneration
        let list = candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let candidateNote = "\n候选: "
            + list.map { String($0.prefix(120)) }.joined(separator: " | ")
        // 诊断入口即写：旧版只在 1650 条规则编译+匹配完成后
        // 写，播放失败先复制诊断时永远是初始「（未匹配）」，
        // 分不清没调用、候选空还是规则没编译完。
        AppDiagnosticStore.shared.badgeSection =
            "匹配中 · 候选 \(list.count) · 包 \(pack.label)"
            + candidateNote
        guard !list.isEmpty else {
            AppDiagnosticStore.shared.badgeSection =
                "断点: 候选为空 · 包 \(pack.label)"
                + "（标题/备注/运行时事实均未传入）"
            return BadgeMatchResult(badges: [], generation: generation,
                                    ruleCount: count, candidateCount: 0)
        }
        warmUp()
        await loadTask?.value
        guard generation == matchGeneration else {
            return BadgeMatchResult(badges: [], generation: generation,
                                    ruleCount: count,
                                    candidateCount: list.count)
        }
        if count == 0 {
            AppDiagnosticStore.shared.badgeSection =
                "断点: 规则 0 · 候选 \(list.count) · 包 \(pack.label)"
                + "（徽章包未加载/内置 JSON 缺失/编译失败 \(compileFailed)）"
                + candidateNote
            return BadgeMatchResult(badges: [], generation: generation,
                                    ruleCount: 0,
                                    candidateCount: list.count)
        }
        let box = entriesBox
        // utility 优先级：1650 条规则逐候选匹配不与起播/
        // 解码抢 CPU，徽章晚几百毫秒无感。
        let matched = await Task.detached(priority: .utility) {
            box.match(candidates: list, limit: BadgeStore.maxMatch)
        }.value
        let ruleCount = count
        if generation == matchGeneration {
            let joined = list.joined(separator: " ").lowercased()
            func hasAny(_ needles: [String]) -> Bool {
                needles.contains { joined.contains($0) }
            }
            let factNote = "事实覆盖 分辨率\(hasAny(["1080p", "2160p", "720p", "4k", "1440p"]) ? "有" : "无")"
                + "/编码\(hasAny(["hevc", "avc", "h265", "h264", "av1"]) ? "有" : "无")"
                + "/动态范围\(hasAny(["hdr", "dolby vision", "hlg", "sdr"]) ? "有" : "无")"
                + "/音频\(hasAny(["atmos", "aac", "ac-3", "dts", "5.1", "7.1"]) ? "有" : "无")"
                + "/容器\(hasAny(["mkv", "mp4", "m3u8"]) ? "有" : "无")"
            let breakpoint = matched.isEmpty
                ? "断点: 命中 0 · \(factNote)"
                    + "（无运行时事实时仅标题/地址候选，"
                    + "分辨率/编码类徽章必然未命中；标题类也未命中"
                    + "说明候选串无对应关键词）"
                : "断点: 待渲染 · \(factNote) · 本地图标可读 "
                    + "\(BadgeSVGRenderer.bundledIconCount)"
                    + "/\(BadgeSVGRenderer.bundledIconNames.count)"
            AppDiagnosticStore.shared.badgeSection =
                "代次 \(generation) · 规则 \(ruleCount)"
                + (compileFailed > 0 ? "（编译失败 \(compileFailed)）" : "")
                + " · 候选 \(list.count) · 命中 \(matched.count)"
                + " · 命中项 \(matched.map(\.name).joined(separator: ","))"
                + " · 图标 \(matched.map { URL(string: $0.imageURL)?.lastPathComponent ?? "?" }.joined(separator: ","))"
                + "\n" + breakpoint + candidateNote
        }
        let result = BadgeMatchResult(badges: matched, generation: generation,
                                ruleCount: ruleCount,
                                candidateCount: list.count)
        if generation == matchGeneration { lastMatchResult = result }
        return result
    }

    /// 简化匹配（照 YMBox produceState 后台 match）：无代次
    /// 守卫、无渲染管线，命中直接回 Row 直显本地 PNG。
    func matchBadges(candidates: [String]) async -> [MediaBadge] {
        let list = candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !list.isEmpty else { return [] }
        warmUp()
        await loadTask?.value
        let box = entriesBox
        let matched = await Task.detached(priority: .utility) {
            box.match(candidates: list, limit: BadgeStore.maxMatch)
        }.value
        AppDiagnosticStore.shared.badgeSection =
            "规则 \(count) · 候选 \(list.count) · 命中 \(matched.count)"
            + " · 命中项 \(matched.map(\.name).joined(separator: ","))"
            + " · 图标 \(matched.map { URL(string: $0.imageURL)?.lastPathComponent ?? "?" }.joined(separator: ","))"
            + "\n断点: Row直显本地PNG · 本地图标可读 "
            + "\(BadgeSVGRenderer.bundledIconCount)/\(BadgeSVGRenderer.bundledIconNames.count)"
            + "\n候选: " + list.map { String($0.prefix(120)) }.joined(separator: " | ")
        // 相对图标地址按徽章包来源 URL 解析（自定义包常见）。
        let base = URL(string: sourceURL)
        return matched.map { badge in
            guard !badge.imageURL.isEmpty,
                  URL(string: badge.imageURL)?.scheme == nil,
                  let base,
                  let resolved = URL(string: badge.imageURL, relativeTo: base)?.absoluteString
            else { return badge }
            return MediaBadge(id: badge.id, name: badge.name,
                              groupId: badge.groupId, imageURL: resolved,
                              pattern: badge.pattern)
        }
    }

    /// 渲染结果续写诊断（仅最新代次，防旧任务覆盖）；逐枚
    /// 开始/完成/失败即时调用，不等全部跑完才汇总——旧版
    /// 远程死链 8s×2 期间导出诊断只见「待渲染」，分不清
    /// 卡在哪枚。返回 false 表示已被新一代匹配取代。
    @discardableResult
    func appendRenderDiagnostic(generation: Int, text: String) -> Bool {
        guard generation == matchGeneration else { return false }
        AppDiagnosticStore.shared.badgeSection += "\n" + text
        return true
    }

    /// 该代次是否仍是最新匹配（旧渲染任务据此停手，不再
    /// 覆盖新一轮徽章行的图片与诊断）。
    func isCurrentGeneration(_ generation: Int) -> Bool {
        generation == matchGeneration
    }

    // MARK: - 切包 / 导入

    /// 切换徽章包：心悦用内置不依赖网络；PPPBOOM 拉取落盘；
    /// 自定义走导入弹窗（此处不处理）。
    func selectPack(_ newPack: BadgePack) async throws {
        guard newPack != .custom else { return }
        await loadTask?.value
        isBusy = true
        defer { isBusy = false }
        switch newPack {
        case .xinyue:
            guard let json = Self.bundledXinyueJSON() else {
                throw BadgeStoreError.bundledMissing
            }
            UserDefaults.standard.set(Self.xinyueURL, forKey: Self.urlKey)
            pack = .xinyue
            UserDefaults.standard.set(BadgePack.xinyue.rawValue, forKey: Self.packKey)
            await compile(json: json)
        case .pppboom:
            let json = try await Self.fetchJSON(urlString: Self.pppboomURL)
            guard !Self.parse(json: json).isEmpty else {
                throw BadgeStoreError.invalidJSON
            }
            Self.persistJSON(json)
            UserDefaults.standard.set(Self.pppboomURL, forKey: Self.urlKey)
            pack = .pppboom
            UserDefaults.standard.set(BadgePack.pppboom.rawValue, forKey: Self.packKey)
            await compile(json: json)
        case .custom:
            break
        }
    }

    /// 自定义导入（url 为空表示本地文件，对齐 Android import）。
    func importCustom(url: String, json: String) async throws {
        await loadTask?.value
        guard !Self.parse(json: json).isEmpty else {
            throw BadgeStoreError.invalidJSON
        }
        isBusy = true
        defer { isBusy = false }
        Self.persistJSON(json)
        UserDefaults.standard.set(url, forKey: Self.urlKey)
        pack = .custom
        UserDefaults.standard.set(BadgePack.custom.rawValue, forKey: Self.packKey)
        await compile(json: json)
    }

    // MARK: - 拉取 / 落盘

    /// 拉取远端 JSON（对齐 Android fetch：raw 直连失败试 ghproxy）。
    nonisolated static func fetchJSON(urlString: String) async throws -> String {
        var candidates = [urlString]
        if urlString.hasPrefix("https://raw.githubusercontent.com/") {
            candidates.append("https://ghproxy.net/" + urlString)
        }
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let text = String(data: data, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }
        throw BadgeStoreError.fetchFailed
    }

    nonisolated static var userAgent: String {
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 "
            + "Mobile/15E148 Safari/604.1"
    }

    nonisolated static func bundledXinyueJSON() -> String? {
        guard let url = Bundle.main.url(forResource: "badge_xinyue",
                                        withExtension: "json"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              !text.isEmpty
        else { return nil }
        return text
    }

    private nonisolated static var persistedJSONURL: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("Badges", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        return dir.appendingPathComponent("current.json")
    }

    private nonisolated static func persistJSON(_ json: String) {
        guard let url = persistedJSONURL else { return }
        try? json.write(to: url, atomically: true, encoding: .utf8)
    }

    private nonisolated static func readPersistedJSON() -> String? {
        guard let url = persistedJSONURL,
              let text = try? String(contentsOf: url, encoding: .utf8),
              !text.isEmpty
        else { return nil }
        return text
    }
}

/// 已编译规则的线程安全盒（后台匹配读、主线程切包写）。
private final class BadgeEntriesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(MediaBadge, NSRegularExpression)] = []
    private var cacheKey = ""
    private var cacheValue: [MediaBadge] = []

    func replace(with newEntries: [(MediaBadge, NSRegularExpression)]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        entries = newEntries
        cacheKey = ""
        cacheValue = []
        return entries.count
    }

    func match(candidates: [String], limit: Int) -> [MediaBadge] {
        lock.lock()
        let snapshot = entries
        let key = candidates.joined(separator: "\u{1}")
        if key == cacheKey {
            let cached = cacheValue
            lock.unlock()
            return cached
        }
        lock.unlock()

        var out: [MediaBadge] = []
        for (badge, regex) in snapshot {
            if out.count >= limit { break }
            var hit = false
            for candidate in candidates {
                let range = NSRange(candidate.startIndex..., in: candidate)
                if regex.firstMatch(in: candidate, range: range) != nil {
                    hit = true
                    break
                }
            }
            if hit { out.append(badge) }
        }

        lock.lock()
        cacheKey = key
        cacheValue = out
        lock.unlock()
        return out
    }
}

// MARK: - 运行时事实 → 候选串（对齐 BadgeRuntimeSources.kt）

/// 当前音视频流的运行时事实（各内核能取多少填多少，取不到留空，
/// 不造假）。片源元数据只能命中中文徽章，分辨率/编码/动态范围/
/// 音频/容器徽章靠这里生成候选。
struct BadgeRuntimeFacts {
    var width: Int = 0
    var height: Int = 0
    /// 视频编码原始串（fourcc / codec 名 / mime 拼接）。
    var videoCodecRaw: String = ""
    /// 动态范围原始信息（transfer / 色彩描述拼接）。
    var dynamicRangeRaw: String = ""
    var bitDepth: Int = 0
    var frameRate: Double = 0
    var videoBitrate: Int = 0
    /// 音频编码原始串（fourcc / codec 名 / 轨名拼接）。
    var audioCodecRaw: String = ""
    var sampleRate: Int = 0
    var audioBitrate: Int = 0
    var channels: Int = 0
    /// 容器 mime（可空，空则按地址扩展名）。
    var containerMime: String = ""

    var isEmpty: Bool {
        width <= 0 && videoCodecRaw.isEmpty && audioCodecRaw.isEmpty
            && channels <= 0 && frameRate <= 0
    }
}

enum BadgeRuntimeSources {
    private static let extensions = [
        "mkv", "mp4", "m4v", "webm", "mov", "avi", "flv", "ts",
        "m2ts", "wmv", "mpg", "mpeg", "3gp", "ogv",
    ]

    /// 逐项照搬 Android candidates() 口径。
    static func candidates(facts: BadgeRuntimeFacts, urlString: String) -> [String] {
        var out: [String] = []
        func add(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !out.contains(trimmed) { out.append(trimmed) }
        }
        add(resolutionText(facts))
        add(sizeText(facts))
        add(dynamicRangeText(facts))
        // 位深独立成候选：SDR 10bit 片动态范围与 10Bit
        // 两枚都真，旧版二选一恒少一枚（YMBox 靠 Format
        // 位深命中 10Bit，我们 AE 不暴露靠探文件头补）。
        if facts.bitDepth >= 12 { add("12bit") }
        else if facts.bitDepth >= 10 { add("10bit") }
        add(videoCodecText(facts))
        add(frameRateText(facts))
        add(bitrateText(facts.videoBitrate))
        add(audioText(facts))
        add(channelsText(facts.channels))
        add(containerText(facts, urlString: urlString))
        return out
    }

    private static func resolutionText(_ facts: BadgeRuntimeFacts) -> String {
        guard facts.width > 0, facts.height > 0 else { return "" }
        // 长边判定：3840x1608 裁切 4K 按短边会误判 1440P。
        return resolutionLabel(longSide: max(facts.width, facts.height))
    }

    static func resolutionLabel(longSide: Int) -> String {
        switch longSide {
        case 7000...: return "8K 4320p"
        case 3840...: return "4K 2160p"
        case 2560...: return "1440p"
        case 1920...: return "1080p"
        case 1280...: return "720p"
        case 1024...: return "576p"
        case 854...: return "480p"
        case 640...: return "360p"
        case 426...: return "240p"
        case 256...: return "144p"
        default: return ""
        }
    }

    private static func sizeText(_ facts: BadgeRuntimeFacts) -> String {
        guard facts.width > 0, facts.height > 0 else { return "" }
        return "\(facts.width)x\(facts.height)"
    }

    private static func dynamicRangeText(_ facts: BadgeRuntimeFacts) -> String {
        let raw = (facts.videoCodecRaw + " " + facts.dynamicRangeRaw).lowercased()
        if raw.contains("dvhe") || raw.contains("dvh1")
            || raw.contains("dolby-vision") || raw.contains("dolby vision") {
            return "Dolby Vision"
        }
        // 显式档位优先于泛称：旧版 AE 传 "HDR10"/"HDR10+" 只
        // 命中 contains("hdr") 降级成 HDR 徽章，HDR10/HDR10+
        // 两枚本地图标永远命不中。
        if raw.contains("hdr10+") || raw.contains("hdr10plus")
            || raw.contains("hdr10 plus") {
            return "HDR10+"
        }
        if raw.contains("hdr10") || raw.contains("2084")
            || (raw.contains("pq") && raw.contains("st")) {
            return "HDR10"
        }
        if raw.contains("hlg") || raw.contains("b67")
            || raw.contains("arib") || raw.contains("2100") {
            return "HLG"
        }
        if raw.contains("hdr") { return "HDR" }
        if raw.contains("sdr") { return "SDR" }
        return ""
    }

    private static func videoCodecText(_ facts: BadgeRuntimeFacts) -> String {
        let value = facts.videoCodecRaw.lowercased()
        if value.isEmpty { return "" }
        if value.contains("dvhe") || value.contains("dvh1")
            || value.contains("dolby-vision") || value.contains("dolby vision") {
            return "HEVC Dolby Vision"
        }
        if value.contains("dav1") { return "AV1" }
        if value.contains("dvav") || value.contains("dva1") { return "AVC" }
        if value.contains("hev1") || value.contains("hvc1")
            || value.contains("hevc") || value.contains("h265")
            || value.contains("x265") {
            return "HEVC"
        }
        if value.contains("avc") || value.contains("h264")
            || value.contains("x264") {
            return "AVC"
        }
        if value.contains("av01") || value.contains("av1") { return "AV1" }
        if value.contains("vvc") || value.contains("h266")
            || value.contains("x266") {
            return "VVC"
        }
        if value.contains("vp09") || value.contains("vp9") { return "VP9" }
        if value.contains("vp08") || value.contains("vp8") { return "VP8" }
        return facts.videoCodecRaw
    }

    private static func frameRateText(_ facts: BadgeRuntimeFacts) -> String {
        guard facts.frameRate > 0, facts.frameRate.isFinite else { return "" }
        return "\(Int(min(facts.frameRate, 240).rounded()))fps"
    }

    private static func audioText(_ facts: BadgeRuntimeFacts) -> String {
        var parts: [String] = []
        let codec = audioCodecLabel(facts.audioCodecRaw)
        if !codec.isEmpty { parts.append(codec) }
        if facts.sampleRate > 0 { parts.append(sampleRateText(facts.sampleRate)) }
        if facts.audioBitrate > 0 { parts.append(bitrateLabel(facts.audioBitrate)) }
        return parts.joined(separator: " ")
    }

    static func channelsLabel(_ channels: Int) -> String {
        channelsText(channels)
    }

    private static func channelsText(_ channels: Int) -> String {
        switch channels {
        case 1: return "1.0"
        case 2: return "2.0"
        case 3: return "3.0"
        case 4: return "4.0"
        case 5: return "5.0"
        case 6: return "5.1"
        case 7: return "6.1"
        case 8: return "7.1"
        default: return channels > 0 ? "\(channels)ch" : ""
        }
    }

    /// 与 Android audioCodecLabel 同口径（fourcc 一并覆盖：
    /// ac-3/ec-3/dtsc/dtsh/dtsl/aac /mp4a）。
    static func audioCodecLabel(_ raw: String) -> String {
        let value = raw.lowercased()
        if value.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
        func any(_ needles: [String]) -> Bool {
            needles.contains { value.contains($0) }
        }
        // Atmos 不能被编码档位吞掉：E-AC-3+Atmos 旧版只出
        // "E-AC-3"，全景声徽章命不中。
        if value.contains("atmos") {
            if value.contains("truehd") || value.contains("true hd") {
                return "Dolby TrueHD Atmos"
            }
            if any(["eac3", "e-ac-3", "e-ac3", "ec-3"]) {
                return "E-AC-3 Dolby Atmos"
            }
            if any(["ac3", "ac-3"]) { return "AC-3 Dolby Atmos" }
            return "Dolby Atmos"
        }
        if any(["dts:x", "dtsx"]) { return "DTS:X" }
        if any(["dts-hd ma", "dts hd ma", "master audio"]) { return "DTS-HD MA" }
        if any(["dts-hd hra", "dts hd hra", "high resolution"]) { return "DTS-HD HRA" }
        if any(["dts-hd", "dts_hd", "dtshd", "dts hd", "dtsh", "dtsl"]) {
            return "DTS-HD"
        }
        if value.contains("truehd") || value.contains("true hd") {
            return value.contains("atmos") ? "Dolby TrueHD Atmos" : "Dolby TrueHD"
        }
        if any(["eac3-joc", "e-ac-3 joc", "eac3_joc"]) { return "E-AC-3 JOC" }
        if any(["eac3", "e-ac-3", "e-ac3", "ec-3"]) { return "E-AC-3" }
        if any(["ac3", "ac-3"]) { return "AC-3" }
        if value.contains("dts") { return "DTS" }
        if value.contains("aac") || value.contains("mp4a.40")
            || value.contains("mp4a") {
            return "AAC"
        }
        if value.contains("opus") { return "Opus" }
        if value.contains("vorbis") { return "Vorbis" }
        if value.contains("flac") { return "FLAC" }
        if value.contains("alac") { return "ALAC" }
        if any(["mp3", "mpeg audio", "audio/mpeg", ".mp3"]) { return "MP3" }
        if any(["pcm", "audio/raw", "lpcm", "sowt", "twos"]) { return "PCM" }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private static func containerText(_ facts: BadgeRuntimeFacts,
                                      urlString: String) -> String {
        switch facts.containerMime.lowercased()
            .trimmingCharacters(in: .whitespaces) {
        case "video/x-matroska", "audio/x-matroska": return "MKV"
        case "video/mp4", "audio/mp4", "video/m4v": return "MP4"
        case "video/webm": return "WEBM"
        case "video/quicktime": return "MOV"
        case "video/x-msvideo": return "AVI"
        case "video/mp2t": return "TS"
        default: break
        }
        let fileName = urlString
            .components(separatedBy: "?").first?
            .components(separatedBy: "/").last?
            .lowercased() ?? ""
        for ext in extensions where fileName.hasSuffix(".\(ext)") {
            return ext.uppercased()
        }
        return ""
    }

    private static func sampleRateText(_ sampleRate: Int) -> String {
        let value: String
        if sampleRate % 1000 == 0 {
            value = String(sampleRate / 1000)
        } else {
            value = trimZeros(String(format: "%.1f", Float(sampleRate) / 1000))
        }
        return value + "kHz"
    }

    private static func bitrateText(_ bitrate: Int) -> String {
        bitrate > 0 ? bitrateLabel(bitrate) : ""
    }

    private static func bitrateLabel(_ bitrate: Int) -> String {
        // 整数 Mbps 量化：遥测瞬时码率逐秒抖动，0.1 精度会让
        // 候选串每秒变化、徽章行反复重启匹配/渲染永不落地。
        if bitrate >= 1_000_000 {
            return "\(max(1, Int((Float(bitrate) / 1_000_000).rounded())))Mbps"
        }
        return "\(max(1, bitrate / 1000))kbps"
    }

    private static func trimZeros(_ value: String) -> String {
        value.hasSuffix(".0") ? String(value.dropLast(2)) : value
    }
}

// MARK: - 文件头探针（补 AE 不暴露的运行时事实）

/// AE 不暴露视频编码/位深/帧率/轨语言，同片 YMBox（ExoPlayer
/// Format 全量）能显 6-8 枚、我们只有 3-4 枚，差的正是
/// HEVC/10Bit/语言类。探文件头补：MKV 解析 EBML Tracks
/// （CodecID/DefaultDuration/Colour/Channels/Language/Name），
/// MP4/MOV 扫 stsd fourcc + colr。只探本机回环/本地文件/
/// 预拉已落盘片头，远程直链不发第二连接防消费一次性地址；
/// 探不到留空不造假。
enum BadgeMediaProbe {
    struct Result {
        var facts = BadgeRuntimeFacts()
        /// 轨语言/轨名/全部音轨编码等额外候选。
        var extraCandidates: [String] = []
        var note = ""
    }

    private static let headLimit = 2 * 1024 * 1024

    static func probe(urlString: String,
                      headers: [String: String]) async -> Result? {
        // 1) 预拉片头已落盘：零网络直接解析。
        let headFile = PrebufferCacheService.headsDirectory
            .appendingPathComponent(
                PrebufferCacheService.cacheKey(for: urlString) + ".head")
        if let data = try? Data(contentsOf: headFile), data.count > 64 {
            return parse(data: data, source: "预拉片头")
        }
        // 2) 本地文件读头。
        if urlString.hasPrefix("file://"),
           let url = URL(string: urlString),
           let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: headLimit),
               data.count > 64 {
                return parse(data: data, source: "本地文件头")
            }
            return nil
        }
        // 3) 本机回环（spider/direct 代理）Range 拉头；
        //    远程地址不探（一次性 token 风险）。
        guard let url = URL(string: urlString),
              PrebufferCacheService.isLoopbackHost(url.host)
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("bytes=0-\(headLimit - 1)",
                         forHTTPHeaderField: "Range")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let data = await CappedFetcher.fetch(
            request: request, cap: headLimit), data.count > 64
        else { return nil }
        return parse(data: data, source: "回环Range片头")
    }

    static func parse(data: Data, source: String) -> Result? {
        let bytes = [UInt8](data)
        if bytes.count > 4, bytes[0] == 0x1A, bytes[1] == 0x45,
           bytes[2] == 0xDF, bytes[3] == 0xA3 {
            return parseMatroska(bytes: bytes, source: source)
        }
        if bytes.count > 8,
           String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp" {
            return parseMP4(bytes: bytes, source: source)
        }
        return nil
    }

    // MARK: Matroska EBML

    private struct Track {
        var type: Int = 0
        var codecID = ""
        var language = ""
        var name = ""
        var defaultDurationNs: UInt64 = 0
        var bitDepth = 0
        var transfer = 0
        var channels = 0
        var sampleRate = 0
        var width = 0
        var height = 0
    }

    private static func parseMatroska(bytes: [UInt8],
                                      source: String) -> Result? {
        let masters: Set<UInt32> = [
            0x1A45DFA3, 0x18538067, 0x114D9B74, 0x1549A966,
            0x1654AE6B, 0xAE, 0xE0, 0xE1, 0x55B0, 0xB9,
            0x1941A469, 0x1043A770, 0x1254C367, 0x7373,
        ]
        var tracks: [Track] = []
        var current: Track?
        var stack: [(id: UInt32, end: Int)] = []
        var pos = 0
        func readVint(at start: Int, keepMarker: Bool)
            -> (value: UInt64, length: Int)? {
            guard start < bytes.count, bytes[start] != 0 else { return nil }
            var mask: UInt8 = 0x80
            var length = 1
            while length <= 8, bytes[start] & mask == 0 {
                mask >>= 1
                length += 1
            }
            guard length <= 8, start + length <= bytes.count else { return nil }
            var value: UInt64 = keepMarker
                ? UInt64(bytes[start])
                : UInt64(bytes[start] & ~mask)
            for i in 1..<length {
                value = (value << 8) | UInt64(bytes[start + i])
            }
            return (value, length)
        }
        while pos < bytes.count {
            while let top = stack.last, pos >= top.end {
                stack.removeLast()
                if top.id == 0xAE, let track = current {
                    tracks.append(track)
                    current = nil
                }
            }
            guard let idVint = readVint(at: pos, keepMarker: true) else { break }
            let id = UInt32(idVint.value)
            pos += idVint.length
            guard let sizeVint = readVint(at: pos, keepMarker: false)
            else { break }
            pos += sizeVint.length
            let unknownSize = sizeVint.value
                == (UInt64(1) << UInt64(7 * sizeVint.length)) - 1
            let end = unknownSize
                ? bytes.count
                : min(bytes.count, pos + Int(min(sizeVint.value,
                                                 UInt64(bytes.count))))
            if masters.contains(id) {
                if id == 0xAE { current = Track() }
                // Cluster（0x1F43B675）不进：Tracks 在其前，
                // 进了只会扫媒体数据误读。
                stack.append((id, end))
                continue
            }
            if id == 0x1F43B675 { break }
            let payload = Array(bytes[pos..<end])
            if current != nil {
                switch id {
                case 0x83: current?.type = intValue(payload)
                case 0x86: current?.codecID = stringValue(payload)
                case 0x22B59C: current?.language = stringValue(payload)
                case 0x536E: current?.name = stringValue(payload)
                case 0x23E383:
                    current?.defaultDurationNs = uintValue(payload)
                case 0x55B2: current?.bitDepth = intValue(payload)
                case 0x55BA: current?.transfer = intValue(payload)
                case 0x9F: current?.channels = intValue(payload)
                case 0xB5: current?.sampleRate = int(floatValue(payload))
                case 0xB0: current?.width = intValue(payload)
                case 0xBA: current?.height = intValue(payload)
                default: break
                }
            }
            pos = end
        }
        if let track = current { tracks.append(track) }
        guard !tracks.isEmpty else { return nil }
        var result = Result()
        result.facts.containerMime = "video/x-matroska"
        for track in tracks {
            appendTrack(track, into: &result)
        }
        result.note = "\(source) MKV轨\(tracks.count)"
        return result
    }

    private static func appendTrack(_ track: Track, into result: inout Result) {
        let language = languageCandidate(track.language)
        if !language.isEmpty { result.extraCandidates.append(language) }
        if !track.name.isEmpty { result.extraCandidates.append(track.name) }
        switch track.type {
        case 1: // 视频
            if result.facts.videoCodecRaw.isEmpty {
                result.facts.videoCodecRaw = track.codecID
            }
            if result.facts.width <= 0 { result.facts.width = track.width }
            if result.facts.height <= 0 { result.facts.height = track.height }
            if track.bitDepth > 0 { result.facts.bitDepth = track.bitDepth }
            if track.transfer == 16 {
                result.facts.dynamicRangeRaw = "HDR10"
            } else if track.transfer == 18 {
                result.facts.dynamicRangeRaw = "HLG"
            }
            if track.defaultDurationNs > 0 {
                let fps = 1_000_000_000.0 / Double(track.defaultDurationNs)
                if fps >= 5, fps <= 120 { result.facts.frameRate = fps }
            }
        case 2: // 音频：全部音轨编码都成候选（第二音轨 DTS 类）
            let label = BadgeRuntimeSources.audioCodecLabel(track.codecID)
            if !label.isEmpty { result.extraCandidates.append(label) }
            if result.facts.audioCodecRaw.isEmpty {
                result.facts.audioCodecRaw = track.codecID
                result.facts.channels = track.channels
                result.facts.sampleRate = track.sampleRate
            }
        default:
            break
        }
    }

    private static func languageCandidate(_ raw: String) -> String {
        switch raw.lowercased() {
        case "chi", "zho", "cmn", "zh", "chs": return "中文"
        case "cht", "zht": return "繁体字"
        case "yue": return "粤语"
        case "eng", "en": return "English"
        case "jpn", "ja": return "日语"
        case "kor", "ko": return "韩语"
        default: return ""
        }
    }

    private static func uintValue(_ payload: [UInt8]) -> UInt64 {
        payload.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func intValue(_ payload: [UInt8]) -> Int {
        Int(min(uintValue(payload), UInt64(Int.max)))
    }

    private static func stringValue(_ payload: [UInt8]) -> String {
        String(bytes: payload, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func floatValue(_ payload: [UInt8]) -> Double {
        if payload.count == 4 {
            var bits: UInt32 = 0
            for byte in payload { bits = (bits << 8) | UInt32(byte) }
            return Double(Float(bitPattern: bits))
        }
        if payload.count == 8 {
            var bits: UInt64 = 0
            for byte in payload { bits = (bits << 8) | UInt64(byte) }
            return Double(bitPattern: bits)
        }
        return 0
    }

    // MARK: MP4/MOV

    private static func parseMP4(bytes: [UInt8], source: String) -> Result? {
        var result = Result()
        let brand = String(bytes: bytes[8..<min(12, bytes.count)],
                           encoding: .ascii) ?? ""
        result.facts.containerMime = brand.hasPrefix("qt")
            ? "video/quicktime" : "video/mp4"
        let videoCodecs = ["hev1", "hvc1", "avc1", "av01", "vp09",
                           "dvh1", "dvhe"]
        for codec in videoCodecs where contains(bytes, codec) {
            result.facts.videoCodecRaw = codec
            break
        }
        for codec in ["mp4a", "ac-3", "ec-3", "dtsc", "dtsh", "Opus"]
        where contains(bytes, codec) {
            let label = BadgeRuntimeSources.audioCodecLabel(codec)
            if !label.isEmpty { result.extraCandidates.append(label) }
            if result.facts.audioCodecRaw.isEmpty {
                result.facts.audioCodecRaw = codec
            }
        }
        if contains(bytes, "dvcC") || contains(bytes, "dvvC") {
            result.facts.dynamicRangeRaw = "Dolby Vision"
        } else if let transfer = colrTransfer(bytes) {
            if transfer == 16 { result.facts.dynamicRangeRaw = "HDR10" }
            else if transfer == 18 { result.facts.dynamicRangeRaw = "HLG" }
        }
        guard !result.facts.videoCodecRaw.isEmpty
                || !result.extraCandidates.isEmpty else { return nil }
        result.note = "\(source) MP4"
        return result
    }

    private static func contains(_ bytes: [UInt8], _ needle: String) -> Bool {
        let pattern = [UInt8](needle.utf8)
        guard pattern.count <= bytes.count else { return false }
        for start in 0...(bytes.count - pattern.count) {
            if Array(bytes[start..<(start + pattern.count)]) == pattern {
                return true
            }
        }
        return false
    }

    /// colr nclx 的 transfer_characteristics（16=PQ/HDR10，18=HLG）。
    private static func colrTransfer(_ bytes: [UInt8]) -> Int? {
        let pattern = [UInt8]("colr".utf8)
        guard pattern.count + 8 <= bytes.count else { return nil }
        for start in 0...(bytes.count - pattern.count - 8) {
            guard Array(bytes[start..<(start + 4)]) == pattern else { continue }
            let type = String(bytes: bytes[(start + 4)..<(start + 8)],
                              encoding: .ascii)
            guard type == "nclx" else { continue }
            let transfer = (Int(bytes[start + 10]) << 8)
                | Int(bytes[start + 11])
            return transfer
        }
        return nil
    }

    /// 限量拉取：收满 cap 即取消，防忽略 Range 的回环代理
    /// 把整文件灌进内存。
    private final class CappedFetcher: NSObject, URLSessionDataDelegate,
        @unchecked Sendable {
        private var data = Data()
        private var continuation: CheckedContinuation<Data?, Never>?
        private let cap: Int
        private var task: URLSessionDataTask?
        private var session: URLSession?

        private init(cap: Int) { self.cap = cap }

        static func fetch(request: URLRequest, cap: Int) async -> Data? {
            let fetcher = CappedFetcher(cap: cap)
            return await withCheckedContinuation { continuation in
                fetcher.continuation = continuation
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 8
                config.timeoutIntervalForResource = 15
                let session = URLSession(configuration: config,
                                         delegate: fetcher,
                                         delegateQueue: nil)
                fetcher.session = session
                let task = session.dataTask(with: request)
                fetcher.task = task
                task.resume()
            }
        }

        private func finish() {
            guard let continuation else { return }
            self.continuation = nil
            session?.invalidateAndCancel()
            continuation.resume(returning: data.isEmpty ? nil : data)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http = response as? HTTPURLResponse,
               http.statusCode != 200, http.statusCode != 206 {
                completionHandler(.cancel)
                finish()
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            self.data.append(data)
            if self.data.count >= cap {
                task?.cancel()
                finish()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            finish()
        }
    }
}
