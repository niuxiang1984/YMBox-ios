import Foundation

/// M3U8 净化（去广告，对齐 YMBox M3u8/M3u8PurifyUseCase）：
/// 点播 m3u8 起播前拉 playlist，按配置 rules 的 ads 正则 +
/// 通用广告标记 + 少数派 URL/域名 + discontinuity 分组启发式
/// 剔除广告分片，净化结果写本地文件喂内核（分片/key 地址
/// 已补全为绝对地址）。开关默认开（用户口径，与安卓默认关
/// 不同）；拉取超时短（每跳 1.5 秒）、任何失败/无广告/净化结果
/// 不可播一律回退原地址，绝不阻塞起播。直播不净化。
enum M3u8Purifier {
    /// 配置 rules 中 hosts+regex 的广告规则（host -> 正则表），
    /// 配置加载时由 ApiConfig 注入（对齐 Android ConfigApplier：
    /// M3u8.isAd 判定为广告正则的才进表）。
    private static var hostAdRules: [String: [String]] = [:]
    private static let rulesLock = NSLock()

    static func updateRules(_ rules: [AppConfigData.RuleConfig]?) {
        var table: [String: [String]] = [:]
        for rule in rules ?? [] {
            guard let hosts = rule.hosts, let regexes = rule.regex else { continue }
            let ads = regexes.filter { isAdRegex($0) }
            guard !ads.isEmpty else { continue }
            for host in hosts {
                table[host] = ads
            }
        }
        rulesLock.lock()
        hostAdRules = table
        rulesLock.unlock()
    }

    /// 对齐 Android M3u8.isAd：含 discontinuity/EXTINF/ENDLIST/
    /// KEY/CUE/DATERANGE 标记或纯数字的正则视为广告规则。
    static func isAdRegex(_ regex: String) -> Bool {
        regex.contains("#EXT-X-DISCONTINUITY")
            || regex.contains("#EXTINF")
            || regex.contains("#EXT-X-ENDLIST")
            || regex.contains("#EXT-X-KEY")
            || regex.contains("#EXT-X-CUE-OUT")
            || regex.contains("#EXT-X-CUE-IN")
            || regex.contains("#EXT-X-DATERANGE")
            || (Double(regex) != nil && Double(regex) != 0)
    }

    private static func adRules(forPlaylistURL url: String) -> [String] {
        rulesLock.lock()
        defer { rulesLock.unlock() }
        for (host, ads) in hostAdRules where url.contains(host) {
            return ads
        }
        return []
    }

    /// 是否应净化：开关开 + http(s) m3u8 + 非本地代理 +
    /// 非解析转发地址（url= 参数，对齐安卓）。
    /// 官方线路免净化关键词（对齐 Android DefaultConfig.noAd）：
    /// 腾讯/优酷/爱奇艺等官方线路本身无广告分片，不净化。
    private static let noAdFlagKeywords = [
        "tx", "youku", "qq", "qiyi", "letv", "leshi", "sohu",
        "mgtv", "bilibili", "imgo", "优酷", "芒果", "腾讯", "奇艺",
    ]

    static func shouldPurify(_ urlString: String, flag: String = "") -> Bool {
        guard AppSettings.m3u8Purify else { return false }
        if noAdFlagKeywords.contains(where: { flag.contains($0) }) {
            return false
        }
        // 按解析结果判定（与预缓冲共用校验）：坏地址
        // （无 host/端口越界/含空白）与本机地址（引擎代理
        // localhost:9988、自家 127 代理）不净化、直连；
        // 子串判定会误伤 localhoster 等远端 host 与路径里
        // 含 127.0.0.1/url= 的正常地址。
        guard let url = PrebufferCacheService
                .validatedHTTPURL(urlString),
              !PrebufferCacheService.isLoopbackHost(url.host),
              PrebufferCacheService.isHLS(urlString) else { return false }
        // 夸克极速签名清单免净化：无广告分片，净化
        // 先拉一遍可能消费一次性/短时效签名，代理
        // 再拉即被拒（2026-12-24 极速全后缀播不了）。
        if let host = url.host?.lowercased(),
           host == "quark.cn" || host.hasSuffix(".quark.cn") {
            return false
        }
        // getM3u8 类 time 签名中转免净化：净化先拉
        // 一遍消费短时效签名，预载静默 5 秒后代理
        // 再拉恒回 200 HTML 错误页 0KB；正式重解析
        // 立即拉能播（2026-12-24 热播线路二）。
        if url.path.lowercased().contains("getm3u8") {
            return false
        }
        // 解析转发地址（query 带 url= 参数）不净化。
        let queryNames = URLComponents(url: url,
                                       resolvingAgainstBaseURL: false)?
            .queryItems?.map { $0.name.lowercased() } ?? []
        guard !queryNames.contains("url") else { return false }
        return true
    }

