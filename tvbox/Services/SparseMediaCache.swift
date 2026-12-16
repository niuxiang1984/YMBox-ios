import Foundation
import Network
#if os(iOS)
import UIKit
#endif

/// 全资源落盘缓存（用户 2026-12-14：所有资源都可以缓存，
/// 暂停切后台回来应秒播）：直链/网盘（spider 回环）/远程
/// 直链统一经本机代理 Range 稀疏落盘——4MB 一块存
/// Caches/PrebufferCache/sparse/<集键哈希>/，索引即块文件
/// 本身 + meta.json（总长/ETag/类型/最近使用）。代理应答
/// 先查块命中直喂，未命中向上游 Range 拉一块、边喂边落盘；
/// 上游不支持 Range（回 200 整文件）/无总长/探活失败则
/// fail-open 原样转发不缓存，绝不为缓存拖垮播放。
/// HLS 仍走分片落盘（segments/），本类负责其暂停预拉与
/// 进度条缓存区间统计。缓存上限 = 预缓冲设置（Wi-Fi/蜂窝），
/// 超限按最旧集/文件淘汰，当前播放集不淘汰；写块前查
/// 全局占用与磁盘余量，超限只转发不落盘。
final class SparseMediaCache: @unchecked Sendable {
    static let shared = SparseMediaCache()

    static let blockSize: Int64 = 4 * 1024 * 1024

    struct Context {
        var key: String            // 集键哈希（目录名）
        var identity: String       // 集身份原文（诊断/校验）
        var upstream: String       // 直链上游或 HLS 原 playlist
        var headers: [String: String]
        var isHLS: Bool
        var playlistProxyURL: String?
        var limitBytes: Int64
    }

    private struct Meta: Codable {
        var total: Int64
        var etag: String?
        var contentType: String
        var lastAccess: Double
        var identity: String
    }

    private let lock = NSLock()
    private var contexts: [String: Context] = [:]
    private var contextOrder: [String] = []
    private var validatedUpstream: [String: String] = [:]
    private var uncacheableUpstream: [String: String] = [:]
    private var hlsSegments: [String: [String]] = [:]
    private var hlsDurations: [String: [Double]] = [:]
    private var materializedBlocks: [String: Set<Int64>] = [:]
    private var currentKey: String?
    private var approxTotalBytes: Int64 = -1
    private var lastEvictScanAt = Date.distantPast
    private var hitBytes: Int64 = 0
    private var missBytes: Int64 = 0
    private var prefetchTask: Task<Void, Never>?
    private var prefetchKey: String?
    private var prefetchState = "未预拉"
    /// 预载优先闸门：详情预载/预载下一集/备机 load 期间
    /// 暂停缓存预拉，防抢上游连接致预拉片头 0KB、备机
    /// load 拖到十几秒。计数嵌套，归零恢复被挂起的预拉。
    private var preloadPriorityCount = 0
    private var preloadPriorityGeneration = 0
    private var preloadPriorityWatchdog: Task<Void, Never>?
    private var suspendedPrefetch: (proxyURL: String?, fraction: Double,
                                    playing: Bool)?
    private var lastPrefetchRequest: (proxyURL: String?, fraction: Double,
                                      playing: Bool)?
    /// 连续预缓存（用户 2026-12-14：从播放点一直往前连续
    /// 缓存，不是一段一段）：单流顺序拉取。2026-12-15 改
    /// 全速策略：首帧后立即网速拉满到上限/集尾，拉完即停
    /// （射频突发后闲置，比全程限速慢拉更省电）；仅播放
    /// 缓冲不足/卡顿时自动让路降速，暂停全速，低电量
    /// 播放限速。anchor 为本轮连续起点，缓存条只画
    /// anchor 起的连续区间，散段不画，条连贯增长。
    private var prefetchPlaying = false
    /// 播放健康度（播放器上报）：缓冲领先墙钟秒数与是否
    /// 卡顿/重缓冲，决定全速还是让路降速。
    private var playbackBufferAheadSeconds: Double?
    private var playbackStruggling = false
    /// 当前倍速（播放器上报）：>=1.5x 时播放吃带宽/解码
    /// 翻倍，预缓存改自适应全速——领先充足不限速、掉到
    /// 阈值下立即让路（见 throttleModeLocked），防 2x
    /// 音画不同步又不牺牲源快时的缓存速度。
    private var playbackRate: Double = 1
    private var lastThrottleMode = "全速"
    /// 让路滞回：1x 领先 <12 秒进让路、>20 秒回全速；
    /// >=1.5x 提前到 <16 进、>24 回（自适应全速）。
    /// 旧版单阈值 10 秒，领先在 9.7↔11.7 间每 2 秒
    /// 全速/让路横跳（2026-12-15 诊断），全速突发抢
    /// spider 上游致播放卡帧几下再恢复。
    private var throttleYielding = false
    /// seek/重启后全速宽限截止：seek 瞬间 bufferedPosition
    /// 还是旧位置、phase 必经 seeking/rebuffering，健康度
    /// 必然报「缓冲领先 0 + 卡顿」，旧版据此把新锚点预
    /// 缓存压到 0.5~2MB/s 让路档，滑到新位置缓存很慢
    /// 很慢（用户 2026-12-15）。宽限内忽略让路判定全速
    /// 拉，缓冲真跟不上宽限过后自然回到让路档。
    private var seekGraceUntil = Date.distantPast
    private var prefetchGeneration = 0
    private var continuousAnchor: [String: Double] = [:]
    private var continuousFrontier: Double = 0
    private var prefetchFetchedBytes: Int64 = 0
    /// 连续预缓存累计拉取（耗电诊断专用口径：只计连续流
    /// 自己拉的字节，不混正式播放/备机经代理的 miss）。
    private var cumulativeContinuousFetchedBytes: Int64 = 0
    private var prefetchCompletedKey: String?
    private var prefetchStartedAt: Date?
    /// 块级单飞：同集同块并发请求（引擎多路 Range/预拉/
    /// 抽帧）合并为一次上游拉取，等待者吃同一结果；
    /// 首拉者边收边喂，其余等整块落盘后读切片。
    private var inflightBlocks: [String: (token: UUID,
        task: Task<BlockFetchOutcome, Never>)] = [:]
    private var blockFailureCount = 0
    private var blockCancelCount = 0
    private var blockRetryCount = 0

    struct BlockFetchOutcome {
        var http: HTTPURLResponse?
        var data: Data
        var errorCode: Int?
        var cancelled: Bool
        var isSuccess: Bool {
            http?.statusCode == 206 || (http == nil && !data.isEmpty)
        }
    }
    #if os(iOS)
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif

    private init() {}

    // MARK: - 目录

    nonisolated static var sparseDirectory: URL {
        PrebufferCacheService.cacheDirectory
            .appendingPathComponent("sparse", isDirectory: true)
    }

    private func episodeDirectory(_ key: String) -> URL {
        Self.sparseDirectory.appendingPathComponent(key, isDirectory: true)
    }

    private func blockURL(_ key: String, _ index: Int64) -> URL {
        episodeDirectory(key)
            .appendingPathComponent("block-\(index).bin")
    }

    // MARK: - 上下文登记（代理改写时由 PrebufferCacheService 调）

    func register(identity: String, upstream: String,
                  headers: [String: String], isHLS: Bool,
                  playlistProxyURL: String?, limitBytes: Int64) -> String {
        let key = PrebufferCacheService.cacheKey(for: identity)
        lock.lock()
        contexts[key] = Context(key: key, identity: identity,
                                upstream: upstream, headers: headers,
                                isHLS: isHLS,
                                playlistProxyURL: playlistProxyURL,
                                limitBytes: limitBytes)
        contextOrder.removeAll { $0 == key }
        contextOrder.append(key)
        while contextOrder.count > 16 {
            let old = contextOrder.removeFirst()
            if old != currentKey { contexts.removeValue(forKey: old) }
        }
        currentKey = key
        lock.unlock()
        return key
    }

    func context(forKey key: String) -> Context? {
        lock.lock(); defer { lock.unlock() }
        return contexts[key]
    }

    /// 从代理地址解析集键（k 参数）。
    static func cacheKey(fromProxyURL urlString: String?) -> String? {
        guard let urlString,
              let components = URLComponents(string: urlString) else {
            return nil
        }
        return components.queryItems?.first { $0.name == "k" }?.value
    }

    func noteHLSPlaylist(key: String, segmentUpstreams: [String],
                         durations: [Double] = []) {
        guard !segmentUpstreams.isEmpty else { return }
        lock.lock()
        hlsSegments[key] = segmentUpstreams
        if durations.count == segmentUpstreams.count {
            hlsDurations[key] = durations
        }
        lock.unlock()
    }

    // MARK: - meta

