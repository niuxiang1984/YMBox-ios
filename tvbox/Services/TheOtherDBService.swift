import Foundation
import CoreGraphics
import CryptoKit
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

/// 播放器内身份自解析提示（详情未匹配/不经详情入口
/// 时兜底，对齐 Android refreshTheOtherDBIdentity）：
/// 片名+年份+英文名查 TMDB，季取季提示、集优先集名
/// 解析。详情身份优先，提示只在身份缺失时用。
struct TheOtherDBIdentityHint: Equatable {
    var title: String
    var year: String = ""
    var altName: String = ""
    var episodeName: String = ""
    var episodeIndex: Int = 0
    var episodeCount: Int = 0
    var seasonHint: Int? = nil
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

/// 社区片头起播口径（纯函数）：标记在 load 前已知
/// （详情预热命中）时直接作起播点，首帧前定位，
/// 不先播文件头约 1 秒再 seek 跳片头尾（用户
/// 2026-12-26 归因：社区片头跳过 1s→94s、首帧后
/// +1024ms seek94s）。选版仍守时长校验：有时长
/// 提示（上一集/历史时长）按选版口径挑版；无提示
/// 只认单候选或各版片头尾一致（±2s），多版不一致
/// 宁可等真实时长选版后晚到 seek，不拿错版标记
/// 当起播点。手动片头恒优先，社区只补未设时。
enum TheOtherDBIntroPolicy {
    static func validated(_ introEnd: Double?) -> Double? {
        guard let introEnd, introEnd.isFinite,
              introEnd > 5, introEnd <= 600
        else { return nil }
        return introEnd
    }

    /// 按真实/提示时长选版：runtime 最接近者，偏差
    /// 超过 max(120s, 时长 10%) 判版本不符整版不用；
    /// 无 runtime 的版本仅在单候选时可用。与会话
    /// updateDuration 同一口径，防起播点与选版分叉。
    static func selectedVersion(
        versions: [TheOtherDBVersion], duration: Double
    ) -> TheOtherDBVersion? {
        guard duration > 60, !versions.isEmpty else { return nil }
        let tolerance = max(120, duration * 0.1)
        let ranked = versions.sorted {
            abs(($0.runtime ?? .infinity) - duration)
                < abs(($1.runtime ?? .infinity) - duration)
        }
        guard let best = ranked.first else { return nil }
        if let runtime = best.runtime,
           abs(runtime - duration) > tolerance {
            return nil
        }
        if best.runtime == nil, versions.count > 1 { return nil }
        return best
    }

    /// load 前已知标记：有时长提示走选版；无提示只
    /// 认无歧义标记（单候选，或每版都有片头尾且
    /// 极差 ≤2s 取中位版值）。credits 同版同出，
    /// 预载片尾终点与正式片尾触发同源。
    static func knownMarkers(
        versions: [TheOtherDBVersion],
        durationHint: Double = 0
    ) -> (introEnd: Double?, creditsStart: Double?) {
        if durationHint > 60 {
            guard let best = selectedVersion(
                versions: versions, duration: durationHint)
            else { return (nil, nil) }
            return (validated(best.introEnd),
                    best.creditsStart)
        }
        guard !versions.isEmpty else { return (nil, nil) }
        if versions.count == 1 {
            return (validated(versions[0].introEnd),
                    versions[0].creditsStart)
        }
        let intros = versions.compactMap {
            validated($0.introEnd)
        }
        guard intros.count == versions.count,
              let lo = intros.min(), let hi = intros.max(),
              hi - lo <= 2
        else { return (nil, nil) }
        let sorted = intros.sorted()
        return (sorted[sorted.count / 2], nil)
    }

    /// 有效片头秒数：手动优先（>0），未设用社区。
    static func effectiveIntroSeconds(
        manualIntroSeconds: Int,
        communityIntroEnd: Double?
    ) -> Double {
        manualIntroSeconds > 0
            ? Double(manualIntroSeconds)
            : (validated(communityIntroEnd) ?? 0)
    }

    /// 有效片尾秒数：手动优先，未设用社区 credits
    /// 起点换算距尾（须在后半程、距尾 5...600s，
    /// 与 PlayerView.effectiveOutroSeconds 同口径）。
    static func effectiveOutroSeconds(
        manualOutroSeconds: Int,
        creditsStart: Double?, duration: Double
    ) -> Double {
        if manualOutroSeconds > 0 {
            return Double(manualOutroSeconds)
        }
        guard let creditsStart, duration > 60,
              creditsStart > duration * 0.5
        else { return 0 }
        let outro = duration - creditsStart
        return (5...600).contains(outro) ? outro : 0
    }

