import Foundation
import Combine
import CryptoKit

/// 首波选站信号：是否曾实际播放成功 + 历史搜索耗时。
/// 顶层类型（非 @MainActor 嵌套），搜索调度可在任意隔离域读。
struct SourceSearchSignal: Equatable, Sendable {
    var played = false
    var latencyMs: Double?
}

/// 实际播放成功 + 单站搜索历史耗时记录，供搜索首波选站。
/// 站源检测（自动/手动）已去掉，不再抽查首页；旧版本存档里的
/// 首页检测字段解码时自动忽略，旧检测结论不再影响排序。
/// Evidence is local and keyed by configuration plus full source identity; URLs/media titles are not stored.
@MainActor
final class SourceVerificationStore: ObservableObject {
    struct Context: Equatable { let configID: String; let sourceID: String }
    struct Site: Codable, Identifiable { let id: String; let name: String }
    struct Evidence: Codable {
        var playedAt: Date?
        /// 单站搜索成功耗时 EMA（毫秒）：首波选站的历史耗时
        /// 依据。只记成功（含回空，耗时本身真实），失败/超时
        /// 不记——快失败会误升、40 秒超时样本会毒化均值。
        /// 可选字段，旧存档解码自动为 nil。
        var searchLatencyMs: Double?
        var searchSamples: Int?
    }

    struct Report: Codable {
        let configID: String
        var sites: [Site]
        var evidence: [String: Evidence]
        var updatedAt: Date
        var playedCount: Int { evidence.values.filter { $0.playedAt != nil }.count }
    }

    static let shared = SourceVerificationStore(
        persisted: PrivateSettingsStore.value(for: .sourceVerification),
        persist: { try PrivateSettingsStore.save($0, for: .sourceVerification) })
    @Published private(set) var reports: [Report]
    @Published private(set) var persistenceFailed = false
    private let persist: ((String) throws -> Void)?

    init(persisted: String = "", persist: ((String) throws -> Void)? = nil) {
        reports = (try? JSONDecoder().decode([Report].self, from: Data(persisted.utf8))) ?? []
        self.persist = persist
    }

    static func configID(_ url: String) -> String { digest(Data(ApiConfig.normalizeConfigUrl(url).utf8)) }
    static func sourceID(_ source: SourceBean) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return digest((try? encoder.encode(source)) ?? Data())
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func report(for url: String) -> Report? { reports.first { $0.configID == Self.configID(url) } }

    /// Updating the catalog retains evidence only for unchanged sources.
    func register(configURL: String, sources: [SourceBean]) {
        guard !configURL.isEmpty else { return }
        let id = Self.configID(configURL)
        var seen = Set<String>()
        // 搜索聚合/纯搜索站（hide 或 isSearchOnly）也要记搜索
        // 耗时供首波选站，故登记范围含可搜索站，不只首页站。
        let sites = sources.filter { $0.isHomeEligible || $0.isSearchable }
            .compactMap { source -> Site? in
                let id = Self.sourceID(source)
                return seen.insert(id).inserted ? Site(id: id, name: source.name) : nil
            }
        let old = report(for: configURL)
        let valid = Set(sites.map(\.id))
        let evidence = (old?.evidence ?? [:]).filter { valid.contains($0.key) }
        let report = Report(configID: id, sites: sites, evidence: evidence, updatedAt: old?.updatedAt ?? Date())
        reports.removeAll { $0.configID == id }
        reports.insert(report, at: 0)
        save()
    }

    /// 搜索调度等级：0 曾实际播放成功，其余不标等级、保持原次序。
    func searchRanks(configURL: String, sources: [SourceBean]) -> [String: Int] {
        searchSignals(configURL: configURL, sources: sources)
            .filter { $0.value.played }
            .mapValues { _ in 0 }
    }

    /// 首波选站信号（按站 key）：播放成功历史 + 搜索历史耗时。
    /// 无记录的站不入表，调用方按未知处理（不奖不罚）。
    func searchSignals(configURL: String, sources: [SourceBean]) -> [String: SourceSearchSignal] {
        guard let report = report(for: configURL) else { return [:] }
        var signals: [String: SourceSearchSignal] = [:]
        for source in sources {
            guard let evidence = report.evidence[Self.sourceID(source)] else { continue }
            let signal = SourceSearchSignal(
                played: evidence.playedAt != nil,
                latencyMs: evidence.searchLatencyMs)
            if signal.played || signal.latencyMs != nil {
                signals[source.key] = signal
            }
        }
        return signals
    }