    private func loadMeta(_ key: String) -> Meta? {
        let url = episodeDirectory(key).appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Meta.self, from: data)
    }

    private func saveMeta(_ key: String, _ meta: Meta) {
        let dir = episodeDirectory(key)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: dir.appendingPathComponent("meta.json"),
                            options: .atomic)
        }
    }

    private func touchMeta(_ key: String) {
        guard var meta = loadMeta(key) else { return }
        meta.lastAccess = Date().timeIntervalSince1970
        saveMeta(key, meta)
    }

    // MARK: - 校验（跨会话复用防串片）

    /// 首次用某上游地址服务前探活：Range bytes=0-0 取总长/
    /// ETag，与已存 meta 比对，不一致整集作废重拉；上游回
    /// 200（不支持 Range）或无总长判不可缓存，调用方
    /// fail-open 原样转发。同上游已校验过直接放行（不重复
    /// 探活抢连接）。返回 meta（可缓存）或 nil（不可缓存）。
    func validate(key: String, upstream: URL,
                  headers: [String: String]) async -> (total: Int64, contentType: String)? {
        lock.lock()
        let already = validatedUpstream[key] == upstream.absoluteString
        let uncacheable = uncacheableUpstream[key] == upstream.absoluteString
        lock.unlock()
        if uncacheable { return nil }
        // 集键已含源+剧+线+集+集地址+清晰度，meta 总长可
        // 跨上游地址复用：spider 地址每次解析 uuid/pst 都变，
        // 旧版按地址判已校验恒不命中、每集必探活，探活与
        // 正式播放/备机抢 spider 单连接超时 20 秒，预缓存
        // 恒 0MB、备机 load 被堵。块拉取仍逐块验 206/字节数，
        // 串片风险由集键+块校验兜底。
        if let meta = loadMeta(key), meta.total > 0 {
            lock.lock()
            validatedUpstream[key] = upstream.absoluteString
            lock.unlock()
            return (meta.total, meta.contentType)
        }
        _ = already
        var request = URLRequest(url: upstream)
        // 探活封顶 8 秒：旧版 20 秒与片头预拉再叠 20 秒，
        // 预载下一集 41 秒预拉 0KB 即此。
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        // 探活不用 bytes=0-0：部分网盘代理对 1 字节 Range
        // 挂起/拒答；拉首 1MB 顺带暖连接，Content-Range
        // 总长口径不变。
        request.setValue("bytes=0-1048575", forHTTPHeaderField: "Range")
        let probeStartedAt = Date()
        let probeResult = await RangeBlockFetcher.fetchDetailed(
            request: request, cap: 1024 * 1024, onChunk: nil)
        guard let http = probeResult.http else {
            // 探活失败先查片头预拉留下的 headmeta 总长：
            // 有总长即可按块拉取验 206，不因一次探活超时
            // 整集放弃缓存。
            if let total = headMetaTotal(upstream: upstream), total > 0 {
                let identity = context(forKey: key)?.identity ?? key
                saveMeta(key, Meta(
                    total: total, etag: nil,
                    contentType: "application/octet-stream",
                    lastAccess: Date().timeIntervalSince1970,
                    identity: identity))
                lock.lock()
                validatedUpstream[key] = upstream.absoluteString
                lock.unlock()
                log("缓存探活失败 用片头总长继续缓存 total=\(total / 1024 / 1024)MB")
                return (total, "application/octet-stream")
            }
            // 探活失败不判死刑（可能瞬时断网）：本次不缓存，
            // 下次请求再探；正式转发由调用方 fail-open。
            log("缓存探活失败 本次直转不缓存 error=\(probeResult.errorCode.map(String.init) ?? "无") 耗时\(Int(Date().timeIntervalSince(probeStartedAt) * 1000))ms")
            return nil
        }
        var total: Int64 = 0
        if http.statusCode == 206,
           let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let tail = cr.split(separator: "/").last,
           let value = Int64(tail) {
            total = value
        }
        guard total > 0 else {
            lock.lock()
            uncacheableUpstream[key] = upstream.absoluteString
            lock.unlock()
            log("上游不支持Range/无总长 不缓存直转 status=\(http.statusCode)")
            return nil
        }
        let etag = http.value(forHTTPHeaderField: "ETag")
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
            ?? "application/octet-stream"
        if let old = loadMeta(key),
           old.total != total
            || (old.etag != nil && etag != nil && old.etag != etag) {
            // 同集键但文件已变（换源/换清晰度串片风险）：
            // 整集作废，绝不混喂旧块。
            log("缓存校验不一致 整集作废重拉 旧总长\(old.total) 新总长\(total)")
            purgeEpisodeFiles(key)
        }
        let identity = context(forKey: key)?.identity ?? key
        saveMeta(key, Meta(total: total, etag: etag,
                           contentType: contentType,
                           lastAccess: Date().timeIntervalSince1970,
                           identity: identity))
        seedHeadBlocks(key: key, upstream: upstream, total: total)
        lock.lock()
        validatedUpstream[key] = upstream.absoluteString
        lock.unlock()
        return (total, contentType)
    }

    /// 片头预拉 headmeta 总长（探活失败兜底）。
    private func headMetaTotal(upstream: URL) -> Int64? {
        let headKey = PrebufferCacheService.cacheKey(
            for: upstream.absoluteString)
        let url = PrebufferCacheService.headsDirectory
            .appendingPathComponent(headKey + ".headmeta")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let total = (object["total"] as? NSNumber)?.int64Value,
              total > 0 else { return nil }
        return total
    }

    /// 预载片头（heads/*.head）按块切入稀疏缓存：详情预载/
    /// 预载下一集已拉的 8/16MB 不浪费，起播直接命中。
    private func seedHeadBlocks(key: String, upstream: URL, total: Int64) {
        let headKey = PrebufferCacheService.cacheKey(
            for: upstream.absoluteString)
        let headURL = PrebufferCacheService.headsDirectory
            .appendingPathComponent(headKey + ".head")
        guard let head = try? Data(contentsOf: headURL), !head.isEmpty
        else { return }
        var index: Int64 = 0
        while (index + 1) * Self.blockSize <= Int64(head.count),
              (index + 1) * Self.blockSize <= total {
            let start = Int(index * Self.blockSize)
            let slice = head.subdata(
                in: start..<(start + Int(Self.blockSize)))
            writeBlock(key: key, index: index, data: slice,
                       expected: Self.blockSize, countTowardLimit: false)
            index += 1
        }
    }

    // MARK: - 块读写

    func readBlockSlice(key: String, index: Int64,
                        offset: Int64, length: Int64) -> Data? {
        let url = blockURL(key, index)
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            let data = try handle.read(upToCount: Int(length))
            return (data?.count ?? 0) == Int(length) ? data : nil
        } catch {
            return nil
        }
    }

    func hasBlock(key: String, index: Int64, expected: Int64) -> Bool {
        let url = blockURL(key, index)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?
            .fileSize ?? -1
        return Int64(size) == expected
    }

    @discardableResult
    func writeBlock(key: String, index: Int64, data: Data,
                    expected: Int64, countTowardLimit: Bool = true) -> Bool {
        guard Int64(data.count) == expected else { return false }
        if hasBlock(key: key, index: index, expected: expected) {
            return true
        }
        if countTowardLimit, !canWrite(bytes: Int64(data.count), key: key) {
            return false
        }
        let dir = episodeDirectory(key)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent("block-\(index).tmp")
        let dst = blockURL(key, index)
        do {
            // 直写 tmp 再 move：.atomic 会再套一层临时文件
            // 写+rename，播放期每 4MB 一次纯多余 IO。
            try? FileManager.default.removeItem(at: tmp)
            FileManager.default.createFile(atPath: tmp.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tmp)
            try handle.write(contentsOf: data)
            try handle.close()
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        lock.lock()
        if approxTotalBytes >= 0 { approxTotalBytes += Int64(data.count) }
        lock.unlock()
        return true
    }

    func noteHit(bytes: Int64) {
        lock.lock(); hitBytes += bytes; lock.unlock()
    }

    func noteMiss(bytes: Int64) {
        lock.lock(); missBytes += bytes; lock.unlock()
    }

    func noteExternalWrite(bytes: Int64) {
        lock.lock()
        if approxTotalBytes >= 0 { approxTotalBytes += bytes }
        lock.unlock()
    }

    // MARK: - 预载优先闸门

    /// 预载优先租约：返回代次，end 时带回。闸门最长持有
    /// 20 秒——备机 load 曾超时 41 秒、片头拉取也可能久
    /// 挂，旧版计数闸门一直不归零，连续预缓存被停后永
    /// 不恢复（真机缓存条基本不动）。超时强制释放并恢
    /// 复预缓存，旧租约迟到 end 按代次忽略，不误关新闸门。
    @discardableResult
    func beginPreloadPriority() -> Int {
        lock.lock()
        if preloadPriorityCount == 0 {
            preloadPriorityGeneration += 1
            if prefetchTask != nil {
                suspendedPrefetch = lastPrefetchRequest
            }
        }
        preloadPriorityCount += 1
        let generation = preloadPriorityGeneration
        let first = preloadPriorityCount == 1
        lock.unlock()
        if first {
            // 预载解析/片头拉取期切后台同样保活；先 begin
            // 再 cancelPrefetch（其 end 只抵预缓存那一份）。
            BackgroundKeepAlive.shared.begin(.preload)
            cancelPrefetch(reason: "预载优先", keepSuspended: true)
            preloadPriorityWatchdog?.cancel()
            preloadPriorityWatchdog = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.forceReleasePreloadPriority(generation: generation)
            }
        }
        return generation
    }

    func endPreloadPriority(generation: Int) {
        lock.lock()
        guard generation == preloadPriorityGeneration,
              preloadPriorityCount > 0 else {
            lock.unlock()
            return
        }
        preloadPriorityCount -= 1
        var resume: (proxyURL: String?, fraction: Double, playing: Bool)?
        if preloadPriorityCount == 0 {
            BackgroundKeepAlive.shared.end(.preload)
            resume = suspendedPrefetch
            suspendedPrefetch = nil
            preloadPriorityWatchdog?.cancel()
            preloadPriorityWatchdog = nil
        }
        lock.unlock()
        if let resume {
            // 延迟 3 秒恢复：预载就绪提示弹出的同一刻
            // 连续预缓存全速恢复，与备机生产者/正式播放
            // 三路抢上游，画面卡帧两三下（用户
            // 2026-12-15）。期间新预载起闸则放弃恢复。
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled,
                      !self.isPreloadPriorityActive else { return }
                self.log("预载结束 恢复连续预缓存 起点\(Int(resume.fraction * 100))%")
                self.startPrefetch(proxyURL: resume.proxyURL,
                                   positionFraction: resume.fraction,
                                   playing: resume.playing)
            }
        }
    }

    private func forceReleasePreloadPriority(generation: Int) {
        lock.lock()
        guard generation == preloadPriorityGeneration,
              preloadPriorityCount > 0 else {
            lock.unlock()
            return
        }
        preloadPriorityCount = 0
        BackgroundKeepAlive.shared.end(.preload)
        preloadPriorityGeneration += 1
        let resume = suspendedPrefetch
        suspendedPrefetch = nil
        preloadPriorityWatchdog = nil
        lock.unlock()
        log("预载优先超20秒 强制恢复连续预缓存（预载继续后台跑）")
        if let resume {
            startPrefetch(proxyURL: resume.proxyURL,
                          positionFraction: resume.fraction,
                          playing: resume.playing)
        }
    }

    var isPreloadPriorityActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return preloadPriorityCount > 0
    }

    // MARK: - 块级单飞拉取

    /// 同块单飞：已有在途拉取直接等同一结果（streamed=false，
    /// 调用方从整块数据切所需段）；首拉者 streamed=true，
    /// onChunk 边收边喂。真失败重试 1 次；取消类错误
    /// （引擎断开/切集）不记失败、不重试。诊断只汇总计数，
    /// 不逐块刷屏。成功整块落盘（只存完整块）。
    func fetchBlock(key: String, index: Int64, expected: Int64,
                    upstream: URL, headers: [String: String],
                    onChunk: ((Data) -> Void)? = nil) async
        -> (outcome: BlockFetchOutcome, streamed: Bool) {
        if hasBlock(key: key, index: index, expected: expected),
           let data = try? Data(contentsOf: blockURL(key, index)),
           Int64(data.count) == expected {
            return (BlockFetchOutcome(http: nil, data: data,
                                      errorCode: nil, cancelled: false),
                    false)
        }
        let flightKey = "\(key)|\(index)"
        lock.lock()
        if let existing = inflightBlocks[flightKey] {
            lock.unlock()
            return (await existing.task.value, false)
        }
        let token = UUID()
        let task = Task<BlockFetchOutcome, Never> { [weak self] in
            guard let self else {
                return BlockFetchOutcome(http: nil, data: Data(),
                                         errorCode: nil, cancelled: true)
            }
            return await self.fetchBlockWithRetry(
                key: key, index: index, expected: expected,
                upstream: upstream, headers: headers, onChunk: onChunk)
        }
        inflightBlocks[flightKey] = (token, task)
        lock.unlock()
        let outcome = await task.value
        lock.lock()
        if inflightBlocks[flightKey]?.token == token {
            inflightBlocks.removeValue(forKey: flightKey)
        }
        lock.unlock()
        return (outcome, true)
    }

    private func fetchBlockWithRetry(
        key: String, index: Int64, expected: Int64,
        upstream: URL, headers: [String: String],
        onChunk: ((Data) -> Void)?) async -> BlockFetchOutcome {
        let blockStart = index * Self.blockSize
        var last = BlockFetchOutcome(http: nil, data: Data(),
                                     errorCode: nil, cancelled: false)
        for attempt in 0..<2 {
            if attempt > 0 {
                lock.lock(); blockRetryCount += 1; lock.unlock()
                // 重试不重复喂流：首拉已喂的部分由调用方按
                // 整块数据补齐缺口（forwarded 计数对账）。
            }
            var request = URLRequest(url: upstream)
            request.timeoutInterval = 30
            request.cachePolicy = .reloadIgnoringLocalCacheData
            for (name, value) in headers {
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.setValue(
                "bytes=\(blockStart)-\(blockStart + expected - 1)",
                forHTTPHeaderField: "Range")
            let result = await RangeBlockFetcher.fetchDetailed(
                request: request, cap: Int(expected), require206: true,
                onChunk: attempt == 0 ? onChunk : nil)
            last = BlockFetchOutcome(
                http: result.http, data: result.data,
                errorCode: result.errorCode,
                cancelled: result.errorCode == NSURLErrorCancelled)
            if last.cancelled {
                lock.lock(); blockCancelCount += 1; lock.unlock()
                return last
            }
            if last.http?.statusCode == 206,
               Int64(last.data.count) == expected {
                writeBlock(key: key, index: index, data: last.data,
                           expected: expected)
                return last
            }
        }
        lock.lock(); blockFailureCount += 1; lock.unlock()
        return last
    }

    /// 预载片头走稀疏缓存块：已落盘块直接复用计数，
    /// 缺块经单飞拉取落盘（含尾块供 MKV 索引探测），
    /// 不再与正式播放/缓存预拉重复拉同一片头。
    /// 返回已备字节数（片头+尾块），不可缓存返回 0。
    func prefetchHeadBlocks(identity: String, upstreamString: String,
                            headers: [String: String],
                            byteLimit: Int) async -> Int {
        guard let upstream = URL(string: upstreamString) else { return 0 }
        let key = PrebufferCacheService.cacheKey(for: identity)
        if context(forKey: key) == nil {
            _ = register(identity: identity, upstream: upstreamString,
                         headers: headers, isHLS: false,
                         playlistProxyURL: nil, limitBytes: 0)
        }
        guard let validated = await validate(
            key: key, upstream: upstream, headers: headers)
        else { return 0 }
        let total = validated.total
        let headBlocks = max(
            (Int64(byteLimit) + Self.blockSize - 1) / Self.blockSize, 1)
        var prepared: Int64 = 0
        var index: Int64 = 0
        while index < headBlocks, !Task.isCancelled {
            let expected = min(Self.blockSize,
                               total - index * Self.blockSize)
            guard expected > 0 else { break }
            if hasBlock(key: key, index: index, expected: expected) {
                prepared += expected
            } else {
                let (outcome, _) = await fetchBlock(
                    key: key, index: index, expected: expected,
                    upstream: upstream, headers: headers)
                if outcome.cancelled { return Int(prepared) }
                if Int64(outcome.data.count) == expected {
                    prepared += expected
                } else {
                    break
                }
            }
            index += 1
        }
        // 尾块（MKV Cues/时长探测常读尾部）。
        let lastIndex = (total - 1) / Self.blockSize
        if lastIndex >= headBlocks, !Task.isCancelled {
            let expected = min(Self.blockSize,
                               total - lastIndex * Self.blockSize)
            if hasBlock(key: key, index: lastIndex, expected: expected) {
                prepared += expected
            } else {
                let (outcome, _) = await fetchBlock(
                    key: key, index: lastIndex, expected: expected,
                    upstream: upstream, headers: headers)
                if Int64(outcome.data.count) == expected {
                    prepared += expected
                }
            }
        }
        return Int(prepared)
    }

    /// 写盘守卫：全局占用达上限或磁盘余量不足 1GB 时只
    /// 转发不落盘（先淘汰最旧非当前集腾位）。
    private func canWrite(bytes: Int64, key: String) -> Bool {
        let limit = context(forKey: key)?.limitBytes ?? 0
        if limit > 0 {
            var total = totalCachedBytes()
            if total + bytes > limit {
                evict(limitBytes: limit, protecting: key)
                total = totalCachedBytes()
            }
            if total + bytes > limit { return false }
        }
        if let available = try? PrebufferCacheService.cacheDirectory
            .resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage,
           available < 1024 * 1024 * 1024 {
            return false
        }
        return true
    }

    func totalCachedBytes() -> Int64 {
        lock.lock()
        let cached = approxTotalBytes
        lock.unlock()
        if cached >= 0 { return cached }
        let computed = Self.directorySize(PrebufferCacheService.cacheDirectory)
        lock.lock()
        approxTotalBytes = computed
        lock.unlock()
        return computed
    }

    private static func directorySize(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    // MARK: - 淘汰 / 删除

    /// 超上限按最旧淘汰：先整集（非当前集）后散文件
    /// （HLS 分片/片头），当前集块永不淘汰。
    func evict(limitBytes: Int64, protecting key: String?) {
        guard limitBytes > 0 else { return }
        // 耗电：达上限且当前集占满时淘汰删不掉任何东西，
        // 旧版每写一块都全目录扫描。30s 内只扫一次。
        lock.lock()
        let sinceScan = Date().timeIntervalSince(lastEvictScanAt)
        if sinceScan < 30, approxTotalBytes > limitBytes {
            lock.unlock()
            return
        }
        lastEvictScanAt = Date()
        lock.unlock()
        lock.lock()
        let key = key ?? currentKey
        lock.unlock()
        var total = Self.directorySize(PrebufferCacheService.cacheDirectory)
        guard total > limitBytes else {
            lock.lock(); approxTotalBytes = total; lock.unlock()
            return
        }
        let fm = FileManager.default
        // 整集按 meta 最近使用升序。
        let sparse = Self.sparseDirectory
        let episodeDirs = (try? fm.contentsOfDirectory(
            at: sparse, includingPropertiesForKeys: nil)) ?? []
        let sorted = episodeDirs
            .filter { $0.lastPathComponent != key }
            .sorted {
                (loadMeta($0.lastPathComponent)?.lastAccess ?? 0)
                    < (loadMeta($1.lastPathComponent)?.lastAccess ?? 0)
            }
        for dir in sorted {
            if total <= limitBytes { break }
            let size = Self.directorySize(dir)
            try? fm.removeItem(at: dir)
            total -= size
            lock.lock()
            validatedUpstream.removeValue(forKey: dir.lastPathComponent)
            lock.unlock()
        }
        // 散文件（分片/片头）按 mtime 升序。
        if total > limitBytes {
            var files: [(URL, Int64, Date)] = []
            for dir in [PrebufferCacheService.segmentsDirectory,
                        PrebufferCacheService.headsDirectory] {
                for item in (try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.fileSizeKey,
                                                 .contentModificationDateKey]))
                    ?? [] {
                    let values = try? item.resourceValues(
                        forKeys: [.fileSizeKey, .contentModificationDateKey])
                    files.append((item, Int64(values?.fileSize ?? 0),
                                  values?.contentModificationDate
                                      ?? .distantPast))
                }
            }
            for file in files.sorted(by: { $0.2 < $1.2 }) {
                if total <= limitBytes { break }
                try? fm.removeItem(at: file.0)
                total -= file.1
            }
        }
        lock.lock(); approxTotalBytes = max(total, 0); lock.unlock()
        log("缓存淘汰至\(total / 1024 / 1024)MB 上限\(limitBytes / 1024 / 1024)MB")
    }

    private func purgeEpisodeFiles(_ key: String) {
        let dir = episodeDirectory(key)
        let size = Self.directorySize(dir)
        try? FileManager.default.removeItem(at: dir)
        lock.lock()
        if approxTotalBytes >= 0 {
            approxTotalBytes = max(approxTotalBytes - size, 0)
        }
        validatedUpstream.removeValue(forKey: key)
        lock.unlock()
    }

    /// 删除单集影视缓存（切集删上一集调用；预载下一集
    /// 的缓存是另一集身份，不受影响）。含稀疏块、HLS
    /// 分片、预载片头/片尾、预览物化文件。只取消本集
    /// 预拉，不误停新集预拉。
    func deleteEpisode(identity: String, reason: String) {
        let key = PrebufferCacheService.cacheKey(for: identity)
        lock.lock()
        let ownPrefetch = prefetchKey == key
        if let suspended = suspendedPrefetch,
           Self.cacheKey(fromProxyURL: suspended.proxyURL) == key {
            suspendedPrefetch = nil
        }
        if let last = lastPrefetchRequest,
           Self.cacheKey(fromProxyURL: last.proxyURL) == key {
            lastPrefetchRequest = nil
        }
        lock.unlock()
        if ownPrefetch { cancelPrefetch(reason: reason) }
        var removed = Self.directorySize(episodeDirectory(key))
        purgeEpisodeFiles(key)
        lock.lock()
        let segments = hlsSegments.removeValue(forKey: key) ?? []
        hlsDurations.removeValue(forKey: key)
        uncacheableUpstream.removeValue(forKey: key)
        let ctx = contexts.removeValue(forKey: key)
        contextOrder.removeAll { $0 == key }
        if currentKey == key { currentKey = nil }
        lock.unlock()
        let fm = FileManager.default
        for segment in segments {
            let file = PrebufferCacheService.segmentsDirectory
                .appendingPathComponent(
                    PrebufferCacheService.cacheKey(for: segment) + ".seg")
            removed += Int64((try? file.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            try? fm.removeItem(at: file)
        }
        if let upstream = ctx?.upstream {
            let headKey = PrebufferCacheService.cacheKey(for: upstream)
            for suffix in [".head", ".tail", ".headmeta"] {
                try? fm.removeItem(
                    at: PrebufferCacheService.headsDirectory
                        .appendingPathComponent(headKey + suffix))
            }
        }
        try? FileManager.default.removeItem(at: previewFileURL(key))
        lock.lock()
        materializedBlocks.removeValue(forKey: key)
        continuousAnchor.removeValue(forKey: key)
        lock.unlock()
        log("删除本集影视缓存 \(reason) 释放\(removed / 1024 / 1024)MB")
    }

    /// 启动清理：开关开时上次会话（返回退出未删净/后台被
    /// 彻底关闭）全部影视资源缓存整清；开关关保留复用。
    func handleLaunchCleanup() {
        guard AppSettings.prebufferClearOnClose else {
            log("启动保留影视缓存（退出删除开关关）")
            return
        }
        clearAll(reason: "启动清理上次会话")
    }

    /// 删除全部影视资源缓存：只清 PrebufferCache 目录
    /// （所有集稀疏块/HLS 分片/预载片头片尾）与预览
    /// 物化临时文件。TMDB 海报/Logo/匹配、弹幕、图片、
    /// 详情缓存不在此目录，不受影响；下载文件亦然。
    func clearAll(reason: String) {
        cancelPrefetch(reason: reason)
        let size = Self.directorySize(PrebufferCacheService.cacheDirectory)
        try? FileManager.default.removeItem(
            at: PrebufferCacheService.cacheDirectory)
        let tmp = FileManager.default.temporaryDirectory
        for item in (try? FileManager.default
            .contentsOfDirectory(atPath: tmp.path)) ?? []
        where item.hasPrefix("ymbox-cache-preview-") {
            try? FileManager.default.removeItem(
                at: tmp.appendingPathComponent(item))
        }
        lock.lock()
        approxTotalBytes = 0
        validatedUpstream.removeAll()
        uncacheableUpstream.removeAll()
        hlsSegments.removeAll()
        hlsDurations.removeAll()
        contexts.removeAll()
        contextOrder.removeAll()
        materializedBlocks.removeAll()
        continuousAnchor.removeAll()
        prefetchCompletedKey = nil
        suspendedPrefetch = nil
        lastPrefetchRequest = nil
        currentKey = nil
        lock.unlock()
        log("删除全部影视缓存 \(reason) 释放\(size / 1024 / 1024)MB"
            + "（TMDB/弹幕/图片缓存保留）")
    }

    // MARK: - 进度条缓存区间（实际落盘）

    /// 缓存条显示区间：只画从播放点（连续预缓存 anchor）
    /// 起的连续已缓存段，整条连起来；散段（引擎探针/抽帧
    /// 落的孤块）不画。anchor 块未落盘时在 ±2 块内找正式
    /// 播放已落盘的连续段先画（时间比例与字节比例因 VBR
    /// 有偏差，旧版 anchor 块缺失整条不画、看着没预缓存）。
    func cachedFractions(proxyURL: String?) -> [ClosedRange<Double>] {
        guard let key = Self.cacheKey(fromProxyURL: proxyURL),
              let ctx = context(forKey: key) else { return [] }
        lock.lock()
        let anchor = continuousAnchor[key]
        lock.unlock()
        guard let anchor else { return [] }
        if ctx.isHLS {
            lock.lock()
            let segments = hlsSegments[key] ?? []
            let durations = hlsDurations[key] ?? []
            lock.unlock()
            guard !segments.isEmpty else { return [] }
            let weights = durations.count == segments.count
                && durations.reduce(0, +) > 0
                ? durations
                : [Double](repeating: 1, count: segments.count)
            let totalWeight = weights.reduce(0, +)
            let onDisk = Set((try? FileManager.default
                .contentsOfDirectory(
                    atPath: PrebufferCacheService
                        .segmentsDirectory.path)) ?? [])
            var cursor = 0.0
            var startIndex: Int?
            var startFraction = 0.0
            for (index, _) in segments.enumerated() {
                let segStart = cursor / totalWeight
                cursor += weights[index]
                if anchor < cursor / totalWeight {
                    startIndex = index
                    startFraction = segStart
                    break
                }
            }
            guard let anchorIndex = startIndex else { return [] }
            func exists(_ index: Int) -> Bool {
                onDisk.contains(
                    PrebufferCacheService.cacheKey(for: segments[index])
                        + ".seg")
            }
            var start = anchorIndex
            if !exists(start) {
                guard let found = [1, -1, 2, -2].compactMap({ offset -> Int? in
                    let candidate = anchorIndex + offset
                    return segments.indices.contains(candidate)
                        && exists(candidate) ? candidate : nil
                }).first else { return [] }
                start = found
                startFraction = weights[..<start].reduce(0, +) / totalWeight
            }
            var endFraction = startFraction
            var weightCursor = weights[..<start].reduce(0, +)
            for index in start..<segments.count {
                if !exists(index) { break }
                weightCursor += weights[index]
                endFraction = min(weightCursor / totalWeight, 1.0)
            }
            guard endFraction > startFraction else { return [] }
            return [startFraction...endFraction]
        }
        guard let meta = loadMeta(key), meta.total > 0 else { return [] }
        let anchorByte = Int64(min(max(anchor, 0), 1)
            * Double(meta.total))
        let anchorIndex = anchorByte / Self.blockSize
        func expected(_ index: Int64) -> Int64 {
            min(Self.blockSize, meta.total - index * Self.blockSize)
        }
        func present(_ index: Int64) -> Bool {
            index >= 0 && expected(index) > 0
                && hasBlock(key: key, index: index,
                            expected: expected(index))
        }
        var index = anchorIndex
        if !present(index) {
            guard let found = [Int64(1), -1, 2, -2].first(where: {
                present(anchorIndex + $0)
            }) else { return [] }
            index = anchorIndex + found
        }
        let startByte = index * Self.blockSize
        var endByte = startByte
        while present(index) {
            endByte = index * Self.blockSize + expected(index)
            index += 1
            if endByte >= meta.total { break }
        }
        guard endByte > startByte else { return [] }
        return [Double(startByte) / Double(meta.total)
            ... Double(endByte) / Double(meta.total)]
    }

    /// 全部落盘区间（含散段，预览命中判定用，不上缓存条）。
    func allCachedFractions(proxyURL: String?) -> [ClosedRange<Double>] {
        guard let key = Self.cacheKey(fromProxyURL: proxyURL),
              let ctx = context(forKey: key) else { return [] }
        if ctx.isHLS {
            lock.lock()
            let segments = hlsSegments[key] ?? []
            let durations = hlsDurations[key] ?? []
            lock.unlock()
            guard !segments.isEmpty else { return [] }
            // 按 EXTINF 时长累计映射（无时长退化为等分估算）：
            // 缓存条长度 = 已落盘分片时长占总时长比例。
            let weights = durations.count == segments.count
                && durations.reduce(0, +) > 0
                ? durations
                : [Double](repeating: 1, count: segments.count)
            let totalWeight = weights.reduce(0, +)
            let onDisk = Set((try? FileManager.default
                .contentsOfDirectory(
                    atPath: PrebufferCacheService
                        .segmentsDirectory.path)) ?? [])
            var ranges: [ClosedRange<Double>] = []
            var runStart: Double?
            var cursor = 0.0
            for (index, segment) in segments.enumerated() {
                let exists = onDisk.contains(
                    PrebufferCacheService.cacheKey(for: segment)
                        + ".seg")
                let segStart = cursor / totalWeight
                cursor += weights[index]
                let segEnd = cursor / totalWeight
                if exists, runStart == nil { runStart = segStart }
                if !exists, let start = runStart {
                    ranges.append(start...segStart)
                    runStart = nil
                }
                if index == segments.count - 1, let start = runStart {
                    ranges.append(start...min(segEnd, 1.0))
                }
            }
            return ranges
        }
        guard let meta = loadMeta(key), meta.total > 0 else { return [] }
        let dir = episodeDirectory(key)
        let items = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var blocks: [(index: Int64, size: Int64)] = []
        for item in items where item.lastPathComponent.hasPrefix("block-")
            && item.pathExtension == "bin" {
            let name = item.deletingPathExtension().lastPathComponent
            guard let index = Int64(name.dropFirst(6)) else { continue }
            let size = Int64((try? item.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            blocks.append((index, size))
        }
        var ranges: [ClosedRange<Double>] = []
        var runStartByte: Int64?
        var runEndByte: Int64 = 0
        for block in blocks.sorted(by: { $0.index < $1.index }) {
            let start = block.index * Self.blockSize
            let end = min(start + block.size, meta.total)
            if let runStart = runStartByte, start <= runEndByte {
                runEndByte = max(runEndByte, end)
                _ = runStart
            } else {
                if let runStart = runStartByte {
                    ranges.append(Double(runStart) / Double(meta.total)
                        ... Double(runEndByte) / Double(meta.total))
                }
                runStartByte = start
                runEndByte = end
            }
        }
        if let runStart = runStartByte {
            ranges.append(Double(runStart) / Double(meta.total)
                ... Double(runEndByte) / Double(meta.total))
        }
        return ranges
    }

    // MARK: - 连续预缓存

    /// 连续预缓存：首帧后从播放点单流顺序全速向前拉到
    /// 上限/集尾，播放/暂停都继续（缓冲不足自动让路
    /// 降速、暂停全速）；seek 后 forceRestart 从新位置重新连续
    /// 拉，已缓存块跳过不重拉。预载下一集期间闸门挂起
    /// 让路。开关关不拉。切后台申请有限后台时间，系统
    /// 回收即停，回前台由播放器再次调用续拉。
    func startPrefetch(proxyURL: String?, positionFraction: Double,
                       playing: Bool = false,
                       forceRestart: Bool = false) {
        guard AppSettings.prebufferToFile,
              let key = Self.cacheKey(fromProxyURL: proxyURL),
              let ctx = context(forKey: key) else {
            // 缓存条一直不动定位：记守卫失败原因
            // （用户 2026-12-16 百度原画无缓存条）。
            let reason = "连续预缓存未启动 开关\(AppSettings.prebufferToFile) "
                + "k\(Self.cacheKey(fromProxyURL: proxyURL) != nil) "
                + "ctx\(Self.cacheKey(fromProxyURL: proxyURL).flatMap { context(forKey: $0) } != nil)"
            lock.lock()
            let changed = prefetchState != reason
            prefetchState = reason
            lock.unlock()
            if changed { log(reason) }
            return
        }
        let fraction = min(max(positionFraction, 0), 1)
        lock.lock()
        lastPrefetchRequest = (proxyURL, fraction, playing)
        if preloadPriorityCount > 0 {
            // 预载进行中：挂起待闸门归零恢复，不抢连接。
            suspendedPrefetch = (proxyURL, fraction, playing)
            lock.unlock()
            return
        }
        if prefetchKey == key, prefetchTask != nil {
            // 同集连续流已在跑：只切换限速档（播放/暂停），
            // seek 到远处才重启换 anchor，避免反复断流。
            // 播放点已越过连续前沿 1% 以上（限速追不上
            // 2 倍速播放点）也重启到播放点重新向前拉，
            // 不然一直在播放点后面补、缓存条看着不动。
            prefetchPlaying = playing
            let anchor = continuousAnchor[key] ?? fraction
            let overtaken = fraction > continuousFrontier + 0.01
            if (!forceRestart && !overtaken)
                || (forceRestart && abs(fraction - anchor) < 0.002) {
                // anchor 跟随播放点（不越过前沿）：缓存条
                // 从当前点向连续前沿画，增长可见。
                if fraction > anchor {
                    continuousAnchor[key] = min(fraction, continuousFrontier)
                }
                lock.unlock()
                return
            }
        }
        if prefetchTask == nil, prefetchCompletedKey == key,
           !forceRestart,
           fraction <= continuousFrontier + 0.01 {
            // 本轮已完成/达上限且播放点没越过前沿：播放器
            // 5 秒自愈轮询不反复重启刷日志。
            lock.unlock()
            return
        }
        prefetchTask?.cancel()
        prefetchGeneration += 1
        let generation = prefetchGeneration
        prefetchKey = key
        prefetchPlaying = playing
        continuousAnchor[key] = fraction
        continuousFrontier = fraction
        prefetchFetchedBytes = 0
        prefetchCompletedKey = nil
        prefetchStartedAt = Date()
        prefetchState = "连续预缓存中"
        // (重)启动即全速宽限 15 秒：seek 后立即全速，不被
        // seek 瞬间的假卡顿/零缓冲健康度压到让路档；5 秒
        // 自愈轮询在跑时不重启，宽限不会被无限续命。
        seekGraceUntil = Date().addingTimeInterval(15)
        // 旧锚点在途块取消：fetchBlock 是非结构化 Task，
        // 取消 prefetchTask 停不掉已在拉的旧块，旧块与
        // 引擎 seek 新流、新锚点预缓存三路抢 spider 单
        // 连接。只取消远离新锚点的块（引擎已离开旧位置，
        // 等待者吃 cancelled 静默收尾）；锚点附近 ±3 块
        // 可能是引擎新位置正在等的，保留单飞共享。
        var staleFlights: [Task<BlockFetchOutcome, Never>] = []
        if let total = loadMeta(key)?.total, total > 0 {
            let anchorBlock = Int64(fraction * Double(total))
                / Self.blockSize
            for (flightKey, flight) in inflightBlocks {
                let parts = flightKey.split(separator: "|")
                guard parts.count == 2, String(parts[0]) == key,
                      let index = Int64(parts[1]),
                      abs(index - anchorBlock) > 3 else { continue }
                staleFlights.append(flight.task)
                inflightBlocks.removeValue(forKey: flightKey)
            }
        }
        lock.unlock()
        staleFlights.forEach { $0.cancel() }
        beginBackgroundTaskIfNeeded()
        log("连续预缓存启动 \(ctx.isHLS ? "HLS" : "直链") 起点\(Int(fraction * 100))% \(playing ? "播放全速" : "暂停全速")\(forceRestart ? " seek宽限全速15s" : "") 上限\(ctx.limitBytes / 1024 / 1024)MB")
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            if ctx.isHLS {
                await self.prefetchHLS(ctx: ctx,
                                       positionFraction: fraction)
            } else {
                await self.prefetchDirect(ctx: ctx,
                                          positionFraction: fraction)
            }
            self.finishPrefetch(key: key, generation: generation)
        }
    }

    func cancelPrefetch(reason: String, keepSuspended: Bool = false) {
        lock.lock()
        let had = prefetchTask != nil
        prefetchGeneration += 1
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchKey = nil
        if !keepSuspended { suspendedPrefetch = nil }
        if had { prefetchState = "已停（\(reason)）" }
        prefetchCompletedKey = nil
        lock.unlock()
        endBackgroundTaskIfNeeded()
        if had { log("连续预缓存停止 \(reason)") }
    }

    private func finishPrefetch(key: String, generation: Int) {
        lock.lock()
        // seek 重启后旧任务迟到收尾不得清新任务引用。
        guard prefetchGeneration == generation else {
            lock.unlock()
            return
        }
        if prefetchKey == key {
            prefetchTask = nil
            prefetchKey = nil
            if prefetchState == "连续预缓存中" {
                prefetchState = "连续预缓存完成/达上限"
            }
            if prefetchState.contains("完成")
                || prefetchState.contains("达上限") {
                prefetchCompletedKey = key
            }
        }
        lock.unlock()
        endBackgroundTaskIfNeeded()
        lock.lock()
        let fetched = prefetchFetchedBytes
        let elapsed = prefetchStartedAt.map {
            max(Date().timeIntervalSince($0), 0.1)
        } ?? 0.1
        let frontier = continuousFrontier
        lock.unlock()
        log("连续预缓存结束 已连续到\(Int(frontier * 100))% 本轮拉取\(fetched / 1024 / 1024)MB 全速均速\(String(format: "%.1f", Double(fetched) / 1048576 / elapsed))MB/s 完成耗时\(String(format: "%.1f", elapsed))s 现有缓存\(totalCachedBytes() / 1024 / 1024)MB")
    }

    /// 播放器上报播放健康度：缓冲领先（墙钟秒，已按倍速
    /// 折算）与卡顿/重缓冲状态。模式变化记诊断，防刷屏
    /// 只在全速↔让路切换时记一行。
    func updatePlaybackHealth(bufferAheadSeconds: Double?,
                              struggling: Bool,
                              rate: Double = 1) {
        lock.lock()
        playbackBufferAheadSeconds = bufferAheadSeconds
        playbackStruggling = struggling
        playbackRate = rate.isFinite ? max(rate, 0.5) : 1
        let mode = throttleModeLocked()
        let changed = mode != lastThrottleMode
        if changed { lastThrottleMode = mode }
        let running = prefetchTask != nil
        lock.unlock()
        if changed, running {
            let ahead = bufferAheadSeconds.map {
                String(format: "%.1f", $0)
            } ?? "未知"
            log("连续预缓存\(mode) 缓冲领先\(ahead)s 卡顿=\(struggling)")
        }
    }

    /// 当前限速档：全速不限速 / 缓冲不足让路 1MB/s /
    /// 卡顿让路与低电量播放 256KB/s。暂停恒全速
    /// （低电量暂停亦全速，
    /// 拉完即停、射频闲置）。须持 lock 调用。
    private func throttleModeLocked() -> String {
        guard prefetchPlaying else { return "全速" }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return "低电量限速"
        }
        // 自适应全速（用户 2026-12-16）：不再固定封顶。
        // 高倍速让路提前：2x 时缓冲领先墙钟秒减半、引擎
        // 前向缓冲也只够约 12 墙钟秒，等跌破 12 才让路，
        // 预缓存 4MB 全速突发已与播放抢同一上游十几秒，
        // 画面跟不上声音（2026-12-16 百度原画 2x 诊断：
        // 领先在 11.9~24.8 间横跳、全速突发均速 3~5MB/s
        // 而播放本身只吃约 0.7MB/s）。>=1.5x：领先
        // >=24 且健康全速不限速，<16 立即让路 1MB/s，
        // 恢复 >24 才回全速；16~24 维持上一档（迟滞防
        // 横跳）。1x 阈值不变（<12 进、>20 回）。
        let highRate = playbackRate >= 1.5
        // seek 宽限同样按领先判断：领先已达回全速线
        // （>=24/20）立即全速不限速；领先不足/未知/假报
        // 零缓冲时维持宽限封顶兜底，且不锁让路档——
        // seek 瞬间健康度必假报卡顿/零领先，据此锁进
        // 1MB/s 会重演滑到新位置缓存很慢（2026-12-15）。
        // 宽限过后领先仍 <16/12 才正式进让路档。
        if Date() < seekGraceUntil {
            if let ahead = playbackBufferAheadSeconds,
               ahead >= (highRate ? 24 : 20) {
                throttleYielding = false
                return "全速"
            }
            return "seek宽限限速"
        }
        if playbackStruggling { return "卡顿让路降速" }
        if let ahead = playbackBufferAheadSeconds {
            if throttleYielding {
                if ahead > (highRate ? 24 : 20) {
                    throttleYielding = false
                }
            } else if ahead < (highRate ? 16 : 12) {
                throttleYielding = true
            }
            if throttleYielding { return "缓冲不足让路降速" }
            return "全速"
        }
        // 领先未知：已在让路档就维持让路，不因一帧无
        // 数据跳回全速突发。
        if throttleYielding { return "缓冲不足让路降速" }
        return "全速"
    }

    private func throttleRateLocked() -> Double? {
        switch throttleModeLocked() {
        case "低电量限速", "卡顿让路降速":
            return 256.0 * 1024
        case "缓冲不足让路降速":
            // 4K 高码率 2 倍速播放本身吃约 3.75MB/s，
            // 让路档旧值 2MB/s 仍抢上游，降到 1MB/s。
            return 1.0 * 1024 * 1024
        case "seek宽限限速":
            // 仅领先不足/未知时封顶兜底（高倍速 2.5、
            // 1x 4MB/s）；领先达线已在 throttleModeLocked
            // 直接判全速不限速，不进此档。
            return (playbackRate >= 1.5 ? 2.5 : 4.0)
                * 1024 * 1024
        default:
            return nil
        }
    }

    /// 全速策略（用户 2026-12-15）：缓冲健康不睡、网速
    /// 拉满，缓存完即停；缓冲不足/卡顿/低电量才按档
    /// 补睡让路正式播放。按本块实际拉取耗时补睡到
    /// 字节/档位速率，拉取本身慢则不额外睡。
    private func throttleIfPlaying(fetchedBytes: Int64,
                                   startedAt: Date) async {
        guard fetchedBytes > 0 else { return }
        // 分片补睡并复查档位：旧版整段睡满（卡顿档一块
        // 睡 8 秒），期间 seek 全速宽限/缓冲恢复也醒不
        // 过来，缓存条长时间不动。档位变全速立即结束
        // 补睡；变档按新速率重算剩余。
        while !Task.isCancelled {
            lock.lock()
            let rate = throttleRateLocked()
            lock.unlock()
            guard let rate else { return }
            let target = Double(fetchedBytes) / rate
            let elapsed = Date().timeIntervalSince(startedAt)
            guard target > elapsed else { return }
            let slice = min(target - elapsed, 0.25)
            try? await Task.sleep(
                nanoseconds: UInt64(slice * 1_000_000_000))
        }
    }

    private func noteContinuousProgress(frontier: Double,
                                        fetchedBytes: Int64) {
        lock.lock()
        continuousFrontier = max(continuousFrontier, frontier)
        prefetchFetchedBytes += fetchedBytes
        cumulativeContinuousFetchedBytes += fetchedBytes
        lock.unlock()
    }

    private func prefetchDirect(ctx: Context,
                                positionFraction: Double) async {
        guard let upstream = URL(string: ctx.upstream),
              let validated = await validate(
                key: ctx.key, upstream: upstream,
                headers: ctx.headers) else {
            lock.lock(); prefetchState = "连续预缓存不可用（上游不支持Range）"
            lock.unlock()
            return
        }
        let total = validated.total
        let startBlock = max(
            Int64(positionFraction * Double(total)) / Self.blockSize, 0)
        let blockCount = (total + Self.blockSize - 1) / Self.blockSize
        var index = startBlock
        while index < blockCount, !Task.isCancelled {
            let blockStart = index * Self.blockSize
            let expected = min(Self.blockSize, total - blockStart)
            if hasBlock(key: ctx.key, index: index, expected: expected) {
                // 已缓存块跳过不重拉，连续前沿照常推进。
                noteContinuousProgress(
                    frontier: Double(blockStart + expected)
                        / Double(total), fetchedBytes: 0)
                index += 1
                continue
            }
            if ctx.limitBytes > 0,
               totalCachedBytes() + expected > ctx.limitBytes {
                evict(limitBytes: ctx.limitBytes, protecting: ctx.key)
                if totalCachedBytes() + expected > ctx.limitBytes {
                    lock.lock(); prefetchState = "连续预缓存达上限"
                    lock.unlock()
                    return
                }
            }
            // 单飞拉取：与引擎正式播放同块合并，不互相断流；
            // 取消（恢复播放/预载优先/退出）静默停，不记失败。
            let fetchStartedAt = Date()
            let (outcome, _) = await fetchBlock(
                key: ctx.key, index: index, expected: expected,
                upstream: upstream, headers: ctx.headers)
            if outcome.cancelled || Task.isCancelled { return }
            guard Int64(outcome.data.count) == expected else {
                lock.lock(); prefetchState = "连续预缓存中断（上游失败）"
                lock.unlock()
                return
            }
            noteContinuousProgress(
                frontier: Double(blockStart + expected)
                    / Double(total), fetchedBytes: expected)
            index += 1
            await throttleIfPlaying(fetchedBytes: expected,
                                    startedAt: fetchStartedAt)
        }
        touchMeta(ctx.key)
    }

    private func prefetchHLS(ctx: Context,
                             positionFraction: Double) async {
        guard let playlist = ctx.playlistProxyURL else { return }
        // 拉代理 playlist（分片已改写为 /seg，GET 即落盘）。
        var segmentURLs = await fetchPlaylistSegments(playlist)
        if segmentURLs.count == 1,
           segmentURLs[0].contains("/playlist.m3u8") {
            segmentURLs = await fetchPlaylistSegments(segmentURLs[0])
        }
        guard !segmentURLs.isEmpty else {
            lock.lock(); prefetchState = "连续预缓存不可用（playlist为空）"
            lock.unlock()
            return
        }
        let start = min(
            max(Int(positionFraction * Double(segmentURLs.count)), 0),
            segmentURLs.count - 1)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var consecutiveFailures = 0
        for (offset, urlString) in segmentURLs[start...].enumerated() {
            if Task.isCancelled || isPreloadPriorityActive { return }
            if ctx.limitBytes > 0,
               totalCachedBytes() > ctx.limitBytes {
                evict(limitBytes: ctx.limitBytes, protecting: ctx.key)
                if totalCachedBytes() > ctx.limitBytes {
                    lock.lock(); prefetchState = "连续预缓存达上限"
                    lock.unlock()
                    return
                }
            }
            guard let url = URL(string: urlString) else { continue }
            // 已落盘分片代理直接命中返回，不重复拉上游；
            // 字节数只计新增（命中时文件已在占用统计内）。
            let upstreamSegment = Self.upstreamFromProxySegment(urlString)
            let alreadyCached = upstreamSegment.map {
                FileManager.default.fileExists(
                    atPath: PrebufferCacheService.segmentsDirectory
                        .appendingPathComponent(
                            PrebufferCacheService.cacheKey(for: $0)
                                + ".seg").path)
            } ?? false
            var fetched: Int64 = 0
            let fetchStartedAt = Date()
            let result = try? await session.data(from: url)
            if result == nil, !alreadyCached {
                // 拉取失败不许推进前沿报完成：连续失败
                // 3 次停本轮并标不可用，5 秒自愈轮询重试。
                consecutiveFailures += 1
                if consecutiveFailures >= 3 {
                    lock.lock()
                    prefetchState = "连续预缓存不可用（分片拉取失败）"
                    lock.unlock()
                    return
                }
                continue
            }
            consecutiveFailures = 0
            if let (data, _) = result, !alreadyCached {
                fetched = Int64(data.count)
                noteExternalWrite(bytes: fetched)
            }
            noteContinuousProgress(
                frontier: Double(start + offset + 1)
                    / Double(segmentURLs.count),
                fetchedBytes: fetched)
            if fetched > 0 {
                await throttleIfPlaying(fetchedBytes: fetched,
                                        startedAt: fetchStartedAt)
            }
        }
    }

    private func fetchPlaylistSegments(_ playlistURL: String) async -> [String] {
        guard let url = URL(string: playlistURL) else { return [] }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let (data, _) = try? await session.data(from: url),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        // 分片行可能是相对地址：必须按 playlist 地址
        // 解析成绝对 URL。旧版原样返回，URLSession 拉
        // 相对地址全失败，连续预缓存拉 0MB 就报到
        // 100%，缓存条只动一点就停（用户 2026-12-15）。
        return text.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#")
            else { return nil }
            return URL(string: trimmed, relativeTo: url)?
                .absoluteString ?? trimmed
        }
    }

    static func upstreamFromProxySegment(_ urlString: String) -> String? {
        guard let components = URLComponents(string: urlString),
              let encoded = components.queryItems?
                .first(where: { $0.name == "u" })?.value,
              let data = PrebufferProxyServer.base64URLDecode(encoded)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - 后台任务（暂停切后台续拉有限时间）

    private func beginBackgroundTaskIfNeeded() {
        #if os(iOS)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.backgroundTaskID == .invalid else { return }
            // 预载/连续预缓存进行中切后台：静音保活补位
            // beginBackgroundTask 的有限时间（按需开关，
            // 与下方 end 成对，回前台/预拉结束即停）。
            BackgroundKeepAlive.shared.begin(.preload)
            self.backgroundTaskID = UIApplication.shared
                .beginBackgroundTask(withName: "ymbox-cache-prefetch") {
                    [weak self] in
                    // 系统回收：停预拉，回前台播放器续拉。
                    self?.cancelPrefetch(reason: "后台时间到期")
                }
        }
        #endif
    }

    private func endBackgroundTaskIfNeeded() {
        #if os(iOS)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.backgroundTaskID != .invalid else { return }
            BackgroundKeepAlive.shared.end(.preload)
            UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
            self.backgroundTaskID = .invalid
        }
        #endif
    }

    // MARK: - 本地缓存抽帧（拖动预览优先落盘）

    private func previewFileURL(_ key: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ymbox-cache-preview-\(key).bin")
    }

    /// 目标位置是否落在已落盘区间（预览/秒播判定）。
    func isCached(proxyURL: String?, fraction: Double) -> Bool {
        allCachedFractions(proxyURL: proxyURL)
            .contains { $0.contains(min(max(fraction, 0), 1)) }
    }

    /// 物化稀疏预览文件：临时文件截断到总长（空洞不占盘），
    /// 只写入头部块/目标块±1/尾块供本地 demuxer 抽帧，
    /// 无第二连接、不抢带宽。目标块或头部块未缓存返回 nil，
    /// 调用方走 spider 抽帧兜底。已物化块不重复写。
    func materializedPreviewFile(proxyURL: String?,
                                 fraction: Double) -> URL? {
        guard let key = Self.cacheKey(fromProxyURL: proxyURL),
              let ctx = context(forKey: key), !ctx.isHLS,
              let meta = loadMeta(key), meta.total > 0 else { return nil }
        let targetByte = Int64(min(max(fraction, 0), 1)
            * Double(meta.total))
        let targetBlock = targetByte / Self.blockSize
        let lastBlock = (meta.total - 1) / Self.blockSize
        let needed: [Int64] = [0, targetBlock - 1, targetBlock,
                               targetBlock + 1, lastBlock]
            .filter { $0 >= 0 && $0 <= lastBlock }
        func expected(_ index: Int64) -> Int64 {
            min(Self.blockSize, meta.total - index * Self.blockSize)
        }
        guard hasBlock(key: key, index: 0, expected: expected(0)),
              hasBlock(key: key, index: targetBlock,
                       expected: expected(targetBlock)) else { return nil }
        let url = previewFileURL(key)
        let fm = FileManager.default
        lock.lock()
        var done = materializedBlocks[key] ?? []
        if !fm.fileExists(atPath: url.path) { done = [] }
        lock.unlock()
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url)
        else { return nil }
        defer { try? handle.close() }
        do {
            try handle.truncate(atOffset: UInt64(meta.total))
            for index in needed where !done.contains(index) {
                guard hasBlock(key: key, index: index,
                               expected: expected(index)),
                      let data = try? Data(
                        contentsOf: blockURL(key, index)) else { continue }
                try handle.seek(toOffset: UInt64(index * Self.blockSize))
                try handle.write(contentsOf: data)
                done.insert(index)
            }
        } catch {
            return nil
        }
        lock.lock()
        materializedBlocks[key] = done
        lock.unlock()
        return url
    }

    // MARK: - 诊断

    /// 连续预缓存累计拉取字节（耗电诊断会话差值用）。
    /// 旧版返回 missBytes（正式播放+备机+预缓存经代理的
    /// 全部 miss），均速记出 2.5-8MB/s 与连续流口径
    /// 对不上；现只计连续流自己拉的字节。
    func fetchedBytesSnapshot() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return cumulativeContinuousFetchedBytes
    }

    func diagnosticSummary() -> String {
        lock.lock()
        let hit = hitBytes
        let miss = missBytes
        let state = prefetchState
        let failures = blockFailureCount
        let cancels = blockCancelCount
        let retries = blockRetryCount
        let frontier = continuousFrontier
        let fetched = prefetchFetchedBytes
        let elapsed = prefetchStartedAt.map {
            max(Date().timeIntervalSince($0), 0.1)
        } ?? 0.1
        let anchor = prefetchKey.flatMap { continuousAnchor[$0] }
        lock.unlock()
        let total = hit + miss
        let rate = total > 0 ? Int(Double(hit) * 100 / Double(total)) : 0
        return "落盘\(totalCachedBytes() / 1024 / 1024)MB · 命中率\(rate)%"
            + "（命中\(hit / 1024 / 1024)MB/拉取\(miss / 1024 / 1024)MB）"
            + " · 块失败\(failures) 取消\(cancels) 重试\(retries)"
            + " · 连续预缓存：\(state)"
            + (anchor.map {
                " 起点\(Int($0 * 100))%→已连续\(Int(frontier * 100))%"
                + " 本轮\(fetched / 1024 / 1024)MB"
                + " 均速\(String(format: "%.1f", Double(fetched) / 1048576 / elapsed))MB/s"
            } ?? "")
            + " · 开关\(AppSettings.prebufferToFile ? "开" : "关")"
            + " · 退出删除\(AppSettings.prebufferClearOnClose ? "开" : "关")"
    }

    func log(_ line: String) {
        Task { @MainActor in
            AppDiagnosticStore.shared.appendCacheNote(line)
        }
    }
}

