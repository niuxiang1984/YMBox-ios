import Foundation
import CoreGraphics
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - TheOtherDB 社区标记 + 服务器预览雪碧图
//
// 对齐 Rex 新版「进度预览 → 拖动时预览画面 → 来源
// TheOtherDB」与片头片尾社区标记同源：公开只读接口
// POST playback.theotherdb.org/api/metadata，免 key
// （2026-12-24 实测：includes 带 marker/sprite 才回
// 两类数据；sprite 的 vtt_url 为 WebVTT storyboard，
// 每秒一帧、#xywh= 裁剪雪碧图，Content-Type 标
// text/html 但正文是 WEBVTT，解析不看 Content-Type）。
// 覆盖靠社区提交，国产/平台剧为主，未命中静默回落
// 手动标记 + 本地抽帧，不挡起播。

/// 播放身份：TMDB ID + 媒体类型 + 季集（电影季集 0）。
struct TheOtherDBIdentity: Equatable, Hashable {
    var tmdbId: Int
    var mediaType: String // movie / tv
    var season: Int
    var episode: Int

    var isValid: Bool {
        tmdbId > 0 && (mediaType == "movie"
            || (mediaType == "tv" && season > 0 && episode > 0))
    }
    var cacheKey: String {
        "\(mediaType)-\(tmdbId)-\(season)-\(episode)"
    }
}

struct TheOtherDBMarker: Equatable {
    var type: String
    var start: Double?
    var end: Double?
}

struct TheOtherDBSpriteCue: Equatable {
    var start: Double
    var end: Double
    var imageURL: URL
    var crop: CGRect
}

struct TheOtherDBVersion: Equatable {
    var runtime: Double?
    var markers: [TheOtherDBMarker]
    var spriteVTTURL: URL?

    var introEnd: Double? {
        markers.first {
            $0.type == "intro" && ($0.end ?? 0) > 0
        }?.end
    }
    var creditsStart: Double? {
        markers.first {
            ["credits", "outro", "ending"].contains($0.type)
                && ($0.start ?? 0) > 0
        }?.start
    }
}

enum TheOtherDBService {
    private static let endpoint = URL(
        string: "https://playback.theotherdb.org/api/metadata")!

    /// 按身份查全部候选版本（多版本时长选版在会话层
    /// 等真实时长到齐后做）。失败/未命中回空数组。
    static func fetchVersions(
        identity: TheOtherDBIdentity
    ) async -> [TheOtherDBVersion] {
        guard identity.isValid else { return [] }
        var body: [String: Any] = [
            "platform_type": identity.mediaType == "movie"
                ? "tmdb_id_movie" : "tmdb_id_tv",
            "platform_value": String(identity.tmdbId),
            "includes": ["marker", "sprite"],
            "page": 1,
            "page_size": 10,
        ]
        if identity.mediaType == "tv" {
            body["season_number"] = identity.season
            body["episode_number"] = identity.episode
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: body)
        guard let (data, response) = try? await URLSession.shared
            .data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let root = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
            let items = root["items"] as? [[String: Any]]
        else { return [] }
        return items.map { item in
            let markers = (item["marker"] as? [[String: Any]] ?? [])
                .map { marker in
                    TheOtherDBMarker(
                        type: (marker["marker_type"] as? String ?? "")
                            .lowercased(),
                        start: number(marker["time_start"]),
                        end: number(marker["time_end"]))
                }
            let sprite = (item["sprite"] as? [[String: Any]] ?? [])
                .first
            return TheOtherDBVersion(
                runtime: number(item["version_runtime"]),
                markers: markers,
                spriteVTTURL: (sprite?["vtt_url"] as? String)
                    .flatMap(URL.init(string:)))
        }.filter { !$0.markers.isEmpty || $0.spriteVTTURL != nil }
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber {
            return number.doubleValue
        }
        if let string = value as? String {
            return Double(string)
        }
        return nil
    }