    /// 净化入口：成功且确有广告剔除返回本地文件地址与剔除数，
    /// 否则返回原地址（失败回退不阻塞）。
    static func purify(urlString: String,
                       headers: [String: String]) async -> (url: String, removed: Int) {
        guard shouldPurify(urlString),
              let url = PrebufferCacheService
                .validatedHTTPURL(urlString) else {
            return (urlString, 0)
        }
        guard let (content, finalURL) = await fetch(
                url: url, headers: headers),
              content.hasPrefix("#EXTM3U") else {
            return (urlString, 0)
        }
        // 主 playlist（多码率）：跟随第一个变体净化（对齐安卓
        // extractForwardUrl）；变体拉取失败回退原主地址。
        if content.contains("#EXT-X-STREAM-INF") {
            guard let variant = firstVariantURL(base: finalURL, content: content)
            else { return (urlString, 0) }
            guard let (variantContent, variantFinal) = await fetch(
                    url: variant, headers: headers),
                  variantContent.hasPrefix("#EXTM3U") else {
                return (urlString, 0)
            }
            // 302 落点作相对分片基准（同代理层口径）。
            let result = process(url: variantFinal,
                                 content: variantContent,
                                 fallback: urlString)
            if result.seedable {
                // master 与变体分别种各自键：代理
                // serve master 命中免二拉，引擎选
                // 首变体时变体键也命中；不把 master
                // 降成首变体表（码率选择权归引擎，
                // 与净化前一致）。base 各为其 302 落点。
                await PrebufferCacheService.shared
                    .seedPlaylistCache(
                        upstream: urlString, headers: headers,
                        text: content, base: finalURL)
                await PrebufferCacheService.shared
                    .seedPlaylistCache(
                        upstream: variant.absoluteString,
                        headers: headers,
                        text: variantContent, base: variantFinal)
            }
            return (result.url, result.removed)
        }
        let result = process(url: finalURL, content: content,
                             fallback: urlString)
        if result.seedable {
            // 无广告原文种代理缓存：随后套代理 serve
            // 直接命中，免代理二拉同一 playlist
            // （base=净化拉取 302 落点，键=headers
            // 指纹同代理会话口径）。
            await PrebufferCacheService.shared
                .seedPlaylistCache(
                    upstream: urlString, headers: headers,
                    text: content, base: finalURL)
        }
        return (result.url, result.removed)
    }

    private static func fetch(url: URL, headers: [String: String])
        async -> (String, URL)? {
        var request = URLRequest(url: url)
        // 短超时：净化在起播关键路径上串行等（master+变体
        // 两跳），每跳 1.5s 封顶，超时直接回退原地址直连，
        // 不为去广告拖慢首帧。
        request.timeoutInterval = 1.5
        // 净化拉 playlist 同 HLS 口径：无 UA 补
        // okhttp，不先用浏览器 UA 把一次性地址
        // 消费成 404 再回退。
        for (key, value) in PrebufferCacheService
            .collectionHeaders(headers) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= 4 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
        else { return nil }
        return (text, http.url ?? url)
    }

    private static func firstVariantURL(base: URL, content: String) -> URL? {
        let lines = content.components(separatedBy: .newlines)
        for (index, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("#EXT-X-STREAM-INF") else { continue }
            for next in lines[(index + 1)...] {
                let target = next.trimmingCharacters(in: .whitespaces)
                if target.isEmpty { continue }
                guard !target.hasPrefix("#"),
                      target.contains(".m3u8") else { break }
                // 变体地址完整性校验：无 host/端口越界/本机
                // 地址不跟随，回退原主地址直连。
                guard let absolute = URL(string: target, relativeTo: base)?
                        .absoluteURL.absoluteString,
                      let variant = PrebufferCacheService
                        .validatedHTTPURL(absolute),
                      !PrebufferCacheService
                        .isLoopbackHost(variant.host) else { return nil }
                return variant
            }
        }
        return nil
    }

