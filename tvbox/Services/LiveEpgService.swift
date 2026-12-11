import Foundation

/// 直播 EPG 服务：按直播源声明的 `lives[].epg` 模板请求节目单。
///
/// 模板口径对齐 Android：含 `{name}`/`{date}` 时替换（name 做 URL 编码，
/// date 为 yyyy-MM-dd）；`.xml` 地址原样请求并按 XMLTV 解析；
/// 其余地址拼 `?ch=name&date=yyyy-MM-dd`。无 EPG 字段时不请求，
/// UI 显示「暂无节目单」诚实空态，不内置第三方默认源。
@MainActor
final class LiveEpgService {
    static let shared = LiveEpgService()

    /// 缓存键：频道名_日期，避免切台回切重复请求。
    private var cache: [String: [Epginfo]] = [:]

    private init() {}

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
        let path = address.components(separatedBy: "?").first?.lowercased() ?? ""
        if path.hasSuffix(".xml") { return address }
        let separator = address.contains("?") ? "&" : "?"
        return "\(address)\(separator)ch=\(encodedName)&date=\(dateText)"
    }

    /// EPG 查询名候选：tvg-id 优先，其次频道名首段、完整频道名（去重保序）。
    static func queryNames(for channel: LiveChannelItem) -> [String] {
        var names: [String] = []
        func add(_ raw: String) {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        add(channel.tvgId)
        add(channel.channelName.components(separatedBy: " ").first ?? "")
        add(channel.channelName)
        return names
    }

    /// 拉取频道当日节目单；无模板/请求失败/解析为空均返回空数组。
    func fetchEpg(template: String, channel: LiveChannelItem) async -> [Epginfo] {
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let cacheKey = "\(channel.channelName)_\(dayFormatter.string(from: Date()))"
        if let cached = cache[cacheKey] { return cached }
        guard !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        for name in Self.queryNames(for: channel) {
            guard let url = Self.buildUrl(template: template, channelName: name) else { return [] }
            do {
                let body = try await NetworkManager.shared.getString(from: url, maxRetries: 0)
                let list = Self.parse(body: body, channelName: channel.channelName)
                if !list.isEmpty {
                    cache[cacheKey] = list
                    return list
                }
            } catch {
                continue
            }
        }
        cache[cacheKey] = []
        return []
    }

    /// 解析 EPG 响应：JSON（epg_data/data/list）或 XMLTV。
    static func parse(body: String, channelName: String) -> [Epginfo] {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<?xml") || trimmed.hasPrefix("<tv") || trimmed.contains("<programme") {
            return parseXml(body: body, channelName: channelName)
        }
        return parseJson(body: body)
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

    static func parseXml(body: String, channelName: String) -> [Epginfo] {
        let parser = LiveEpgXmlParser(channelName: channelName)
        let xmlParser = XMLParser(data: Data(body.utf8))
        xmlParser.delegate = parser
        _ = xmlParser.parse()
        return parser.result
    }
}

/// XMLTV 解析：只收当日、频道匹配（channel 属性含频道名或为空）的 programme。
private final class LiveEpgXmlParser: NSObject, XMLParserDelegate {
    private let channelName: String
    private(set) var result: [Epginfo] = []
    private var current: Epginfo?
    private var currentChannel = ""
    private var textBuffer = ""
    private var inTitle = false

    init(channelName: String) {
        self.channelName = channelName
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "programme" {
            currentChannel = attributeDict["channel"] ?? ""
            var info = Epginfo()
            info.startTime = Self.xmlTime(attributeDict["start"] ?? "")
            info.endTime = Self.xmlTime(attributeDict["stop"] ?? "")
            current = info
        } else if elementName == "title", current != nil {
            inTitle = true
            textBuffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inTitle { textBuffer += string }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "title", inTitle {
            current?.title = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            inTitle = false
        } else if elementName == "programme", var info = current {
            let channelMatches = currentChannel.isEmpty
                || currentChannel.localizedCaseInsensitiveContains(channelName)
                || channelName.localizedCaseInsensitiveContains(currentChannel)
            if channelMatches, !info.title.isEmpty, !info.startTime.isEmpty, !info.endTime.isEmpty {
                info.index = result.count
                result.append(info)
            }
            current = nil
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
