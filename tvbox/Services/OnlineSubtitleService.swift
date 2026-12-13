import Foundation

/// 在线字幕候选（借鉴 Arcane 形态：迅雷 + assrt 双源搜索、
/// 下载未压缩文本字幕后加载；实现为自有代码，未复制专有代码）。
struct OnlineSubtitleCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let language: String
    let source: String
    /// 直接下载地址（迅雷）；assrt 需再查 detail 取 filelist。
    let downloadURL: URL?
    /// assrt 字幕 id（detail 查询用）。
    let assrtID: Int?
}

enum OnlineSubtitleService {
    static let supportedExtensions: Set<String> = ["srt", "ass", "ssa", "vtt"]
    static let maxBytes = 10 * 1024 * 1024

    struct ServiceError: Error {
        let message: String
    }

    /// 双源并行搜索：迅雷 oracle（免 token）+ assrt（用户填
    /// token 才查）；任一源失败不挡另一源，合并去重。
    static func search(query: String, assrtToken: String)
        async -> [OnlineSubtitleCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        async let xunlei = searchXunlei(query: trimmed)
        async let assrt = searchAssrt(query: trimmed, token: assrtToken)
        let merged = await xunlei + assrt
        var seen: Set<String> = []
        return merged.filter { seen.insert($0.id).inserted }
    }

    private static func searchXunlei(query: String)
        async -> [OnlineSubtitleCandidate] {
        var components = URLComponents(
            string: "https://api-shoulei-ssl.xunlei.com/oracle/subtitle")
        components?.queryItems = [URLQueryItem(name: "name", value: query)]
        guard let url = components?.url,
              let json = try? await requestJSON(url) else { return [] }
        var out: [OnlineSubtitleCandidate] = []
        collectCandidates(json, source: "迅雷", into: &out)
        return out
    }

    private static func searchAssrt(query: String, token: String)
        async -> [OnlineSubtitleCandidate] {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return [] }
        var components = URLComponents(
            string: "https://api.assrt.net/v1/sub/search")
        components?.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "cnt", value: "15"),
        ]
        guard let url = components?.url,
              let json = try? await requestJSON(url) as? [String: Any],
              let sub = json["sub"] as? [String: Any],
              let subs = sub["subs"] as? [[String: Any]] else { return [] }
        return subs.compactMap { row in
            guard let id = (row["id"] as? NSNumber)?.intValue else { return nil }
            let title = (row["native_name"] as? String)
                ?? (row["videoname"] as? String) ?? "assrt 字幕 \(id)"
            let lang = ((row["lang"] as? [String: Any])?["desc"] as? String) ?? ""
            return OnlineSubtitleCandidate(
                id: "assrt-\(id)", title: title, language: lang,
                source: "assrt", downloadURL: nil, assrtID: id)
        }
    }

    /// 递归收集带 url 的候选行（迅雷响应形态容错）。
    private static func collectCandidates(
        _ value: Any, source: String,
        into out: inout [OnlineSubtitleCandidate]
    ) {
        if let dict = value as? [String: Any] {
            if let urlText = (dict["url"] as? String)
                ?? (dict["download_url"] as? String),
               let url = URL(string: urlText),
               ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                let title = (dict["name"] as? String)
                    ?? (dict["title"] as? String)
                    ?? url.lastPathComponent
                let lang = (dict["lang"] as? String)
                    ?? (dict["language"] as? String) ?? ""
                out.append(OnlineSubtitleCandidate(
                    id: "\(source)-\(urlText)", title: title,
                    language: lang, source: source,
                    downloadURL: url, assrtID: nil))
            }
            for child in dict.values {
                collectCandidates(child, source: source, into: &out)
            }
        } else if let array = value as? [Any] {
            for child in array {
                collectCandidates(child, source: source, into: &out)
            }
        }
    }

    /// 下载候选到本地字幕目录并校验（扩展名/大小/文本可解析），
    /// 返回本地文件 URL 供 AE 外挂字幕加载。
    static func download(_ candidate: OnlineSubtitleCandidate,
                         assrtToken: String) async throws -> URL {
        let remote: URL
        if let direct = candidate.downloadURL {
            remote = direct
        } else if let assrtID = candidate.assrtID {
            remote = try await assrtDownloadURL(id: assrtID, token: assrtToken)
        } else {
            throw ServiceError(message: "字幕下载地址无效")
        }
        var request = URLRequest(url: remote, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw ServiceError(message: "字幕下载失败 HTTP \(http.statusCode)")
        }
        guard data.count <= maxBytes else {
            throw ServiceError(message: "字幕文件过大")
        }
        var ext = remote.pathExtension.lowercased()
        if !supportedExtensions.contains(ext) {
            ext = sniffExtension(data) ?? ext
        }
        guard supportedExtensions.contains(ext) else {
            throw ServiceError(
                message: "请下载未压缩的 SRT/ASS/SSA/VTT 字幕")
        }
        guard ExternalSubtitleParser.parse(data: data).isEmpty == false else {
            throw ServiceError(message: "下载内容不是受支持的文本字幕")
        }
        let directory = try subtitleDirectory()
        let safeTitle = candidate.title
            .components(separatedBy: CharacterSet(
                charactersIn: "/\\:?%*|\"<>")).joined(separator: "_")
        let file = directory.appendingPathComponent(
            "\(String(safeTitle.prefix(60))).\(ext)")
        try data.write(to: file, options: .atomic)
        return file
    }

    private static func assrtDownloadURL(id: Int, token: String)
        async throws -> URL {
        var components = URLComponents(
            string: "https://api.assrt.net/v1/sub/detail")
        components?.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "id", value: "\(id)"),
        ]
        guard let url = components?.url,
              let json = try await requestJSON(url) as? [String: Any],
              let sub = json["sub"] as? [String: Any],
              let subs = sub["subs"] as? [[String: Any]] else {
            throw ServiceError(message: "获取字幕下载地址失败")
        }
        for row in subs {
            for file in (row["filelist"] as? [[String: Any]]) ?? [] {
                if let text = file["url"] as? String,
                   let found = URL(string: text),
                   supportedExtensions.contains(
                       found.pathExtension.lowercased()) {
                    return found
                }
            }
            if let text = row["url"] as? String,
               let found = URL(string: text) {
                return found
            }
        }
        throw ServiceError(message: "获取字幕下载地址失败")
    }

    static func subtitleDirectory() throws -> URL {
        let base = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("Subtitles",
                                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func sniffExtension(_ data: Data) -> String? {
        guard let text = String(data: data.prefix(4096), encoding: .utf8)
        else { return nil }
        if text.contains("[Script Info]") || text.contains("Dialogue:") {
            return "ass"
        }
        if text.hasPrefix("WEBVTT") { return "vtt" }
        if text.contains("-->") { return "srt" }
        return nil
    }

    private static func requestJSON(_ url: URL) async throws -> Any {
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw ServiceError(message: "字幕服务请求失败 HTTP \(http.statusCode)")
        }
        return try JSONSerialization.jsonObject(with: data)
    }
}

