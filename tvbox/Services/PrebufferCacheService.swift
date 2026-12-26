import Foundation
import Network
import CryptoKit

/// 预缓冲到本地文件（Beta，对齐 Rex 18/19/27 号）：
/// KSPlayer 2.3.4 的 options.cache 是死开关（源码注释
/// 「这个开关不能用」且无消费方），落盘缓存自研——HLS 经
/// 本地 HTTP 缓存代理播放，分片落盘 Caches/PrebufferCache，
/// 回看/切回同集直接命中文件；直链/网盘/远程直链经
/// SparseMediaCache Range 稀疏落盘（4MB 块），所有资源
/// 都可缓存，暂停继续预拉到上限。AE 向前缓冲段数保持
/// 起播口径（钳 60s），落盘预拉独立不受此限。
/// 缓存只清本目录，去广告净化文件与下载文件不在此目录。
@MainActor
final class PrebufferCacheService {
    static let shared = PrebufferCacheService()

    private let proxy = PrebufferProxyServer()

    private init() {}

    // MARK: - 设置口径

    var isCellular: Bool {
        NetworkMonitor.shared.connectionType == .cellular
    }

    /// 当前网络对应的缓冲上限（字节）。
    var currentLimitBytes: Int64 {
        let mb = isCellular
            ? AppSettings.prebufferCellularLimitMB
            : AppSettings.prebufferWifiLimitMB
        return Int64(mb) * 1024 * 1024
    }

    /// 向前缓冲时长：关时恢复 KS 默认（preferred 3s / max 30s）；
    /// 开时按上限字节 ÷ 假定码率 10Mbps 换算，preferred 钳
    /// 10...60s（过大拖慢起播判定），max 钳 30...60s。
    func bufferDurations() -> (preferred: Double, max: Double) {
        guard AppSettings.prebufferToFile else { return (3, 30) }
        let seconds = Double(currentLimitBytes) * 8 / 10_000_000
        // max 钳 60s：旧版按 2GB 上限换算出 600s 喂 KS
        // maxBufferDuration，FFmpeg 读包水位过高疑似拖垮起播，
        // 恢复播放优先先收紧（落盘缓存不受此限）。
        return (min(max(seconds, 10), 60), min(max(seconds, 30), 60))
    }

    // MARK: - 缓存目录