    /// WebVTT storyboard 解析：cue 时间行 + 图片地址
    /// （可带 #xywh=x,y,w,h，相对地址按 VTT 地址解析）。
    static func parseStoryboard(
        _ text: String, baseURL: URL
    ) -> [TheOtherDBSpriteCue] {
        var cues: [TheOtherDBSpriteCue] = []
        var pending: (start: Double, end: Double)?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if line.contains("-->") {
                let parts = line.components(separatedBy: "-->")
                if parts.count == 2,
                   let start = vttTime(parts[0]),
                   let end = vttTime(
                    parts[1].components(separatedBy: " ").first ?? "") {
                    pending = (start, end)
                } else {
                    pending = nil
                }
                continue
            }
            guard let range = pending, !line.isEmpty,
                  !line.hasPrefix("WEBVTT") else { continue }
            pending = nil
            let fragmentSplit = line.components(separatedBy: "#xywh=")
            guard let imageURL = URL(
                string: fragmentSplit[0], relativeTo: baseURL)?
                .absoluteURL else { continue }
            var crop = CGRect.zero
            if fragmentSplit.count == 2 {
                let values = fragmentSplit[1]
                    .components(separatedBy: ",")
                    .compactMap { Double($0) }
                if values.count == 4 {
                    crop = CGRect(x: values[0], y: values[1],
                                  width: values[2], height: values[3])
                }
            }
            cues.append(TheOtherDBSpriteCue(
                start: range.start, end: range.end,
                imageURL: imageURL, crop: crop))
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func vttTime(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces)
            .components(separatedBy: ":")
        guard (2...3).contains(parts.count) else { return nil }
        let values = parts.compactMap { Double($0) }
        guard values.count == parts.count else { return nil }
        return values.reduce(0) { $0 * 60 + $1 }
    }
}

/// 单集会话：身份查询与起播并行，真实时长到齐后选版；
/// 标记/雪碧图只在选版通过时长校验后发布，选不准
/// 宁可不用（剪辑版本错位比没有更糟）。
@MainActor
final class TheOtherDBSession: ObservableObject {
    @Published private(set) var introEnd: Double?
    @Published private(set) var creditsStart: Double?
    @Published private(set) var hasSprite = false

    private var identity: TheOtherDBIdentity?
    private var versions: [TheOtherDBVersion] = []
    private var selected: TheOtherDBVersion?
    private var cues: [TheOtherDBSpriteCue] = []
    private var sheetCache: [URL: CGImage] = [:]
    private var sheetOrder: [URL] = []
    private var fetchTask: Task<Void, Never>?
    private var loggedSelection = false

    /// 身份变化（切集/TMDB 迟到）重查；同身份不重复。
    func configure(identity: TheOtherDBIdentity?) {
        guard identity != self.identity else { return }
        self.identity = identity
        fetchTask?.cancel()
        versions = []
        selected = nil
        cues = []
        sheetCache.removeAll()
        sheetOrder.removeAll()
        introEnd = nil
        creditsStart = nil
        hasSprite = false
        loggedSelection = false
        guard let identity, identity.isValid,
              AppSettings.theOtherDBMarkers
                || AppSettings.theOtherDBServerPreview
        else { return }
        fetchTask = Task { [weak self] in
            let fetched = await TheOtherDBService
                .fetchVersions(identity: identity)
            guard !Task.isCancelled, let self,
                  self.identity == identity else { return }
            self.versions = fetched
            AppDiagnosticStore.shared.appendSeekPreviewNote(
                "TheOtherDB查询 tmdb\(identity.tmdbId) "
                + "\(identity.mediaType) S\(identity.season)"
                + "E\(identity.episode) 候选版本\(fetched.count)")
        }
    }