// MARK: - Range 块拉取（限量、边收边转发）

/// 单块 Range 拉取：delegate 收块，cap 封顶防忽略 Range
/// 的上游把整文件灌进内存；onChunk 同步转发（调用方以
/// 发送完成信号做背压）。重定向保留头与 Range，自家代理
/// 环不跟随，spider 回环放行。
final class RangeBlockFetcher: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    private var data = Data()
    private var http: HTTPURLResponse?
    private var continuation: CheckedContinuation<
        (http: HTTPURLResponse?, data: Data, errorCode: Int?), Never>?
    private let cap: Int
    private let require206: Bool
    private let onChunk: ((Data) -> Void)?
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private let lock = NSLock()
    private var finished = false
    private var errorCode: Int?

    private init(cap: Int, require206: Bool,
                 onChunk: ((Data) -> Void)?) {
        self.cap = cap
        self.require206 = require206
        self.onChunk = onChunk
    }

    static func fetch(request: URLRequest, cap: Int,
                      require206: Bool = false,
                      onChunk: ((Data) -> Void)?) async
        -> (HTTPURLResponse, Data)? {
        let result = await fetchDetailed(
            request: request, cap: cap, require206: require206,
            onChunk: onChunk)
        guard let http = result.http else { return nil }
        return (http, result.data)
    }

    /// 带错误码版：区分取消（-999，引擎断开/切集，不记
    /// 失败）与真断流/超时（重试后汇总计数）。
    /// 共享 session：旧版每 4MB 块新建 URLSession+队列，
    /// 播放期每几秒建拆一次连接池/队列纯耗电。共享
    /// session 按 task 路由到各 fetcher，连接复用。
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = 6
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        return URLSession(configuration: config,
                          delegate: RangeBlockRouter.shared,
                          delegateQueue: queue)
    }()

    static func fetchDetailed(request: URLRequest, cap: Int,
                              require206: Bool = false,
                              onChunk: ((Data) -> Void)?) async
        -> (http: HTTPURLResponse?, data: Data, errorCode: Int?) {
        let fetcher = RangeBlockFetcher(cap: cap, require206: require206,
                                        onChunk: onChunk)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                fetcher.continuation = continuation
                let task = sharedSession.dataTask(with: request)
                fetcher.task = task
                RangeBlockRouter.shared.register(fetcher, for: task)
                task.resume()
            }
        } onCancel: {
            fetcher.task?.cancel()
        }
    }

    private func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        if let task { RangeBlockRouter.shared.unregister(task) }
        continuation?.resume(returning: (http, data, errorCode))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler:
                        @escaping (URLSession.ResponseDisposition) -> Void) {
        http = response as? HTTPURLResponse
        // 块拉取要求 206：上游忽略 Range 回 200 整文件时
        // 在响应头阶段就取消，绝不把文件头字节当区间数据
        // 喂给引擎/落盘。
        if require206, http?.statusCode != 206 {
            completionHandler(.cancel)
            finish()
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        let room = cap - self.data.count
        guard room > 0 else {
            task?.cancel()
            finish()
            return
        }
        // 零拷贝转发：整块未截断时直接把 URLSession 的
        // Data 交给下游（append 保留一份落盘用），不再
        // Data(slice) 多拷一遍；截断时才切。
        if data.count <= room {
            self.data.append(data)
            onChunk?(data)
        } else {
            let slice = data.prefix(room)
            self.data.append(slice)
            onChunk?(Data(slice))
        }
        if self.data.count >= cap, data.count > room {
            // 上游给的比 cap 多（忽略 Range 整文件）：截断
            // 取消，调用方按状态码/字节数判不可缓存。
            task?.cancel()
            finish()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error {
            errorCode = (error as NSError).code
        }
        finish()
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler:
                        @escaping (URLSession.AuthChallengeDisposition,
                                   URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod
            == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard !(request.url.map {
            PrebufferCacheService.isOwnProxyURL($0.absoluteString)
        } ?? false) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}


/// 共享 session 的 delegate 路由：按 task 分发到 fetcher。
final class RangeBlockRouter: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    static let shared = RangeBlockRouter()
    private let lock = NSLock()
    private var fetchers: [Int: RangeBlockFetcher] = [:]

    func register(_ fetcher: RangeBlockFetcher, for task: URLSessionTask) {
        lock.lock(); fetchers[task.taskIdentifier] = fetcher; lock.unlock()
    }
    func unregister(_ task: URLSessionTask) {
        lock.lock(); fetchers.removeValue(forKey: task.taskIdentifier); lock.unlock()
    }
    private func fetcher(for task: URLSessionTask) -> RangeBlockFetcher? {
        lock.lock(); defer { lock.unlock() }
        return fetchers[task.taskIdentifier]
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let f = fetcher(for: dataTask) else { completionHandler(.cancel); return }
        f.urlSession(session, dataTask: dataTask, didReceive: response,
                     completionHandler: completionHandler)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        fetcher(for: dataTask)?.urlSession(session, dataTask: dataTask, didReceive: data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        fetcher(for: task)?.urlSession(session, task: task, didCompleteWithError: error)
    }
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod
            == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard !(request.url.map {
            PrebufferCacheService.isOwnProxyURL($0.absoluteString)
        } ?? false) else { completionHandler(nil); return }
        completionHandler(request)
    }
}

// MARK: - 直链缓存应答流

/// 引擎 Range 请求 → 稀疏缓存应答：校验总长/ETag 后按块
/// 喂数据，命中读盘、未命中上游 Range 拉块边喂边落盘。
/// 不可缓存（不支持 Range/探活失败）时 fail-open 走原
/// DirectProxyStream 转发；已发响应头后上游失败只能断流，
/// 引擎按失败走既有换线/重解析，不拼假数据。
final class CachedDirectStream: @unchecked Sendable {
    private let connection: NWConnection
    private let upstream: URL
    private let headers: [String: String]
    private let range: String?
    private let headOnly: Bool
    private let key: String
    private let onFinish: () -> Void
    private var task: Task<Void, Never>?
    private var fallbackStream: DirectProxyStream?

    init(connection: NWConnection, upstream: URL,
         headers: [String: String], range: String?,
         headOnly: Bool, key: String,
         onFinish: @escaping () -> Void) {
        self.connection = connection
        self.upstream = upstream
        self.headers = headers
        self.range = range
        self.headOnly = headOnly
        self.key = key
        self.onFinish = onFinish
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.task?.cancel()
            default:
                break
            }
        }
        task = Task { [weak self] in
            guard let self else { return }
            await self.run()
            self.onFinish()
        }
    }

    private func run() async {
        let cache = SparseMediaCache.shared
        guard let validated = await cache.validate(
            key: key, upstream: upstream, headers: headers) else {
            // fail-open：原转发（含预载片头喂缓存逻辑）。
            await withCheckedContinuation { continuation in
                let once = OnceResumeBox()
                let fallback = DirectProxyStream(
                    connection: connection, upstream: upstream,
                    headers: headers, range: range,
                    headOnly: headOnly) {
                    if once.claim() { continuation.resume() }
                }
                self.fallbackStream = fallback
                fallback.start()
            }
            fallbackStream = nil
            return
        }
        let total = validated.total
        var start: Int64 = 0
        var end: Int64 = total - 1
        var isRange = false
        if let range, range.hasPrefix("bytes=") {
            let parts = range.dropFirst(6).split(
                separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 {
                if let value = Int64(parts[0]) {
                    start = value
                    if let value = Int64(parts[1]) {
                        end = min(value, total - 1)
                    }
                    isRange = true
                } else if let suffix = Int64(parts[1]), suffix > 0 {
                    // bytes=-N 后缀范围（尾部探测）。
                    start = max(total - suffix, 0)
                    isRange = true
                }
            }
        }
        guard start >= 0, start < total, end >= start else {
            await send(Self.head(status: 416, contentType: "text/plain",
                                 length: 0, range: nil, total: total))
            await finishConnection()
            return
        }
        let length = end - start + 1
        await send(Self.head(
            status: isRange ? 206 : 200,
            contentType: validated.contentType, length: length,
            range: isRange ? (start, end) : nil, total: total))
        if headOnly {
            await finishConnection()
            return
        }
        var position = start
        while position <= end, !Task.isCancelled {
            let index = position / SparseMediaCache.blockSize
            let blockStart = index * SparseMediaCache.blockSize
            let blockExpected = min(SparseMediaCache.blockSize,
                                    total - blockStart)
            let offset = position - blockStart
            let want = min(blockExpected - offset, end - position + 1)
            if cache.hasBlock(key: key, index: index,
                              expected: blockExpected),
               let slice = cache.readBlockSlice(
                key: key, index: index, offset: offset, length: want) {
                cache.noteHit(bytes: want)
                await send(slice)
                position += want
                continue
            }
            // 未命中：块级单飞拉取。首拉者边收边喂请求
            // 所需段；同块等待者（引擎多路 Range/预拉/抽帧
            // 并发）等整块后从数据补切片，不重复拉上游、
            // 不互相断流。收满整块落盘（部分块不存）。
            var forwarded: Int64 = 0
            let (outcome, streamed) = await cache.fetchBlock(
                key: key, index: index, expected: blockExpected,
                upstream: upstream, headers: headers) { chunk in
                // chunk 在 fetcher 串行队列：只转发落在
                // [offset, offset+want) 的部分，发送完成
                // 信号做背压，防内存堆积。
                let chunkStart = forwarded
                forwarded += Int64(chunk.count)
                let from = max(offset - chunkStart, 0)
                let to = min(offset + want - chunkStart,
                             Int64(chunk.count))
                guard to > from else { return }
                // 整 chunk 落在所需区间内零拷贝直发。
                if from == 0, to == Int64(chunk.count) {
                    self.sendBlocking(chunk)
                } else {
                    self.sendBlocking(chunk.subdata(
                        in: Int(from)..<Int(to)))
                }
            }
            if Task.isCancelled || outcome.cancelled {
                // 引擎已断开/切集：静默收尾，不记失败刷屏。
                await finishConnection()
                return
            }
            guard Int64(outcome.data.count) == blockExpected else {
                // 已发头后上游真失败（已重试 1 次）：断流
                // 明示，引擎走换线/重解析；不写半块、不拼
                // 数据。诊断只在汇总计数，不逐块刷屏。
                await finishConnection()
                return
            }
            if !streamed || forwarded < offset + want {
                // 等待者或首拉重试补齐：从整块数据补发
                // 尚未喂出的部分。
                let sentUpTo = streamed ? max(forwarded, offset) : offset
                let from = min(sentUpTo, offset + want)
                if from < offset + want {
                    await send(outcome.data.subdata(
                        in: Int(from)..<Int(offset + want)))
                }
            }
            cache.noteMiss(bytes: want)
            position += want
        }
        await finishConnection()
    }

    private func send(_ data: Data) async {
        await withCheckedContinuation { continuation in
            connection.send(content: data,
                            completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }

    private func sendBlocking(_ data: Data) {
        let semaphore = DispatchSemaphore(value: 0)
        connection.send(content: data,
                        completion: .contentProcessed { _ in
            semaphore.signal()
        })
        // 背压等待上限 30s：引擎不读（暂停/断开）不无限堵
        // fetcher 队列，超时继续收块落盘（预拉效果）。
        _ = semaphore.wait(timeout: .now() + 30)
    }

    private func finishConnection() async {
        await withCheckedContinuation { continuation in
            connection.send(content: nil,
                            contentContext: .finalMessage,
                            isComplete: true,
                            completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
        connection.cancel()
    }

    private static func head(status: Int, contentType: String,
                             length: Int64,
                             range: (Int64, Int64)?,
                             total: Int64) -> Data {
        var text = "HTTP/1.1 \(status) "
            + "\(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
        text += "Content-Type: \(contentType)\r\n"
        text += "Content-Length: \(length)\r\n"
        if let range {
            text += "Content-Range: bytes \(range.0)-\(range.1)/\(total)\r\n"
        }
        text += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
        return Data(text.utf8)
    }
}