    /// 选版晚到 seek 目标：仅手动未设、本集未处理、
    /// 起播点与当前进度都还在片头区间内才跳。已播
    /// 过片头尾（或续播点已过）不回跳；调用方见
    /// 进度越过片头尾即消费本集标记，用户拖回片头
    /// 不重跳。seek 本身不唤控制栏（控制栏显隐只
    /// 认点按/切集前状态，见 PlayerChromeState）。
    static func lateSeekTarget(
        manualIntroSeconds: Int, alreadyHandled: Bool,
        introEnd: Double?, seconds: Double,
        startPosition: Double
    ) -> Double? {
        guard manualIntroSeconds == 0, !alreadyHandled,
              let introEnd = validated(introEnd),
              seconds >= 0.5, seconds < introEnd - 2,
              startPosition < introEnd - 2
        else { return nil }
        return introEnd
    }
}

enum TheOtherDBService {
    private static let endpoint = URL(
        string: "https://playback.theotherdb.org/api/metadata")!

    /// 查询内容口径（纯函数）：自动片头片尾关时
    /// 完全不查标记，includes 只带雪碧图（拖动
    /// 预览独立开关）；两开关都关不查。手动标记
    /// 不受此开关影响（用户 2026-12-26 定性：
    /// 关自动标记后手动片头仍生效、社区标记
    /// 不得漏进起播/片尾/预载）。
    static func metadataIncludes(
        markersEnabled: Bool, previewEnabled: Bool
    ) -> [String] {
        var includes: [String] = []
        if markersEnabled { includes.append("marker") }
        if previewEnabled { includes.append("sprite") }
        return includes
    }

    /// 按身份查全部候选版本（多版本时长选版在会话层
    /// 等真实时长到齐后做）。失败/未命中回空数组。
    static func fetchVersions(
        identity: TheOtherDBIdentity
    ) async -> [TheOtherDBVersion] {
        let markersEnabled = AppSettings.theOtherDBMarkers
        let includes = metadataIncludes(
            markersEnabled: markersEnabled,
            previewEnabled: AppSettings.seekPreviewThumbnail)
        guard identity.isValid, !includes.isEmpty else {
            return []
        }
        var body: [String: Any] = [
            "platform_type": identity.mediaType == "movie"
                ? "tmdb_id_movie" : "tmdb_id_tv",
            "platform_value": String(identity.tmdbId),
            "includes": includes,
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
                // 自动标记关：即使服务端无视 includes
                // 回了 marker 也整段剥掉，预热仓/会话
                // 无从漏用。
                markers: markersEnabled ? markers : [],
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
                // 结束时间前有空格（" --> 00:00:03.000"），
                // 先去空白再取首段（其后可能带 cue 设置）；
                // 直接按空格拆首段为空串，vttTime 恒 nil，
                // 全部 cue 被丢弃（2026-12-25 诊断解析
                // 0cue/127538字节，实测同文件应出 900 cue）。
                let endText = parts.count == 2
                    ? parts[1].trimmingCharacters(
                        in: .whitespaces)
                        .components(separatedBy: .whitespaces)
                        .first { !$0.isEmpty } ?? ""
                    : ""
                if parts.count == 2,
                   let start = vttTime(parts[0]),
                   let end = vttTime(endText) {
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

    /// 裁剪矩形落到整图坐标。爱奇艺雪碧图实测为竖条
    /// （400×6750，30 帧上下排），VTT 却按横条声明
    /// xywh=9600,0,400,225：旧版交集钳制与整图无交集
    /// 回 nil，只有每片首帧（x=0）裁得出，909 cue
    /// 里仅分片边界秒数（0/90/180…）服务器命中，其余
    /// 桶全回 nil 触发本地抽帧——独占形同虚设
    /// （2026-12-25 诊断：分片 31/31 就绪，151–210s
    /// 只命中 180s 一桶）。横/竖条互换时按帧序号转置
    /// 映射（与 Android 同口径自写）；其余越界只接受
    /// 过半交集，否则回 nil 走本地，绝不把边缘一列
    /// 像素拉满气泡。
    static func resolveCrop(
        _ crop: CGRect, sheetWidth: Int, sheetHeight: Int
    ) -> CGRect? {
        let x = crop.origin.x
        let y = crop.origin.y
        let w = crop.width
        let h = crop.height
        guard w > 0, h > 0, sheetWidth > 0, sheetHeight > 0
        else { return nil }
        let sheetW = Double(sheetWidth)
        let sheetH = Double(sheetHeight)
        if x >= 0, y >= 0, x + w <= sheetW, y + h <= sheetH {
            return crop
        }
        // 声明横条、整图竖条：帧序号 = x/w，竖向偏移
        // = 序号*h。
        if y == 0, x >= 0, x.truncatingRemainder(
            dividingBy: w) == 0,
           sheetW == w,
           sheetH.truncatingRemainder(dividingBy: h) == 0 {
            let transposedY = (x / w) * h
            if transposedY + h <= sheetH {
                return CGRect(x: 0, y: transposedY,
                              width: w, height: h)
            }
        }
        // 声明竖条、整图横条：镜像映射。
        if x == 0, y >= 0, y.truncatingRemainder(
            dividingBy: h) == 0,
           sheetH == h,
           sheetW.truncatingRemainder(dividingBy: w) == 0 {
            let transposedX = (y / h) * w
            if transposedX + w <= sheetW {
                return CGRect(x: transposedX, y: 0,
                              width: w, height: h)
            }
        }
        let bounds = CGRect(x: 0, y: 0, width: sheetW,
                            height: sheetH)
        let rect = crop.intersection(bounds)
        guard rect.width >= w / 2, rect.height >= h / 2
        else { return nil }
        return rect
    }
}

/// 雪碧图分片落盘缓存：按分片 URL 哈希命名，跨集/
 /// 跨会话复用（同剧多集分片地址不同但重播/切回
 /// 命中；预热拉到的分片起播直接用）。容量上限
 /// 128MB/1024 片，先淘汰最旧（mtime，读命中刷新）。
enum TheOtherDBSheetDiskCache {
    static let byteLimit = 128 * 1024 * 1024
    static let fileLimit = 1024

    static func fileName(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
            + ".img"
    }

    private static var directory: URL {
        FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(
                "TheOtherDBSheets", isDirectory: true)
    }

    static func read(_ url: URL) -> Data? {
        let file = directory.appendingPathComponent(
            fileName(for: url))
        guard let data = try? Data(contentsOf: file),
              !data.isEmpty else { return nil }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: file.path)
        return data
    }

    static func write(_ data: Data, for url: URL) {
        let dir = directory
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(
            fileName(for: url))
        try? data.write(to: file, options: .atomic)
        evictIfNeeded()
    }

    private static func evictIfNeeded() {
        let dir = directory
        guard let files = try? FileManager.default
            .contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [
                    .fileSizeKey, .contentModificationDateKey])
        else { return }
        var entries: [(url: URL, size: Int, date: Date)] = []
        var total = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            total += size
            entries.append((file, size,
                values?.contentModificationDate ?? .distantPast))
        }
        entries.sort { $0.date < $1.date }
        var count = entries.count
        for entry in entries
        where total > byteLimit || count > fileLimit {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
            count -= 1
        }
    }