    nonisolated static var cacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory,
                                              in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("PrebufferCache", isDirectory: true)
    }

    nonisolated static var segmentsDirectory: URL {
        cacheDirectory.appendingPathComponent("segments", isDirectory: true)
    }

    nonisolated static var headsDirectory: URL {
        cacheDirectory.appendingPathComponent("heads", isDirectory: true)
    }

    /// 清空预缓冲缓存（只删本目录；净化/下载文件不在此）。
    func clearCache() {
        SparseMediaCache.shared.clearAll(reason: "手动清空")
    }

    /// 超上限或磁盘紧张时按最旧优先清理到上限以内。
    func evictIfNeeded() {
        let limit = currentLimitBytes
        Task.detached(priority: .utility) {
            SparseMediaCache.shared.evict(limitBytes: limit,
                                          protecting: nil)
        }
    }

    // MARK: - HLS 缓存代理入口

    /// 地址完整性校验：scheme 必须 http/https、host 非空、
    /// 端口（如有）在 1...65535、整串无空白/控制字符。
    /// 不合格一律视为坏地址，调用方回退原地址直连，绝不
    /// 把坏地址包进本地代理再以 502 形式失败（掩盖真因）。
    nonisolated static func validatedHTTPURL(_ urlString: String) -> URL? {
        guard !urlString.isEmpty,
              urlString.rangeOfCharacter(
                from: .whitespacesAndNewlines) == nil,
              urlString.rangeOfCharacter(
                from: .controlCharacters) == nil,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              !host.contains("..") else { return nil }
        if let port = url.port, !(1...65535).contains(port) {
            return nil
        }
        return url
    }

    /// 本机 host 精确判定（按解析出的 host，不做子串匹配：
    /// 子串 "://localhost" 会把 localhoster.example.com /
    /// localhost.evil.com 误判本机，路径/query 里含
    /// "127.0.0.1" 的远端地址也会被误排除）。
    nonisolated static func isLoopbackHost(_ host: String?) -> Bool {
        guard let host else { return false }
        var normalized = host.lowercased()
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
            normalized = String(normalized.dropFirst().dropLast())
        }
        if normalized.hasSuffix(".") {
            normalized = String(normalized.dropLast())
        }
        if normalized == "localhost"
            || normalized.hasSuffix(".localhost")
            || normalized == "::1" || normalized == "::"
            || normalized == "0.0.0.0" {
            return true
        }
        // 127.0.0.0/8 全段回环。
        let labels = normalized.split(separator: ".")
        return labels.count == 4 && labels[0] == "127"
            && labels.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
    }

    /// 自家代理地址判定（防 direct 代理套自己成环）。
    /// CatVod spider 回环代理（127.0.0.1:9988/spider/...）
    /// 不是自家代理：网盘原画正是这种地址，旧版一律按
    /// 回环挡掉，预拉恒 0KB、引擎 load 等网盘探文件。
    nonisolated static func isOwnProxyURL(_ urlString: String) -> Bool {
        guard let url = validatedHTTPURL(urlString),
              isLoopbackHost(url.host) else { return false }
        return ["/playlist.m3u8", "/localplaylist.m3u8", "/seg", "/direct"]
            .contains(url.path) || url.path.hasPrefix("/direct.")
    }

    /// 改写结果校验：必须是自家回环代理形态
    /// http://127.0.0.1:<合法端口>/playlist.m3u8|localplaylist.m3u8|seg|direct[.ext]，
    /// 端口与监听端口一致（给了 expectedPort 时）。
    nonisolated static func isValidProxyURL(_ urlString: String,
                                            expectedPort: UInt16? = nil) -> Bool {
        guard let url = validatedHTTPURL(urlString),
              url.scheme?.lowercased() == "http",
              url.host == "127.0.0.1",
              let port = url.port, (1...65535).contains(port),
              ["/playlist.m3u8", "/localplaylist.m3u8", "/seg"]
                .contains(url.path)
                || url.path == "/direct"
                || url.path.hasPrefix("/direct.") else { return false }
        if let expectedPort {
            return port == Int(expectedPort)
        }
        return true
    }

    /// 内容格式判定（与是否套自家代理分离）：spider 回环
    /// HLS（127.0.0.1:9988/spider/…/proxy/…/m3u8?domain=…）
    /// 也是 HLS。旧版回环一律 false，这类线落入直链稀疏
    /// 缓存：playlist 文本无 Range、预缓存每 5 秒空转、
    /// 缓存条假连续、拖动预览抽帧全未命中（2026-12-19
    /// 《免费分享》线）。网盘回环直链无 m3u8 标记仍 false。
    nonisolated static func isHLSContent(_ urlString: String) -> Bool {
        guard let url = validatedHTTPURL(urlString) else { return false }
        let path = url.path.lowercased()
        let query = (url.query ?? "").lowercased()
        let pathQuery = path + "?" + query
        return path.hasSuffix(".m3u8") || path.hasSuffix(".m3u")
            || path.hasSuffix("/m3u8") || path.hasSuffix("/m3u")
            || pathQuery.contains(".m3u8/") || pathQuery.contains("/m3u8/")
            || pathQuery.contains("getm3u8") || query.contains(".m3u8")
            || pathQuery.contains("type=hls")
            || pathQuery.contains("format=hls")
            || pathQuery.contains("type=m3u8")
            || pathQuery.contains("format=m3u8")
    }

    /// spider 回环 cenc 短剧地址判定：不补 okhttp、
    /// playlist 失败回 502 快失败（见下）。
    nonisolated static func isSpiderLoopbackCencURL(
        _ urlString: String) -> Bool {
        guard let url = validatedHTTPURL(urlString),
              isLoopbackHost(url.host) else { return false }
        let text = urlString.lowercased()
        return text.contains("/spider/") && text.contains("cenc")
    }

    /// 夸克极速签名 HLS：昨晚 1df4a1f 非 mp3 后缀
    /// 走自家代理原头单拉能播（用户 2026-12-24
    /// 纠正，撤「代理一直没通」判读）。783 后
    /// seg 400，343 去头重试+失效旧表、d779 源头
    /// 摘头（412）、aa 头档阶梯都在同一签名
    /// playlist/分片上反复试错头/重拉，签名疑似
    /// 一次性/绑头组合，试错即消费。该线恢复
    /// 1df 口径：原头单拉、不阶梯、不暖 playlist、
    /// playlist 缓存不 TTL 失效、分片失败不失效
    /// 旧表；仍走代理落盘，不绕直连。
    nonisolated static func isQuarkHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "quark.cn" || host.hasSuffix(".quark.cn")
    }

    nonisolated static func isQuarkSignedHLS(
        _ urlString: String) -> Bool {
        guard let url = validatedHTTPURL(urlString),
              isQuarkHost(url.host)
        else { return false }
        return isHLS(urlString)
    }

    /// 极速下一步实验（2026-12-24 22:02 诊断）：
    /// 对齐头（裸 okhttp+identity+cookie/referer
    /// 原样）经自家代理单拉，playlist 能拉、
    /// 分片仍恒 400；同集直切原画出画，极速#02
    /// 为 mp3 形态 Cannot Open（参考壳同败）。
    /// 头组合已试尽，下一步只剩拉取形态判别：
    /// 新鲜解析地址首拉直交 AE ingest（UZN
    /// 形态），不经自家代理、不暖 playlist、
    /// 不挂备机、宿主预缓存与下一集预载停拉，
    /// 全程只有 AE 一个拉取者。直交出画 =
    /// 自家代理拉取口径（URLSession 指纹/
    /// ephemeral 会话/改写）问题；直交仍败 =
    /// 签名在解析侧已被消费或 AE 版本差异，
    /// 再查解析链多拉。实验期极速无落盘预缓存/
    /// 缓存条/秒切，判读后再定永久口径。
    // 极速旧链恢复（2026-12-26 参考包结论）：
    // 12-20 晚 1.0.0/AE7.82 极速无特判、自家
    // 代理原头单拉、playlist 只拉一次会话共享、
    // AE 摄取 nativeRemoteHLS=false、探针
    // 2MiB/2s 能播。恢复该链：线路名判极速
    // （地址形态不可靠，07:20 诊断门未触发），
    // 登记原址+代理址供播放器/代理层查表
    // （native 关、探针 2MiB/2s、playlist 无
    // TTL 只拉一次、分片失败不失效旧表）。
    // 净化/清晰度二拉/warm 对极速关；下一集
    // 只备地址不拉分片、详情不挂备机；正式
    // 真单拉：正式预缓存停拉（引擎单拉落盘
    // 画缓存条），边下边喂保留。
    private nonisolated static let quarkFastLock =
        NSLock()
    private nonisolated(unsafe) static var
        quarkFastURLs: [String] = []

    nonisolated static func markQuarkFastURL(
        _ urlString: String) {
        quarkFastLock.lock()
        defer { quarkFastLock.unlock() }
        quarkFastURLs.removeAll { $0 == urlString }
        quarkFastURLs.append(urlString)
        if quarkFastURLs.count > 64 {
            quarkFastURLs.removeFirst(
                quarkFastURLs.count - 64)
        }
    }

    nonisolated static func isQuarkFastURL(
        _ urlString: String) -> Bool {
        if isQuarkSignedHLS(urlString) { return true }
        quarkFastLock.lock()
        defer { quarkFastLock.unlock() }
        return quarkFastURLs.contains(urlString)
    }

    /// 线路名判极速：flag 含「极速」即旧链；
    /// .mp3 形态参考壳同败、保持直切下一线。
    /// 原画线路名不含极速，不受影响。
    nonisolated static func isQuarkFastLine(
        _ urlString: String, flag: String) -> Bool {
        if isQuarkFastURL(urlString) { return true }
        guard flag.contains("极速"),
              let url = validatedHTTPURL(urlString)
        else { return false }
        let path = url.path.lowercased()
        let query = (url.query ?? "").lowercased()
        return !path.hasSuffix(".mp3")
            && !query.contains(".mp3")
    }

    /// 极速下一步单变量实验（2026-12-25 23:48
    /// 诊断 a2e48cb）：停清晰度二拉后仍 seg400，
    /// cookie 形态正常（长415 键
    /// __pus/__uid/__puus），头/参数/TTL/后缀
    /// 全部排除。只换分片拉取执行者：宿主
    /// URLSession 不再直拉上游分片，改经蜘蛛
    /// gateway（Node fetch 栈）单拉原头；playlist
    /// 仍宿主拉，AE 参数/预载形态不变。出画 =
    /// 拉取执行者是根；仍 400 = 解析链签名/AE
    /// 版本，下一步 nativeRemoteHLS 直交实验。
    nonisolated static func shouldRouteQuarkSegViaGateway(
        host: String?, route: String) -> Bool {
        // 旧链恢复：分片宿主自家代理原头单拉，
        // 网关 Node 拉分片实验已证伪（上游 400）。
        _ = host; _ = route
        return false
    }

    /// playlist 单飞后到者动作（纯函数供单测）：
    /// 极速真单拉——等首拉落地共享成功/失败，
    /// 绝不等满 5 秒兜底自拉第二遍上游（2026-12-26
    /// 诊断两次「单飞等满5s兜底自拉」后 seg400：
    /// 首拉慢时第二拉与首拉并发，签名/分片表被
    /// 第二拉轮换，首表分片全拒）。等待上限取
    /// playlist 拉取超时 15s+余量，超限仍不自拉，
    /// 共享失败回 502 走换线。非极速保持旧口径。
    enum PlaylistSingleFlightAction: Equatable {
        case wait, claimFetch, fallbackFetch, sharedFailure
    }

    nonisolated static func playlistSingleFlightAction(
        quarkFast: Bool, waitedSeconds: Double,
        inFlight: Bool, hasCache: Bool,
        previouslyFailed: Bool
    ) -> PlaylistSingleFlightAction {
        if hasCache { return .wait }
        if quarkFast, previouslyFailed {
            return .sharedFailure
        }
        if !inFlight {
            // 极速等过首拉且首拉已结束无缓存 =
            // 首拉失败，共享失败不自拉；从未等过
            // （首拉者本人）才 claim。
            return quarkFast && waitedSeconds > 0
                ? .sharedFailure : .claimFetch
        }
        if quarkFast {
            return waitedSeconds < 20
                ? .wait : .sharedFailure
        }
        return waitedSeconds < 5 ? .wait : .fallbackFetch
    }

    /// playlist 首拉硬截止（秒）：timeoutInterval-
    /// ForRequest=15 是空闲超时（等下一包），连接
    /// 建立/重定向链/慢滴时不触发，旧版首拉可挂满
    /// timeoutIntervalForResource=60；单飞等待上限
    /// 20s 先到，等待者（AE 第二 reader）被 502 杀、
    /// load sourceOpenFailed，首拉后来成功也无人接
    /// （2026-12-26 3d568fb：首拉 03:20:23、等待者
    /// 等满 20000ms 共享失败、-1001 迟到）。硬截止
    /// 15s 总时长取消任务，等待上限 20s 恒大于硬
    /// 截止+改写余量，等待者必先看到首拉落地
    /// （成功共享缓存/失败共享失败），不再被等待
    /// 上限误杀。参考包无单飞等待杀、慢但能播，
    /// 本口径恢复「慢归慢、不误杀」。
    nonisolated static let playlistFetchDeadlineSeconds:
        TimeInterval = 15
    /// 单飞 claim 泄漏保险（秒）：硬截止后 claim
    /// 必释放，超过硬截止+10s 仍在途只可能是
    /// claim 泄漏（owner 任务被取消未走释放路径），
    /// 后到者接管 claim 重拉，好过同地址永久 502。
    /// 正常路径永不触发，触发即面包屑明记。
    nonisolated static let playlistClaimStaleSeconds:
        TimeInterval = 25
    /// 极速 playlist 失败负缓存 TTL（秒）：旧版
    /// 无过期，失败链重解析若回同一地址（签名
    /// 确定性生成时 cacheID 不变）立即共享失败
    /// 502、load 101ms sourceOpenFailed，永远
    /// 没机会重试。TTL 内挡引擎重试风暴，过期后
    /// 重解析的新一轮允许再 claim 首拉一次。
    /// 2026-12-26 收体停滞已有同址快速重试，
    /// 负缓存再缩到 5s：一次上游抖动不把整集
    /// 锁满换线+重解析一轮。
    nonisolated static let quarkPlaylistFailureTTLSeconds:
        TimeInterval = 5

    nonisolated static func quarkPlaylistFailureActive(
        failedAt: Date, now: Date
    ) -> Bool {
        now.timeIntervalSince(failedAt)
            < quarkPlaylistFailureTTLSeconds
    }

    /// 极速 playlist 收体/首字节停滞阈值（秒）：
    /// 2026-12-26 74e3768 首字节 221ms 后收体
    /// 挂满 15s 硬截止 -1001，同链上一包 664ms
    /// 成功、再上一包 seg400——形态在成功/收体
    /// 挂/分片拒之间漂移，h2 流在收体中途停滞
    /// 时等满硬截止必死且吃掉起播看门狗 15s。
    /// 首字节 6s 无响应/收体 4s 无进展即判停滞
    /// 取消，同址快速重试一次（共享会话新流），
    /// 两次都停滞才共享失败走换线。
    nonisolated static let quarkPlaylistResponseStallSeconds:
        TimeInterval = 6
    nonisolated static let quarkPlaylistBodyStallSeconds:
        TimeInterval = 4

    nonisolated static func shouldRetryQuarkPlaylistStall(
        quarkFast: Bool, route: String, attempt: Int,
        stalled: Bool
    ) -> Bool {
        quarkFast && route == "playlist"
            && attempt == 0 && stalled
    }

    /// 代理请求发起者类别（只记类别不记 UA 值）：
    /// 区分正式引擎 reader/宿主 warm·预拉/
    /// AVPlayer 抽帧谁在首拉、谁在单飞等待。
    nonisolated static func proxyRequesterClassNote(
        userAgent: String?
    ) -> String {
        let ua = (userAgent ?? "").lowercased()
        if ua.isEmpty { return "无UA" }
        if ua.contains("lavf") || ua.contains("ffmpeg")
            || ua.contains("aether") {
            return "引擎reader"
        }
        if ua.contains("cfnetwork") || ua.contains("darwin") {
            return "宿主URLSession"
        }
        if ua.contains("okhttp") { return "okhttp" }
        if ua.contains("mozilla") { return "浏览器/AVPlayer" }
        return "自定义UA"
    }

    /// 是否应套自家 playlist 缓存代理：HLS 内容且不是自家
    /// 代理地址（防套自己成环）。spider 回环 HLS 要套：
    /// 分片经 /seg 落盘、预缓存按分片拉；净化层另有回环
    /// 排除，不受本判定影响。
    nonisolated static func isHLS(_ urlString: String) -> Bool {
        isHLSContent(urlString) && !isOwnProxyURL(urlString)
    }

    /// playlist 上游能否套自家代理：spider 回环 HLS
    /// （127.0.0.1:9988/spider/…/m3u8）是正常上游，
    /// 必须放行——旧版 playlistURL 一律拒回环，isHLS
    /// 判定说要套、代理层却套不上，正式播放绕代理
    /// 直连 spider、上下文 playlistProxyURL 为空，
    /// 连续预缓存每轮 0.1 秒拉 0MB 假结束、5 秒轮询
    /// 反复重启（2026-12-21《新聊斋》免费分享线：
    /// 起点 59%/90% 轮轮 0MB、现有缓存 0MB）。只挡
    /// 自家代理套自己成环，与 respond/direct 同口径。
    nonisolated static func shouldProxyPlaylistUpstream(
        _ urlString: String) -> Bool {
        validatedHTTPURL(urlString) != nil
            && !isOwnProxyURL(urlString)
    }

    /// 诊断用请求头名清单（只记名不记值）：分片 400 时
    /// 对照猫源给了哪些头、代理/引擎带了哪些头。
    nonisolated static func headerNamesNote(
        _ headers: [String: String]
    ) -> String {
        let names = effectiveHeaders(headers).keys
            .map { $0.lowercased() }.sorted()
        let joined = names.isEmpty ? "无" : names.joined(separator: ",")
        return joined + " UA类=" + userAgentKindNote(headers)
    }

    /// 诊断用请求头形态（只记长度与 cookie 键名，
    /// 不记任何值）：夸克极速 seg400/原画无首帧时
    /// 分辨 cookie 是正常键值串、超长 jar 形态还是
    /// 缺关键键——只看头名分不出来（2026-12-25
    /// b0e3633 诊断盲区）。
    nonisolated static func headerShapeNote(
        _ headers: [String: String]
    ) -> String {
        let effective = effectiveHeaders(headers)
        let lengths = effective
            .map { "\($0.key.lowercased())长\($0.value.count)" }
            .sorted().joined(separator: ",")
        var note = headerNamesNote(headers) + " " + lengths
        if let cookie = effective.first(where: {
            $0.key.lowercased() == "cookie"
        })?.value {
            let keys = cookie.split(separator: ";")
                .compactMap { pair -> String? in
                    let name = pair.split(separator: "=",
                                          maxSplits: 1).first?
                        .trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    guard let name, !name.isEmpty,
                          name.count <= 32,
                          name.allSatisfy({
                              $0.isLetter || $0.isNumber
                                  || $0 == "_" || $0 == "-"
                                  || $0 == "."
                          }) else { return nil }
                    return name
                }
            note += " cookie键["
                + (keys.isEmpty ? "无可辨键"
                   : keys.prefix(16).joined(separator: ","))
                + "]"
        }
        return note
    }

    /// UA 值类别（只报类别不报值）：诊断头名只有
    /// user-agent 分不清 okhttp/浏览器/蜘蛛自带，
    /// 采集 403/404 定性必须看类别。
    nonisolated static func userAgentKindNote(
        _ headers: [String: String]
    ) -> String {
        let value = effectiveHeaders(headers).first {
            $0.key.lowercased() == "user-agent"
        }?.value ?? ""
        if value.lowercased().hasPrefix("okhttp") { return "okhttp" }
        if value.contains("Mozilla/") { return "浏览器" }
        return value.isEmpty ? "无" : "自定义"
    }

    /// 采集站防盗链默认头：站点/猫源没给 UA 时补浏览器
    /// UA（引擎直连已有同口径，代理拉 playlist/分片旧版
    /// 用 CFNetwork 默认 UA，许多采集 CDN 直接 403/502）。
    nonisolated static let defaultBrowserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
        + "Version/17.0 Mobile/15E148 Safari/604.1"

    nonisolated static func effectiveHeaders(
        _ headers: [String: String]
    ) -> [String: String] {
        var result = headers
        if !result.keys.contains(where: {
            $0.lowercased() == "user-agent"
        }) {
            result["User-Agent"] = defaultBrowserUserAgent
        }
        return result
    }

    /// 采集（CMS）默认 UA：TVBox 安卓生态口径 okhttp，
    /// 采集 CDN 多认这个；浏览器 UA 反被防盗链拒
    /// （2026-12-23 ReelFlow 对照：其采集基本能播，
    /// 默认 okhttp/3.15；我们浏览器 UA 批量 404）。
    /// 配置/蜘蛛给了 UA 不覆盖。2026-12-23 真机：
    /// 咕噜秒播是蜘蛛站（type=3）采集线，只补 CMS
    /// 时蜘蛛采集仍发浏览器 UA，seg 403/404；现
    /// HLS 线不分源一律 okhttp，网盘直链不动。
    nonisolated static let collectionUserAgent = "okhttp/3.15"

    nonisolated static func collectionHeaders(
        _ headers: [String: String]
    ) -> [String: String] {
        var result = headers
        if !result.keys.contains(where: {
            $0.lowercased() == "user-agent"
        }) {
            result["User-Agent"] = collectionUserAgent
        }
        return result
    }

    nonisolated static func headerVariants(
        _ headers: [String: String]
    ) -> [[String: String]] {
        PrebufferProxyServer.headerVariants(headers)
    }

    /// 发布/预备共用头处理：@后缀全源解析剥尾巴；
    /// 采集站或 HLS 线无 UA 补 okhttp（蜘蛛采集线
    /// 同样吃到），已有 UA 不覆盖；非 HLS 直链
    /// （网盘原画）不动，后续 effectiveHeaders
    /// 仍补浏览器 UA。
    nonisolated static func playbackHeaders(
        url: String, headers: [String: String],
        collection: Bool
    ) -> (url: String, headers: [String: String]) {
        let parsed = parseHeaderSuffix(url)
        var merged = headers
        for (name, value) in parsed.headers {
            merged = merged.filter {
                $0.key.lowercased() != name.lowercased()
            }
            merged[name] = value
        }
        // spider 回环 cenc 短剧上一版正常：不补
        // okhttp，保持原头口径（4127934 回归比对）。
        if (collection || isHLSContent(parsed.url)),
           !isSpiderLoopbackCencURL(parsed.url) {
            merged = collectionHeaders(merged)
        }
        // 夸克极速原头 verbatim（1df 能播口径）：
        // 蜘蛛给的 UA 不覆盖，无 UA 才由上方
        // collectionHeaders 补 okhttp/3.15。
        return (parsed.url, merged)
    }

    /// TVBox 播放地址头后缀解析：采集蜘蛛/drpy 常把
    /// @Referer=…/@User-Agent=…/@Cookie=…/@Headers={json}
    /// 拼在地址尾巴，不解析等于丢头且 URL 带垃圾尾巴
    /// 上游 404（ReelFlow 有此解析）。剥尾巴进 headers，
    /// 后缀显式头覆盖已有同名头。无后缀原样返回。
    nonisolated static func parseHeaderSuffix(
        _ urlString: String
    ) -> (url: String, headers: [String: String]) {
        let keys = ["Referer", "User-Agent", "Cookie", "Headers"]
        var earliest: (index: String.Index, key: String)?
        for key in keys {
            if let range = urlString.range(
                of: "@\(key)=", options: .caseInsensitive),
               earliest == nil || range.lowerBound < earliest!.index {
                earliest = (range.lowerBound, key)
            }
        }
        guard let first = earliest else { return (urlString, [:]) }
        let cleanURL = String(urlString[..<first.index])
        var rest = String(urlString[first.index...])
        var headers: [String: String] = [:]
        while rest.hasPrefix("@") {
            var matched: String?
            for key in keys where rest.lowercased()
                .hasPrefix("@\(key.lowercased())=") {
                matched = key
                break
            }
            guard let key = matched else { break }
            rest = String(rest.dropFirst(key.count + 2))
            // 值到下一个 @Key= 或串尾；@Headers 的 JSON
            // 值含 } 时按配平截取，防 JSON 内 @ 误切。
            var valueEnd = rest.endIndex
            if key == "Headers", rest.hasPrefix("{") {
                var depth = 0
                var idx = rest.startIndex
                while idx < rest.endIndex {
                    if rest[idx] == "{" { depth += 1 }
                    if rest[idx] == "}" {
                        depth -= 1
                        if depth == 0 {
                            valueEnd = rest.index(after: idx)
                            break
                        }
                    }
                    idx = rest.index(after: idx)
                }
            } else {
                for next in keys {
                    if let range = rest.range(
                        of: "@\(next)=", options: .caseInsensitive),
                       range.lowerBound < valueEnd {
                        valueEnd = range.lowerBound
                    }
                }
            }
            let rawValue = String(rest[..<valueEnd])
            let value = rawValue.removingPercentEncoding ?? rawValue
            if key == "Headers" {
                if let data = value.data(using: .utf8),
                   let object = try? JSONSerialization
                       .jsonObject(with: data) as? [String: Any] {
                    for (name, item) in object {
                        if let text = item as? String {
                            headers[name] = text
                        }
                    }
                }
            } else {
                headers[key] = value
            }
            rest = String(rest[valueEnd...])
        }
        return (cleanURL, headers)
    }

    /// headers 指纹（playlist 跨 token 缓存键用）：
    /// 名小写排序+值拼接，只作字典键不落诊断。
    nonisolated static func headersFingerprint(
        _ headers: [String: String]
    ) -> String {
        effectiveHeaders(headers)
            .map { "\($0.key.lowercased())=\($0.value)" }
            .sorted().joined(separator: "&")
    }

    /// HLS 地址改写为本地缓存代理地址；开关关/非 HLS/代理
    /// 起不来返回 nil，调用方回退原地址（绝不阻塞起播）。
    func proxiedPlaylistURL(for urlString: String,
                            headers: [String: String],
                            force: Bool = false,
                            forceHLS: Bool = false,
                            cacheIdentity: String? = nil) async -> String? {
        // force：详情预载/预载下一集单独开启时也走缓存代理
        // 拉片头分片落盘，正式起播命中；不依赖预缓冲开关。
        // forceHLS：极速线路名判定，地址伪装后缀也按
        // playlist 套自家代理（旧链）。
        guard force || AppSettings.prebufferToFile,
              Self.validatedHTTPURL(urlString) != nil,
              forceHLS || Self.isHLS(urlString) else {
            return nil
        }
        let cacheKey = cacheIdentity.map {
            SparseMediaCache.shared.register(
                identity: $0, upstream: urlString, headers: headers,
                isHLS: true, playlistProxyURL: nil,
                limitBytes: currentLimitBytes)
        }
        guard let proxied = await proxy.playlistURL(
            upstream: urlString, headers: headers, cacheKey: cacheKey),
              Self.isValidProxyURL(proxied) else {
            // 改写结果不合格（host/port 异常）回退原地址直连。
            return nil
        }
        if let cacheIdentity {
            _ = SparseMediaCache.shared.register(
                identity: cacheIdentity, upstream: urlString,
                headers: headers, isHLS: true,
                playlistProxyURL: proxied, limitBytes: currentLimitBytes)
        }
        return proxied
    }

    /// 本地 playlist 文件（去广告净化产物）改写为缓存代理
    /// 地址：分片仍落盘缓存，净化与预缓冲可同时生效。
    func proxiedLocalPlaylistURL(fileURLString: String,
                                 headers: [String: String],
                                 cacheIdentity: String? = nil) async -> String? {
        guard AppSettings.prebufferToFile,
              let fileURL = URL(string: fileURLString), fileURL.isFileURL,
              let text = try? String(contentsOf: fileURL, encoding: .utf8),
              text.hasPrefix("#EXTM3U") else { return nil }
        let cacheKey = cacheIdentity.map {
            SparseMediaCache.shared.register(
                identity: $0, upstream: fileURLString, headers: headers,
                isHLS: true, playlistProxyURL: nil,
                limitBytes: currentLimitBytes)
        }
        guard let proxied = await proxy.localPlaylistURL(
            content: text, headers: headers, cacheKey: cacheKey),
              Self.isValidProxyURL(proxied) else { return nil }
        if let cacheIdentity {
            _ = SparseMediaCache.shared.register(
                identity: cacheIdentity, upstream: fileURLString,
                headers: headers, isHLS: true,
                playlistProxyURL: proxied, limitBytes: currentLimitBytes)
        }
        return proxied
    }

    /// 拖动预览单分片 playlist 经自家代理 serve：
    /// 分片/key/map URI 改写到 /seg（落盘命中读盘、
    /// 未落盘单飞拉一片落盘复用），AVPlayer 取帧用。
    /// 故意不带 cacheKey——带了 serve 时会把单片
    /// 清单登记覆盖整集分片表，预缓存/缓存条全乱；
    /// 会话头照带，/seg 拉上游防盗链口径不变。
    func previewPlaylistURL(content: String,
                            headers: [String: String],
                            quarkFast: Bool = false) async -> String? {
        guard let proxied = await proxy.localPlaylistURL(
            content: content, headers: headers, cacheKey: nil,
            quarkFast: quarkFast),
              Self.isValidProxyURL(proxied) else { return nil }
        return proxied
    }

    /// 直链文件本地代理转发（百度 dlink 探活全拒时）：AE 只连
    /// 127.0.0.1，代理带胜出/默认头 + Range 透传 + 重定向跟随
    /// （重定向保留头）流式转发，不落盘、不受预缓冲开关限制
    /// （这是可播性修复不是缓存）。代理起不来返回 nil 回退直连。
    func proxiedDirectURL(for urlString: String,
                          headers: [String: String],
                          cacheIdentity: String? = nil) async -> String? {
        guard Self.validatedHTTPURL(urlString) != nil,
              !Self.isOwnProxyURL(urlString),
              !Self.isHLS(urlString) else { return nil }
        // cacheIdentity 非空 = 预缓冲开：走稀疏落盘缓存应答；
        // 空 = 纯转发（百度探活/证书兜底等可播性修复）。
        let cacheKey = cacheIdentity.map {
            SparseMediaCache.shared.register(
                identity: $0, upstream: urlString, headers: headers,
                isHLS: false, playlistProxyURL: nil,
                limitBytes: currentLimitBytes)
        }
        guard let proxied = await proxy.directURL(
            upstream: urlString, headers: headers, cacheKey: cacheKey),
              Self.isValidProxyURL(proxied) else { return nil }
        return proxied
    }

    /// 预载登记后立即暖 playlist：只 GET 自家代理
    /// playlist 一次，上游拉取+缓存+分片清单登记在
    /// 地址最新鲜时完成（同正式起播 resolve 后立即
    /// 拉）。旧版等静默 5 秒后首段预拉才首拉，
    /// getM3u8 类 time 签名已老化/被净化先拉消费，
    /// 上游恒回 200 HTML 错误页、预载 0KB；正式
    /// 重解析立即拉同址能播（2026-12-24 热播）。
    /// 不拉分片，不破串行静默（静默防的是分片带宽
    /// 竞争）；60 秒 TTL 内首段/备机命中缓存。
    @discardableResult
    func warmPlaylist(proxyURLString: String) async -> Bool {
        guard Self.isOwnProxyURL(proxyURLString),
              Self.isHLSContent(proxyURLString),
              let url = URL(string: proxyURLString)
        else { return false }
        // 后台暖超时 5 秒（原 15）：暖只是抢新鲜度，
        // 慢上游不值得久占；超时首段/备机现拉兜底，
        // 且与在途暖同拉由代理单飞合并。
        let startedAt = Date()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(
                from: url),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8),
              Self.isPlaylistText(text) else {
            AppDiagnosticStore.shared.appendCacheNote(
                "预载暖playlist失败 耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms 首段将现拉")
            return false
        }
        AppDiagnosticStore.shared.appendCacheNote(
            "预载暖playlist成功 \(data.count)B 耗时\(Int(Date().timeIntervalSince(startedAt) * 1000))ms 已缓存")
        return true
    }

    /// 净化复用种代理缓存：净化已拉 playlist 且
    /// removed=0 时把原文+302 落点 base 种进代理
    /// playlistCache，代理 serve 命中免二拉同一
    /// playlist（少一跳延迟、不二次消费短时效
    /// 签名）。键口径与 respond 一致：upstream+
    /// headers 指纹，指纹按会话头（collectionHeaders
    /// 补 okhttp 后）算，净化拉取同口径。
    func seedPlaylistCache(upstream: String,
                           headers: [String: String],
                           text: String, base: URL) {
        guard Self.isPlaylistText(text) else { return }
        proxy.seedPlaylistCache(
            upstream: upstream, headers: headers,
            text: text, base: base)
        AppDiagnosticStore.shared.appendCacheNote(
            "净化复用种代理缓存 removed=0 文本\(text.utf8.count)B base=\(AppDiagnosticStore.maskedURL(base.absoluteString)) 代理免二拉")
    }

    // MARK: - 片头预拉（详情预加载 / 预载下一集共用）

    /// 预拉片头数据限量：HLS 经代理拉 playlist + 前几个分片
    /// 落盘（正式播放命中缓存）；直链 Range 拉前 byteLimit
    /// 字节存 heads（暖连接/服务器，播放器不复用该文件）。
    /// 任何失败静默放弃（服务器不支持 Range 等）。
    /// 返回实际预拉字节数（0=跳过/失败），供预载诊断定性。
    @discardableResult
    func prefetchHead(
        urlString: String, headers: [String: String],
        byteLimit: Int, outroSeconds: Int = 0,
        introSeconds: Int = 0,
        yieldToFormalPlayback: Bool = false,
        stopAtCacheLimit: Bool = false,
        onProgress: (@Sendable (Int) -> Void)? = nil
    ) async -> Int {
        // 已是自家代理 playlist（预载先改写再预拉的
        // 常态）：直接拉它分片经 /seg 落盘。spider
        // 回环 HLS 不是自家代理，落到下方先套代理——
        // 直拉 spider playlist 分片不落盘，预拉字节
        // 计数了、正式播放却命中不了。
        if Self.isOwnProxyURL(urlString),
           Self.isHLSContent(urlString),
           let playlistURL = URL(string: urlString) {
            return await prefetchSegments(
                playlistURL: playlistURL, byteLimit: byteLimit,
                outroSeconds: outroSeconds,
                introSeconds: introSeconds,
                yieldToFormalPlayback: yieldToFormalPlayback,
                stopAtCacheLimit: stopAtCacheLimit,
                onProgress: onProgress)
        }
        if Self.isHLS(urlString),
           let proxied = await proxiedPlaylistURL(for: urlString, headers: headers, force: true),
           let playlistURL = URL(string: proxied) {
            return await prefetchSegments(
                playlistURL: playlistURL, byteLimit: byteLimit,
                outroSeconds: outroSeconds,
                introSeconds: introSeconds,
                yieldToFormalPlayback: yieldToFormalPlayback,
                stopAtCacheLimit: stopAtCacheLimit,
                onProgress: onProgress)
        }
        // 直链 heads 兜底同让路：整段 Range 一拉最高
        // 32MB，正式播放期不让路与直链首段同抢上游。
        if yieldToFormalPlayback {
            await Self.waitPreloadYield(
                key: "")
            if Task.isCancelled { return 0 }
        }
        // 直链（网盘原画等）：Range 预拉片头落盘+片尾
        // （MKV Cues 常在尾部，引擎 load 要探尾），起播经
        // 本机 direct 代理先喂缓存再续上游（DirectProxyStream
        // 命中 .head/.tail），load 不再等网盘首字节。旧版
        // 只备地址不拉数据，load 11.6s/首帧 13.8s 即此。
        // token 时效内 Range 可复用；预载地址 10 分钟过期
        // 重新解析，缓存按完整地址 key 不串集。
        guard let url = Self.validatedHTTPURL(urlString),
              !Self.isOwnProxyURL(urlString) else { return 0 }
        // 直链兜底整段进内存再写 heads 文件：封顶
        // 32MB，200MB 预拉量只走稀疏块落盘路径，
        // 兜底不为大预拉量吃 200MB 内存。
        let byteLimit = min(byteLimit, 32 * 1024 * 1024)
        // spider 回环片头预拉封顶 8 秒：与探活 8 秒叠加也
        // 不再拖成 41 秒预拉 0KB；远程直链保留 20 秒。
        let headTimeout: TimeInterval =
            Self.isLoopbackHost(url.host) ? 8 : 20
        // 流式限量拉取：spider/网盘代理可能忽略 Range 回
        // 200 整文件（5GB），整包进内存不可。RangeBlockFetcher
        // 逐块收满上限即取消，200 也只截片头。
        func fetchRange(_ range: String, cap: Int) async -> (Data, HTTPURLResponse)? {
            var request = URLRequest(url: url)
            // 播放期块内真限速拉满 32MB 最低档约 43
            // 秒，超时须放宽防限速中途被掐；无播放
            // 不限速保持原封顶快失败。
            request.timeoutInterval = yieldToFormalPlayback
                ? max(headTimeout, 60) : headTimeout
            request.setValue(range, forHTTPHeaderField: "Range")
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            // heads 兜底整段最高 32MB 旧版全速突发，
            // 播放期同走块内真限速（无播放速率 nil）。
            let paceRate: (() -> Double?)? =
                yieldToFormalPlayback
                ? { SparseMediaCache.shared
                        .preloadPaceRateBytesPerSecond(
    ) }
                : nil
            guard let (http, data) = await RangeBlockFetcher
                .fetch(request: request, cap: cap,
                       require206: false, onChunk: nil,
                       paceRate: paceRate),
                  !data.isEmpty,
                  http.statusCode == 206
                    || http.statusCode == 200 else {
                return nil
            }
            return (data, http)
        }
        guard let (data, http) = await fetchRange(
            "bytes=0-\(max(byteLimit - 1, 0))", cap: byteLimit) else { return 0 }
        // 200=服务器忽略 Range 整文件回：只截片头存，
        // 总长取 Content-Length（可能为整文件长）。
        let capped = Data(data.prefix(byteLimit))
        var total: Int64 = 0
        if let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let tail = cr.split(separator: "/").last,
           let value = Int64(tail) {
            total = value
        } else if http.statusCode == 200,
                  let length = http.value(forHTTPHeaderField: "Content-Length"),
                  let value = Int64(length) {
            total = value
        }
        let dir = Self.headsDirectory
        let key = Self.cacheKey(for: urlString)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        try? capped.write(to: dir.appendingPathComponent(key + ".head"))
        let meta: [String: Any] = [
            "total": total,
            "contentType": http.value(forHTTPHeaderField: "Content-Type")
                ?? "application/octet-stream",
        ]
        if let metaData = try? JSONSerialization.data(withJSONObject: meta) {
            try? metaData.write(
                to: dir.appendingPathComponent(key + ".headmeta"))
        }
        var fetched = capped.count
        // 片尾 2MB：MKV 索引/时长探测常读尾部。
        let tailLimit: Int64 = 2 * 1024 * 1024
        if total > Int64(byteLimit) + tailLimit,
           let (tailData, _) = await fetchRange(
               "bytes=\(total - tailLimit)-\(total - 1)",
               cap: Int(tailLimit)),
           tailData.count > 0 {
            try? Data(tailData.suffix(Int(tailLimit))).write(
                to: dir.appendingPathComponent(key + ".tail"))
            fetched += min(tailData.count, Int(tailLimit))
        }
        // 首段完成不触发淘汰扫盘：淘汰由写盘守卫/
        // 地址发布触发，首段收尾与正式读片并发
        // 扫盘删除是延后期崩嫌疑（2026-12-22）。
        onProgress?(fetched)
        return fetched
    }

    /// 片头预拉起始片：与正式起播/连续预缓存同起点
    /// （片头点所在片）。旧版恒从第 0 片拉，采集线
    /// 片头前多为广告/失效片（正式从片头点起播、
    /// 预缓存从播放点起拉都绕开），首窗全失败即
    /// 整轮 0KB（2026-12-20 热播线路二：预缓存
    /// 345MB 正常、预载恒首窗全失败）。
    static func headSegmentStartIndex(
        durations: [Double], introSeconds: Int) -> Int {
        guard introSeconds > 0, !durations.isEmpty else { return 0 }
        var cursor = 0.0
        for (i, duration) in durations.enumerated() {
            cursor += max(duration, 0)
            if cursor > Double(introSeconds) { return i }
        }
        return max(durations.count - 1, 0)
    }

    /// 预载让路等待（HLS分片/heads兜底共用）：串行
    /// 模型真让路无封顶硬推，正式demand独占/真卡顿/
    /// lead见底/正式预缓存阶段活跃时暂停，解除或取消
    /// 才恢复；lead不足由爬坡速率收回。
    static func waitPreloadYield(key: String) async {
        var waited: TimeInterval = 0
        while SparseMediaCache.shared
                .shouldYieldPreloadContinuation(key: key),
              !Task.isCancelled {
            if waited == 0 {
                SparseMediaCache.shared.logYieldThrottled(
                    signature: "hlsPreloadYieldWait-\(key)",
                    message: "串行拉取让路正式播放 HLS暂停预拉 "
                        + SparseMediaCache.shared
                            .serialPullStageNote)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            waited += 0.5
        }
        if waited > 0, !Task.isCancelled {
            SparseMediaCache.shared.restartSerialPullRamp(
                reason: "HLS让路解除",
                pausedSeconds: waited)
        }
    }

    private func prefetchSegments(
        playlistURL: URL, byteLimit: Int,
        outroSeconds: Int = 0, introSeconds: Int = 0,
        yieldToFormalPlayback: Bool = false,
        stopAtCacheLimit: Bool = false,
        onProgress: (@Sendable (Int) -> Void)? = nil
    ) async -> Int {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let playlistFetch = try? await session.data(from: playlistURL)
        guard let (data, playlistResponse) = playlistFetch,
              (playlistResponse as? HTTPURLResponse).map({
                  (200..<300).contains($0.statusCode)
              }) ?? false,
              let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1),
              Self.isPlaylistText(text) else {
            // 0KB 定性：playlist 拉不到（代理 502=上游
            // 一次性签名二次拉被拒）与分片拉不到分开记。
            // 上游 200 回 HTML 错误页旧版被当清单解析，
            // HTML 行成 23 个假分片全 400 扫完才 0KB
            // （2026-12-24 热播线路二，分片路径=/<pre>）。
            let status = (playlistFetch?.1 as? HTTPURLResponse)?
                .statusCode ?? 0
            let bytes = playlistFetch?.0.count ?? 0
            AppDiagnosticStore.shared.appendCacheNote(
                "HLS片头预拉0KB playlist非清单 HTTP\(status) \(bytes)B")
            return 0
        }
        // 主 playlist：先跟随第一个变体（同样经代理改写）。
        let parsed = SparseMediaCache.parsePlaylistLines(
            text, base: playlistURL)
        let segmentURLs = parsed.urls.compactMap { URL(string: $0) }
        let segmentDurations = parsed.durations
        // 主 playlist 单/多变体都跟随第一个变体：多变体
        // 旧版把变体 playlist 当分片拉，片头预拉字节与
        // 时长全错位、续拉清单为空。
        if !segmentURLs.isEmpty,
           segmentURLs.allSatisfy({
               Self.isHLSContent($0.absoluteString)
           }) {
            return await prefetchSegments(
                playlistURL: segmentURLs[0], byteLimit: byteLimit,
                outroSeconds: outroSeconds,
                introSeconds: introSeconds,
                yieldToFormalPlayback: yieldToFormalPlayback,
                stopAtCacheLimit: stopAtCacheLimit,
                onProgress: onProgress)
        }
        // 并行分片预取（4 路）：旧版串行逐片拉，采集源
        // 单片 2-4 秒、片头 8-16MB 叠成预载下一集
        // 28-38 秒，切集等备机花瓣。分片经代理落盘，
        // 备机/正式播放命中；窗口推进到 byteLimit 即停，
        // 在途窗口拉完为止（最多多拉 3 片）。
        // 续拉终点不越片尾：EXTINF 累计总时长，片尾
        // 开始处所在片为最后一片（无时长信息不截）。
        var endIndex = segmentURLs.count
        let totalDuration = segmentDurations.reduce(0, +)
        if outroSeconds > 0, totalDuration > Double(outroSeconds) + 10 {
            let outroStart = totalDuration - Double(outroSeconds)
            var cursor = 0.0
            for (i, duration) in segmentDurations.enumerated() {
                cursor += duration
                if cursor > outroStart {
                    endIndex = i + 1
                    break
                }
            }
        }
        var fetched = 0
        // HLS 锚点口径（2026-12-23 与直链锚点向前
        // 连续同步）：从片头点所在片向后连续拉，
        // 百分比只计锚点后分片；片头 0 从第 0 片。
        var index = Self.headSegmentStartIndex(
            durations: segmentDurations,
            introSeconds: introSeconds)
        if index >= endIndex { index = 0 }
        AppDiagnosticStore.shared.appendCacheNote(
            "HLS预载锚点向前连续 起始片\(index)/\(segmentURLs.count) 片头\(introSeconds)s 目标\(byteLimit / 1024 / 1024)MB ")
        var consecutiveZeroSegments = 0
        var firstZeroStatuses: [Int] = []
        // 0KB 全零扫描预算：起始时刻（首窗前），
        // 6 秒无字节或连扫 8 片全零即判 0KB 放弃，
        // 不再扫满 32 片拖起播/重备判定。
        let zeroScanStartedAt = Date()
        var zeroVerdict = ""
        var zeroScannedSegments = 0
        // 播放中下一集 HLS 首段慢速单路
        // （2026-12-22 用户定，对齐 UZN）：
        // 限速按连接挂起，4 路并行等于
        // 4×2MB/s 又成全速冲，首段单片串行
        // 封顶 2MB/s；首段就绪后转预缓存
        // （pacePreload=false）恢复 4 路不限速
        // 持续拉到片尾，窗口间仍查让路——
        // 正式卡顿/领先不足时暂停。
        let preloadKey = SparseMediaCache.cacheKey(
            fromProxyURL: playlistURL.absoluteString) ?? ""
        // 串行爬坡限速期内部单窗，全速后放开。
        while index < endIndex, fetched < byteLimit,
              !Task.isCancelled {
            if stopAtCacheLimit,
               SparseMediaCache.shared.totalCachedBytes()
                   >= currentLimitBytes {
                AppDiagnosticStore.shared.appendCacheNote(
                    "下一集预缓存达缓存上限"
                    + "\(currentLimitBytes / 1024 / 1024)MB 停续拉")
                break
            }
            if yieldToFormalPlayback {
                await Self.waitPreloadYield(key: preloadKey)
                if Task.isCancelled { break }
            }
            let windowStartedAt = Date()
            let windowSize = yieldToFormalPlayback
                ? SparseMediaCache.shared.serialPullLaneCap()
                : 4
            let window = Array(segmentURLs[
                index..<min(index + windowSize, endIndex)])
            index += window.count
            let windowResult = await withTaskGroup(
                of: (bytes: Int, status: Int).self
            ) { group in
                for url in window {
                    group.addTask {
                        // 只计 2xx 非空分片：代理转上游拒绝
                        // 回 502 空体旧版计 0 尚可，带错误体
                        // 时会把错误页字节算成预拉进度。
                        if yieldToFormalPlayback {
                            var request = URLRequest(url: url)
                            request.timeoutInterval = 30
                            let result = await RangeBlockFetcher
                                .fetchDetailed(
                                    request: request,
                                    cap: 64 * 1024 * 1024,
                                    require206: false,
                                    onChunk: nil,
                                    paceRate: {
                                        SparseMediaCache.shared
.preloadPaceRateBytesPerSecond()
                                    },
                                    countUpstream: false)
                            let status = result.http?
                                .statusCode ?? 0
                            return (200..<300).contains(status)
                                ? (result.data.count, status)
                                : (0, status)
                        }
                        guard let (data, response) =
                                try? await session.data(from: url),
                              let http = response
                                as? HTTPURLResponse else {
                            return (0, 0)
                        }
                        return (200..<300).contains(http.statusCode)
                            ? (data.count, http.statusCode)
                            : (0, http.statusCode)
                    }
                }
                var sum = 0
                var statuses: [Int] = []
                for await result in group {
                    sum += result.bytes
                    statuses.append(result.status)
                }
                return (bytes: sum, statuses: statuses)
            }
            fetched += windowResult.bytes
            onProgress?(fetched)
            if yieldToFormalPlayback,
               windowResult.bytes > 0 {
                let delay = SparseMediaCache.shared
                    .preloadPaceDelay(
                        bytes: Int64(windowResult.bytes),
                        elapsed: Date().timeIntervalSince(
                            windowStartedAt),
)
                if delay > 0 {
                    var remaining = delay
                    while remaining > 0, !Task.isCancelled {
                        let step = min(remaining, 0.5)
                        try? await Task.sleep(nanoseconds:
                            UInt64(step * 1_000_000_000))
                        remaining -= step
                    }
                }
            }
            if windowResult.bytes == 0 {
                if firstZeroStatuses.isEmpty {
                    firstZeroStatuses = windowResult.statuses
                }
                consecutiveZeroSegments += window.count
                if fetched == 0 {
                    zeroScannedSegments += window.count
                    // 0KB 判定收紧：连扫 8 片全零或扫描
                    // 满 6 秒仍无字节即判上游不可用
                    // 放弃（原 32 片，慢失败窗叠成数十
                    // 秒才定性、切集/重备全被拖住）。
                    // 首窗死片/广告片仍跳窗续扫到预算
                    // 为止，不一窗判死。
                    let zeroElapsed = Date()
                        .timeIntervalSince(zeroScanStartedAt)
                    if zeroScannedSegments >= 8
                        || zeroElapsed >= 6 {
                        zeroVerdict = zeroScannedSegments >= 8
                            ? "连扫\(zeroScannedSegments)片全零"
                            : "扫描\(Int(zeroElapsed))s无字节"
                        break
                    }
                } else if consecutiveZeroSegments >= 32 {
                    // 已有字节后的连续死片留洞口径不变：
                    // 32 片全零才停续拉，不误杀中段洞。
                    break
                }
                continue
            }
            consecutiveZeroSegments = 0
        }
        if fetched == 0, !firstZeroStatuses.isEmpty {
            let segHost = segmentURLs.first?.host ?? "?"
            let maskedSegHost = segHost.split(separator: ".")
                .map { String($0.prefix(1)) + "***" }
                .joined(separator: ".")
            AppDiagnosticStore.shared.appendCacheNote(
                "HLS片头预拉0KB 首窗分片全失败 清单\(segmentURLs.count)片 状态\(firstZeroStatuses) 扫到片\(index) 判定\(zeroVerdict.isEmpty ? "清单扫完" : zeroVerdict) 扫描耗时\(Int(Date().timeIntervalSince(zeroScanStartedAt) * 1000))ms 分片host=\(maskedSegHost) 路径=\(segmentURLs.first?.path ?? "?")")
        }
        // 同上：首段完成不淘汰扫盘。
        return fetched
    }

    /// playlist 文本判定：容 BOM/首尾空白，首行须
    /// #EXTM3U。HTML 错误页/防盗链页不算清单。
    nonisolated static func isPlaylistText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("#EXTM3U")
            || trimmed.hasPrefix("\u{FEFF}#EXTM3U")
    }

    nonisolated static func cacheKey(for urlString: String) -> String {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 本地 HTTP 缓存代理

/// 续体一次性回值盒：超时与迟到回调竞速时只许首个 claim
/// 者 resume，防 withCheckedContinuation 重复 resume 崩溃。
final class OnceResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// 极简本地代理：/playlist 拉上游 playlist 并把分片/key/map
/// 地址改写到 /seg；/seg 先查落盘缓存，命中直出，未命中
/// 拉上游落盘再出。只监听回环，请求头按会话 token 保存
/// （猫源 UA/Referer/Cookie 透传上游）。
final class PrebufferProxyServer: @unchecked Sendable {
    /// 状态串行队列：sessions/流登记/playlist 缓存
    /// 等字典只在此队列读写（或 queue.sync 进入）。
    private let queue = DispatchQueue(label: "com.tvbox.prebuffer-proxy")
    /// 连接并发队列（2026-12-21 优化代理）：旧版
    /// listener 与所有连接共用一条串行队列，正式/
    /// 备机/抽帧连接的收发回调互相排队。连接回调改
    /// 并发队列，状态访问仍回串行队列同步取。
    private let connectionQueue = DispatchQueue(
        label: "com.tvbox.prebuffer-proxy.connections",
        attributes: .concurrent)
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var startWaiters: [(UInt16?) -> Void] = []
    private var sessions: [String: [String: String]] = [:]
    private var sessionOrder: [String] = []
    private var localPlaylists: [String: String] = [:]
    private var directStreams: [UUID: DirectProxyStream] = [:]
    private var cachedStreams: [UUID: CachedDirectStream] = [:]
    private var sessionCacheKeys: [String: String] = [:]
    /// playlist 上游响应缓存（token|upstream -> 文本+落点）：
    /// getM3u8 类地址带一次性签名，备机 load 首拉成功后
    /// 片头预拉/正式 load 再拉同一 playlist 上游回 HTML/
    /// 空体、代理 502、预拉恒 0KB（2026-12-20 热播线路二，
    /// 正式播放只拉一次+预缓存用已登记清单故正常）。
    /// 同会话同地址只拉上游一次，后续 serve 缓存改写。
    private var playlistCache: [String: (text: String, base: URL, fetchedAt: Date, seeded: Bool)] = [:]
    /// playlist 上游拉取单飞键（cacheID 同上）：
    /// warm 后台与备机/首段同拉同一 playlist 时
    /// 后到者等缓存落地，不双拉上游消费签名。
    /// 值=claim 时刻，供等待者面包屑报首拉已进行
    /// 时长、泄漏保险判 stale（见
    /// playlistClaimStaleSeconds）。
    private var playlistInFlight: [String: Date] = [:]
    /// /seg 在途单飞：备机先行与并行分片预取同片只拉
    /// 一次上游，后到者等同一结果（防双路抢采集源）。
    private var segInFlight: [String: Task<Data?, Never>] = [:]
    /// 极速会话 token 集：playlist 改写出的变体/
    /// 分片/key 地址 host 常非夸克域、也不在已登记
    /// 原址表里，旧判定靠 host/原址猜，分片可能掉进
    /// 头档阶梯逐档多拉。会话在注册时按原址定性，
    /// 改写全程带同一 token，极速身份随会话走。
    private var quarkFastSessions: Set<String> = []
    /// 极速 playlist 首拉失败 cacheID 集：同地址
    /// 再请求共享失败回 502，不二拉上游；新解析
    /// 新地址 cacheID 不同，不受影响。
    /// 值=失败登记时刻，TTL 过期后允许重解析
    /// 新一轮再 claim（见
    /// quarkPlaylistFailureTTLSeconds）。
    private var quarkPlaylistFailed: [String: Date] = [:]
    /// 极速分片首拉失败 upstream->时刻：TTL 内
    /// 同片再请求直接 502 不重拉（探针/生产者
    /// 重试风暴收口）；旧版无过期，一次 400 把
    /// 整集钉死（2026-12-26 5baca58：首片 400
    /// 后负缓存连环 502 满 32s nativeItemFailed，
    /// 重解析同址也永不重试）。TTL 同 playlist
    /// 负缓存 10s，过期后引擎/重解析可再拉一次。
    private var quarkSegFailed: [String: Date] = [:]

    private func registerSession(headers: [String: String],
                                 localContent: String? = nil,
                                 cacheKey: String? = nil,
                                 hls: Bool = false,
                                 quarkFast: Bool = false) -> String {
        let token = UUID().uuidString
        queue.sync {
            // HLS 会话无 UA 补 okhttp：旧版注册即补
            // 浏览器 UA，后续 fetch 见已有 UA 不再
            // 换，蜘蛛采集线 playlist/seg 全程浏览器
            // UA 被 CDN 拒。直链会话保持浏览器口径。
            sessions[token] = hls
                ? PrebufferCacheService.collectionHeaders(headers)
                : PrebufferCacheService.effectiveHeaders(headers)
            if let cacheKey { sessionCacheKeys[token] = cacheKey }
            if quarkFast { quarkFastSessions.insert(token) }
            sessionOrder.append(token)
            if let localContent {
                localPlaylists[token] = localContent
            }
            // 会话保活：上限 32→128 且在用 token 请求时
            // 触活移到队尾（touchSession），正式/备机在用
            // 会话不被新注册挤掉丢 headers（2026-12-23
            // 诊断半小时 standbyGen 到 31，旧上限正好挤掉
            // 在用 token 播一阵突然失败）。playlist 缓存
            // 跨 token 共享，不随会话淘汰清。
            while sessionOrder.count > 128 {
                let old = sessionOrder.removeFirst()
                sessions.removeValue(forKey: old)
                localPlaylists.removeValue(forKey: old)
                sessionCacheKeys.removeValue(forKey: old)
                quarkFastSessions.remove(old)
            }
        }
        return token
    }

    /// 净化复用种缓存（见 PrebufferCacheService
    /// .seedPlaylistCache）：键 upstream+会话头指纹，
    /// 与 respond 查缓存同口径；base 为净化拉取的
    /// 302 落点，相对分片按落点解析不按原地址。
    func seedPlaylistCache(upstream: String,
                           headers: [String: String],
                           text: String, base: URL) {
        let cacheID = upstream + "|"
            + PrebufferCacheService.headersFingerprint(
                PrebufferCacheService.collectionHeaders(headers))
        queue.sync {
            playlistCache[cacheID] = (text, base, Date(), true)
            while playlistCache.count > 128,
                  let oldest = playlistCache.keys.first {
                playlistCache.removeValue(forKey: oldest)
            }
        }
    }

    func localPlaylistURL(content: String,
                          headers: [String: String],
                          cacheKey: String? = nil,
                          quarkFast: Bool = false) async -> String? {
        guard let port = await ensureStarted() else { return nil }
        let token = registerSession(headers: headers, localContent: content,
                                    cacheKey: cacheKey, hls: true,
                                    quarkFast: quarkFast)
        let result = "http://127.0.0.1:\(port)/localplaylist.m3u8?t=\(token)"
            + (cacheKey.map { "&k=\($0)" } ?? "")
        return PrebufferCacheService.isValidProxyURL(
            result, expectedPort: port) ? result : nil
    }

    func playlistURL(upstream: String, headers: [String: String],
                     cacheKey: String? = nil) async -> String? {
        guard PrebufferCacheService
                .shouldProxyPlaylistUpstream(upstream),
              let port = await ensureStarted() else { return nil }
        let token = registerSession(
            headers: headers, cacheKey: cacheKey, hls: true,
            quarkFast: PrebufferCacheService
                .isQuarkFastURL(upstream)
                || PrebufferCacheService.isQuarkHost(
                    PrebufferCacheService
                        .validatedHTTPURL(upstream)?.host))
        let encoded = Self.base64URL(Data(upstream.utf8))
        let result = "http://127.0.0.1:\(port)/playlist.m3u8?u=\(encoded)&t=\(token)"
            + (cacheKey.map { "&k=\($0)" } ?? "")
        return PrebufferCacheService.isValidProxyURL(
            result, expectedPort: port) ? result : nil
    }

    /// 直链转发地址：保留上游扩展名（.mkv/.mp4 等）供引擎
    /// 判容器；扩展名只留字母数字防路径注入。
    func directURL(upstream: String, headers: [String: String],
                   cacheKey: String? = nil) async -> String? {
        guard let upstreamURL = PrebufferCacheService
                .validatedHTTPURL(upstream),
              !PrebufferCacheService.isOwnProxyURL(upstream),
              let port = await ensureStarted() else { return nil }
        let token = registerSession(headers: headers, cacheKey: cacheKey)
        let ext = upstreamURL.pathExtension.lowercased()
            .filter { $0.isLetter || $0.isNumber }
        // 网盘伪装音频后缀（夸克极速 [4.1GB]E06.mp3 实为
        // 视频/HLS）不保留：direct.mp3 会让引擎 audioOnly
        // 只出音频、宿主误进音频模式。真音乐经代理同走
        // direct，靠引擎 route 判纯音频，不靠后缀。
        let audioExts = ["mp3", "m4a", "aac", "flac", "wav",
                         "ogg", "oga", "opus", "wma"]
        let route = ext.isEmpty || ext.count > 5
            || audioExts.contains(ext)
            ? "direct" : "direct.\(ext)"
        let encoded = Self.base64URL(Data(upstream.utf8))
        let result = "http://127.0.0.1:\(port)/\(route)?u=\(encoded)&t=\(token)"
            + (cacheKey.map { "&k=\($0)" } ?? "")
        return PrebufferCacheService.isValidProxyURL(
            result, expectedPort: port) ? result : nil
    }

    private func ensureStarted() async -> UInt16? {
        let knownPort = queue.sync { port }
        if knownPort != 0 { return knownPort }
        // 2s 超时：监听起不来/状态回调丢失时 publishPlayUrl
        // 不能无限等在代理启动上（playUrl 恒 nil 全屏转圈），
        // 超时回 nil 调用方回退原地址直连。续体只回一次，
        // 迟到的 ready/failed 不重复 resume。
        return await withCheckedContinuation { continuation in
            let once = OnceResumeBox()
            let resume: (UInt16?) -> Void = { value in
                if once.claim() { continuation.resume(returning: value) }
            }
            queue.asyncAfter(deadline: .now() + 2) { resume(nil) }
            queue.async {
                if self.port != 0 {
                    resume(self.port)
                    return
                }
                self.startWaiters.append { resume($0) }
                guard self.listener == nil else { return }
                do {
                    // 只监听回环：旧版 .any 绑全部接口，局域网
                    // 可达此代理（与类注释「只监听回环」不符）。
                    // noDelay：响应头/小分片不等 Nagle 合并，
                    // seek 小读首字节不被攒包拖住。
                    let tcp = NWProtocolTCP.Options()
                    tcp.noDelay = true
                    let parameters = NWParameters(tls: nil, tcp: tcp)
                    parameters.requiredLocalEndpoint = .hostPort(
                        host: .ipv4(.loopback), port: .any)
                    let listener = try NWListener(using: parameters)
                    self.listener = listener
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            self.port = listener.port?.rawValue ?? 0
                            let waiters = self.startWaiters
                            self.startWaiters = []
                            waiters.forEach {
                                $0(self.port == 0 ? nil : self.port)
                            }
                        case .failed, .cancelled:
                            self.port = 0
                            self.listener = nil
                            let waiters = self.startWaiters
                            self.startWaiters = []
                            waiters.forEach { $0(nil) }
                        default:
                            break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in
                        self?.handle(connection)
                    }
                    listener.start(queue: self.queue)
                } catch {
                    self.listener = nil
                    let waiters = self.startWaiters
                    self.startWaiters = []
                    waiters.forEach { $0(nil) }
                }
            }
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: connectionQueue)
        receiveRequest(connection, buffer: Data())
    }

    /// 保活请求循环（2026-12-21 优化代理）：响应长度
    /// 已知且客户端请求保活时，喂完在同一连接收下一
    /// 条请求，seek 探索的小 Range 读不再每条新建
    /// TCP。增量收头（头可能分片到达）、流水线残留
    /// 字节带入下一轮、请求体按 Content-Length 消费
    /// 后才收下一条，防串帧。
    private func receiveRequest(_ connection: NWConnection,
                                buffer: Data) {
        if let parsed = Self.parseRequest(buffer) {
            let leftover = buffer.subdata(
                in: parsed.headerLength..<buffer.count)
            dispatch(connection, request: parsed.request,
                     leftover: leftover)
            return
        }
        // 头已收满却解析不出请求行=坏请求，立即断开
        // 不等 64KB 上限/客户端关闭。
        guard buffer.count < 65536,
              buffer.range(of: Data("\r\n\r\n".utf8)) == nil else {
            connection.cancel()
            return
        }
        connection.receive(minimumIncompleteLength: 1,
                           maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, let data, !data.isEmpty,
                  error == nil else {
                connection.cancel()
                return
            }
            var next = buffer
            next.append(data)
            if isComplete, Self.parseRequest(next) == nil {
                connection.cancel()
                return
            }
            self.receiveRequest(connection, buffer: next)
        }
    }

    private func dispatch(_ connection: NWConnection,
                          request: Request, leftover: Data) {
        // 请求体（GET/HEAD 正常无体）：先消费满
        // Content-Length，剩余才是下一条请求字节；
        // 声明超 1MB 的体不是播放请求，直接断开防
        // 无界累积。
        guard request.contentLength <= 1024 * 1024 else {
            connection.cancel()
            return
        }
        guard leftover.count >= request.contentLength else {
            connection.receive(minimumIncompleteLength: 1,
                               maximumLength: 65536) { [weak self] data, _, _, error in
                guard let self, let data, !data.isEmpty,
                      error == nil else {
                    connection.cancel()
                    return
                }
                var next = leftover
                next.append(data)
                self.dispatch(connection, request: request,
                              leftover: next)
            }
            return
        }
        let pipelined = leftover.subdata(
            in: request.contentLength..<leftover.count)
        // 直链转发流式进行（整文件不能进内存走 respond）。
        if request.path == "/direct"
            || request.path.hasPrefix("/direct.") {
            streamDirect(connection: connection, request: request,
                         leftover: pipelined)
            return
        }
        Task {
            let response = await self.respond(to: request)
            self.sendChunked(connection, data: response) { [weak self] in
                guard let self else {
                    connection.cancel()
                    return
                }
                if request.keepAlive {
                    self.receiveRequest(connection, buffer: pipelined)
                } else {
                    connection.cancel()
                }
            }
        }
    }

    /// 分片发送整包响应（HLS 分片可达数 MB）：256KB
    /// 一片顺序发，首片不等整包拷贝/发送完成信号
    /// 逐片背压，不把数 MB 一次压进连接队列。
    private func sendChunked(_ connection: NWConnection,
                             data: Data,
                             completion: @escaping () -> Void) {
        func sendFrom(_ offset: Int) {
            guard offset < data.count else {
                completion()
                return
            }
            let length = Int(SparseMediaCache.feedChunkLength(
                remaining: Int64(data.count - offset)))
            connection.send(
                content: data.subdata(in: offset..<(offset + length)),
                completion: .contentProcessed { _ in
                    sendFrom(offset + length)
                })
        }
        if data.isEmpty {
            completion()
        } else {
            sendFrom(0)
        }
    }

    private struct Request {
        var method: String
        var path: String
        var query: [String: String]
        var range: String?
        var keepAlive: Bool
        var contentLength: Int
        var userAgent: String?
    }

    /// HTTP 保活判定：1.1 默认保活（Connection: close
    /// 关），1.0 仅显式 keep-alive。
    static func shouldKeepAlive(httpVersion: String,
                                connection: String?) -> Bool {
        let tokens = (connection ?? "").lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if tokens.contains("close") { return false }
        if httpVersion == "HTTP/1.0" {
            return tokens.contains("keep-alive")
        }
        return true
    }

    /// 头未收满返回 nil（调用方继续收）；头收满但
    /// 请求行坏也返回 nil，靠 64KB 上限/连接关闭收尾。
    private static func parseRequest(_ data: Data)
        -> (request: Request, headerLength: Int)? {
        let terminator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: terminator) else {
            return nil
        }
        let headerData = data.subdata(in: 0..<headerRange.upperBound)
        guard let text = String(data: headerData, encoding: .utf8)
        else { return nil }
        let lines = text.split(separator: "\r\n",
                               omittingEmptySubsequences: false)
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let target = String(parts[1])
        let version = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"
        let pathQuery = target.split(separator: "?", maxSplits: 1)
        var query: [String: String] = [:]
        if pathQuery.count == 2 {
            for pair in pathQuery[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    query[String(kv[0])] = String(kv[1])
                }
            }
        }
        var range: String?
        var connection: String?
        var contentLength = 0
        var userAgent: String?
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("range:") {
                range = line.dropFirst(6)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else if lower.hasPrefix("connection:") {
                connection = line.dropFirst(11)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else if lower.hasPrefix("user-agent:") {
                userAgent = line.dropFirst(11)
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines)
            } else if lower.hasPrefix("content-length:") {
                contentLength = max(Int(line.dropFirst(15)
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines)) ?? 0, 0)
            }
        }
        let request = Request(
            method: String(parts[0]),
            path: String(pathQuery.first ?? "/"),
            query: query, range: range,
            keepAlive: shouldKeepAlive(httpVersion: version,
                                       connection: connection),
            contentLength: contentLength,
            userAgent: userAgent)
        return (request, headerRange.upperBound)
    }

    private func streamDirect(connection: NWConnection,
                              request: Request, leftover: Data) {
        guard let encoded = request.query["u"],
              let upstreamData = Self.base64URLDecode(encoded),
              let upstream = String(data: upstreamData, encoding: .utf8),
              let upstreamURL = PrebufferCacheService
                .validatedHTTPURL(upstream),
              // spider 回环代理（127.0.0.1:9988/spider/...）是
              // 网盘原画的正常上游，必须放行转发；只挡自家
              // 代理套自己成环。旧版按回环一律回 400，预载
              // 备机/命中 load 全被自家代理拒绝（真机 400），
              // 预拉直连 spider 成功、经代理必失败即此。
              !PrebufferCacheService.isOwnProxyURL(upstream)
        else {
            connection.send(
                content: Self.httpResponse(
                    status: 400, body: Data(),
                    contentType: "text/plain",
                    keepAlive: request.keepAlive),
                completion: .contentProcessed { [weak self] _ in
                    guard let self, request.keepAlive else {
                        connection.cancel()
                        return
                    }
                    self.receiveRequest(connection, buffer: leftover)
                })
            return
        }
        // 连接回调在并发队列，状态字典回串行队列取/登记。
        let headers = queue.sync {
            sessions[request.query["t"] ?? ""] ?? [:]
        }
        // 预缓冲开且带集键：稀疏落盘缓存应答（命中读盘、
        // 未命中边拉边存）；关/无集键走原转发。
        if AppSettings.prebufferToFile, let key = request.query["k"] {
            let id = UUID()
            let stream = CachedDirectStream(
                connection: connection, upstream: upstreamURL,
                headers: headers, range: request.range,
                headOnly: request.method == "HEAD", key: key,
                keepAlive: request.keepAlive) { [weak self] reusable in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.queue.async {
                    self.cachedStreams.removeValue(forKey: id)
                }
                if reusable {
                    self.receiveRequest(connection, buffer: leftover)
                } else {
                    connection.cancel()
                }
            }
            queue.sync { cachedStreams[id] = stream }
            stream.start()
            return
        }
        let id = UUID()
        let stream = DirectProxyStream(
            connection: connection, upstream: upstreamURL,
            headers: headers, range: request.range,
            headOnly: request.method == "HEAD",
            keepAlive: request.keepAlive) { [weak self] reusable in
            guard let self else {
                connection.cancel()
                return
            }
            self.queue.async {
                self.directStreams.removeValue(forKey: id)
            }
            if reusable {
                self.receiveRequest(connection, buffer: leftover)
            } else {
                connection.cancel()
            }
        }
        queue.sync { directStreams[id] = stream }
        stream.start()
    }

    private func respond(to request: Request) async -> Data {
        // 响应头保活口径与请求一致；port 回串行队列
        // 取快照（连接回调已改并发队列）。
        func response(status: Int, body: Data,
                      contentType: String,
                      range: String? = nil,
                      headOnly: Bool = false) -> Data {
            Self.httpResponse(status: status, body: body,
                              contentType: contentType, range: range,
                              headOnly: headOnly,
                              keepAlive: request.keepAlive)
        }
        let portSnapshot = queue.sync { port }
        // 会话触活：在用 token 移到淘汰队尾。
        if let token = request.query["t"], !token.isEmpty {
            queue.sync {
                if sessions[token] != nil,
                   let index = sessionOrder.firstIndex(of: token) {
                    sessionOrder.remove(at: index)
                    sessionOrder.append(token)
                }
            }
        }
        if request.path == "/localplaylist.m3u8" {
            let token = request.query["t"] ?? ""
            let content = queue.sync { localPlaylists[token] }
            guard let content,
                  let base = URL(string: "http://127.0.0.1/") else {
                return response(status: 404, body: Data(),
                                         contentType: "text/plain")
            }
            if let key = queue.sync(execute: {
                sessionCacheKeys[token]
            }) {
                let parsed = Self.playlistSegments(content, base: base)
                SparseMediaCache.shared.noteHLSPlaylist(
                    key: key, segmentUpstreams: parsed.upstreams,
                    durations: parsed.durations,
                    previewHeaderLines: parsed.headerLines)
            }
            let rewritten = Self.rewritePlaylist(
                content, base: base, port: portSnapshot, token: token)
            return response(
                status: 200, body: Data(rewritten.utf8),
                contentType: "application/vnd.apple.mpegurl",
                headOnly: request.method == "HEAD")
        }
        guard let encoded = request.query["u"],
              let upstreamData = Self.base64URLDecode(encoded),
              let upstream = String(data: upstreamData, encoding: .utf8),
              let upstreamURL = PrebufferCacheService
                .validatedHTTPURL(upstream),
              // spider 回环 HLS/分片是正常上游（同 direct
              // 口径放行），只挡自家代理套自己成环。
              !PrebufferCacheService.isOwnProxyURL(upstream)
        else {
            return response(status: 400, body: Data(),
                                     contentType: "text/plain")
        }
        let headers = queue.sync { sessions[request.query["t"] ?? ""] ?? [:] }
        let sessionQuarkFast = queue.sync {
            quarkFastSessions.contains(request.query["t"] ?? "")
        }
        if request.path == "/playlist.m3u8" {
            // 跨 token 共享：键 upstream+headers 指纹，
            // 详情备机/预载/正式同地址同头只拉上游一次
            // （旧键带 token 每次新注册不共享，一次性
            // 签名首拉成功再拉 404，ReelFlow 同注册共享）。
            let cacheID = upstream + "|"
                + PrebufferCacheService.headersFingerprint(headers)
            // TTL 60s：getM3u8 类签名 playlist 分片地址
            // 时效短，旧版无 TTL 恒 serve 旧表，分片全
            // 400、预载 0KB（2026-12-24 热播线路二，
            // 正式重解析 time 参数变了才绕开缓存）。
            let quarkUpstream = sessionQuarkFast
                || PrebufferCacheService
                    .isQuarkHost(upstreamURL.host)
                || PrebufferCacheService
                    .isQuarkFastURL(upstream)
            // 单飞：warm 后台/备机/首段同拉同一
            // playlist 时首拉者 claim，后到者轮询等
            // 缓存落地。极速真单拉：等首拉落地共享
            // 成功/失败，绝不等满兜底自拉第二遍
            // （见 playlistSingleFlightAction）；
            // 非极速封顶 5 秒兜底自拉旧口径。
            var cachedPlaylist: (text: String, base: URL)?
            var claimedPlaylistFetch = false
            var singleFlightWaited: TimeInterval = 0
            let requesterClass = PrebufferCacheService
                .proxyRequesterClassNote(
                    userAgent: request.userAgent)
            while true {
                let lookup = queue.sync {
                    () -> (hit: (text: String, base: URL)?,
                           wait: Bool, seeded: Bool,
                           previouslyFailed: Bool,
                           claimAgeSeconds: TimeInterval,
                           failedAgeSeconds: TimeInterval?,
                           staleClaimTaken: Bool,
                           failureExpired: Bool) in
                    // 夸克极速 playlist 无 TTL 共享
                    // （1df 能播口径）：同会话只拉一次，
                    // 不因 TTL 到期二拉消费签名；其余
                    // HLS 60s TTL 不变。
                    if let entry = playlistCache[cacheID],
                       quarkUpstream
                        || Date().timeIntervalSince(
                           entry.fetchedAt) < 60 {
                        return ((entry.text, entry.base),
                                false, entry.seeded, false,
                                0, nil, false, false)
                    }
                    playlistCache.removeValue(forKey: cacheID)
                    let now = Date()
                    var staleClaimTaken = false
                    if let claimedAt =
                        playlistInFlight[cacheID] {
                        let age = now
                            .timeIntervalSince(claimedAt)
                        if age < PrebufferCacheService
                            .playlistClaimStaleSeconds {
                            return (nil, true, false,
                                    false, age, nil,
                                    false, false)
                        }
                        // claim 泄漏保险：硬截止后仍
                        // 在途超 25s 只可能是 owner
                        // 未释放，接管重拉（面包屑
                        // 明记，正常永不触发）。
                        playlistInFlight
                            .removeValue(forKey: cacheID)
                        staleClaimTaken = true
                    }
                    playlistInFlight[cacheID] = now
                    var failedAge: TimeInterval?
                    var failureExpired = false
                    if let failedAt =
                        quarkPlaylistFailed[cacheID] {
                        failedAge = now
                            .timeIntervalSince(failedAt)
                        if !PrebufferCacheService
                            .quarkPlaylistFailureActive(
                                failedAt: failedAt,
                                now: now) {
                            quarkPlaylistFailed
                                .removeValue(forKey: cacheID)
                            failureExpired = true
                        }
                    }
                    return (nil, false, false,
                            failedAge != nil
                                && !failureExpired,
                            0, failedAge,
                            staleClaimTaken,
                            failureExpired)
                }
                if let hit = lookup.hit {
                    cachedPlaylist = hit
                    if lookup.seeded {
                        Task { @MainActor in
                            AppDiagnosticStore.shared
                                .appendCacheNote(
                                    "playlist命中净化种缓存 免二拉上游")
                        }
                    }
                    if singleFlightWaited > 0 {
                        let waitedMs = Int(
                            singleFlightWaited * 1000)
                        Task { @MainActor in
                            AppDiagnosticStore.shared
                                .appendCacheNote(
                                    "playlist单飞等待命中缓存 等\(waitedMs)ms 免双拉")
                        }
                    }
                    break
                }
                let action = PrebufferCacheService
                    .playlistSingleFlightAction(
                        quarkFast: quarkUpstream,
                        waitedSeconds: singleFlightWaited,
                        inFlight: lookup.wait,
                        hasCache: false,
                        previouslyFailed:
                            lookup.previouslyFailed)
                if action == .wait {
                    try? await Task.sleep(
                        nanoseconds: 100_000_000)
                    singleFlightWaited += 0.1
                    continue
                }
                if action == .sharedFailure {
                    // 首拉已失败/等超上限：共享失败
                    // 回 502，不自拉第二遍上游。lookup
                    // 已顺手 claim 的一并摘掉。
                    if !lookup.wait {
                        queue.sync {
                            playlistInFlight
                                .removeValue(forKey: cacheID)
                        }
                    }
                    // 共享失败三因分开记：负缓存命中
                    // （没等过/距失败时长）/等首拉
                    // 落地失败/等满上限首拉仍在途，
                    // 旧版一条日志分不清（101ms
                    // sourceOpenFailed 定性盲区）。
                    let reason = lookup.previouslyFailed
                        ? "负缓存命中 距失败\(Int((lookup.failedAgeSeconds ?? 0) * 1000))ms"
                        : (lookup.wait
                           ? "等满上限首拉仍在途 首拉已进行\(Int(lookup.claimAgeSeconds * 1000))ms"
                           : "等首拉落地失败")
                    Task { @MainActor in
                        AppDiagnosticStore.shared
                            .appendCacheNote(
                                "极速playlist单飞共享首拉失败 原因=\(reason) 发起者=\(requesterClass) 等\(Int(singleFlightWaited * 1000))ms 不自拉回502")
                    }
                    return response(
                        status: 502, body: Data(),
                        contentType: "text/plain")
                }
                claimedPlaylistFetch = !lookup.wait
                if claimedPlaylistFetch {
                    // 首拉 claim 面包屑：谁发起/等了
                    // 多久才 claim/是否接管泄漏
                    // claim/负缓存是否刚过期放行。
                    let staleNote = lookup.staleClaimTaken
                        ? " 接管泄漏claim" : ""
                    let expiredNote = lookup.failureExpired
                        ? " 负缓存过期放行 距失败\(Int((lookup.failedAgeSeconds ?? 0) * 1000))ms"
                        : ""
                    Task { @MainActor in
                        AppDiagnosticStore.shared
                            .appendCacheNote(
                                "playlist首拉claim 发起者=\(requesterClass) 极速\(quarkUpstream) 等\(Int(singleFlightWaited * 1000))ms\(staleNote)\(expiredNote)")
                    }
                }
                if lookup.wait {
                    Task { @MainActor in
                        AppDiagnosticStore.shared
                            .appendCacheNote(
                                "playlist单飞等满5s仍在途 兜底自拉")
                    }
                }
                break
            }
            func releasePlaylistFetchClaim() {
                guard claimedPlaylistFetch else { return }
                claimedPlaylistFetch = false
                queue.sync {
                    playlistInFlight.removeValue(forKey: cacheID)
                }
            }
            // 极速首拉失败登记：TTL 内同地址后续
            // 请求共享失败不二拉，过期后重解析新
            // 一轮可再 claim（见
            // quarkPlaylistFailureTTLSeconds）。
            func noteQuarkPlaylistFailure() {
                guard quarkUpstream else { return }
                queue.sync {
                    quarkPlaylistFailed[cacheID] = Date()
                    while quarkPlaylistFailed.count > 128,
                          let oldest = quarkPlaylistFailed
                            .min(by: { $0.value < $1.value })?
                            .key {
                        quarkPlaylistFailed
                            .removeValue(forKey: oldest)
                    }
                }
            }
            let text: String
            let baseURL: URL
            if let cachedPlaylist {
                text = cachedPlaylist.text
                baseURL = cachedPlaylist.base
            } else {
                // 透传档（ReelFlow 口径）：上游非 2xx/防盗链
                // HTML 原样透传状态与体，引擎看到真 404 走
                // 失败链换线；旧版回 502 空体是死路且掩盖
                // 真因。只有连响应都拿不到才回 502。
                guard var (data, http) = await Self.fetch(
                        url: upstreamURL, headers: headers,
                        route: "playlist", allowAnyStatus: true,
                        quarkFast: quarkUpstream)
                else {
                    noteQuarkPlaylistFailure()
                    releasePlaylistFetchClaim()
                    return response(
                        status: 502, body: Data(),
                        contentType: "text/plain")
                }
                func playlistText(_ body: Data) -> String? {
                    guard let decoded = String(
                            data: body, encoding: .utf8)
                            ?? String(data: body,
                                      encoding: .isoLatin1),
                          PrebufferCacheService
                            .isPlaylistText(decoded)
                    else { return nil }
                    return decoded
                }
                // 上游 2xx 回 HTML 错误页（热播 getM3u8
                // 预载期恒回、正式重解析能播）：去头
                // 重试一次探因，同分片去头口径只留
                // okhttp UA；仍非清单不透传 200——
                // 预拉把 HTML 行当假分片全 400、备机
                // Invalid data（2026-12-24）。
                if !quarkUpstream,
                   (200..<300).contains(http.statusCode),
                   playlistText(data) == nil,
                   (headers.keys.contains(where: {
                       ["cookie", "referer"].contains(
                           $0.lowercased())
                   }) || PrebufferCacheService
                       .userAgentKindNote(headers) == "浏览器"),
                   let retry = await Self.fetch(
                       url: upstreamURL,
                       headers: ["User-Agent":
                           PrebufferCacheService
                               .collectionUserAgent],
                       route: "playlist", allowAnyStatus: true),
                   (200..<300).contains(retry.1.statusCode),
                   playlistText(retry.0) != nil {
                    (data, http) = retry
                    Task { @MainActor in
                        AppDiagnosticStore.shared.appendCacheNote(
                            "playlist非清单去头重试成功")
                    }
                }
                guard (200..<300).contains(http.statusCode),
                      let fetchedText = playlistText(data) else {
                    // spider 回环上游失败回 502 快失败
                    // （上一版口径）：透传 HTML/404 给
                    // 备机引擎会挂 No response 等满
                    // 领先门（4127934 短集回归）。
                    // 2xx 非清单同回 502 快失败触发重解析，
                    // 不透传 200 HTML 冒充清单；非 2xx
                    // 仍透传真状态供引擎换线。
                    if PrebufferCacheService.isLoopbackHost(
                            upstreamURL.host)
                        || (200..<300).contains(http.statusCode) {
                        Task { @MainActor in
                            AppDiagnosticStore.shared
                                .appendCacheNote(
                                    "playlist非清单 HTTP\(http.statusCode) \(data.count)B \(Self.nonPlaylistTitleNote(data)) 回502")
                        }
                        noteQuarkPlaylistFailure()
                        releasePlaylistFetchClaim()
                        return response(
                            status: 502, body: Data(),
                            contentType: "text/plain")
                    }
                    noteQuarkPlaylistFailure()
                    releasePlaylistFetchClaim()
                    return response(
                        status: http.statusCode, body: data,
                        contentType: http.value(
                            forHTTPHeaderField: "Content-Type")
                            ?? "text/plain",
                        headOnly: request.method == "HEAD")
                }
                // 302 落点才是相对分片的基准：采集站 playlist
                // 常 302 到 CDN 另一路径，旧版按原地址解析相对
                // 分片全错位 404。重定向落本机已在 fetch 挡。
                text = fetchedText
                baseURL = http.url.flatMap {
                    PrebufferCacheService.validatedHTTPURL(
                        $0.absoluteString)
                } ?? upstreamURL
                queue.sync {
                    playlistCache[cacheID] = (text, baseURL, Date(), false)
                    // 跨 token 共享后不再随会话清，设上限
                    // 防长会话无界涨（文本小，128 份足够）。
                    while playlistCache.count > 128,
                          let oldest = playlistCache.keys.first {
                        playlistCache.removeValue(forKey: oldest)
                    }
                }
                releasePlaylistFetchClaim()
            }
            if let key = queue.sync(execute: {
                sessionCacheKeys[request.query["t"] ?? ""]
            }) {
                let parsed = Self.playlistSegments(text, base: baseURL)
                SparseMediaCache.shared.noteHLSPlaylist(
                    key: key, segmentUpstreams: parsed.upstreams,
                    durations: parsed.durations,
                    previewHeaderLines: parsed.headerLines)
            }
            let rewritten = Self.rewritePlaylist(
                text, base: baseURL, port: portSnapshot,
                token: request.query["t"] ?? "")
            return response(
                status: 200, body: Data(rewritten.utf8),
                contentType: "application/vnd.apple.mpegurl",
                headOnly: request.method == "HEAD")
        }
        if request.path == "/seg" {
            let cacheFile = PrebufferCacheService.segmentsDirectory
                .appendingPathComponent(
                    PrebufferCacheService.cacheKey(for: upstream) + ".seg")
            if let cached = try? Data(contentsOf: cacheFile), !cached.isEmpty {
                // 命中刷新 mtime，淘汰按最近使用走。
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()], ofItemAtPath: cacheFile.path)
                return response(
                    status: 200, body: cached,
                    contentType: Self.contentType(for: upstreamURL),
                    range: request.range,
                    headOnly: request.method == "HEAD")
            }
            // 极速分片真单拉：首拉失败同片再请求
            // 直接 502，不重拉消费签名（探针/生产者
            // 二次请求、预缓存重试都收口在此）。
            let segQuarkFast = sessionQuarkFast
                || PrebufferCacheService
                    .isQuarkHost(upstreamURL.host)
                || PrebufferCacheService
                    .isQuarkFastURL(upstream)
            if segQuarkFast,
               queue.sync(execute: {
                   quarkSegFailed[upstream].map {
                       PrebufferCacheService
                           .quarkPlaylistFailureActive(
                               failedAt: $0, now: Date())
                   } ?? false
               }) {
                Task { @MainActor in
                    AppDiagnosticStore.shared.appendCacheNote(
                        "极速分片失败负缓存命中 不重拉回502")
                }
                return response(status: 502, body: Data(),
                                         contentType: "text/plain")
            }
            let segKey = queue.sync(execute: {
                sessionCacheKeys[request.query["t"] ?? ""]
            })
            let fetchTask: Task<Data?, Never> = queue.sync {
                if let existing = segInFlight[upstream] {
                    return existing
                }
                // 落盘并入单飞任务：旧版先摘单飞回
                // 响应、再 detached 异步写盘，写盘
                // 落地前同片请求二次拉上游、二次写、
                // 双记账，写盘守卫还可能再触发淘汰
                // 与正式读片相撞（2026-12-22 延后期
                // 崩审计）。单飞保持到写盘落地，
                // 后到者等同一结果或直接命中落盘。
                let task = Task<Data?, Never> {
                    let result = await Self.fetch(
                        url: upstreamURL, headers: headers,
                        route: "seg", quarkFast: segQuarkFast)
                    guard let data = result?.0,
                          !data.isEmpty else { return nil }
                    // 落盘受设置上限守卫：超上限淘汰后
                    // 仍装不下只转发不写（播放不受
                    // 影响），防片尾引擎缓冲分片顶爆
                    // 上限堵死连续预缓存。
                    if SparseMediaCache.shared
                        .shouldCacheExternalWrite(
                            bytes: Int64(data.count),
                            key: segKey) {
                        try? FileManager.default
                            .createDirectory(
                                at: PrebufferCacheService
                                    .segmentsDirectory,
                                withIntermediateDirectories: true)
                        let existed = FileManager.default
                            .fileExists(atPath: cacheFile.path)
                        // 原子写防撕裂分片喂 demuxer。
                        if (try? data.write(
                            to: cacheFile,
                            options: .atomic)) != nil,
                           !existed {
                            SparseMediaCache.shared
                                .noteExternalWrite(
                                    bytes: Int64(data.count))
                        }
                    }
                    return data
                }
                segInFlight[upstream] = task
                return task
            }
            let fetchedData = await fetchTask.value
            queue.sync {
                if segInFlight[upstream] == fetchTask {
                    segInFlight.removeValue(forKey: upstream)
                }
            }
            guard let data = fetchedData else {
                if segQuarkFast {
                    queue.sync {
                        quarkSegFailed[upstream] = Date()
                        while quarkSegFailed.count > 512,
                              let oldest = quarkSegFailed
                                .min(by: { $0.value < $1.value })?
                                .key {
                            quarkSegFailed.removeValue(
                                forKey: oldest)
                        }
                    }
                }
                // 分片上游拒绝多为签名过期：失效含该分片
                // 的 playlist 缓存，下次拉表拿新鲜签名。
                // 夸克极速不失效（1df 能播口径）：旧表
                // 保留共享，不二拉 playlist。极速身份认
                // 会话标记，不只认分片 host——异域分片
                // 旧版在此失效旧表，下次拉表二拉上游。
                if !segQuarkFast {
                queue.sync {
                    // 分片行常是相对 URI，原文不含绝对
                    // upstream，旧 contains 恒不命中、旧表
                    // 不失效（2026-12-24 极速#01 seg400
                    // 同表反复 serve）。按解析出的绝对
                    // 分片清单匹配。
                    playlistCache = playlistCache.filter { entry in
                        !PrebufferCacheService.isQuarkFastURL(
                            String(entry.key.split(
                                separator: "|",
                                maxSplits: 1).first ?? ""))
                            && !entry.value.text.contains(upstream)
                            && !Self.playlistSegments(
                                entry.value.text,
                                base: entry.value.base)
                                .upstreams.contains(upstream)
                    }
                }
                }
                return response(status: 502, body: Data(),
                                         contentType: "text/plain")
            }
            return response(
                status: 200, body: data,
                contentType: Self.contentType(for: upstreamURL),
                range: request.range,
                headOnly: request.method == "HEAD")
        }
        return response(status: 404, body: Data(),
                                 contentType: "text/plain")
    }

    /// 分片 URI 含空格/竖线等未编码字符时先编码再解析：
    /// 旧版 validatedHTTPURL 拒空白，相对分片原样留下，
    /// 引擎按 127 代理地址解析必 404。
    static func encodedSegmentURI(_ uri: String) -> String {
        uri.replacingOccurrences(of: " ", with: "%20")
            .replacingOccurrences(of: "|", with: "%7C")
            .replacingOccurrences(of: "\"", with: "%22")
    }

    /// playlist 分片清单（绝对上游地址 + EXTINF 时长
    /// + 每片生效的 KEY/MAP 头行）：供缓存条按分片
    /// 时长映射区间、退出删除定位分片文件、单分片
    /// 预览 playlist 带加密/init 头。头行 URI 绝对化，
    /// KEY 轮换/MAP 变更按片记录当时生效行。
    static func playlistSegments(_ text: String, base: URL)
        -> (upstreams: [String], durations: [Double],
            headerLines: [[String]]) {
        var upstreams: [String] = []
        var durations: [Double] = []
        var headerLines: [[String]] = []
        var pendingDuration = 0.0
        var currentKeyLine: String?
        var currentMapLine: String?
        func currentHeaders() -> [String] {
            [currentKeyLine, currentMapLine].compactMap { $0 }
        }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n") {
            let line = String(rawLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXTINF:") {
                pendingDuration = Double(
                    line.dropFirst(8).split(separator: ",").first
                        ?? "") ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                // METHOD=NONE 后续片不加密，摘掉旧 key 行。
                currentKeyLine = line.contains("METHOD=NONE")
                    ? nil
                    : Self.absolutizedHeaderLine(line, base: base)
            } else if line.hasPrefix("#EXT-X-MAP:") {
                currentMapLine = Self.absolutizedHeaderLine(
                    line, base: base)
                // MAP 本身仍按分片登记（init 落盘/淘汰
                // 口径不变），在此一并登记不走下方分支。
                if let uri = SparseMediaCache
                    .playlistURIAttribute(line),
                   let absolute = URL(
                    string: encodedSegmentURI(uri),
                    relativeTo: base)?.absoluteURL.absoluteString,
                   PrebufferCacheService.validatedHTTPURL(absolute)
                    != nil,
                   !PrebufferCacheService.isOwnProxyURL(absolute),
                   !PrebufferCacheService.isHLSContent(absolute) {
                    upstreams.append(absolute)
                    durations.append(SparseMediaCache
                        .playlistDurationAttribute(line))
                    headerLines.append(currentHeaders())
                }
            } else if line.hasPrefix("#EXT-X-PART:")
                || line.hasPrefix("#EXT-X-MAP:"),
                      let uri = SparseMediaCache
                        .playlistURIAttribute(line),
                      let absolute = URL(
                        string: encodedSegmentURI(uri),
                        relativeTo: base)?
                        .absoluteURL.absoluteString,
                      PrebufferCacheService.validatedHTTPURL(absolute)
                        != nil,
                      !PrebufferCacheService.isOwnProxyURL(absolute),
                      !PrebufferCacheService.isHLSContent(absolute) {
                upstreams.append(absolute)
                durations.append(SparseMediaCache
                    .playlistDurationAttribute(line))
                headerLines.append(currentHeaders())
            } else if !line.isEmpty, !line.hasPrefix("#"),
                      let absolute = URL(
                        string: encodedSegmentURI(line),
                        relativeTo: base)?
                        .absoluteURL.absoluteString,
                      PrebufferCacheService.validatedHTTPURL(absolute)
                        != nil,
                      !PrebufferCacheService.isOwnProxyURL(absolute),
                      !PrebufferCacheService.isHLSContent(absolute) {
                upstreams.append(absolute)
                durations.append(pendingDuration)
                headerLines.append(currentHeaders())
                pendingDuration = 0
            }
        }
        return (upstreams, durations, headerLines)
    }

    /// KEY/MAP 头行 URI 绝对化（单分片预览 playlist
    /// serve 时再由 rewritePlaylist 改写到 /seg）；
    /// data: 内嵌 key 原样保留；解析不出/自家代理
    /// 返回 nil 摘行（预览失败回落抽帧器，不连累
    /// 正式播放——正式走整表改写不经此函数）。
    static func absolutizedHeaderLine(_ line: String,
                                      base: URL) -> String? {
        guard let uri = SparseMediaCache
                .playlistURIAttribute(line) else { return line }
        let lower = uri.lowercased()
        if lower.hasPrefix("data:") { return line }
        guard let absolute = URL(
                string: encodedSegmentURI(uri), relativeTo: base)?
                .absoluteURL.absoluteString,
              PrebufferCacheService.validatedHTTPURL(absolute)
                != nil,
              !PrebufferCacheService.isOwnProxyURL(absolute),
              let range = line.range(of: "URI=\""),
              let end = line[range.upperBound...]
                .firstIndex(of: "\"") else { return nil }
        return String(line[..<range.upperBound]) + absolute
            + String(line[end...])
    }

    /// playlist 改写：URI 行与 URI="..." 属性补全绝对地址后
    /// 指向代理；变体 playlist 走 /playlist，分片/key/map 走 /seg。
    static func rewritePlaylist(_ text: String, base: URL,
                                port: UInt16, token: String) -> String {
        // 端口非法时整表不改写，分片按原地址直连，
        // 绝不产出 http://127.0.0.1:0/... 之类坏地址。
        guard port != 0 else { return text }
        let text = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        func proxied(_ uri: String) -> String {
            let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            // data:/blob:/file: 等非 http URI（如内嵌 key）
            // 原样保留，包进代理必然拉不到。
            if lower.hasPrefix("data:") || lower.hasPrefix("blob:")
                || lower.hasPrefix("file:") || lower.hasPrefix("about:") {
                return uri
            }
            guard let absolute = URL(
                string: encodedSegmentURI(trimmed),
                relativeTo: base)?
                    .absoluteURL.absoluteString,
                  PrebufferCacheService.validatedHTTPURL(absolute) != nil,
                  // spider 回环分片/变体也要进代理落盘，
                  // 只挡自家代理套自己；变体按内容判定走
                  // /playlist，不再被当分片。
                  !PrebufferCacheService.isOwnProxyURL(absolute) else {
                return uri
            }
            let route = PrebufferCacheService.isHLSContent(absolute)
                ? "playlist.m3u8" : "seg"
            let encoded = base64URL(Data(absolute.utf8))
            let result = "http://127.0.0.1:\(port)/\(route)?u=\(encoded)&t=\(token)"
            return PrebufferCacheService.isValidProxyURL(
                result, expectedPort: port) ? result : uri
        }
        var out: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                out.append(line)
            } else if trimmed.hasPrefix("#") {
                if let range = line.range(of: "URI=\""),
                   let end = line[range.upperBound...].firstIndex(of: "\"") {
                    let uri = String(line[range.upperBound..<end])
                    out.append(String(line[..<range.upperBound])
                        + proxied(uri) + String(line[end...]))
                } else {
                    out.append(line)
                }
            } else {
                out.append(proxied(trimmed))
            }
        }
        return out.joined(separator: "\n")
    }

    private static var lastFetchFailureLog = Date.distantPast
    private static let fetchLogLock = NSLock()
    /// 分片去头才通的 host（夸克极速：蜘蛛给的浏览器
    /// UA+cookie/referer 带到签名分片上游回 400，
    /// ReelFlow 默认 okhttp 口径、历史直连引擎不带
    /// 这套头能播）。记住后该 host 分片直接去头拉，
    /// 不再每片先吃一次 400。
    private static var strippedSegHosts: Set<String> = []
    /// host+route 胜出头档下标，记住后直拉该档。
    private static var winningVariant: [String: Int] = [:]
    /// 头档阶梯全败负缓存（host+route -> 到期+命中
    /// 已记）：全败后 30 秒内同 host 只试首档
    /// （胜出档优先序首），死 host 每片逐档试错
    /// 叠数十秒的等待砍掉；到期恢复全阶梯，
    /// 任一档成功即清。单档失败不续期，防新地址
    /// 正确档变化时被负缓存永久挡住。
    private static var ladderNegativeUntil:
        [String: (until: Date, hitLogged: Bool)] = [:]
    /// playlist 上下文（Set-Cookie + playlist 地址）：
    /// 极速分片四档头全 400、无胜出面包屑，签名可能
    /// 绑 playlist 响应 cookie 或 Referer=playlist，
    /// 每拉独立 ephemeral 会话把它们丢了（引擎直连
    /// 同会话能播）。seg 拉取带上再试（2026-12-24）。
    private static var playlistContext:
        [String: (cookie: String?, referer: String)] = [:]

    /// 头组合阶梯：原样 → 换 okhttp UA 保 cookie/
    /// referer → 原 UA 摘 cookie/referer → 只 okhttp。
    /// 412=前置条件失败（签名绑头），400=头被拒，
    /// 两头都试才定性；去重保序。
    nonisolated static func headerVariants(
        _ headers: [String: String]
    ) -> [[String: String]] {
        func pick(_ names: [String]) -> [String: String] {
            headers.filter { names.contains($0.key.lowercased()) }
        }
        var swapped = headers
        for key in swapped.keys where key.lowercased() == "user-agent" {
            swapped[key] = nil
        }
        swapped["User-Agent"] = PrebufferCacheService.collectionUserAgent
        let all = [headers, swapped,
                   pick(["user-agent"]),
                   ["User-Agent": PrebufferCacheService.collectionUserAgent]]
        var seen = Set<String>(); var out: [[String: String]] = []
        for v in all {
            let fp = v.map { "\($0.key.lowercased())=\($0.value)" }
                .sorted().joined(separator: "&")
            if seen.insert(fp).inserted { out.append(v) }
        }
        return out
    }

    /// 阶梯胜出判定：playlist 路由 2xx 还须是真清单。
    /// 热播 getM3u8 上游对错头档回 HTTP200 HTML 错误
    /// 页（3397B 定长），旧版见 2xx 即胜出返回、阶梯
    /// 后面档位永不试，调用方只剩去头一档重试仍
    /// HTML 回 502，预载恒 0KB（2026-12-24）。
    nonisolated static func fetchAcceptable(
        route: String, status: Int, data: Data) -> Bool {
        guard (200..<300).contains(status) else { return false }
        guard route == "playlist" else { return true }
        guard let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
        else { return false }
        return PrebufferCacheService.isPlaylistText(text)
    }

    /// 非清单体定性只记 <title>（截 40 字）：3397B
    /// 是防盗链页还是签名过期页，下份诊断一眼分。
    /// 不记正文/地址参数。
    nonisolated static func nonPlaylistTitleNote(
        _ data: Data) -> String {
        guard let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
        else { return "无标题" }
        let lower = text.lowercased()
        guard let open = lower.range(of: "<title"),
              let close = lower.range(
                of: "</title>", range: open.upperBound..<lower.endIndex),
              let tagEnd = text.range(
                of: ">", range: open.upperBound..<close.lowerBound)
        else { return "无标题" }
        let title = text[tagEnd.upperBound..<close.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "无标题"
            : "标题「\(String(title.prefix(40)))」"
    }

    private static func fetch(url: URL,
                              headers: [String: String],
                              route: String = "seg",
                              allowAnyStatus: Bool = false,
                              quarkFast: Bool = false) async -> (Data, HTTPURLResponse)? {
        let host = url.host?.lowercased() ?? ""
        // 夸克极速单拉（阶梯试错消费签名），头集对齐
        // 参考壳（2026-12-24 用户证 UZN/ReelFlow AE
        // 非 mp3 极速都能播、我们 #01 seg400，撤
        // 「#01 上游坏」判读）：UZN 原 URL+头直给 AE
        // ingest，默认 UA 裸 okhttp、Accept */*、
        // Accept-Encoding identity、cookie jar 连续性、
        // credential 跨 host 剥离；ReelFlow Dart 代理
        // merge 头、默认 okhttp/3.15、无 cookie jar、
        // playlist 单拉共享。共同差异于我们：不用
        // 蜘蛛浏览器 UA、不用 URLSession 默认
        // gzip/br、playlist 上下文不丢。我们原头
        // （浏览器 UA+cookie+referer）单拉/阶梯/绕
        // 代理直连全 400，裸 okhttp+identity+上下文
        // 合并是未试组合。cookie/referer 原样保留
        // （摘头 playlist 412 已证伪）。
        if (quarkFast
                || PrebufferCacheService.isQuarkHost(host)
                || PrebufferCacheService
                    .isQuarkFastURL(url.absoluteString)),
           route == "playlist" || route == "seg" {
            // 极速整链回退 1df 能播口径：原头单拉，
            // 不换 UA、不加 Accept/identity、不合并
            // playlist Set-Cookie 上下文、不阶梯试错、
            // 重定向不剥 cookie（scrub 残留已撤）。
            if route == "playlist" {
                Task { @MainActor in
                    AppDiagnosticStore.shared.appendCacheNote(
                        "极速旧链恢复 自家代理原头单拉 playlist只拉一次 native关 探针2MiB/2s")
                }
            }
            if PrebufferCacheService
                .shouldRouteQuarkSegViaGateway(
                    host: host, route: route) {
                return await fetchQuarkSegViaGateway(
                    url: url, headers: headers)
            }
            return await fetchOnce(
                url: url, headers: headers, route: route,
                allowAnyStatus: allowAnyStatus,
                quarkFast: true)
        }
        var variants = PrebufferCacheService.headerVariants(headers)
        if route == "seg" {
            fetchLogLock.lock()
            // 分片 host 常与 playlist 不同子域：同注册域
            // （末两段）兜底取最近上下文。
            let suffix = host.split(separator: ".")
                .suffix(2).joined(separator: ".")
            let ctx = playlistContext[host]
                ?? playlistContext.first {
                    $0.key.hasSuffix(suffix)
                }?.value
            fetchLogLock.unlock()
            if let ctx {
                // 带 playlist cookie/Referer 的两档追加
                // 在四档后：原 UA 与 okhttp 各一。
                for base in [headers,
                             ["User-Agent": PrebufferCacheService
                                 .collectionUserAgent]] {
                    var v = base
                    v = v.filter {
                        !["cookie", "referer"].contains(
                            $0.key.lowercased())
                    }
                    if let cookie = ctx.cookie {
                        v["Cookie"] = cookie
                    }
                    v["Referer"] = ctx.referer
                    if !variants.contains(v) { variants.append(v) }
                }
            }
        }
        let key = host + "|" + route
        fetchLogLock.lock()
        let known = winningVariant[key]
        var negativeHit = false
        var negativeLogHit = false
        if route == "playlist" || route == "seg",
           let negative = ladderNegativeUntil[key] {
            if negative.until > Date() {
                negativeHit = true
                negativeLogHit = !negative.hitLogged
                ladderNegativeUntil[key] =
                    (negative.until, true)
            } else {
                ladderNegativeUntil.removeValue(forKey: key)
            }
        }
        fetchLogLock.unlock()
        var order = Array(variants.indices)
        if let known, variants.indices.contains(known) {
            order = [known] + order.filter { $0 != known }
        }
        if negativeHit, order.count > 1 {
            order = [order[0]]
            if negativeLogHit {
                let firstVariant = order[0]
                Task { @MainActor in
                    AppDiagnosticStore.shared.appendCacheNote(
                        "\(route)头档负缓存命中 只试首档\(firstVariant) 30s内不逐档")
                }
            }
        }
        var last: (Data, HTTPURLResponse)?
        var tried: [String] = []
        for idx in order {
            guard let result = await fetchOnce(
                url: url, headers: variants[idx], route: route,
                // playlist/seg 阶梯内看真状态定档；
                // seg 全败下方回 nil 不喂错误体。
                allowAnyStatus: allowAnyStatus
                    || route == "playlist" || route == "seg") else {
                tried.append("\(idx):无响应")
                continue
            }
            tried.append("\(idx):\(result.1.statusCode)")
            if fetchAcceptable(route: route,
                               status: result.1.statusCode,
                               data: result.0) {
                // 胜出档含原样档一并记：旧胜出档失效后
                // 不再每拉先吃一次失败。
                fetchLogLock.lock()
                winningVariant[key] = idx
                ladderNegativeUntil.removeValue(forKey: key)
                fetchLogLock.unlock()
                if idx != 0 {
                    Task { @MainActor in
                        AppDiagnosticStore.shared.appendCacheNote(
                            "\(route)头档\(idx)成功 host已记")
                    }
                }
                return result
            }
            last = result
            // 非清单路由非 2xx 不逐档（采集换线口径）；
            // playlist/seg 签名绑头才逐档试。
            if route != "playlist" && route != "seg" { break }
        }
        if route == "seg" || route == "playlist" {
            // 全阶梯真试满才进负缓存：负缓存期内只试
            // 首档的失败不续期，到期必恢复全阶梯
            // 复试一次（新地址/正确档变化能自愈）。
            var negativeNote = ""
            if tried.count > 1 {
                fetchLogLock.lock()
                ladderNegativeUntil[key] = (
                    Date().addingTimeInterval(30), false)
                fetchLogLock.unlock()
                negativeNote = " 负缓存30s只试首档"
            }
            // 全档失败汇总（旧日志 10 秒节流只剩原头
            // 一条，看不出阶梯试没试）：每档状态一览。
            let note = "\(route)头档全失败 [\(tried.joined(separator: ","))]"
                + negativeNote
            Task { @MainActor in
                AppDiagnosticStore.shared.appendCacheNote(note)
            }
        }
        // seg 全败回 nil：错误体不许当分片喂引擎。
        if route == "seg" { return nil }
        return last
    }

    private static func fetchOnce(url: URL,
                              headers: [String: String],
                              route: String = "seg",
                              allowAnyStatus: Bool = false,
                              quarkFast: Bool = false,
                              attempt: Int = 0) async -> (Data, HTTPURLResponse)? {
        var request = URLRequest(url: url)
        request.timeoutInterval = route == "playlist" ? 15 : 30
        // 显式口径（旧版靠默认）：不等待连通性
        // （waitsForConnectivity 默认 false，挂起
        // 等网络会把首拉拖过单飞等待上限）、不读
        // 本地缓存（ephemeral 本无缓存，签名地址
        // 绝不 serve 旧响应）。Accept 不手工加，
        // URLSession 默认 */* 与参考包同口径；
        // httpMaximumConnectionsPerHost 每拉独立
        // session 不共享连接池，分片并发不挤占
        // playlist 首拉的池内名额。
        // 极速不设 cachePolicy：参考包（dc5cbdd）
        // 无此行，reloadIgnoringLocalCacheData 会
        // 让 URLSession 附 Cache-Control: no-cache，
        // 是分片请求形态与参考包的已知差异之一，
        // 恢复参考形态单变量排除（ephemeral 本无
        // 缓存，不设不 serve 旧响应）。
        if !quarkFast {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        // playlist/seg 上游无 UA 一律 okhttp（与
        // 会话注册同口径，防调用方漏补又发浏览器）。
        for (key, value) in PrebufferCacheService
            .collectionHeaders(headers) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = request.timeoutInterval
        // playlist 资源总时长=硬截止（旧版 60s：
        // 空闲超时 15s 在连接建立/重定向/慢滴时
        // 不触发，首拉挂满 60s 才 -1001，单飞
        // 等待者 20s 先被误杀）；分片整段下载
        // 保持 60s 不变。
        config.timeoutIntervalForResource =
            route == "playlist"
            ? PrebufferCacheService
                .playlistFetchDeadlineSeconds
            : 60
        config.waitsForConnectivity = false
        // 每拉取独立 delegate：证书接受 + 302 时把会话头
        // 重新带上（URLSession 跨域重定向默认丢手工
        // Cookie/Referer，采集 CDN 落点无头即拒）；
        // 同时收集 body/连接指标（DNS/连接/TLS/
        // 首字节分段）供首拉挂住定性，session.data
        // 拿不到 taskMetrics。
        // 极速 playlist+分片共享同一 URLSession/连接池
        // （2026-12-26 单变量）：旧版每拉 ephemeral 新
        // 会话 invalidateAndCancel，playlist 与分片各建
        // h2 连接、cookie jar 不连续；UZN/ReelFlow 都是
        // 长命会话复用连接。共享会话只给极速，非极速
        // 保持每拉独立（头档阶梯/采集隔离不变）。
        let delegate: ProxyFetchDelegate
        let session: URLSession
        if quarkFast {
            delegate = ProxyFetchDelegate.sharedQuarkDelegate
            session = ProxyFetchDelegate.sharedQuarkSession
        } else {
            delegate = ProxyFetchDelegate()
            session = URLSession(configuration: config,
                                     delegate: delegate,
                                     delegateQueue: nil)
        }
        defer { if !quarkFast { session.invalidateAndCancel() } }
        let fetchStartedAt = Date()
        do {
            let fetched = try await Self
                .fetchData(session: session,
                           request: request,
                           headers: PrebufferCacheService
                               .collectionHeaders(headers),
                           delegate: delegate,
                           deadlineSeconds:
                               route == "playlist"
                               ? PrebufferCacheService
                                   .playlistFetchDeadlineSeconds
                               : nil,
                           stallWatch: quarkFast
                               && route == "playlist")
            let data = fetched.data
            let response = fetched.response
            guard let http = response as? HTTPURLResponse else {
                logFetchFailure(route: route, url: url,
                                detail: "非HTTP响应", headers: headers)
                return nil
            }
            // 远程重定向落到本机不跟随消费；上游本身是
            // spider 回环（playlist/分片）时落点回环正常。
            let finalIsOwnProxy = http.url.map {
                PrebufferCacheService.isOwnProxyURL($0.absoluteString)
            } ?? false
            let redirectedToLoopback =
                PrebufferCacheService.isLoopbackHost(http.url?.host)
                && !PrebufferCacheService.isLoopbackHost(url.host)
            guard (allowAnyStatus
                   || (200..<300).contains(http.statusCode)),
                  !finalIsOwnProxy, !redirectedToLoopback
            else {
                if route == "seg", quarkFast {
                    let keys = request.allHTTPHeaderFields?
                        .keys.sorted().joined(separator: ",")
                        ?? ""
                    let ext = url.pathExtension.lowercased()
                    let queryKeys = URLComponents(
                        url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?.map(\.name)
                        .joined(separator: ",") ?? ""
                    Task { @MainActor in
                        AppDiagnosticStore.shared.appendCacheNote(
                            "极速分片上游失败指纹 HTTP\(http.statusCode) 方法GET Range无 头键[\(keys)] 后缀.\(ext) 查询键[\(queryKeys)] \(fetched.metricsNote) 共享会话\(quarkFast) 尝试\(attempt)")
                    }
                }
                logFetchFailure(route: route, url: url,
                                detail: "HTTP \(http.statusCode)",
                                headers: headers)
                return nil
            }
            if route == "playlist",
               (200..<300).contains(http.statusCode),
               let host = url.host?.lowercased() {
                // 全量 Set-Cookie（旧版 split 只留第一个，
                // 多 cookie 绑定时 seg 仍缺键）。
                let fields = http.allHeaderFields.reduce(
                    into: [String: String]()) { acc, pair in
                    if let key = pair.key as? String,
                       let value = pair.value as? String {
                        acc[key] = value
                    }
                }
                let cookies = HTTPCookie.cookies(
                    withResponseHeaderFields: fields, for: url)
                let cookie = cookies.isEmpty
                    ? http.value(forHTTPHeaderField: "Set-Cookie")
                        .map { String($0.split(separator: ";").first ?? "") }
                    : cookies.map { "\($0.name)=\($0.value)" }
                        .joined(separator: "; ")
                fetchLogLock.lock()
                playlistContext[host] = (cookie, url.absoluteString)
                fetchLogLock.unlock()
            }
            SparseMediaCache.shared
                .noteUpstreamReceived(bytes: Int64(data.count))
            if route == "seg", quarkFast {
                // 分片上游请求形态指纹（只记形态不记
                // 值/地址参数）：方法/Range 有无/头键
                // 序/协议/重定向，与 playlist 首拉
                // 成功形态对照判 seg400 卡在哪层。
                let keys = request.allHTTPHeaderFields?
                    .keys.sorted().joined(separator: ",")
                    ?? ""
                Task { @MainActor in
                    AppDiagnosticStore.shared.appendCacheNote(
                        "极速分片上游成功 指纹 方法GET Range无 头键[\(keys)] \(fetched.metricsNote) 共享会话\(quarkFast) 尝试\(attempt)")
                }
            }
            if route == "playlist" {
                // 首拉成功分段面包屑：耗时/状态/
                // 字节/重定向/连接阶段，慢首拉
                // 卡在哪一段一眼分（只记打码
                // host 与头形态，不记地址参数）。
                let elapsedMs = Int(Date()
                    .timeIntervalSince(fetchStartedAt)
                    * 1000)
                let metrics = fetched.metricsNote + " 共享会话\(quarkFast) 尝试\(attempt)"
                Task { @MainActor in
                    AppDiagnosticStore.shared
                        .appendCacheNote(
                            "playlist首拉成功 耗时\(elapsedMs)ms HTTP\(http.statusCode) \(data.count)B \(metrics)")
                }
            }
            return (data, http)
        } catch {
            let elapsedMs = Int(Date()
                .timeIntervalSince(fetchStartedAt) * 1000)
            let stall = error as? ProxyFetchStallError
            logFetchFailure(
                route: route, url: url,
                detail: "错误码\((error as NSError).code) 耗时\(elapsedMs)ms \(stall?.metricsNote ?? "指标无") 共享会话\(quarkFast) 尝试\(attempt)\(stall.map { " 停滞已收\($0.receivedBytes)B" } ?? "")",
                headers: headers)
            if PrebufferCacheService
                .shouldRetryQuarkPlaylistStall(
                    quarkFast: quarkFast, route: route,
                    attempt: attempt, stalled: stall != nil) {
                Task { @MainActor in
                    AppDiagnosticStore.shared.appendCacheNote(
                        "极速playlist停滞同址快速重试 已收\(stall?.receivedBytes ?? 0)B 共享会话新流")
                }
                return await fetchOnce(
                    url: url, headers: headers, route: route,
                    allowAnyStatus: allowAnyStatus,
                    quarkFast: quarkFast, attempt: attempt + 1)
            }
            return nil
        }
    }

    /// 带硬截止的数据拉取：deadline 到取消任务
    /// （-1001/-999 由调用方按耗时定性），不靠
    /// 空闲超时猜。delegate 收 body/响应/指标，
    /// 完成回调只触发一次（URLSession 保证
    /// didCompleteWithError 单次）。
    private static func fetchData(
        session: URLSession, request: URLRequest,
        headers: [String: String],
        delegate: ProxyFetchDelegate,
        deadlineSeconds: TimeInterval?,
        stallWatch: Bool = false
    ) async throws -> (data: Data, response: URLResponse,
                       metricsNote: String) {
        try await withCheckedThrowingContinuation {
            continuation in
            let task = session.dataTask(with: request)
            let taskID = task.taskIdentifier
            delegate.register(
                taskID: taskID, headers: headers
            ) { data, response, error, metricsNote, stalled, bytes in
                if let error {
                    if stalled {
                        continuation.resume(throwing:
                            ProxyFetchStallError(
                                metricsNote: metricsNote,
                                receivedBytes: bytes))
                    } else {
                        continuation.resume(throwing: error)
                    }
                } else if let response {
                    continuation.resume(returning:
                        (data, response, metricsNote))
                } else {
                    continuation.resume(throwing:
                        URLError(.badServerResponse))
                }
            }
            task.resume()
            if deadlineSeconds != nil || stallWatch {
                Task {
                    let startedAt = Date()
                    while !task.progress.isFinished {
                        try? await Task.sleep(
                            nanoseconds: 250_000_000)
                        if task.progress.isFinished { break }
                        let elapsed = Date()
                            .timeIntervalSince(startedAt)
                        if let deadlineSeconds,
                           elapsed >= deadlineSeconds {
                            task.cancel()
                            break
                        }
                        if stallWatch,
                           delegate.isStalled(taskID: taskID) {
                            delegate.markStalled(taskID: taskID)
                            task.cancel()
                            break
                        }
                    }
                }
            }
        }
    }

    /// 极速分片经蜘蛛 gateway 拉取（实验，见
    /// shouldRouteQuarkSegViaGateway）：原头单拉，
    /// gateway 白名单只放行夸克分片形态，上游状态
    /// 经 x-upstream-status 回判读。gateway 未配置
    /// 时回退宿主直拉并明记，不冒充实验结果。
    private static func fetchQuarkSegViaGateway(
        url: URL, headers: [String: String]
    ) async -> (Data, HTTPURLResponse)? {
        let connection = SpiderGatewaySettings.connection
        guard !connection.baseURL.isEmpty,
              let endpoint = URL(
                string: connection.baseURL
                    + "/v1/quark-seg/fetch")
        else {
            Task { @MainActor in
                AppDiagnosticStore.shared.appendCacheNote(
                    "极速蜘蛛代理拉分片 gateway未配置 回退宿主直拉")
            }
            return await fetchOnce(
                url: url, headers: headers, route: "seg",
                allowAnyStatus: true)
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 35
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        if !connection.token.isEmpty {
            request.setValue("Bearer \(connection.token)",
                             forHTTPHeaderField: "Authorization")
        }
        let payload: [String: Any] = [
            "url": url.absoluteString,
            "headers": PrebufferCacheService
                .collectionHeaders(headers)
        ]
        request.httpBody = try? JSONSerialization
            .data(withJSONObject: payload)
        do {
            let (data, response) = try await URLSession.shared
                .data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let upstream = http.value(
                    forHTTPHeaderField: "x-upstream-status")
                    .flatMap(Int.init)
            else {
                logFetchFailure(
                    route: "seg", url: url,
                    detail: "蜘蛛代理无上游状态",
                    headers: headers)
                return nil
            }
            Task { @MainActor in
                AppDiagnosticStore.shared.appendCacheNote(
                    "极速蜘蛛代理拉分片 上游HTTP\(upstream) 字节\(data.count)")
            }
            guard (200..<300).contains(upstream) else {
                logFetchFailure(
                    route: "seg", url: url,
                    detail: "HTTP \(upstream) 蜘蛛代理",
                    headers: headers)
                return nil
            }
            SparseMediaCache.shared
                .noteUpstreamReceived(bytes: Int64(data.count))
            let synthetic = HTTPURLResponse(
                url: url, statusCode: upstream,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": http.value(
                        forHTTPHeaderField: "Content-Type")
                        ?? "application/octet-stream"
                ]) ?? http
            return (data, synthetic)
        } catch {
            logFetchFailure(
                route: "seg", url: url,
                detail: "蜘蛛代理错误码\((error as NSError).code)",
                headers: headers)
            return nil
        }
    }

    /// 上游失败面包屑（10 秒节流，只记路由/打码 host/状态，
    /// 不带地址参数）：502 定性到 playlist 还是分片、
    /// 403 防盗链还是 404 分片错位。
    private static func logFetchFailure(route: String, url: URL,
                                        detail: String,
                                        headers: [String: String]) {
        fetchLogLock.lock()
        let now = Date()
        // playlist 失败不节流：10s 节流曾把首拉
        // -1001 迟到/吞掉，时间线对不上（首拉
        // 03:20:23、失败日志 03:21:39）。分片
        // 失败量大保持节流。
        let shouldLog = route == "playlist"
            || now.timeIntervalSince(lastFetchFailureLog) > 10
        if shouldLog { lastFetchFailureLog = now }
        fetchLogLock.unlock()
        guard shouldLog else { return }
        let host = url.host ?? "?"
        let masked = host.split(separator: ".").map {
            String($0.prefix(1)) + "***"
        }.joined(separator: ".")
        Task { @MainActor in
            AppDiagnosticStore.shared.appendCacheNote(
                "采集代理上游失败 \(route) \(detail) host=\(masked) 头形态=\(PrebufferCacheService.headerShapeNote(headers))")
        }
    }

    private static func contentType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "ts", "m2ts": return "video/mp2t"
        case "m4s", "mp4": return "video/mp4"
        case "aac": return "audio/aac"
        case "key": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }

    static func httpResponse(status: Int, body: Data,
                                     contentType: String,
                                     range: String? = nil,
                                     headOnly: Bool = false,
                                     keepAlive: Bool = false) -> Data {
        var payload = body
        var statusLine = "\(status) \(status == 200 ? "OK" : "Error")"
        var extraHeaders = ""
        if let range, status == 200 {
            if let parsed = parseRange(range, total: body.count) {
                payload = body.subdata(in: parsed)
                statusLine = "206 Partial Content"
                extraHeaders = "Content-Range: bytes \(parsed.lowerBound)-\(parsed.upperBound - 1)/\(body.count)\r\n"
            } else if range.hasPrefix("bytes=") {
                // Range 起点超出分片（淘汰后重拉到更短
                // 错误体/引擎按旧长度请求尾部）：回
                // 416 明示不可满足，旧版回 200 整片
                // 与请求不符喂 demuxer 可 abort
                // （2026-12-22 延后期崩审计）。
                payload = Data()
                statusLine = "416 Range Not Satisfiable"
                extraHeaders = "Content-Range: bytes */\(body.count)\r\n"
            }
        }
        let header = "HTTP/1.1 \(statusLine)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(payload.count)\r\n"
            + "Accept-Ranges: bytes\r\n"
            + extraHeaders
            + "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        var response = Data(header.utf8)
        if !headOnly {
            response.append(payload)
        }
        return response
    }

    private static func parseRange(_ header: String, total: Int) -> Range<Int>? {
        // 仅支持 bytes=start-end / bytes=start- 形态。
        guard header.hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst(6)
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Int(parts[0]),
              start >= 0, start < total else { return nil }
        let end = Int(parts[1]).map { min($0 + 1, total) } ?? total
        guard end > start else { return nil }
        return start..<end
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return Data(base64Encoded: base64)
    }
}