    /// 批量记一轮单站搜索成功耗时（EMA，α=0.4：近几轮为主、
    /// 单轮抖动不翻盘），整轮只落盘一次，不逐站写主线程。
    /// 样本封顶单站预算量级；未登记站（内置网盘源等）跳过。
    func recordSearchLatencies(
        configURL: String,
        samples: [(source: SourceBean, milliseconds: Double)]
    ) {
        guard !samples.isEmpty,
              let index = reports.firstIndex(
                where: { $0.configID == Self.configID(configURL) })
        else { return }
        var report = reports[index]
        let valid = Set(report.sites.map(\.id))
        var changed = false
        for (source, milliseconds) in samples {
            guard milliseconds.isFinite, milliseconds > 0 else { continue }
            let id = Self.sourceID(source)
            guard valid.contains(id) else { continue }
            var evidence = report.evidence[id] ?? Evidence()
            let sample = min(milliseconds, 40_000)
            if let previous = evidence.searchLatencyMs {
                evidence.searchLatencyMs = previous * 0.6 + sample * 0.4
            } else {
                evidence.searchLatencyMs = sample
            }
            evidence.searchSamples = (evidence.searchSamples ?? 0) + 1
            report.evidence[id] = evidence
            changed = true
        }
        guard changed else { return }
        report.updatedAt = Date()
        reports[index] = report
        save()
    }

    func context(configURL: String, source: SourceBean) -> Context {
        .init(configID: Self.configID(configURL), sourceID: Self.sourceID(source))
    }

    func recordPlayback(context: Context, at date: Date = Date()) {
        update(context, at: date) { $0.playedAt = date }
    }

    func remove(configURL: String) {
        reports.removeAll { $0.configID == Self.configID(configURL) }
        save()
    }

    private func update(_ context: Context, at date: Date, mutate: (inout Evidence) -> Void) {
        guard let index = reports.firstIndex(where: { $0.configID == context.configID }),
              reports[index].sites.contains(where: { $0.id == context.sourceID }) else { return }
        var evidence = reports[index].evidence[context.sourceID] ?? Evidence()
        mutate(&evidence)
        reports[index].evidence[context.sourceID] = evidence
        reports[index].updatedAt = date
        save()
    }

    private func save() {
        guard let persist else { return }
        reports = Array(reports.prefix(8))
        do {
            var data = try JSONEncoder().encode(reports)
            while data.count > 60 * 1024, !reports.isEmpty {
                reports.removeLast()
                data = try JSONEncoder().encode(reports)
            }
            try persist(String(decoding: data, as: UTF8.self))
            persistenceFailed = false
        } catch { persistenceFailed = true }
    }
}

/// A seek/resume position, paused callback or resolved URL alone is not playback evidence.
struct PlaybackProgressEvidence {
    private var playbackID: String?
    private var previous: (seconds: Double, date: Date)?
    private var advancingSeconds: Double = 0
    private var elapsedSeconds: Double = 0
    private var recorded = false

    mutating func observe(playbackID: String, seconds: Double, playing: Bool, at date: Date = Date()) -> Bool {
        if self.playbackID != playbackID {
            self = Self()
            self.playbackID = playbackID
        }
        guard !recorded else { return false }
        guard playing, seconds.isFinite, seconds >= 0 else {
            previous = nil; advancingSeconds = 0; elapsedSeconds = 0
            return false
        }
        defer { previous = (seconds, date) }
        guard let previous else { return false }
        let elapsed = date.timeIntervalSince(previous.date)
        let delta = seconds - previous.seconds
        guard elapsed > 0, elapsed <= 3, delta > 0, delta <= elapsed * 4 + 0.5 else {
            advancingSeconds = 0; elapsedSeconds = 0
            return false
        }
        advancingSeconds += delta
        elapsedSeconds += elapsed
        if advancingSeconds >= 3, elapsedSeconds >= 2 {
            recorded = true
            return true
        }
        return false
    }
}
