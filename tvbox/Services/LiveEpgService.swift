import Compression
import Foundation

/// 直播 EPG 服务（学 UZN）：源自带地址优先、全局设置兜底。
///
/// 地址来源优先序：`lives[].epg` → m3u 头 `tvg-url`/`x-tvg-url`/
/// `url-tvg`（ApiConfig.liveEpgAddresses）→ 设置里手填的全局兜底
/// （HawkConfig.LIVE_EPG_GLOBAL_URL）。逐个尝试，任一出结果即停。
/// 模板口径对齐 Android：含 `{name}`/`{date}` 时替换；`.xml`/
/// `.xml.gz` 地址整表下载按 XMLTV 解析（gzip 自动解压）；其余地址
/// 拼 `?ch=name&date=yyyy-MM-dd`。频道匹配多关键字回退：
/// tvg-id → tvg-name → 频道名首段 → 完整频道名，并认 XMLTV
/// `<channel>` 的 display-name 推断。整表与单频道结果都落磁盘
/// 缓存（Caches/LiveEpg），刷新失败降级用旧缓存（48 小时内），
/// 不再一失败就空白。不内置第三方默认源。
@MainActor
final class LiveEpgService {
    static let shared = LiveEpgService()

    /// 内存缓存键：频道名_日期，避免切台回切重复请求。只存非空，
    /// 空结果不缓存，免得一次失败锁死全天。
    private var cache: [String: [Epginfo]] = [:]
    /// 空结果内存缓存时刻：30 分钟内不重复整表解析，过期可重试。
    private var missCache: [String: Date] = [:]
    /// 整表 XML 内存缓存：地址_日期 → 原文，同一天切台不重复下载整表。
    private var guideCache: [String: String] = [:]

    private init() {}

    // MARK: - 地址拼装