// MARK: - 直链流式转发（百度 dlink 本地代理）

/// 上游直链 → 本机连接的流式转发：带会话头（UA/Cookie/
/// Referer）+ 播放器 Range 透传，重定向时把头重新带上
/// （URLSession 默认可能丢手工 Cookie，d.pcs 302 到 CDN 后
/// 无头即拒，疑似 AE sourceRefused 一因）。状态/长度/
/// Content-Range 原样回给引擎，引擎只连 127.0.0.1。
final class DirectProxyStream: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    private let connection: NWConnection
    private let upstream: URL
    private let headers: [String: String]
    private let range: String?
    private let headOnly: Bool
    /// 保活且响应长度已知、完整喂完才交回连接复用；
    /// 无长度（靠关连接定界）/上游失败一律关。
    private let keepAlive: Bool
    private let onFinish: (Bool) -> Void
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var sentHead = false
    private var finished = false
    private let lock = NSLock()
    private var pendingBytes = 0
    private var suspended = false
    /// 预载缓存已喂字节后上游续拉的 Range 覆盖。
    private var upstreamRangeOverride: String?
    private var cacheServedBytes = 0
    /// 本响应应喂体字节（头 Content-Length）与已喂
    /// 字节：完整喂完才可保活复用，防截断串帧。
    private var expectedBodyBytes: Int64?
    private var sentBodyBytes: Int64 = 0
    private var upstreamStartedAt = Date()
    /// 直链转发上游失败日志节流（10 秒一条）：
    /// 旧版非 2xx/无响应头/断流全静默，原画无
    /// 首帧时诊断无上游记录（2026-12-25）。
    private static let failureLogLock = NSLock()
    private static var lastFailureLog = Date.distantPast

    private func logUpstreamFailure(_ detail: String) {
        Self.failureLogLock.lock()
        let shouldLog = Date()
            .timeIntervalSince(Self.lastFailureLog) >= 10
        if shouldLog { Self.lastFailureLog = Date() }
        Self.failureLogLock.unlock()
        guard shouldLog else { return }
        let elapsedMs = Int(
            Date().timeIntervalSince(upstreamStartedAt) * 1000)
        let host = upstream.host ?? "?"
        let masked = host.split(separator: ".").map {
            String($0.prefix(1)) + "***"
        }.joined(separator: ".")
        let note = "直链代理上游失败 \(detail) host=\(masked) "
            + "耗时\(elapsedMs)ms 已喂\(sentBodyBytes)字节 "
            + "头形态=\(PrebufferCacheService.headerShapeNote(headers))"
        Task { @MainActor in
            AppDiagnosticStore.shared.appendCacheNote(note)
        }
    }

    init(connection: NWConnection, upstream: URL,
         headers: [String: String], range: String?,
         headOnly: Bool, keepAlive: Bool = false,
         onFinish: @escaping (Bool) -> Void) {
        self.connection = connection
        self.upstream = upstream
        self.headers = headers
        self.range = range
        self.headOnly = headOnly
        self.keepAlive = keepAlive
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
        if servePreloadCacheIfHit() { return }
        startUpstream()
    }

    private func startUpstream() {
        upstreamStartedAt = Date()
        var request = URLRequest(url: upstream)
        request.httpMethod = headOnly ? "HEAD" : "GET"
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        applyHeaders(to: &request)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 86_400
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config,
                                 delegate: self, delegateQueue: queue)
        self.session = session
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    /// 预载片头/片尾缓存命中：先喂缓存字节（本地磁盘，
    /// 毫秒级），再按偏移续拉上游拼成完整响应。引擎
    /// load 的 probesize/尾部索引探测直接吃缓存，不等
    /// 网盘。无缓存/范围不覆盖返回 false 走原转发。
    private func servePreloadCacheIfHit() -> Bool {
        guard !headOnly else { return false }
        let key = PrebufferCacheService.cacheKey(for: upstream.absoluteString)
        let dir = PrebufferCacheService.headsDirectory
        guard let metaData = try? Data(
                contentsOf: dir.appendingPathComponent(key + ".headmeta")),
              let meta = try? JSONSerialization.jsonObject(
                with: metaData) as? [String: Any],
              let total = (meta["total"] as? NSNumber)?.int64Value,
              total > 0 else { return false }
        let contentType = meta["contentType"] as? String
            ?? "application/octet-stream"
        // 解析请求 Range（bytes=start-end / start- / 无）。
        var start: Int64 = 0
        var end: Int64 = total - 1
        var isRange = false
        if let range, range.hasPrefix("bytes=") {
            let parts = range.dropFirst(6).split(separator: "-",
                                                 omittingEmptySubsequences: false)
            if parts.count == 2, let value = Int64(parts[0]) {
                start = value
                if let value = Int64(parts[1]) { end = min(value, total - 1) }
                isRange = true
            } else { return false }
        }
        guard start >= 0, end >= start, start < total else { return false }
        // 找覆盖 start 的缓存段：片头 [0,head) 或片尾 [total-tail,total)。
        var segment: Data?
        var segmentStart: Int64 = 0
        if let head = try? Data(
            contentsOf: dir.appendingPathComponent(key + ".head")),
           !head.isEmpty, start < Int64(head.count) {
            segment = head
            segmentStart = 0
        } else if let tail = try? Data(
            contentsOf: dir.appendingPathComponent(key + ".tail")),
           !tail.isEmpty {
            let tailStart = total - Int64(tail.count)
            if start >= tailStart {
                segment = tail
                segmentStart = tailStart
            }
        }
        guard let segment else { return false }
        let offset = Int(start - segmentStart)
        let available = segment.count - offset
        guard available > 0 else { return false }
        let serveCount = min(Int64(available), end - start + 1)
        let body = segment.subdata(in: offset..<(offset + Int(serveCount)))
        let length = end - start + 1
        var head = "HTTP/1.1 \(isRange ? 206 : 200) \(isRange ? "Partial Content" : "OK")\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(length)\r\n"
        if isRange {
            head += "Content-Range: bytes \(start)-\(end)/\(total)\r\n"
        }
        head += "Accept-Ranges: bytes\r\nConnection: "
            + (keepAlive ? "keep-alive" : "close") + "\r\n\r\n"
        sentHead = true
        cacheServedBytes = Int(serveCount)
        expectedBodyBytes = length
        sentBodyBytes = serveCount
        // 片头缓存可达 8/16MB：256KB 分片顺序发，
        // 不整包压连接队列（发送 FIFO 保序，上游
        // 续拉数据排在其后）。
        connection.send(content: Data(head.utf8),
                        completion: .contentProcessed { _ in })
        var chunkOffset = 0
        while chunkOffset < body.count {
            let chunkLength = Int(SparseMediaCache
                .feedChunkLength(
                    remaining: Int64(body.count - chunkOffset)))
            connection.send(
                content: body.subdata(
                    in: chunkOffset..<(chunkOffset + chunkLength)),
                completion: .contentProcessed { _ in })
            chunkOffset += chunkLength
        }
        let next = start + serveCount
        if next > end {
            if keepAlive {
                onFinish(true)
            } else {
                connection.send(
                    content: nil, contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] _ in
                        self?.connection.cancel()
                        self?.onFinish(false)
                    })
            }
            return true
        }
        // 续拉上游剩余范围；响应头已发，上游 didReceive
        // 不再重复发头（sentHead 守卫见下）。
        upstreamRangeOverride = "bytes=\(next)-\(end)"
        startUpstream()
        return true
    }

    private func applyHeaders(to request: inout URLRequest) {
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let upstreamRangeOverride {
            request.setValue(upstreamRangeOverride, forHTTPHeaderField: "Range")
        } else if let range {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
    }

    // 本地代理转发上游证书：音乐源等自配源证书被 AE 拒绝
    // （sourceCertificateRejected）时经代理播放，代理接受
    // 上游 server trust（仅用户自配源经本机代理这一路）。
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
        // 重定向落到自家代理不跟随（防代理环）；落到
        // spider 回环代理是网盘正常跳转，放行。
        guard !(request.url.map {
            PrebufferCacheService.isOwnProxyURL($0.absoluteString)
        } ?? false)
        else {
            completionHandler(nil)
            return
        }
        var redirected = request
        applyHeaders(to: &redirected)
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            logUpstreamFailure("非HTTP响应")
            completionHandler(.cancel)
            return
        }
        if !(200..<300).contains(http.statusCode) {
            logUpstreamFailure("HTTP \(http.statusCode)")
        }
        if !sentHead {
            sentHead = true
            if http.expectedContentLength >= 0 {
                expectedBodyBytes = http.expectedContentLength
            }
            connection.send(
                content: Self.responseHead(
                    http,
                    keepAlive: keepAlive
                        && expectedBodyBytes != nil),
                completion: .contentProcessed { _ in })
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        guard !headOnly else { return }
        sentBodyBytes += Int64(data.count)
        SparseMediaCache.shared
            .noteUpstreamReceived(bytes: Int64(data.count))
        lock.lock()
        pendingBytes += data.count
        let shouldSuspend = pendingBytes > 8 * 1024 * 1024 && !suspended
        if shouldSuspend { suspended = true }
        lock.unlock()
        if shouldSuspend { dataTask.suspend() }
        connection.send(content: data,
                        completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.pendingBytes -= data.count
            let shouldResume = self.suspended
                && self.pendingBytes < 2 * 1024 * 1024
            if shouldResume { self.suspended = false }
            self.lock.unlock()
            if shouldResume { self.task?.resume() }
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let already = finished
        finished = true
        lock.unlock()
        guard !already else { return }
        session.finishTasksAndInvalidate()
        if let error {
            logUpstreamFailure(
                "错误码\((error as NSError).code)"
                + (sentHead ? " 已发头" : " 无响应头"))
        } else if !sentHead {
            logUpstreamFailure("无响应头无错误")
        }
        if !sentHead {
            // 上游连响应头都没给（证书/连接/重定向环）：502
            // 明示代理已转发但上游拒，与直连 sourceRefused 区分。
            let body = Data("upstream refused".utf8)
            connection.send(
                content: PrebufferProxyServer.httpResponse(
                    status: 502, body: body, contentType: "text/plain",
                    keepAlive: keepAlive),
                completion: .contentProcessed { [weak self] _ in
                    guard let self else { return }
                    if !self.keepAlive { self.connection.cancel() }
                    self.onFinish(self.keepAlive)
                })
            return
        }
        // 长度已知且完整喂完（HEAD 无体）才保活复用；
        // 无长度靠关连接定界、截断/上游失败一律关，
        // 防下一条响应与残体串帧。
        let reusable = keepAlive && error == nil
            && expectedBodyBytes != nil
            && (headOnly || sentBodyBytes == expectedBodyBytes)
        if reusable {
            onFinish(true)
            return
        }
        connection.send(content: nil, contentContext: .finalMessage,
                        isComplete: true,
                        completion: .contentProcessed { [weak self] _ in
                            self?.connection.cancel()
                            self?.onFinish(false)
                        })
    }

    private static func responseHead(_ http: HTTPURLResponse,
                                     keepAlive: Bool) -> Data {
        let reason = HTTPURLResponse.localizedString(
            forStatusCode: http.statusCode)
        var head = "HTTP/1.1 \(http.statusCode) \(reason)\r\n"
        let passthrough = ["content-type", "content-length",
                           "content-range", "accept-ranges",
                           "etag", "last-modified"]
        var seen = Set<String>()
        for (key, value) in http.allHeaderFields {
            let name = String(describing: key)
            let lower = name.lowercased()
            guard passthrough.contains(lower),
                  seen.insert(lower).inserted else { continue }
            let cleaned = String(describing: value)
                .components(separatedBy: .newlines).joined(separator: " ")
            head += "\(name): \(cleaned)\r\n"
        }
        if !seen.contains("accept-ranges") {
            head += "Accept-Ranges: bytes\r\n"
        }
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        return Data(head.utf8)
    }
}