    /// 真实时长到齐后选版：runtime 最接近者，偏差超过
    /// max(120s, 时长 10%) 判版本不符整版不用；无
    /// runtime 的版本仅在单候选时可用。
    func updateDuration(_ duration: Double) {
        guard selected == nil, duration > 60,
              !versions.isEmpty else { return }
        let tolerance = max(120, duration * 0.1)
        let ranked = versions.sorted {
            abs(($0.runtime ?? .infinity) - duration)
                < abs(($1.runtime ?? .infinity) - duration)
        }
        guard let best = ranked.first else { return }
        if let runtime = best.runtime,
           abs(runtime - duration) > tolerance {
            if !loggedSelection {
                loggedSelection = true
                AppDiagnosticStore.shared.appendSeekPreviewNote(
                    "TheOtherDB版本时长不符 候选\(Int(runtime))s "
                    + "实际\(Int(duration))s 不用")
            }
            return
        }
        if best.runtime == nil, versions.count > 1 { return }
        selected = best
        if AppSettings.theOtherDBMarkers {
            introEnd = best.introEnd
            creditsStart = best.creditsStart
        }
        AppDiagnosticStore.shared.appendSeekPreviewNote(
            "TheOtherDB选版 runtime\(best.runtime.map { "\(Int($0))s" } ?? "未知") "
            + "片头尾\(introEnd.map { "\(Int($0))s" } ?? "无") "
            + "片尾始\(creditsStart.map { "\(Int($0))s" } ?? "无") "
            + "雪碧图\(best.spriteVTTURL == nil ? "无" : "有")")
        if AppSettings.theOtherDBServerPreview,
           let vttURL = best.spriteVTTURL {
            let identity = self.identity
            Task { [weak self] in
                guard let (data, response) = try? await URLSession
                    .shared.data(from: vttURL),
                    (response as? HTTPURLResponse)?.statusCode == 200,
                    let text = String(data: data, encoding: .utf8)
                else { return }
                let parsed = TheOtherDBService.parseStoryboard(
                    text, baseURL: vttURL)
                guard let self, self.identity == identity,
                      !parsed.isEmpty else { return }
                self.cues = parsed
                self.hasSprite = true
                AppDiagnosticStore.shared.appendSeekPreviewNote(
                    "TheOtherDB雪碧图就绪 cue\(parsed.count)")
            }
        }
    }

    /// 服务器预览图（优先于本地抽帧）；无 cue/拉图失败
    /// 回 nil，调用方走本地兜底。
    func previewImage(seconds: Double) async -> PlatformImage? {
        guard hasSprite, seconds.isFinite, seconds >= 0,
              let cue = cue(at: seconds) else { return nil }
        guard let sheet = await sheetImage(cue.imageURL) else {
            return nil
        }
        let cropped: CGImage?
        if cue.crop.width > 0, cue.crop.height > 0 {
            cropped = sheet.cropping(to: cue.crop)
        } else {
            cropped = sheet
        }
        guard let cropped else { return nil }
        #if os(macOS)
        return NSImage(
            cgImage: cropped,
            size: NSSize(width: cropped.width,
                         height: cropped.height))
        #else
        return UIImage(cgImage: cropped)
        #endif
    }

    private func cue(at seconds: Double) -> TheOtherDBSpriteCue? {
        // cue 每秒一帧二分定位；越界取最近一帧。
        var low = 0
        var high = cues.count - 1
        var candidate: TheOtherDBSpriteCue?
        while low <= high {
            let mid = (low + high) / 2
            if cues[mid].start <= seconds {
                candidate = cues[mid]
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return candidate ?? cues.first
    }

    private func sheetImage(_ url: URL) async -> CGImage? {
        if let cached = sheetCache[url] { return cached }
        guard let (data, response) = try? await URLSession.shared
            .data(from: url),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let source = CGImageSourceCreateWithData(
                data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(
                source, 0, nil)
        else { return nil }
        sheetCache[url] = image
        sheetOrder.append(url)
        while sheetOrder.count > 4 {
            sheetCache.removeValue(forKey: sheetOrder.removeFirst())
        }
        return image
    }
}
