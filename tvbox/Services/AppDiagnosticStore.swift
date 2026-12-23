import Foundation
#if os(iOS)
import UIKit
#endif

/// 诊断导出：播放失败/设置页一键复制分享。只含打码信息：
/// scheme/域名打码/后缀/query 键名、header 键与有无、引擎
/// 梯队、探活状态、KSOptions 关键字段、配置监听、弹幕、
/// 徽章、版本。不含完整 token/Cookie/凭据。
@MainActor
final class AppDiagnosticStore: ObservableObject {
    static let shared = AppDiagnosticStore()
    @Published var playbackSection = "（暂无播放失败记录）"
    /// 解析侧诊断（百度直链探活形态/胜出/本地代理转发）：
    /// 独立字段拼进播放段，播放器首帧/失败覆写 playbackSection
    /// 时不被冲掉。
    @Published var resolveNote = ""
    /// 起播分段计时（详情页写解析/净化代理段，播放器首帧/
    /// 失败时拼 load/首帧段）：定位起播慢在解析、探活
    /// （探活耗时在 resolveNote）、净化/代理还是引擎 load。
    @Published var startupTimingNote = ""
    @Published var configSection = "（未查询）"
    @Published var danmakuSection = "（未请求）"
    /// 弹幕开关/渲染独立行：loader 状态段会被状态变化覆写，
    /// 开关与渲染快照单独存，导出时拼进 [弹幕] 段。
    @Published var danmakuSwitchSection = "开关 未进播放页"
    @Published var danmakuRenderSection = "渲染 未挂载"
    /// 字幕独立段：按剧记忆/当前轨/来源/语言/偏移/第二
    /// 字幕/自动选轨触发（用户 2026-12-15 要求加诊断）。
    @Published var subtitleSection = "（未进播放页）"
    @Published var subtitleSecondarySection = "第二字幕 未加载"
    @Published var audioInsetNote = ""
    /// 唱片旋转条件五值+图层状态（2026-12-23 竖屏封面
    /// 不转、暂停再播不恢复，定性用）。
    @Published var audioSpinNote = ""
    /// 画中画独立段：PiP 每步（点按/possible/start 结果/
    /// delegate 回调）追加记录，首帧/失败覆写 playbackSection
    /// 时不被冲掉——PiP 三轮无日志全靠猜，此段定性。
    @Published var pipNote = ""
    func appendPiPNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        pipNote += "\n[\(stamp)] \(line)"
        if pipNote.count > 4000 { pipNote = String(pipNote.suffix(4000)) }
    }
    /// 预载独立段：预载下一集/详情预载的触发、解析、片头
    /// 预拉字节、命中/过期/未命中原因逐条记录，定位
    /// 「开了预载切集仍等几秒」卡在哪一段。
    @Published var preloadNote = ""
    /// 预载真实数据快照（目标/已拉/备机/续拉状态）：
    /// preparePlayback 各阶段覆写，导出时与百分比模型、
    /// 备机状态、缓存段片头预拉状态拼成 [预载真实数据]。
    @Published var preloadRealDataSection = "（无预载快照）"
    func appendPreloadNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        preloadNote += "\n[\(stamp)] \(line)"
        if preloadNote.count > 4000 { preloadNote = String(preloadNote.suffix(4000)) }
    }
    /// 拖动预览独立段：开关、AE 缓存帧支持/命中、AVAsset
    /// 兜底资格/命中逐条记录，定位预览不出图卡在哪路。
    @Published var seekPreviewNote = ""
    func appendSeekPreviewNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        seekPreviewNote += "\n[\(stamp)] \(line)"
        if seekPreviewNote.count > 4000 {
            seekPreviewNote = String(seekPreviewNote.suffix(4000))
        }
    }
    /// 回前台恢复独立段：长后台暂停后引擎/管线健康检查、
    /// 探活播放、超时同地址重载/失败换线逐条记录。
    @Published var foregroundNote = ""
    func appendForegroundNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        foregroundNote += "\n[\(stamp)] \(line)"
        if foregroundNote.count > 4000 {
            foregroundNote = String(foregroundNote.suffix(4000))
        }
    }
    /// 缓存独立段：落盘量/命中率/预拉状态/退出删除动作。
    @Published var cacheNote = ""
    func appendCacheNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        cacheNote += "\n[\(stamp)] \(line)"
        if cacheNote.count > 4000 {
            cacheNote = String(cacheNote.suffix(4000))
        }
    }
    /// 大领先卡顿诊断独立行（2026-12-23）：buffered
    /// 尾/领先/缓存区间连续性/首洞/demand 块距/
    /// droppedFrames 暴露情况，单独存防 cacheNote
    /// 4000 字滚动冲掉，导出拼进 [缓存] 段尾。
    @Published var stallDiagnosticNote = ""
    func appendStallDiagnosticNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        stallDiagnosticNote += "\n[\(stamp)] \(line)"
        if stallDiagnosticNote.count > 3000 {
            stallDiagnosticNote = String(
                stallDiagnosticNote.suffix(3000))
        }
    }
    /// 耗电独立段：播放会话电量/掉电速率、热状态变化时刻
    /// 及当时弹幕/预缓存/解码状态、每分钟采样汇总。
    @Published var powerNote = ""
    func appendPowerNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        powerNote += "\n[\(stamp)] \(line)"
        if powerNote.count > 8000 {
            powerNote = String(powerNote.suffix(8000))
        }
    }
    /// 海报独立段：Hero 匹配覆盖/当前页高清状态 + 匹配
    /// 无结果逐条（2026-12-15 滑大海报闪退+高清不出）。
    @Published var heroSection = "（未进首页）"
    @Published var heroNote = ""
    func appendHeroNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        heroNote += "\n[\(stamp)] \(line)"
        if heroNote.count > 4000 { heroNote = String(heroNote.suffix(4000)) }
    }
    /// 方向独立段：每次方向掩码/几何请求与延迟恢复的
    /// 拦截/放行逐条记录，定位「横屏缓冲突然转竖屏
    /// 缓冲再转横屏」是谁把掩码打回竖屏（用户
    /// 2026-12-15 报告，偶发）。
    @Published var orientationNote = ""
    func appendOrientationNote(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        orientationNote += "\n[\(stamp)] \(line)"
        if orientationNote.count > 4000 {
            orientationNote = String(orientationNote.suffix(4000))
        }
    }
    @Published var badgeSection = "（未匹配：徽章匹配未被调用，播放页未挂载或未进全屏）"

    private init() {}

    /// 打码必须如实保留 scheme/host/端口/路径首段，省略处
    /// 一律用「…」标记，绝不把路径尾段直接拼到 host 后面
    /// （旧版 host+path.suffix(32) 把引擎代理
    /// http://localhost:9988/proxy/player/wexYueYue/3/proxy/
    /// yueyue/m3u8 打码成 http://localhoster/wexYueYue/...，
    /// 看起来像代理把域名截断拼到了 localhost 后）。
    nonisolated static func maskedURL(_ urlString: String) -> String {
        guard let components = URLComponents(string: urlString),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty else {
            return "无法解析的地址（长\(urlString.count)）"
        }
        // data:/blob: 等无 host 地址只报 scheme+长度，不拼假路径。
        guard scheme == "http" || scheme == "https" || scheme == "file" else {
            return "\(scheme):（长\(urlString.count)）"
        }
        let rawHost = components.host ?? ""
        if (scheme == "http" || scheme == "https"), rawHost.isEmpty {
            return "无法解析的地址（长\(urlString.count)）"
        }
        let maskedHost: String
        if rawHost.isEmpty {
            maskedHost = ""
        } else if PrebufferCacheService.isLoopbackHost(rawHost) {
            // 本机地址不是秘密且是定位关键（127 预缓冲代理 vs
            // localhost 引擎代理），原样保留不打码。
            maskedHost = rawHost.contains(":") ? "[\(rawHost)]" : rawHost
        } else {
            let labels = rawHost.split(separator: ".").map(String.init)
            maskedHost = labels.enumerated().map { index, label in
                index == labels.count - 1 || label.count <= 2
                    ? label : String(label.prefix(1)) + "***"
            }.joined(separator: ".")
        }
        let port = components.port.map { ":\($0)" } ?? ""
        // 用 percentEncodedPath 切段，避免 %2F 解码造出假段。
        let segments = components.percentEncodedPath
            .split(separator: "/").map(String.init)
        let pathNote: String
        if segments.isEmpty {
            pathNote = components.percentEncodedPath.isEmpty ? "" : "/"
        } else if segments.count == 1 {
            let first = segments[0]
            pathNote = "/" + (first.count > 24
                ? String(first.prefix(24)) + "…" : first)
        } else {
            let first = segments[0]
            let firstNote = first.count > 24
                ? String(first.prefix(24)) + "…" : first
            let last = segments[segments.count - 1]
            let lastNote = last.count > 12
                ? "…" + String(last.suffix(12)) : last
            pathNote = "/\(firstNote)/…/\(lastNote)"
        }
        let queryKeys = components.queryItems?
            .map(\.name).joined(separator: ",") ?? ""
        var result = maskedHost.isEmpty
            ? "\(scheme):\(pathNote)"
            : "\(scheme)://\(maskedHost)\(port)\(pathNote)"
        if !queryKeys.isEmpty {
            result += "?键:\(queryKeys)"
        }
        if components.user != nil {
            result += "·含用户信息"
        }
        if let portValue = components.port,
           !(1...65535).contains(portValue) {
            result += "·端口无效"
        }
        return result
    }

    func report() -> String {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        #if os(iOS)
        let system = "iOS \(UIDevice.current.systemVersion) \(UIDevice.current.model)"
        #else
        let system = "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #endif
        return """
        YMBox-ios 诊断
        App \(version) · \(system)
        时间 \(ISO8601DateFormatter().string(from: Date()))

        [播放]
        \(playbackSection)\(resolveNote.isEmpty ? "" : "\n解析 \(resolveNote)")

        [配置服务]
        \(configSection)
        凭据（配置中心为单一事实源，脱钩落点单独标注） \(CloudDriveCredentialStore.presenceSummary)

        [弹幕]
        \(danmakuSection)
        \(danmakuSwitchSection)
        \(danmakuRenderSection)

        [字幕]
        \(subtitleSection)
        \(subtitleSecondarySection)

        [回前台恢复]\(foregroundNote.isEmpty ? "\n（无记录）" : foregroundNote)

        [画中画]\(pipNote.isEmpty ? "\n（无记录）" : pipNote)

        [缓存]
        \(SparseMediaCache.shared.diagnosticSummary())\(cacheNote)
        卡顿诊断\(stallDiagnosticNote.isEmpty ? "（无大领先卡顿记录）" : stallDiagnosticNote)

        [图片缓存]
        \(ImageLoader.shared.diagnosticLine)

        [耗电]\(powerNote.isEmpty ? "\n（无记录：未播放）" : powerNote)

        [预载真实数据]
        \(preloadRealDataSection)
        \(PreloadProgressModel.shared.diagnosticLine)
        \(AetherPlayerSessionController.standbyDiagnosticLine)

        [预载]\(preloadNote.isEmpty ? "\n（无记录：未触发预载或开关关）" : preloadNote)

        [方向]\(orientationNote.isEmpty ? "\n（无记录）" : orientationNote)

        [拖动预览]\(seekPreviewNote.isEmpty ? "\n（无记录：未拖动或开关关）" : seekPreviewNote)

        [徽章]
        \(badgeSection)\n\(audioInsetNote)\n\(audioSpinNote)

        [海报]\n        \(heroSection)\(heroNote)\n\n        [崩溃]
        \(CrashLogStore.diagnosticSection())
        """
    }

    func copyToPasteboard() {
        #if os(iOS)
        UIPasteboard.general.string = report()
        #endif
    }
}