/// 外挂文本字幕解析（SRT/VTT/ASS 基础形态）：第二字幕自绘与
/// 下载校验共用；ASS 样式标签剥离，定位/特效不还原（AE 主
/// 字幕轨负责完整 ASS 渲染）。
enum ExternalSubtitleParser {
    struct Cue: Equatable, Sendable {
        let start: Double
        let end: Double
        let text: String
    }

    static func parse(data: Data) -> [Cue] {
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? ""
        return parse(text: text)
    }

    static func parse(text: String) -> [Cue] {
        if text.contains("Dialogue:") { return parseASS(text) }
        return parseSRTVTT(text)
    }

    static func activeText(in cues: [Cue], at time: Double,
                           delay: Double = 0) -> String? {
        let target = time - delay
        return cues.first { target >= $0.start && target <= $0.end }?.text
    }

    private static func parseSRTVTT(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n").map(String.init)
            guard let timingIndex = lines.firstIndex(
                where: { $0.contains("-->") }) else { continue }
            let parts = lines[timingIndex]
                .components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = timestamp(parts[0]),
                  let end = timestamp(parts[1]) else { continue }
            let body = lines.dropFirst(timingIndex + 1)
                .joined(separator: "\n")
            let clean = stripTags(body)
            if !clean.isEmpty {
                cues.append(Cue(start: start, end: end, text: clean))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseASS(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        for line in text.split(separator: "\n") {
            guard line.hasPrefix("Dialogue:") else { continue }
            let fields = line.dropFirst("Dialogue:".count)
                .split(separator: ",", maxSplits: 9).map(String.init)
            guard fields.count == 10,
                  let start = timestamp(fields[1]),
                  let end = timestamp(fields[2]) else { continue }
            let clean = stripTags(
                fields[9].replacingOccurrences(of: "\\N", with: "\n")
                    .replacingOccurrences(of: "\\n", with: "\n"))
            if !clean.isEmpty {
                cues.append(Cue(start: start, end: end, text: clean))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func timestamp(_ raw: String) -> Double? {
        let text = raw.trimmingCharacters(in: .whitespaces)
            .split(separator: " ").first.map(String.init) ?? ""
        let parts = text.replacingOccurrences(of: ",", with: ".")
            .split(separator: ":").map(String.init)
        guard parts.count >= 2,
              let seconds = Double(parts[parts.count - 1]),
              let minutes = Double(parts[parts.count - 2]) else { return nil }
        let hours = parts.count >= 3 ? Double(parts[parts.count - 3]) ?? 0 : 0
        return hours * 3600 + minutes * 60 + seconds
    }

    private static func stripTags(_ text: String) -> String {
        var value = text
        for pattern in [#"\{[^}]*\}"#, #"<[^>]+>"#] {
            value = value.replacingOccurrences(
                of: pattern, with: "", options: .regularExpression)
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