    /// 纯文本净化（测试与 process 共用）：返回净化文本与剔除数，
    /// 无广告/不可播时 removed=0。
    static func purifiedContent(url: URL, content: String) -> (content: String, removed: Int) {
        let engine = Engine(baseURL: url, adRules: adRules(forPlaylistURL: url.absoluteString))
        guard let purified = engine.purify(content), engine.removedCount > 0 else {
            return (content, 0)
        }
        return (purified, engine.removedCount)
    }

    /// seedable=确无广告剔除（原文可种代理缓存）；
    /// 有剔除但写文件失败回退原地址时 seedable
    /// 为 false，不把含广告原文种进代理。
    private static func process(url: URL, content: String,
                                fallback: String)
        -> (url: String, removed: Int, seedable: Bool) {
        let (purified, removed) = purifiedContent(url: url, content: content)
        guard removed > 0 else {
            return (fallback, 0, true)
        }
        // 写本地文件喂内核；分片/key 已是绝对地址。
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("M3u8Purify", isDirectory: true)
        guard let dir else { return (fallback, 0, false) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 文件名用地址 SHA256：hashValue 每进程随机且可撞，
        // 撞名会把别的集的净化 playlist 喂给本集。
        let name = PrebufferCacheService.cacheKey(
            for: url.absoluteString) + ".m3u8"
        let file = dir.appendingPathComponent(name)
        guard (try? purified.write(to: file, atomically: true, encoding: .utf8)) != nil,
              let written = try? String(contentsOf: file, encoding: .utf8),
              written.hasPrefix("#EXTM3U") else {
            return (fallback, 0, false)
        }
        return (file.absoluteString, removed, false)
    }
}

// MARK: - 净化引擎（对齐 Android M3u8.kt 算法口径）

private final class Engine {
    private let baseURL: URL
    private let adRules: [String]
    private(set) var removedCount = 0

    private static let discontinuity = "#EXT-X-DISCONTINUITY"
    private static let extinf = "#EXTINF"
    private static let endList = "#EXT-X-ENDLIST"

    private static let adSegmentRegex = try? NSRegularExpression(
        pattern: "(?i)(^|[/?&=_.-])(ads?|adv|advert(ise(ment)?)?|commercial|preroll|pre-roll|midroll|mid-roll|postroll|post-roll|sponsor|scte|vast|vmap|interstitial|bumper)([/?&=_.-]|$)")
    private static let adDomainKeywords = [
        "adservice", "adserver", "adsystem", "doubleclick", "googlesyndication",
        "advertising", "2mdn.net", "moatads", "scorecardresearch", "quantserve",
    ]

    init(baseURL: URL, adRules: [String]) {
        self.baseURL = baseURL
        self.adRules = adRules
    }

    func purify(_ rawContent: String) -> String? {
        var content = rawContent
        if content.hasPrefix("\u{FEFF}") { content.removeFirst() }
        guard content.hasPrefix("#EXTM3U") else { return nil }
        let totalSegments = mediaLines(content).count

        var result: String
        if let minority = removeMinorityURL(content), removedCount > 0 {
            result = cleanAll(minority)
        } else {
            removedCount = 0
            result = cleanAll(content)
        }
        result = keepEndList(original: content, result: result)

        // 安全阀（对齐安卓）：删过半或结果不可播，回退原文。
        if totalSegments > 0, removedCount > totalSegments / 2 {
            removedCount = 0
            return content
        }
        if removedCount > 0, !isPlayable(result) {
            removedCount = 0
            return content
        }
        return result
    }

    private func cleanAll(_ content: String) -> String {
        var line = resolveContent(content)
        if !adRules.isEmpty {
            line = cleanWithRules(line)
        }
        line = cleanCommonAdMarkers(line)
        if hasEndList(line), line.contains(Self.discontinuity) {
            line = cleanDecimalPrecisionGroups(line)
            line = cleanFrameRateGroups(line)
        }
        return cleanDiscontinuityGroups(line)
    }

    // MARK: 少数派 URL/域名过滤