/// 耗电诊断采样（用户 2026-12-15：2 倍速 50 分钟掉
/// 23 格伴发热，要看什么耗电严重）。播放会话开始/结束
/// 记电量与掉电速率，播放中每分钟采样一行：电量、热
/// 状态、亮度、CPU（task 累计 CPU 时间差/墙钟）、内存
/// （resident）、解码格式/分辨率/倍速、弹幕活跃、连续
/// 预缓存本会话拉取量与均速、雾效是否暂停、备机待命
/// 累计时长。热状态变化单独记时刻 + 当时上下文快照，
/// 对应发热时谁在跑。采样本身每分钟一次，开销可忽略。
@MainActor
final class PowerDiagnosticMonitor {
    static let shared = PowerDiagnosticMonitor()

    struct Context {
        var isPlaying = false
        var format = "无"
        var size = "0x0"
        var rate: Float = 1
        var danmakuActive = 0
        var mistPaused = false
        var standby = false
        var cacheFetchedBytes: Int64 = 0
        var route = "无"
    }

    var contextProvider: (() -> Context)?

    private var sessionStartedAt: Date?
    private var sessionStartLevel: Float = -1
    private var lastSampleAt: Date?
    private var lastCPUSeconds: Double = 0
    private var cacheStartBytes: Int64 = 0
    private var standbySeconds: Double = 0
    private var sampleTask: Task<Void, Never>?
    private var thermalObserver: NSObjectProtocol?