    /// 拼 EPG 请求地址；模板为空返回 nil。
    static func buildUrl(template: String, channelName: String, date: Date = Date()) -> String? {
        let address = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.count >= 5 else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let dateText = formatter.string(from: date)
        let encodedName = channelName.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        ) ?? channelName
        if address.contains("{name}") || address.contains("{date}") {
            return address
                .replacingOccurrences(of: "{name}", with: encodedName)
                .replacingOccurrences(of: "{date}", with: dateText)
        }
        if isGuideAddress(address) { return address }
        let separator = address.contains("?") ? "&" : "?"
        return "\(address)\(separator)ch=\(encodedName)&date=\(dateText)"
    }

    /// 整表 XMLTV 地址（.xml / .xml.gz / .gz 结尾，不带频道参数）。
    static func isGuideAddress(_ address: String) -> Bool {
        let path = address.components(separatedBy: "?").first?.lowercased() ?? ""
        return path.hasSuffix(".xml") || path.hasSuffix(".xml.gz") || path.hasSuffix(".gz")
    }

    /// EPG 查询名候选：tvg-id → tvg-name → 频道名首段 → 完整频道名（去重保序）。
    static func queryNames(for channel: LiveChannelItem) -> [String] {
        var names: [String] = []
        func add(_ raw: String) {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        add(channel.tvgId)
        add(channel.tvgName)
        add(channel.channelName.components(separatedBy: " ").first ?? "")
        add(channel.channelName)
        return names
    }

    /// 匹配归一：小写、去空白与 -_. 分隔、去高清/HD/4K 后缀，
    /// 让 cctv1 / CCTV-1 / CCTV1高清 能互认。
    nonisolated static func normalizedKey(_ raw: String) -> String {
        var key = raw.lowercased()
            .filter { !$0.isWhitespace && $0 != "-" && $0 != "_" && $0 != "." }
        for suffix in ["高清", "hd", "4k", "uhd"] where key.hasSuffix(suffix) && key.count > suffix.count {
            key = String(key.dropLast(suffix.count))
            break
        }
        return key
    }

    // MARK: - 拉取

    /// 兼容旧调用：单模板。
    func fetchEpg(template: String, channel: LiveChannelItem) async -> [Epginfo] {
        await fetchEpg(templates: template.isEmpty ? [] : [template], channel: channel)
    }

    /// 逐个地址尝试（源自带优先，全局兜底追加最后），任一非空即返回；
    /// 全失败时降级返回磁盘旧缓存（48 小时内），再无才空数组。
    func fetchEpg(templates: [String], channel: LiveChannelItem) async -> [Epginfo] {
        let dayKey = Self.dayText(Date())
        let cacheKey = "\(channel.channelName)_\(dayKey)"
        if let cached = cache[cacheKey], !cached.isEmpty { return cached }
        if let missedAt = missCache[cacheKey], Date().timeIntervalSince(missedAt) < 1800 {
            return Self.readDiskList(channelName: channel.channelName) ?? []
        }

        var addresses = templates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 5 }
        let global = (UserDefaults.standard.string(forKey: HawkConfig.LIVE_EPG_GLOBAL_URL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if global.count >= 5, !addresses.contains(global) { addresses.append(global) }
        guard !addresses.isEmpty else { return [] }

        for address in addresses {
            let list = Self.isGuideAddress(address) && !address.contains("{name}")
                ? await fetchGuide(address: address, channel: channel)
                : await fetchPerChannel(template: address, channel: channel)
            if !list.isEmpty {
                cache[cacheKey] = list
                missCache[cacheKey] = nil
                return list
            }
        }
        // 刷新全失败：降级旧缓存，不空白。
        missCache[cacheKey] = Date()
        if let stale = Self.readDiskList(channelName: channel.channelName) {
            return stale
        }
        return []
    }

    /// 整表 XMLTV：内存 → 磁盘（当日）→ 下载（gzip 自动解）→ 失败降级磁盘旧表。
    private func fetchGuide(address: String, channel: LiveChannelItem) async -> [Epginfo] {
        let dayKey = Self.dayText(Date())
        let memoryKey = "\(address)_\(dayKey)"
        if let body = guideCache[memoryKey] {
            return Self.parseXml(body: body, channel: channel)
        }
        if let disk = Self.readDiskGuide(address: address), disk.day == dayKey,
           disk.body.contains("<programme") {
            guideCache[memoryKey] = disk.body
            let list = Self.parseXml(body: disk.body, channel: channel)
            if !list.isEmpty { return list }
            // 当日整表里没这个频道：继续走网络也不变，直接返回空让下一地址试。
            return []
        }
        do {
            let data = try await NetworkManager.shared.getData(from: address, maxRetries: 0)
            guard let body = Self.decodeGuideData(data) else { return [] }
            guideCache[memoryKey] = body
            Self.writeDiskGuide(address: address, body: body)
            return Self.parseXml(body: body, channel: channel)
        } catch {
            // 刷新失败降级：48 小时内旧整表照用。
            if let disk = Self.readDiskGuide(address: address),
               Date().timeIntervalSince(disk.fetchedAt) < 48 * 3600 {
                return Self.parseXml(body: disk.body, channel: channel)
            }
            return []
        }
    }

    /// 单频道模板：按查询名候选逐个试，结果落磁盘供降级。
    private func fetchPerChannel(template: String, channel: LiveChannelItem) async -> [Epginfo] {
        for name in Self.queryNames(for: channel) {
            guard let url = Self.buildUrl(template: template, channelName: name) else { continue }
            do {
                let data = try await NetworkManager.shared.getData(from: url, maxRetries: 0)
                guard let body = Self.decodeGuideData(data) else { continue }
                let list = Self.parse(body: body, channel: channel)
                if !list.isEmpty {
                    Self.writeDiskList(channelName: channel.channelName, list: list)
                    return list
                }
            } catch {
                continue
            }
        }
        return []
    }

    // MARK: - 解码（含 gzip）

    /// 响应字节 → 文本：gzip 魔数自动解压，UTF-8 优先、GB18030 兜底。
    static func decodeGuideData(_ data: Data) -> String? {
        var raw = data
        if raw.count >= 2, raw[0] == 0x1f, raw[1] == 0x8b {
            guard let inflated = gunzip(raw) else { return nil }
            raw = inflated
        }
        if let text = String(data: raw, encoding: .utf8) { return text }
        let gb = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        return String(data: raw, encoding: String.Encoding(rawValue: gb))
    }

    /// gzip 解压：剥 10 字节头（处理 FEXTRA/FNAME/FCOMMENT/FHCRC）
    /// 与 8 字节尾，中间 deflate 流走 Compression 框架。
    static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var offset = 10
        if flags & 0x04 != 0 { // FEXTRA
            guard offset + 2 <= bytes.count else { return nil }
            offset += 2 + Int(bytes[offset]) + (Int(bytes[offset + 1]) << 8)
        }
        if flags & 0x08 != 0 { // FNAME
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 { // FCOMMENT
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 { offset += 2 } // FHCRC
        guard offset < bytes.count - 8 else { return nil }
        let deflate = Array(bytes[offset..<(bytes.count - 8)])
        // ISIZE 尾字段是解压后大小（模 2^32），作初始容量参考。
        let isize = Int(bytes[bytes.count - 4])
            | (Int(bytes[bytes.count - 3]) << 8)
            | (Int(bytes[bytes.count - 2]) << 16)
            | (Int(bytes[bytes.count - 1]) << 24)
        var capacity = max(isize, deflate.count * 4, 64 * 1024)
        for _ in 0..<6 {
            var output = [UInt8](repeating: 0, count: capacity)
            let written = deflate.withUnsafeBufferPointer { src in
                output.withUnsafeMutableBufferPointer { dst in
                    compression_decode_buffer(
                        dst.baseAddress!, capacity,
                        src.baseAddress!, deflate.count,
                        nil, COMPRESSION_ZLIB
                    )
                }
            }
            if written > 0, written < capacity {
                return Data(output[..<written])
            }
            if written == 0 { return nil }
            capacity *= 2 // 写满可能截断，扩容重试
        }
        return nil
    }

    // MARK: - 磁盘缓存（Caches/LiveEpg，刷新失败降级用）

    private struct DiskGuide {
        let body: String
        let day: String
        let fetchedAt: Date
    }

    private struct DiskList: Codable {
        let list: [Epginfo]
        let fetchedAt: Date
    }

    private static func cacheDirectory() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = caches.appendingPathComponent("LiveEpg", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 文件名用 FNV-1a 哈希，避免地址里的斜杠与超长名。
    private static func cacheFileName(_ key: String, ext: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx.%@", hash, ext)
    }

    private static func writeDiskGuide(address: String, body: String) {
        guard let dir = cacheDirectory() else { return }
        let file = dir.appendingPathComponent(cacheFileName(address, ext: "xml"))
        try? Data(body.utf8).write(to: file, options: .atomic)
    }

    private static func readDiskGuide(address: String) -> DiskGuide? {
        guard let dir = cacheDirectory() else { return nil }
        let file = dir.appendingPathComponent(cacheFileName(address, ext: "xml"))
        guard let data = try? Data(contentsOf: file),
              let body = String(data: data, encoding: .utf8),
              let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attrs[.modificationDate] as? Date
        else { return nil }
        return DiskGuide(body: body, day: dayText(modified), fetchedAt: modified)
    }

    private static func writeDiskList(channelName: String, list: [Epginfo]) {
        guard let dir = cacheDirectory(),
              let data = try? JSONEncoder().encode(DiskList(list: list, fetchedAt: Date()))
        else { return }
        let file = dir.appendingPathComponent(cacheFileName("list_\(channelName)", ext: "json"))
        try? data.write(to: file, options: .atomic)
    }

    private static func readDiskList(channelName: String) -> [Epginfo]? {
        guard let dir = cacheDirectory() else { return nil }
        let file = dir.appendingPathComponent(cacheFileName("list_\(channelName)", ext: "json"))
        guard let data = try? Data(contentsOf: file),
              let disk = try? JSONDecoder().decode(DiskList.self, from: data),
              Date().timeIntervalSince(disk.fetchedAt) < 48 * 3600,
              !disk.list.isEmpty
        else { return nil }
        return disk.list
    }

    private static func dayText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }

    // MARK: - 解析

    /// 解析 EPG 响应：JSON（epg_data/data/list）或 XMLTV。
    static func parse(body: String, channel: LiveChannelItem) -> [Epginfo] {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<?xml") || trimmed.hasPrefix("<tv") || trimmed.contains("<programme") {
            return parseXml(body: body, channel: channel)
        }
        return parseJson(body: body)
    }

    static func parse(body: String, channelName: String) -> [Epginfo] {
        parse(body: body, channel: LiveChannelItem(channelName: channelName))
    }

    static func parseJson(body: String) -> [Epginfo] {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        let array = findArray(in: object) ?? []
        var result: [Epginfo] = []
        for case let item as [String: Any] in array {
            let title = ((item["title"] as? String) ?? (item["name"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let start = timeText(item["start"] ?? item["start_time"] ?? item["starttime"])
            let end = timeText(item["end"] ?? item["end_time"] ?? item["endtime"])
            guard !title.isEmpty, !start.isEmpty, !end.isEmpty else { continue }
            var info = Epginfo()
            info.title = title
            info.startTime = start
            info.endTime = end
            info.index = result.count
            result.append(info)
        }
        return result
    }

    private static func findArray(in object: [String: Any]) -> [Any]? {
        for key in ["epg_data", "data", "list"] {
            if let array = object[key] as? [Any] { return array }
        }
        if let nested = object["data"] as? [String: Any] {
            for key in ["epg_data", "list"] {
                if let array = nested[key] as? [Any] { return array }
            }
        }
        return nil
    }

    /// 时间字段归一为 HH:mm：兼容 "HH:mm"、"yyyy-MM-dd HH:mm:ss"、时间戳。
    static func timeText(_ raw: Any?) -> String {
        if let number = raw as? NSNumber {
            let seconds = number.doubleValue > 10_000_000_000
                ? number.doubleValue / 1000 : number.doubleValue
            guard seconds > 0 else { return "" }
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            return formatter.string(from: Date(timeIntervalSince1970: seconds))
        }
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty
        else { return "" }
        if let range = text.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression) {
            let parts = text[range].components(separatedBy: ":")
            if parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]) {
                return String(format: "%02d:%02d", hour, minute)
            }
        }
        return ""
    }

    static func parseXml(body: String, channel: LiveChannelItem) -> [Epginfo] {
        let keys = Set(queryNames(for: channel).map(normalizedKey).filter { !$0.isEmpty })
        let parser = LiveEpgXmlParser(matchKeys: keys)
        let xmlParser = XMLParser(data: Data(body.utf8))
        xmlParser.delegate = parser
        _ = xmlParser.parse()
        return parser.matchedProgrammes()
    }

    static func parseXml(body: String, channelName: String) -> [Epginfo] {
        parseXml(body: body, channel: LiveChannelItem(channelName: channelName))
    }
}

/// XMLTV 解析：先收集当日全部 programme 与 `<channel>` 的
/// display-name，结束后再多关键字匹配（programme 的 channel
/// 属性、或该 channel 的任一 display-name，归一后命中任一
/// 查询名即收；channel 属性为空的旧口径照收）。
private final class LiveEpgXmlParser: NSObject, XMLParserDelegate {
    private let matchKeys: Set<String>
    private var displayNames: [String: [String]] = [:]
    private var programmes: [(channel: String, info: Epginfo)] = []
    private var current: Epginfo?
    private var currentChannel = ""
    private var channelId: String?
    private var textBuffer = ""
    private var capture: Capture?

    private enum Capture { case title, displayName }

    init(matchKeys: Set<String>) {
        self.matchKeys = matchKeys
    }

    func matchedProgrammes() -> [Epginfo] {
        var result: [Epginfo] = []
        for programme in programmes {
            let channelKey = LiveEpgService.normalizedKey(programme.channel)
            let names = displayNames[programme.channel] ?? []
            let matched = programme.channel.isEmpty
                || matchKeys.contains(channelKey)
                || names.contains { matchKeys.contains(LiveEpgService.normalizedKey($0)) }
            guard matched else { continue }
            var info = programme.info
            info.index = result.count
            result.append(info)
        }
        return result
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        switch elementName {
        case "programme":
            currentChannel = attributeDict["channel"] ?? ""
            var info = Epginfo()
            info.startTime = Self.xmlTime(attributeDict["start"] ?? "")
            info.endTime = Self.xmlTime(attributeDict["stop"] ?? "")
            current = info
        case "channel":
            channelId = attributeDict["id"]
        case "title" where current != nil:
            capture = .title
            textBuffer = ""
        case "display-name" where channelId != nil:
            capture = .displayName
            textBuffer = ""
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capture != nil { textBuffer += string }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        switch elementName {
        case "title" where capture == .title:
            current?.title = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            capture = nil
        case "display-name" where capture == .displayName:
            if let channelId {
                let name = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { displayNames[channelId, default: []].append(name) }
            }
            capture = nil
        case "channel":
            channelId = nil
        case "programme":
            if let info = current,
               !info.title.isEmpty, !info.startTime.isEmpty, !info.endTime.isEmpty {
                programmes.append((currentChannel, info))
            }
            current = nil
        default:
            break
        }
    }

    /// XMLTV 时间 "yyyyMMddHHmmss +0800" → "HH:mm"（仅当日）。
    static func xmlTime(_ raw: String) -> String {
        let digits = raw.filter { $0.isNumber }
        guard digits.count >= 12 else { return "" }
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyyMMdd"
        guard String(digits.prefix(8)) == dayFormatter.string(from: Date()) else { return "" }
        let start = digits.index(digits.startIndex, offsetBy: 8)
        let hour = digits[start..<digits.index(start, offsetBy: 2)]
        let minuteStart = digits.index(start, offsetBy: 2)
        let minute = digits[minuteStart..<digits.index(minuteStart, offsetBy: 2)]
        return "\(hour):\(minute)"
    }
}