    /// 分片数据加载：落盘命中直接回，未命中单拉一次
    /// （失败不重试，防风暴）并落盘。回数据与 HTTP
    /// 状态供调用方记失败诊断。
    static func load(
        _ url: URL
    ) async -> (data: Data?, status: Int?) {
        if let cached = await Task.detached(
            priority: .utility, operation: { read(url) }
        ).value {
            return (cached, 200)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession
            .shared.data(for: request) else {
            return (nil, nil)
        }
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200,
              CGImageSourceCreateWithData(
                data as CFData, nil).map({
                    CGImageSourceCreateImageAtIndex($0, 0, nil)
                        != nil
                }) == true
        else { return (nil, status) }
        Task.detached(priority: .utility) {
            write(data, for: url)
        }
        return (data, status)
    }
}

/// 详情预热仓：详情页身份已知即后台查候选版本、
/// 预拉至多 3 版 VTT、并行预拉首选候选分片落盘，
/// 起播时会话直接吃预热结果，雪碧图起播即全量
/// 就绪、少靠本地抽帧。选版仍等真实时长校验，
/// 预热只进缓存不发布，错版不上屏。
@MainActor
final class TheOtherDBPrewarm {
    static let shared = TheOtherDBPrewarm()

    struct Entry {
        var versions: [TheOtherDBVersion]
        var cuesByVTT: [URL: [TheOtherDBSpriteCue]]
        var date: Date
    }

    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var tasks: [String: Task<Void, Never>] = [:]
    private var sheetTasks: [String: Task<Void, Never>] = [:]

    func entry(
        for identity: TheOtherDBIdentity
    ) -> Entry? {
        guard let entry = entries[identity.cacheKey],
              Date().timeIntervalSince(entry.date) < 1800
        else { return nil }
        return entry
    }

    func pendingTask(
        for identity: TheOtherDBIdentity
    ) -> Task<Void, Never>? {
        tasks[identity.cacheKey]
    }

    /// 同步窥预热仓已知标记（起播点/body 求值用，
    /// 不等网络）：详情预热已拿到 marker 时切集/
    /// 点播直接以片头尾为起播点 load；未预热/多版
    /// 有歧义回 nil，走选版晚到 seek 兜底。
    func knownMarkers(
        for identity: TheOtherDBIdentity,
        durationHint: Double = 0
    ) -> (introEnd: Double?, creditsStart: Double?) {
        // 自动标记关时预热仓可能只有雪碧图版本，
        // 不得把社区片头尾漏进起播点。
        guard AppSettings.theOtherDBMarkers,
              let entry = entry(for: identity) else {
            return (nil, nil)
        }
        return TheOtherDBIntroPolicy.knownMarkers(
            versions: entry.versions,
            durationHint: durationHint)
    }