/// 代理拉取 delegate：证书接受（自配源）+ 重定向保留
/// 会话头（防采集 CDN 302 落点丢 UA/Referer/Cookie）。
final class ProxyFetchStallError: Error {
    let metricsNote: String
    let receivedBytes: Int
    init(metricsNote: String, receivedBytes: Int) {
        self.metricsNote = metricsNote
        self.receivedBytes = receivedBytes
    }
}

/// 代理拉取 delegate：证书接受（自配源）+ 重定向保留
/// 会话头（防采集 CDN 302 落点丢 UA/Referer/Cookie）。
/// 多任务路由（taskIdentifier -> 上下文）：极速
/// playlist+分片共享同一 URLSession/连接池时并发
/// 分片不串 body/头/指标；非极速每拉独立会话同走
/// 本 delegate 单任务。
final class ProxyFetchDelegate: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    /// 极速共享会话：长命 ephemeral（无落盘缓存，
    /// cookie jar/连接池在 playlist 与分片间连续，
    /// h2 多路复用）。只给极速 playlist/seg。
    static let sharedQuarkDelegate = ProxyFetchDelegate()
    static let sharedQuarkSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(
            configuration: config,
            delegate: sharedQuarkDelegate,
            delegateQueue: nil)
    }()

    private struct Context {
        var headers: [String: String]
        var onComplete: ((Data, HTTPURLResponse?, Error?,
                          String, Bool, Int) -> Void)?
        var body = Data()
        var httpResponse: HTTPURLResponse?
        var redirectCount = 0
        var metricsNote = "指标无"
        var startedAt = Date()
        var responseAt: Date?
        var lastDataAt: Date?
        var stalled = false
    }
    private let lock = NSLock()
    private var contexts: [Int: Context] = [:]

    func register(
        taskID: Int, headers: [String: String],
        onComplete: @escaping (Data, HTTPURLResponse?, Error?,
                               String, Bool, Int) -> Void
    ) {
        lock.lock()
        contexts[taskID] = Context(
            headers: headers, onComplete: onComplete)
        lock.unlock()
    }

    /// 停滞判定：首字节（响应头）6s 未到，或响应已到
    /// 收体 4s 无新数据。只对极速 playlist 启用
    /// （fetchData stallWatch），分片整段下载慢速
    /// 线路不误杀。
    func isStalled(taskID: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let ctx = contexts[taskID] else { return false }
        let now = Date()
        if let responseAt = ctx.responseAt {
            let last = ctx.lastDataAt ?? responseAt
            return now.timeIntervalSince(last)
                >= PrebufferCacheService
                    .quarkPlaylistBodyStallSeconds
        }
        return now.timeIntervalSince(ctx.startedAt)
            >= PrebufferCacheService
                .quarkPlaylistResponseStallSeconds
    }

    func markStalled(taskID: Int) {
        lock.lock()
        contexts[taskID]?.stalled = true
        lock.unlock()
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        contexts[dataTask.taskIdentifier]?.httpResponse =
            response as? HTTPURLResponse
        contexts[dataTask.taskIdentifier]?.responseAt = Date()
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        lock.lock()
        contexts[dataTask.taskIdentifier]?.body.append(data)
        contexts[dataTask.taskIdentifier]?.lastDataAt = Date()
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let tx = metrics.transactionMetrics.last
        else { return }
        func ms(_ start: Date?, _ end: Date?) -> String {
            guard let start, let end else { return "-" }
            return "\(Int(end.timeIntervalSince(start) * 1000))"
        }
        lock.lock()
        let redirects = contexts[task.taskIdentifier]?
            .redirectCount ?? 0
        contexts[task.taskIdentifier]?.metricsNote =
            "重定向\(redirects) 复用连接\(tx.isReusedConnection)"
            + " 协议\(tx.networkProtocolName ?? "-")"
            + " DNS\(ms(tx.domainLookupStartDate, tx.domainLookupEndDate))ms"
            + " 连接\(ms(tx.connectStartDate, tx.connectEndDate))ms"
            + " TLS\(ms(tx.secureConnectionStartDate, tx.secureConnectionEndDate))ms"
            + " 请求\(ms(tx.requestStartDate, tx.requestEndDate))ms"
            + " 首字节\(ms(tx.requestEndDate, tx.responseStartDate))ms"
            + " 收体\(ms(tx.responseStartDate, tx.responseEndDate))ms"
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let ctx = contexts.removeValue(
            forKey: task.taskIdentifier)
        lock.unlock()
        ctx?.onComplete?(
            ctx?.body ?? Data(), ctx?.httpResponse, error,
            ctx?.metricsNote ?? "指标无",
            ctx?.stalled ?? false, ctx?.body.count ?? 0)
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
        let originalIsLoopback = task.originalRequest?.url.map {
            PrebufferCacheService.isLoopbackHost($0.host)
        } ?? false
        guard !(request.url.map {
            PrebufferCacheService.isOwnProxyURL($0.absoluteString)
                || (PrebufferCacheService.isLoopbackHost($0.host)
                    && !originalIsLoopback)
        } ?? false) else {
            completionHandler(nil)
            return
        }
        lock.lock()
        contexts[task.taskIdentifier]?.redirectCount += 1
        let headers = contexts[task.taskIdentifier]?.headers ?? [:]
        lock.unlock()
        var redirected = request
        for (key, value) in PrebufferCacheService
            .effectiveHeaders(headers) {
            redirected.setValue(value, forHTTPHeaderField: key)
        }
        completionHandler(redirected)
    }
}

/// 本机代理上游证书接受（见 DirectProxyStream 同口径）。
final class ProxyTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    static let shared = ProxyTrustDelegate()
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
}