    private func removeMinorityURL(_ content: String) -> String? {
        let lines = content.components(separatedBy: .newlines)
        let totalSegments = lines.filter { isMediaLine($0) }.count
        var prefixMap: [String: Int] = [:]
        for line in lines where isMediaLine(line) {
            let absolute = absoluteURL(line)
            guard let dot = absolute.lastIndex(of: "."),
                  absolute.distance(from: absolute.startIndex, to: dot) > 4 else { continue }
            let prefix = String(absolute[..<absolute.index(dot, offsetBy: -4)])
            prefixMap[prefix, default: 0] += 1
        }
        guard prefixMap.count > 1 else { return nil }
        var domainFiltering = false
        if maxPercent(prefixMap) < 0.8 {
            prefixMap = [:]
            for line in lines where isMediaLine(line) {
                let absolute = absoluteURL(line)
                guard absolute.hasPrefix("http://") || absolute.hasPrefix("https://") else {
                    return nil
                }
                guard let schemeEnd = absolute.range(of: "://"),
                      let slash = absolute[schemeEnd.upperBound...].firstIndex(of: "/") else {
                    continue
                }
                prefixMap[String(absolute[..<slash]), default: 0] += 1
            }
            guard prefixMap.count > 1, maxPercent(prefixMap) >= 0.8 else { return nil }
            if prefixMap.values.allSatisfy({ $0 > 15 }) { return nil }
            domainFiltering = true
        }
        guard let majority = prefixMap.max(by: { $0.value < $1.value }) else { return nil }

        var out: [String] = []
        var pending: [String] = []
        for raw in lines {
            let item = raw.trimmingCharacters(in: .whitespaces)
            if item.isEmpty {
                if pending.isEmpty { out.append(raw) } else { pending.append(raw) }
                continue
            }
            if item.hasPrefix("#") {
                let resolved = hasURIAttribute(item) ? resolveURILine(raw) : raw
                if isSegmentTag(item) {
                    pending.append(resolved)
                } else {
                    out.append(contentsOf: pending); pending = []
                    out.append(resolved)
                }
                continue
            }
            let absolute = absoluteURL(raw)
            if shouldKeep(absolute, domainFiltering: domainFiltering,
                          majority: majority.key, map: prefixMap) {
                out.append(contentsOf: pending); pending = []
                out.append(absolute)
            } else {
                pending = []
                removedCount += 1
            }
        }
        if totalSegments > 0, Double(removedCount) > Double(totalSegments) * 0.3 {
            removedCount = 0
            return nil
        }
        return normalize(out.joined(separator: "\n"))
    }

    private func maxPercent(_ map: [String: Int]) -> Double {
        let total = map.values.reduce(0, +)
        guard total > 0, let max = map.values.max() else { return 0 }
        return Double(max) / Double(total)
    }

    private func shouldKeep(_ absolute: String, domainFiltering: Bool,
                            majority: String, map: [String: Int]) -> Bool {
        if !domainFiltering { return absolute.hasPrefix(majority) }
        guard let schemeEnd = absolute.range(of: "://"),
              let slash = absolute[schemeEnd.upperBound...].firstIndex(of: "/") else {
            return false
        }
        let domain = String(absolute[..<slash])
        return domain == majority || (map[domain] ?? 0) > 15
    }

    // MARK: 配置 ads 正则清理

    private func cleanWithRules(_ content: String) -> String {
        var line = content
        var scanDurations = false
        for rule in adRules {
            if rule.contains(Self.discontinuity) || rule.contains(Self.extinf) {
                line = scanAd(line, pattern: rule)
            } else if let value = Double(rule), value != 0 {
                scanDurations = true
            }
        }
        return scanDurations ? scanDurationGroups(line) : line
    }