    /// 预备（备机/预载）等预热标记：未启动先启动，
    /// 有界等待预热落仓再取已知标记，备机 load 起点
    /// 与正式起播同带片头尾，不再备机文件头、正式
    /// 片头尾错位接管补 seek。超时回 nil 不挡预备
    /// （正式选版晚到 seek 兜底）；等待可取消。
    func markersAwaitingPrewarm(
        for identity: TheOtherDBIdentity,
        durationHint: Double = 0,
        timeoutSeconds: Double
    ) async -> (introEnd: Double?, creditsStart: Double?) {
        // 自动标记关：不启动预热、不等待，备机起播点
        // 只认手动片头/续播点。
        guard AppSettings.theOtherDBMarkers else {
            return (nil, nil)
        }
        let known = knownMarkers(
            for: identity, durationHint: durationHint)
        if known.introEnd != nil || known.creditsStart != nil {
            return known
        }
        prewarm(identity: identity)
        let deadline = Date().addingTimeInterval(
            max(timeoutSeconds, 0))
        while Date() < deadline, !Task.isCancelled {
            if entry(for: identity) != nil { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return knownMarkers(
            for: identity, durationHint: durationHint)
    }

    func prewarm(identity: TheOtherDBIdentity) {
        guard identity.isValid,
              AppSettings.theOtherDBMarkers
                || AppSettings.seekPreviewThumbnail,
              entry(for: identity) == nil,
              tasks[identity.cacheKey] == nil
        else { return }
        let key = identity.cacheKey
        tasks[key] = Task { @MainActor [weak self] in
            let started = Date()
            let versions = await TheOtherDBService
                .fetchVersions(identity: identity)
            guard let self else { return }
            // 版本先落仓：片头尾标记不等 VTT/雪碧图
            // 预拉完才可用，点播/备机窥仓即知起播点；
            // cue 齐后同键覆盖补全，会话仍等整任务。
            self.store(Entry(
                versions: versions, cuesByVTT: [:],
                date: Date()), key: key)
            var cuesByVTT: [URL: [TheOtherDBSpriteCue]] = [:]
            if AppSettings.seekPreviewThumbnail {
                let urls = versions.prefix(3)
                    .compactMap(\.spriteVTTURL)
                await withTaskGroup(
                    of: (URL, [TheOtherDBSpriteCue]).self
                ) { group in
                    for url in urls {
                        group.addTask {
                            let (cues, _) = await TheOtherDBSession
                                .fetchCues(vttURL: url)
                            return (url, cues)
                        }
                    }
                    for await (url, cues) in group
                    where !cues.isEmpty {
                        cuesByVTT[url] = cues
                    }
                }
            }
            self.store(Entry(
                versions: versions, cuesByVTT: cuesByVTT,
                date: Date()), key: key)
            self.tasks.removeValue(forKey: key)
            let cueCount = cuesByVTT.values
                .map(\.count).max() ?? 0
            AppDiagnosticStore.shared.appendSeekPreviewNote(
                "TheOtherDB预热 tmdb\(identity.tmdbId) "
                + "\(identity.mediaType) S\(identity.season)"
                + "E\(identity.episode) 候选\(versions.count) "
                + "cue\(cueCount) 耗时"
                + "\(Int(Date().timeIntervalSince(started) * 1000))ms")
            self.prewarmSheets(
                identity: identity, versions: versions,
                cuesByVTT: cuesByVTT)
        }
    }

    private func store(_ entry: Entry, key: String) {
        if entries[key] == nil { order.append(key) }
        entries[key] = entry
        while order.count > 8 {
            entries.removeValue(forKey: order.removeFirst())
        }
    }

    /// 首选候选（首个带雪碧图版本）分片 6 路并行
    /// 预拉落盘；选版若落到别的版本，分片仍可经
    /// 落盘缓存复用同址片。
    private func prewarmSheets(
        identity: TheOtherDBIdentity,
        versions: [TheOtherDBVersion],
        cuesByVTT: [URL: [TheOtherDBSpriteCue]]
    ) {
        guard AppSettings.seekPreviewThumbnail,
              let vttURL = versions.compactMap(\.spriteVTTURL)
                .first,
              let cues = cuesByVTT[vttURL]
        else { return }
        var seen = Set<URL>()
        let urls = Array(cues.map(\.imageURL).filter {
            seen.insert($0).inserted
        }.prefix(64))
        guard !urls.isEmpty else { return }
        let key = identity.cacheKey
        sheetTasks[key]?.cancel()
        sheetTasks[key] = Task { @MainActor [weak self] in
            let started = Date()
            var ready = 0
            await withTaskGroup(of: Bool.self) { group in
                var nextIndex = 0
                while nextIndex < min(6, urls.count) {
                    let url = urls[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await TheOtherDBSheetDiskCache
                            .load(url).data != nil
                    }
                }
                while let ok = await group.next() {
                    if ok { ready += 1 }
                    if Task.isCancelled {
                        group.cancelAll()
                        return
                    }
                    if nextIndex < urls.count {
                        let url = urls[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            await TheOtherDBSheetDiskCache
                                .load(url).data != nil
                        }
                    }
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.sheetTasks.removeValue(forKey: key)
            AppDiagnosticStore.shared.appendSeekPreviewNote(
                "TheOtherDB预热分片就绪 \(ready)/\(urls.count) "
                + "并行6路 耗时"
                + "\(Int(Date().timeIntervalSince(started) * 1000))ms")
        }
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
    /// 解码整图 LRU：竖条整图 400×6750 解码约 11MB，
    /// 只常驻最近几片；全集常驻压缩数据（每片数百
    /// KB），拖到未解码片同步解码裁切上屏。旧版解码
    /// 缓存上限 16 片而一集 31 片，预拉 31/31 互相
    /// 淘汰只剩最后 16 片，同步查缓存大半落空
    /// （2026-12-25 诊断）。
    private var sheetCache: [URL: CGImage] = [:]
    private var sheetOrder: [URL] = []
    private var sheetDataCache: [URL: Data] = [:]
    private var sheetDataOrder: [URL] = []
    private var sheetDataBytes = 0
    /// 分片在途合并：拖动每帧都请求同一分片时只拉
    /// 一次（旧版无合并，几十个并发重复下载同一
    /// 分片，图回来拖动桶已变被守卫丢弃，服务器图
    /// 恒不上屏、只见本地抽帧，2026-12-25 诊断
    /// cue909 就绪仍全程本地）。
    private var sheetTasks: [URL: Task<Data?, Never>] = [:]
    private var sheetPrefetchTask: Task<Void, Never>?
    private var loggedServerHit = false
    private var fetchTask: Task<Void, Never>?
    private var spriteTask: Task<Void, Never>?
    private var loggedSelection = false
    /// 最近真实时长：候选版本迟到时立即选版，不等下一
    /// 进度 tick（暂停起播/备机接管后 tick 稀疏时选版
    /// 与雪碧图会被无限推迟，2026-12-24 诊断）。
    private var lastDuration: Double = 0
    /// 候选版本 VTT 预拉缓存（按 VTT 地址）：查询完成
    /// 即并行预拉，选版通过直接发布，不再选版后串行
    /// 等一轮 VTT 网络（拖动时 hasSprite 仍假、整段
    /// 走本地抽帧的根源之一）。
    private var prefetchedCues: [URL: [TheOtherDBSpriteCue]] = [:]
    private var loggedSheetFailures: Set<URL> = []
    private var inFlightSpriteURLs: Set<URL> = []

    /// 身份变化（切集/TMDB 迟到）重查；同身份不重复。
    func configure(identity: TheOtherDBIdentity?) {
        guard identity != self.identity else { return }
        self.identity = identity
        fetchTask?.cancel()
        spriteTask?.cancel()
        spriteTask = nil
        sheetPrefetchTask?.cancel()
        sheetPrefetchTask = nil
        for task in sheetTasks.values { task.cancel() }
        sheetTasks.removeAll()
        loggedServerHit = false
        lastDuration = 0
        prefetchedCues.removeAll()
        loggedSheetFailures.removeAll()
        inFlightSpriteURLs.removeAll()
        versions = []
        selected = nil
        cues = []
        sheetCache.removeAll()
        sheetOrder.removeAll()
        sheetDataCache.removeAll()
        sheetDataOrder.removeAll()
        sheetDataBytes = 0
        introEnd = nil
        creditsStart = nil
        hasSprite = false
        loggedSelection = false
        guard let identity, identity.isValid,
              AppSettings.theOtherDBMarkers
                || AppSettings.seekPreviewThumbnail
        else { return }
        fetchTask = Task { [weak self] in
            // 详情预热在途先等它（查询+VTT 段），
            // 预热命中零等待吃版本与 cue。
            if let pending = TheOtherDBPrewarm.shared
                .pendingTask(for: identity) {
                await pending.value
            }
            guard !Task.isCancelled, let self,
                  self.identity == identity else { return }
            if let entry = TheOtherDBPrewarm.shared
                .entry(for: identity) {
                self.versions = entry.versions
                self.prefetchedCues = entry.cuesByVTT
                AppDiagnosticStore.shared
                    .appendSeekPreviewNote(
                        "TheOtherDB预热命中 候选"
                        + "\(entry.versions.count) cue"
                        + "\(entry.cuesByVTT.values.map(\.count).max() ?? 0)")
                self.prefetchSprites(identity: identity)
                if self.lastDuration > 60 {
                    self.updateDuration(self.lastDuration)
                }
                return
            }
            let fetched = await TheOtherDBService
                .fetchVersions(identity: identity)
            guard !Task.isCancelled,
                  self.identity == identity else { return }
            self.versions = fetched
            AppDiagnosticStore.shared.appendSeekPreviewNote(
                "TheOtherDB查询 tmdb\(identity.tmdbId) "
                + "\(identity.mediaType) S\(identity.season)"
                + "E\(identity.episode) 候选版本\(fetched.count)")
            self.prefetchSprites(identity: identity)
            if self.lastDuration > 60 {
                self.updateDuration(self.lastDuration)
            }
        }
    }

    /// 真实时长到齐后选版：runtime 最接近者，偏差超过
    /// max(120s, 时长 10%) 判版本不符整版不用；无
    /// runtime 的版本仅在单候选时可用。
    func updateDuration(_ duration: Double) {
        if duration > 60 { lastDuration = duration }
        // 自动标记关（含播放中关）：已发布标记清掉，
        // 选版只供雪碧图。
        if !AppSettings.theOtherDBMarkers {
            introEnd = nil
            creditsStart = nil
        }
        guard selected == nil, duration > 60,
              !versions.isEmpty else { return }
        guard let best = TheOtherDBIntroPolicy
            .selectedVersion(
                versions: versions, duration: duration)
        else {
            // 时长不符日志：最近候选 runtime 偏差超
            // 容差才记（无 runtime 多候选静默等）。
            let ranked = versions.sorted {
                abs(($0.runtime ?? .infinity) - duration)
                    < abs(($1.runtime ?? .infinity) - duration)
            }
            if let runtime = ranked.first?.runtime,
               abs(runtime - duration)
                > max(120, duration * 0.1),
               !loggedSelection {
                loggedSelection = true
                AppDiagnosticStore.shared.appendSeekPreviewNote(
                    "TheOtherDB版本时长不符 候选\(Int(runtime))s "
                    + "实际\(Int(duration))s 不用")
            }
            return
        }
        selected = best
        if AppSettings.theOtherDBMarkers {
            introEnd = best.introEnd
            creditsStart = best.creditsStart
        } else {
            // 播放中关自动标记：已发布标记立即清，
            // 不再驱动片头 seek/片尾切集。
            introEnd = nil
            creditsStart = nil
        }
        AppDiagnosticStore.shared.appendSeekPreviewNote(
            "TheOtherDB选版 runtime\(best.runtime.map { "\(Int($0))s" } ?? "未知") "
            + "片头尾\(introEnd.map { "\(Int($0))s" } ?? "无") "
            + "片尾始\(creditsStart.map { "\(Int($0))s" } ?? "无") "
            + "雪碧图\(best.spriteVTTURL == nil ? "无" : "有")")
        if AppSettings.seekPreviewThumbnail,
           let vttURL = best.spriteVTTURL {
            publishSprite(vttURL: vttURL)
        }
    }

    /// 选版雪碧图发布：预拉命中直接就绪，未命中启动
    /// 带重试/超时/失败日志的拉取（旧版静默 return，
    /// 诊断只见选版不见就绪、无从判读）。
    private func publishSprite(vttURL: URL) {
        if let cached = prefetchedCues[vttURL], !cached.isEmpty {
            cues = cached
            hasSprite = true
            AppDiagnosticStore.shared.appendSeekPreviewNote(
                "TheOtherDB雪碧图就绪 cue\(cached.count) 预拉命中")
            prefetchSheets()
            return
        }
        loadSprite(vttURL: vttURL, identity: identity)
    }

    /// 候选版本 VTT 预拉（至多 3 版）：与等时长选版
    /// 并行，选版后零等待；未选版的 cue 只进缓存不
    /// 发布，不会错位上屏。
    private func prefetchSprites(identity: TheOtherDBIdentity) {
        guard AppSettings.seekPreviewThumbnail else { return }
        let urls = versions.prefix(3).compactMap(\.spriteVTTURL)
        for vttURL in urls
        where prefetchedCues[vttURL] == nil
            && !inFlightSpriteURLs.contains(vttURL) {
            inFlightSpriteURLs.insert(vttURL)
            Task { [weak self] in
                let (parsed, failure) = await Self.fetchCues(
                    vttURL: vttURL)
                guard let self, self.identity == identity
                else { return }
                self.inFlightSpriteURLs.remove(vttURL)
                if parsed.isEmpty {
                    AppDiagnosticStore.shared
                        .appendSeekPreviewNote(
                            "TheOtherDB雪碧图预拉失败 "
                            + "\(failure ?? "解析0cue")")
                    return
                }
                self.prefetchedCues[vttURL] = parsed
                if self.selected?.spriteVTTURL == vttURL,
                   !self.hasSprite {
                    self.cues = parsed
                    self.hasSprite = true
                    AppDiagnosticStore.shared
                        .appendSeekPreviewNote(
                            "TheOtherDB雪碧图就绪 "
                            + "cue\(parsed.count) 预拉完成")
                    // 此路发布旧版漏调分片预拉，拖动时
                    // 同步缓存恒空、每桶现拉。
                    self.prefetchSheets()
                }
            }
        }
    }

    private func loadSprite(
        vttURL: URL, identity: TheOtherDBIdentity?
    ) {
        // 预拉在途则等它完成发布，不双拉同一 VTT。
        guard !inFlightSpriteURLs.contains(vttURL) else {
            return
        }
        inFlightSpriteURLs.insert(vttURL)
        spriteTask?.cancel()
        spriteTask = Task { [weak self] in
            let (parsed, failure) = await Self.fetchCues(
                vttURL: vttURL)
            guard !Task.isCancelled, let self else { return }
            self.inFlightSpriteURLs.remove(vttURL)
            guard self.identity == identity else {
                AppDiagnosticStore.shared.appendSeekPreviewNote(
                    "TheOtherDB雪碧图丢弃 身份已变化")
                return
            }
            guard !parsed.isEmpty else {
                AppDiagnosticStore.shared.appendSeekPreviewNote(
                    "TheOtherDB雪碧图失败 "
                    + "\(failure ?? "解析0cue") 本地抽帧兜底")
                return
            }
            self.prefetchedCues[vttURL] = parsed
            self.cues = parsed
            self.hasSprite = true
            AppDiagnosticStore.shared.appendSeekPreviewNote(
                "TheOtherDB雪碧图就绪 cue\(parsed.count)")
            self.prefetchSheets()
        }
    }

    /// VTT 拉取：8 秒超时、失败重试一次，失败原因
    /// 带回写诊断（HTTP 码/网络错误/非 UTF-8/解析 0）。
    static func fetchCues(
        vttURL: URL
    ) async -> ([TheOtherDBSpriteCue], String?) {
        var failure = "未知"
        for _ in 0..<2 {
            if Task.isCancelled { return ([], "已取消") }
            var request = URLRequest(url: vttURL)
            request.timeoutInterval = 8
            do {
                let (data, response) = try await URLSession
                    .shared.data(for: request)
                let status = (response as? HTTPURLResponse)?
                    .statusCode ?? -1
                guard status == 200 else {
                    failure = "HTTP\(status)"
                    continue
                }
                guard let text = String(
                    data: data, encoding: .utf8) else {
                    failure = "非UTF-8 \(data.count)字节"
                    continue
                }
                let parsed = TheOtherDBService.parseStoryboard(
                    text, baseURL: vttURL)
                if parsed.isEmpty {
                    failure = "解析0cue \(data.count)字节"
                    continue
                }
                return (parsed, nil)
            } catch {
                failure = "网络\((error as NSError).code)"
            }
        }
        return ([], failure)
    }

    /// 分片预拉：cue 就绪后按序后台拉全部雪碧图
    /// 分片压缩数据进缓存（Rex 形态：拖动时同步解码
    /// 裁切上屏，不在拖动中现拉图）。串行拉不与起播
    /// 抢带宽。一集可达 31 片（909 cue、3 秒一帧、
    /// 30 帧一片），解码整图全集常驻约 330MB 不可
    /// 行，故预拉只存压缩数据，解码走小 LRU。
    private func prefetchSheets() {
        sheetPrefetchTask?.cancel()
        var seen = Set<URL>()
        let urls = cues.map(\.imageURL).filter {
            seen.insert($0).inserted
        }
        guard !urls.isEmpty else { return }
        let identity = self.identity
        sheetPrefetchTask = Task { @MainActor [weak self] in
            // 6 路并行预拉（旧串行逐片 await，几十片
            // 几十秒，拖动大半程靠本地抽帧）；路数
            // 克制不抢正式播放，失败单拉不重试。
            let started = Date()
            var ready = 0
            await withTaskGroup(of: Bool.self) { group in
                var nextIndex = 0
                while nextIndex < min(6, urls.count) {
                    let url = urls[nextIndex]
                    nextIndex += 1
                    group.addTask { @MainActor [weak self] in
                        guard let self,
                              self.identity == identity
                        else { return false }
                        return await self.sheetData(url) != nil
                    }
                }
                while let ok = await group.next() {
                    if ok { ready += 1 }
                    if Task.isCancelled {
                        group.cancelAll()
                        return
                    }
                    if nextIndex < urls.count {
                        let url = urls[nextIndex]
                        nextIndex += 1
                        group.addTask { @MainActor [weak self] in
                            guard let self,
                                  self.identity == identity
                            else { return false }
                            return await self.sheetData(url) != nil
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            AppDiagnosticStore.shared.appendSeekPreviewNote(
                "TheOtherDB雪碧图分片就绪 \(ready)/\(urls.count) "
                + "并行6路 耗时"
                + "\(Int(Date().timeIntervalSince(started) * 1000))ms")
        }
    }

    /// 同步缓存图：分片数据已预拉时拖动帧内解码裁切
    /// 直接上屏，不等异步任务（拖动跟手的关键）。
    /// 解码整图进小 LRU，同片内后续桶只裁切。
    func cachedPreviewImage(seconds: Double) -> PlatformImage? {
        guard hasSprite, seconds.isFinite, seconds >= 0,
              let cue = cue(at: seconds)
        else { return nil }
        if let sheet = sheetCache[cue.imageURL] {
            touchSheet(cue.imageURL)
            return croppedImage(cue: cue, sheet: sheet)
        }
        guard let data = sheetDataCache[cue.imageURL],
              let sheet = Self.decodeSheet(data)
        else { return nil }
        storeSheet(sheet, url: cue.imageURL)
        return croppedImage(cue: cue, sheet: sheet)
    }

    private static func decodeSheet(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func touchSheet(_ url: URL) {
        sheetOrder.removeAll { $0 == url }
        sheetOrder.append(url)
    }

    private func storeSheet(_ image: CGImage, url: URL) {
        sheetCache[url] = image
        touchSheet(url)
        // 解码 LRU 上限 6 片（竖条约 11MB/片，约
        // 66MB 封顶）；压缩数据全集常驻另算。
        while sheetOrder.count > 6 {
            sheetCache.removeValue(
                forKey: sheetOrder.removeFirst())
        }
    }

    private func storeSheetData(_ data: Data, url: URL) {
        if let old = sheetDataCache[url] {
            sheetDataBytes -= old.count
            sheetDataOrder.removeAll { $0 == url }
        }
        sheetDataCache[url] = data
        sheetDataOrder.append(url)
        sheetDataBytes += data.count
        // 压缩数据上限 64 片/48MB，先到为准淘汰最旧。
        while sheetDataOrder.count > 64
            || sheetDataBytes > 48 * 1024 * 1024 {
            let evicted = sheetDataOrder.removeFirst()
            if let old = sheetDataCache.removeValue(
                forKey: evicted) {
                sheetDataBytes -= old.count
            }
        }
    }

    /// 服务器预览图（优先于本地抽帧）；无 cue/拉图失败
    /// 回 nil，调用方走本地兜底。
    func previewImage(seconds: Double) async -> PlatformImage? {
        if let cached = cachedPreviewImage(seconds: seconds) {
            logServerHit(seconds: seconds)
            return cached
        }
        guard hasSprite, seconds.isFinite, seconds >= 0,
              let cue = cue(at: seconds) else { return nil }
        guard let sheet = await sheetImage(cue.imageURL) else {
            return nil
        }
        let image = croppedImage(cue: cue, sheet: sheet)
        if image != nil { logServerHit(seconds: seconds) }
        return image
    }

    private func logServerHit(seconds: Double) {
        guard !loggedServerHit else { return }
        loggedServerHit = true
        AppDiagnosticStore.shared.appendSeekPreviewNote(
            "TheOtherDB服务器预览命中 \(Int(seconds))s")
    }

    private func croppedImage(
        cue: TheOtherDBSpriteCue, sheet: CGImage
    ) -> PlatformImage? {
        let cropped: CGImage?
        if cue.crop.width > 0, cue.crop.height > 0 {
            // 横/竖条转置 + 过半交集（resolveCrop）：
            // 竖条整图配横条 xywh 时旧交集钳制恒 nil，
            // 只剩每片首帧能裁（2026-12-25 诊断）。
            cropped = TheOtherDBService.resolveCrop(
                cue.crop, sheetWidth: sheet.width,
                sheetHeight: sheet.height)
                .flatMap { sheet.cropping(to: $0) }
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

    /// 分片压缩数据：在途合并只拉一次，拉到存数据
    /// 缓存（全集常驻）；失败记一次诊断。
    private func sheetData(_ url: URL) async -> Data? {
        if let cached = sheetDataCache[url] { return cached }
        if let inFlight = sheetTasks[url] {
            return await inFlight.value
        }
        let identity = self.identity
        let task = Task<Data?, Never> { @MainActor [weak self] in
            // 落盘缓存优先（预热/跨集/跨会话复用），
            // 未命中单拉并落盘。
            let fetched = await TheOtherDBSheetDiskCache
                .load(url)
            guard let self, self.identity == identity
            else { return nil }
            self.sheetTasks.removeValue(forKey: url)
            guard let data = fetched.data,
                  Self.decodeSheet(data) != nil
            else {
                if self.loggedSheetFailures.insert(url).inserted {
                    AppDiagnosticStore.shared.appendSeekPreviewNote(
                        "TheOtherDB雪碧图分片失败 "
                        + "\(fetched.status.map { "HTTP\($0)" } ?? "网络/解码")"
                        + " 本地抽帧兜底")
                }
                return nil
            }
            self.storeSheetData(data, url: url)
            return data
        }
        sheetTasks[url] = task
        return await task.value
    }

    private func sheetImage(_ url: URL) async -> CGImage? {
        if let cached = sheetCache[url] {
            touchSheet(url)
            return cached
        }
        guard let data = await sheetData(url),
              let image = Self.decodeSheet(data)
        else { return nil }
        storeSheet(image, url: url)
        return image
    }
}