    private init() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.recordThermalChange() }
        }
    }

    private var batteryLevel: Float {
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        return UIDevice.current.batteryLevel
        #else
        return -1
        #endif
    }

    private var batteryStateText: String {
        #if os(iOS)
        switch UIDevice.current.batteryState {
        case .charging: return "充电中"
        case .full: return "已充满"
        case .unplugged: return "未充电"
        default: return "未知"
        }
        #else
        return "未知"
        #endif
    }

    private var thermalText: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "正常"
        case .fair: return "微热"
        case .serious: return "发热"
        case .critical: return "严重发热"
        @unknown default: return "未知"
        }
    }

    private var brightnessText: String {
        #if os(iOS)
        return "\(Int(UIScreen.main.brightness * 100))%"
        #else
        return "未知"
        #endif
    }

    /// task 累计 CPU 秒与常驻内存 MB（mach task_info）。
    private func cpuAndMemory() -> (cpuSeconds: Double, memoryMB: Double) {
        var info = task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO),
                          $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        let cpu = Double(info.user_time.seconds)
            + Double(info.user_time.microseconds) / 1_000_000
            + Double(info.system_time.seconds)
            + Double(info.system_time.microseconds) / 1_000_000
        return (cpu, Double(info.resident_size) / 1048576)
    }

    private func levelText(_ level: Float) -> String {
        level < 0 ? "未知" : "\(Int((level * 100).rounded()))%"
    }

    /// 掉电速率口径（2026-12-23）：UIDevice 电量粒度粗
    /// （约 5% 一跳），短会话里一格跳变外推成 299%/小时
    /// 纯属假象。样本时长不足 10 分钟只报掉电格数、不算
    /// 速率；充电/已充满时电量变化不代表耗电，同样不算。
    private static let minimumRateMinutes = 10.0

    private func drainRateText(drained: Double, minutes: Double) -> String {
        let cells = "掉电\(String(format: "%.0f", drained))格"
        #if os(iOS)
        if UIDevice.current.batteryState == .charging
            || UIDevice.current.batteryState == .full {
            return cells + " 速率不计(充电中)"
        }
        #endif
        guard minutes >= Self.minimumRateMinutes else {
            return cells + " 速率样本不足(需≥"
                + "\(Int(Self.minimumRateMinutes))分钟,现"
                + "\(String(format: "%.1f", minutes))分钟)"
        }
        return cells + " 速率"
            + "\(String(format: "%.1f", drained / minutes * 60))%/小时"
    }

    private func context() -> Context {
        contextProvider?() ?? Context()
    }

    private func contextText(_ ctx: Context) -> String {
        let cacheMB = Double(max(ctx.cacheFetchedBytes - cacheStartBytes, 0))
            / 1048576
        let elapsed = sessionStartedAt.map {
            max(Date().timeIntervalSince($0), 1)
        } ?? 1
        return "解码\(ctx.format) \(ctx.size) 路线\(ctx.route) 倍速\(ctx.rate)x"
            + " 播放中\(ctx.isPlaying) 弹幕活跃\(ctx.danmakuActive)"
            + " 连续预缓存本会话\(Int(cacheMB))MB"
            + " 均速\(String(format: "%.2f", cacheMB / elapsed))MB/s"
            + " 雾效暂停\(ctx.mistPaused ? "是" : "否")"
            + " 备机待命累计\(Int(standbySeconds))s"
    }

    func sessionStarted() {
        guard sessionStartedAt == nil else { return }
        sessionStartedAt = Date()
        sessionStartLevel = batteryLevel
        lastSampleAt = Date()
        lastCPUSeconds = cpuAndMemory().cpuSeconds
        cacheStartBytes = context().cacheFetchedBytes
        standbySeconds = 0
        AppDiagnosticStore.shared.appendPowerNote(
            "会话开始 电量\(levelText(sessionStartLevel)) \(batteryStateText)"
            + " 热状态\(thermalText) 亮度\(brightnessText)"
            + " 低电量模式\(ProcessInfo.processInfo.isLowPowerModeEnabled)")
        sampleTask?.cancel()
        sampleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { return }
                self?.sample()
            }
        }
    }

    func sessionEnded() {
        guard let started = sessionStartedAt else { return }
        sampleTask?.cancel()
        sampleTask = nil
        let minutes = Date().timeIntervalSince(started) / 60
        let level = batteryLevel
        var drainText = "掉电未知"
        if sessionStartLevel >= 0, level >= 0, minutes > 0.5 {
            let drained = Double(sessionStartLevel - level) * 100
            drainText = drainRateText(drained: drained,
                                       minutes: minutes)
        }
        AppDiagnosticStore.shared.appendPowerNote(
            "会话结束 时长\(Int(minutes))分钟 电量\(levelText(level))"
            + " \(drainText) 热状态\(thermalText) "
            + contextText(context()))
        sessionStartedAt = nil
        contextProvider = nil
    }

    private func sample() {
        guard sessionStartedAt != nil else { return }
        let now = Date()
        let ctx = context()
        if ctx.standby, let last = lastSampleAt {
            standbySeconds += now.timeIntervalSince(last)
        }
        let (cpu, memoryMB) = cpuAndMemory()
        var cpuText = "CPU未知"
        if let last = lastSampleAt {
            let wall = max(now.timeIntervalSince(last), 1)
            let used = max(cpu - lastCPUSeconds, 0)
            cpuText = "CPU\(Int(used / wall * 100))%"
        }
        lastSampleAt = now
        lastCPUSeconds = cpu
        let level = batteryLevel
        var drainText = ""
        if let started = sessionStartedAt, sessionStartLevel >= 0,
           level >= 0 {
            let minutes = now.timeIntervalSince(started) / 60
            let drained = Double(sessionStartLevel - level) * 100
            drainText = " 累计"
                + drainRateText(drained: drained, minutes: minutes)
        }
        AppDiagnosticStore.shared.appendPowerNote(
            "采样 电量\(levelText(level))\(drainText)"
            + " 热状态\(thermalText) 亮度\(brightnessText)"
            + " \(cpuText) 内存\(Int(memoryMB))MB "
            + contextText(ctx))
    }

    private func recordThermalChange() {
        guard sessionStartedAt != nil else { return }
        AppDiagnosticStore.shared.appendPowerNote(
            "热状态变化→\(thermalText) 电量\(levelText(batteryLevel))"
            + " 亮度\(brightnessText) " + contextText(context()))
    }
}