    private func scanAd(_ content: String, pattern: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.dotMatchesLineSeparators]) else { return content }
        let ns = content as NSString
        var removals: [String] = []
        for match in regex.matches(in: content, range: NSRange(location: 0, length: ns.length)) {
            let group = ns.substring(with: match.range)
            removedCount += group.components(separatedBy: Self.extinf).count - 1
            removals.append(group.replacingOccurrences(of: Self.endList, with: ""))
        }
        var result = content
        for removal in removals where !removal.isEmpty {
            result = result.replacingOccurrences(of: removal, with: "")
        }
        return result
    }

    /// 数字规则：discontinuity 分组首/末/总时长前缀命中即整组删。
    private func scanDurationGroups(_ content: String) -> String {
        let pattern = "#EXT-X-DISCONTINUITY[\\s\\S]*?(?=#EXT-X-DISCONTINUITY|$)"
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.dotMatchesLineSeparators]) else { return content }
        let ns = content as NSString
        var removals: [String] = []
        for match in regex.matches(in: content, range: NSRange(location: 0, length: ns.length)) {
            let group = ns.substring(with: match.range)
            let durations = extinfDurations(group)
            guard let first = durations.first, let last = durations.last else { continue }
            let total = durations.reduce(0, +)
            let hit = adRules.contains { rule in
                if rule.hasPrefix("-") {
                    return formatDuration(last).hasPrefix(String(rule.dropFirst()))
                }
                return formatDuration(first).hasPrefix(rule)
                    || formatDuration(total).hasPrefix(rule)
            }
            if hit {
                removedCount += durations.count
                removals.append(group.replacingOccurrences(of: Self.endList, with: ""))
            }
        }
        var result = content
        for removal in removals where !removal.isEmpty {
            result = result.replacingOccurrences(of: removal, with: "")
        }
        return result
    }

    private func formatDuration(_ value: Double) -> String {
        var text = String(format: "%.6f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    // MARK: 通用广告标记

    private func cleanCommonAdMarkers(_ content: String) -> String {
        var out: [String] = []
        var pending: [String] = []
        var inAdBreak = false
        var changed = false
        for raw in content.components(separatedBy: "\n") {
            let item = raw.trimmingCharacters(in: .whitespaces)
            if item.isEmpty {
                if pending.isEmpty { out.append(raw) } else { pending.append(raw) }
                continue
            }
            if item.hasPrefix("#") {
                if item.hasPrefix("#EXT-X-CUE-IN"), inAdBreak || hasAdSignal(pending) {
                    inAdBreak = false
                    pending = []
                    changed = true
                    continue
                }
                if item.hasPrefix("#EXT-X-CUE-OUT") {
                    out.append(contentsOf: pending); pending = []
                    inAdBreak = true
                    pending.append(raw)
                    changed = true
                    continue
                }
                if inAdBreak {
                    pending.append(raw)
                    changed = true
                    continue
                }
                if isStandaloneAdTag(item) {
                    out.append(contentsOf: pending); pending = []
                    removedCount += 1
                    changed = true
                    continue
                }
                if isSegmentTag(item) || isAdSignalTag(item) {
                    pending.append(raw)
                } else {
                    out.append(contentsOf: pending); pending = []
                    out.append(raw)
                }
                continue
            }
            if inAdBreak || hasAdSignal(pending)
                || isAdSegmentURI(item) || hasAdDomain(item) {
                pending = []
                removedCount += 1
                changed = true
                continue
            }
            out.append(contentsOf: pending); pending = []
            out.append(raw)
        }
        if !inAdBreak { out.append(contentsOf: pending) }
        return changed ? out.joined(separator: "\n") : content
    }

    private func hasAdSignal(_ pending: [String]) -> Bool {
        pending.contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("#EXT-X-CUE-OUT") || isAdSignalTag(line)
        }
    }

    private func isAdSignalTag(_ line: String) -> Bool {
        if line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") { return false }
        return line.hasPrefix("#EXT-OATCLS-SCTE35")
            || line.hasPrefix("#EXT-X-SCTE35")
            || line.hasPrefix("#EXT-X-SPLICEPOINT-SCTE35")
            || line.hasPrefix("#EXT-X-CUE")
            || line.hasPrefix("#EXT-X-ASSET")
            || line.hasPrefix("#EXT-X-VMAP-AD-BREAK")
            || line.hasPrefix("#EXT-X-AD")
    }

    private func isSegmentTag(_ line: String) -> Bool {
        if line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") { return false }
        return line.hasPrefix(Self.extinf)
            || line.hasPrefix("#EXT-X-BYTERANGE")
            || line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME")
            || line.hasPrefix(Self.discontinuity)
            || line.hasPrefix("#EXT-X-PART")
            || line.hasPrefix("#EXT-X-PRELOAD-HINT")
    }

    private func isStandaloneAdTag(_ line: String) -> Bool {
        guard line.hasPrefix("#EXT-X-DATERANGE") else { return false }
        return isAdLikeText(line)
            || line.contains("X-ASSET-URI") || line.contains("X-ASSET-LIST")
    }

    private func isAdLikeText(_ line: String) -> Bool {
        let lower = line.lowercased()
        return ["scte", "cue", "interstitial", "vmap", "vast", "advert",
                "commercial", "ad-", "ad_", "ad.", "preroll", "midroll",
                "postroll", "bumper"].contains { lower.contains($0) }
    }

    private func isAdSegmentURI(_ line: String) -> Bool {
        guard let regex = Self.adSegmentRegex else { return false }
        return regex.firstMatch(
            in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    private func hasAdDomain(_ url: String) -> Bool {
        let lower = url.lowercased()
        return Self.adDomainKeywords.contains { lower.contains($0) }
    }

    // MARK: discontinuity 分组启发式

    private struct Group {
        var lines: [String] = []
        var segmentCount = 0
        var adLikeCount = 0
        var totalDuration = 0.0
        var host = ""
        var pathPrefix = ""
        var score: Double { totalDuration > 0 ? totalDuration : Double(segmentCount) }
    }

    private func buildGroups(_ lines: [String], engine: Engine) -> [Group] {
        var groups: [Group] = []
        var group = Group()
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(Self.discontinuity),
               !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE"),
               group.segmentCount > 0 {
                groups.append(group)
                group = Group()
            }
            group.lines.append(raw)
            if let duration = extinfDuration(line) {
                group.totalDuration += duration
            }
            if line.isEmpty || line.hasPrefix("#") {
                if isAdSignalTag(line) || isStandaloneAdTag(line) {
                    group.adLikeCount += 1
                }
                continue
            }
            group.segmentCount += 1
            if isAdSegmentURI(line) || hasAdDomain(line) {
                group.adLikeCount += 1
            }
            if group.host.isEmpty { group.host = hostOf(line) }
            if group.pathPrefix.isEmpty { group.pathPrefix = pathPrefixOf(line) }
        }
        if group.segmentCount > 0 || !group.lines.isEmpty {
            groups.append(group)
        }
        return groups
    }

    private func cleanDiscontinuityGroups(_ content: String) -> String {
        let groups = buildGroups(content.components(separatedBy: "\n"), engine: self)
        guard groups.count >= 3,
              let main = groups.filter({ $0.segmentCount > 0 })
                  .max(by: { $0.score < $1.score }),
              main.segmentCount >= 3 else { return content }
        var out: [String] = []
        var changed = false
        for group in groups {
            if shouldDrop(group, main: main) {
                removedCount += group.segmentCount
                changed = true
                continue
            }
            out.append(contentsOf: group.lines)
        }
        return changed ? out.joined(separator: "\n") : content
    }

    private func shouldDrop(_ group: Group, main: Group) -> Bool {
        guard group.segmentCount > 0,
              group.lines != main.lines || group.segmentCount != main.segmentCount
        else { return false }
        let shortGroup = group.segmentCount <= 2
            || (main.totalDuration > 0 && group.totalDuration > 0
                && group.totalDuration < main.totalDuration * 0.18)
        let differentHost = !main.host.isEmpty && !group.host.isEmpty
            && main.host != group.host
        let differentPath = !main.pathPrefix.isEmpty && !group.pathPrefix.isEmpty
            && main.pathPrefix != group.pathPrefix
        let hasAdFeature = group.adLikeCount > 0 || hasAdDomain(group.host)
            || isAdSegmentURI(group.pathPrefix)
        let adLike = hasAdFeature || differentHost
            || (group.segmentCount <= 2 && differentPath)
        return shortGroup && adLike
    }

    private func cleanDecimalPrecisionGroups(_ content: String) -> String {
        let groups = buildGroups(content.components(separatedBy: "\n"), engine: self)
        guard groups.count >= 2 else { return content }
        var precisionCounts: [Int: Int] = [:]
        var total = 0
        for group in groups {
            for raw in group.lines {
                guard let precision = decimalPrecision(raw) else { continue }
                total += 1
                precisionCounts[precision, default: 0] += 1
            }
        }
        guard total >= 8, precisionCounts.count >= 2,
              let major = precisionCounts.max(by: { $0.value < $1.value }),
              Double(major.value) / Double(total) >= 0.7 else { return content }
        var removable = 0
        var remove = [Bool](repeating: false, count: groups.count)
        for (index, group) in groups.enumerated() {
            guard index != groups.count - 1, group.segmentCount > 0,
                  group.segmentCount <= 12 else { continue }
            let precisions = group.lines.compactMap { decimalPrecision($0) }
            if !precisions.isEmpty, precisions.allSatisfy({ $0 != major.key }) {
                remove[index] = true
                removable += group.segmentCount
            }
        }
        guard removable > 0, removable <= adSegmentLimit(content),
              Double(removable) <= Double(total) * 0.3 else { return content }
        var out: [String] = []
        for (index, group) in groups.enumerated() {
            if remove[index] {
                removedCount += group.segmentCount
            } else {
                out.append(contentsOf: group.lines)
            }
        }
        return normalize(out.joined(separator: "\n"))
    }

    private func decimalPrecision(_ raw: String) -> Int? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix(Self.extinf + ":") else { return nil }
        let value = line.dropFirst(Self.extinf.count + 1)
            .split(separator: ",", maxSplits: 1).first ?? ""
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard Double(trimmed) != nil else { return nil }
        guard let dot = trimmed.firstIndex(of: ".") else { return 0 }
        return trimmed.distance(from: trimmed.index(after: dot), to: trimmed.endIndex)
    }

    private func cleanFrameRateGroups(_ content: String) -> String {
        let groups = buildGroups(content.components(separatedBy: "\n"), engine: self)
        guard groups.count >= 2 else { return content }
        var counts: [Int: Int] = [:]
        for group in groups {
            for raw in group.lines {
                guard let duration = extinfDuration(
                    raw.trimmingCharacters(in: .whitespaces)) else { continue }
                let rate = exclusiveFrameRate(duration)
                if rate != 0 { counts[rate, default: 0] += 1 }
            }
        }
        guard let master = counts.max(by: { $0.value < $1.value }),
              master.value >= 2,
              counts.values.filter({ $0 == master.value }).count == 1
        else { return content }
        var removable = 0
        var remove = [Bool](repeating: false, count: groups.count)
        for (index, group) in groups.enumerated() {
            guard index != groups.count - 1, group.segmentCount > 0,
                  group.segmentCount <= 12 else { continue }
            var matched = 0
            var mismatched = 0
            for raw in group.lines {
                guard let duration = extinfDuration(
                    raw.trimmingCharacters(in: .whitespaces)) else { continue }
                let rate = exclusiveFrameRate(duration)
                if rate == master.key { matched += 1 }
                else if rate != 0 { mismatched += 1 }
            }
            if mismatched > 0, mismatched >= matched {
                remove[index] = true
                removable += group.segmentCount
            }
        }
        guard removable > 0, removable <= adSegmentLimit(content) else { return content }
        var out: [String] = []
        for (index, group) in groups.enumerated() {
            if remove[index] {
                removedCount += group.segmentCount
            } else {
                out.append(contentsOf: group.lines)
            }
        }
        return normalize(out.joined(separator: "\n"))
    }

    private func exclusiveFrameRate(_ duration: Double) -> Int {
        let aligned = [30, 25, 24].filter { isFrameAligned(duration, rate: $0) }
        return aligned.count == 1 ? aligned[0] : 0
    }

    private func isFrameAligned(_ duration: Double, rate: Int) -> Bool {
        // 分片时长小数部分与帧率网格对齐（容差 1e-4，对齐安卓
        // BigDecimal 特征集的判定效果）。
        for fps in [Double(rate), Double(rate) / 1.001] {
            let frames = duration * fps
            if abs(frames - frames.rounded()) < 0.01, frames >= 1 {
                return true
            }
        }
        return false
    }

    private func adSegmentLimit(_ content: String) -> Int {
        let totalMinutes = extinfDurations(content).reduce(0, +) / 60
        if totalMinutes <= 30 { return 18 }
        if totalMinutes <= 60 { return 24 }
        if totalMinutes <= 90 { return 30 }
        return 36
    }

    // MARK: 地址补全与校验

    private func resolveContent(_ content: String) -> String {
        content.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { raw in
                let item = raw.trimmingCharacters(in: .whitespaces)
                if item.isEmpty { return raw }
                if hasURIAttribute(item) { return resolveURILine(raw) }
                if !item.hasPrefix("#") {
                    return absoluteURL(item)
                }
                return raw
            }
            .joined(separator: "\n")
    }

    private func absoluteURL(_ line: String) -> String {
        let item = line.trimmingCharacters(in: .whitespaces)
        if item.isEmpty { return item }
        let lower = item.lowercased()
        // 非 http scheme（data: 内嵌 key 等）原样保留。
        if lower.hasPrefix("data:") || lower.hasPrefix("blob:")
            || lower.hasPrefix("file:") {
            return item
        }
        guard let absolute = URL(string: item, relativeTo: baseURL)?
                .absoluteURL.absoluteString,
              PrebufferCacheService.validatedHTTPURL(absolute) != nil
        else { return item }
        return absolute
    }

    private func hasURIAttribute(_ line: String) -> Bool {
        line.hasPrefix("#EXT-X-KEY") || line.hasPrefix("#EXT-X-MAP")
    }

    private func resolveURILine(_ line: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "URI=\"(.+?)\""),
              let match = regex.firstMatch(
                in: line, range: NSRange(location: 0, length: (line as NSString).length)),
              match.numberOfRanges > 1 else { return line }
        let value = (line as NSString).substring(with: match.range(at: 1))
        return line.replacingOccurrences(of: value, with: absoluteURL(value))
    }

    private func normalize(_ content: String) -> String {
        var out: [String] = []
        var seenMedia = false
        var pendingDiscontinuity: String?
        for raw in content.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n") {
            let item = raw.trimmingCharacters(in: .whitespaces)
            if item.hasPrefix(Self.discontinuity),
               !item.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                if seenMedia, pendingDiscontinuity == nil {
                    pendingDiscontinuity = raw
                }
                continue
            }
            if let pending = pendingDiscontinuity {
                if item.isEmpty { continue }
                if !item.hasPrefix(Self.endList) { out.append(pending) }
                pendingDiscontinuity = nil
            }
            if item.isEmpty, out.isEmpty { continue }
            out.append(raw)
            if isMediaLine(item) { seenMedia = true }
        }
        return out.joined(separator: "\n") + "\n"
    }

    private func isPlayable(_ content: String) -> Bool {
        guard content.hasPrefix("#EXTM3U") else { return false }
        var mediaCount = 0
        var pendingExtinf = false
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix(Self.extinf) {
                if pendingExtinf { return false }
                pendingExtinf = true
            } else if isMediaLine(line) {
                mediaCount += 1
                pendingExtinf = false
            } else if line.hasPrefix(Self.endList), pendingExtinf {
                return false
            }
        }
        return mediaCount > 0 && !pendingExtinf
    }

    private func keepEndList(original: String, result: String) -> String {
        guard hasEndList(original), !hasEndList(result) else { return result }
        return result + (result.hasSuffix("\n") ? "" : "\n") + Self.endList + "\n"
    }

    private func hasEndList(_ content: String) -> Bool {
        content.components(separatedBy: .newlines).contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix(Self.endList)
        }
    }

    private func mediaLines(_ content: String) -> [String] {
        content.components(separatedBy: .newlines).filter { isMediaLine($0) }
    }

    private func isMediaLine(_ raw: String) -> Bool {
        let line = raw.trimmingCharacters(in: .whitespaces)
        return !line.isEmpty && !line.hasPrefix("#")
    }

    private func extinfDuration(_ line: String) -> Double? {
        guard line.hasPrefix(Self.extinf + ":") else { return nil }
        let value = line.dropFirst(Self.extinf.count + 1)
            .split(separator: ",", maxSplits: 1).first ?? ""
        return Double(value.trimmingCharacters(in: .whitespaces))
    }

    private func extinfDurations(_ content: String) -> [Double] {
        content.components(separatedBy: .newlines).compactMap {
            extinfDuration($0.trimmingCharacters(in: .whitespaces))
        }
    }

    private func hostOf(_ url: String) -> String {
        guard url.hasPrefix("http://") || url.hasPrefix("https://"),
              let schemeEnd = url.range(of: "://") else { return "" }
        let rest = url[schemeEnd.upperBound...]
        return String(rest.split(separator: "/", maxSplits: 1).first ?? "")
    }

    private func pathPrefixOf(_ url: String) -> String {
        var clean = url
        if let query = clean.firstIndex(of: "?") {
            clean = String(clean[..<query])
        }
        guard let slash = clean.lastIndex(of: "/"), slash > clean.startIndex else {
            return ""
        }
        return String(clean[...slash])
    }
}
