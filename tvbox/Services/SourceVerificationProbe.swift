import Foundation
import Combine

/// Read-only sampling; never switches configuration, resolves playback or auto-plays media.
@MainActor
final class SourceVerificationProbe: ObservableObject {
    /// 自动检测与设置页手动检测共用同一实例，避免两路检测同时压网关。
    static let shared = SourceVerificationProbe()
    @Published private(set) var checkingConfigID: String?
    @Published private(set) var completedCount = 0
    @Published private(set) var totalCount = 0
    @Published private(set) var message: String?
    /// 本轮是否设置页手动触发；离开设置页只停手动轮次，不停自动检测。
    private(set) var isManualCheck = false
    private let store: SourceVerificationStore
    private let home: HomeViewModel.SortLoader
    private let category: HomeViewModel.ListLoader
    private var budget: HomeLoadBudget?
    private var generation = UUID()

    /// 跨来源并发检测数；提高吞吐以在时限内覆盖更多站点。
    private static let maxConcurrentChecks = 5
    /// 首页为空时并行抽查的分类数。
    private static let maxCategorySamples = 3

    init(store: SourceVerificationStore = .shared,
         home: @escaping HomeViewModel.SortLoader = { try await SourceService.shared.getSort(sourceBean: $0, maxRetries: 0) },
         category: @escaping HomeViewModel.ListLoader = { source, sort, page, filters in
             try await SourceService.shared.getList(sourceBean: source, sortData: sort, page: page, filters: filters)
         }) {
        self.store = store; self.home = home; self.category = category
    }

    func stop() {
        generation = UUID()
        budget?.cancel()
        budget = nil
        checkingConfigID = nil
        message = "已停止检测，已完成结果已保留"
    }

    func check(configURL: String, sources: [SourceBean], seconds: Double = 45, requestSeconds: Double = 6, manual: Bool = false) async {
        stop()
        isManualCheck = manual
        let token = UUID()
        generation = token
        let budget = HomeLoadBudget(seconds: seconds, requestSeconds: requestSeconds)
        self.budget = budget
        checkingConfigID = SourceVerificationStore.configID(configURL)
        completedCount = 0
        var seen = Set<String>()
        let candidates = sources.filter { $0.isHomeEligible && seen.insert(SourceVerificationStore.sourceID($0)).inserted }
        totalCount = candidates.count
        message = nil
        store.register(configURL: configURL, sources: sources)
        await withTaskGroup(of: (SourceBean, SourceVerificationStore.HomeState).self) { group in
            var iterator = candidates.makeIterator()
            func enqueue(_ source: SourceBean) {
                group.addTask { (source, await self.inspect(source, budget: budget)) }
            }
            for _ in 0..<Self.maxConcurrentChecks { if let source = iterator.next() { enqueue(source) } }
            for await (source, state) in group {
                guard generation == token, !Task.isCancelled else { group.cancelAll(); break }
                store.recordHome(state, context: store.context(configURL: configURL, source: source))
                completedCount += 1
                if !budget.isFinished, let source = iterator.next() { enqueue(source) }
            }
        }
        guard generation == token else { return }
        let expired = budget.isExpired
        budget.cancel()
        self.budget = nil
        checkingConfigID = nil
        message = expired ? "已到检测时限；尚未检测的站点保留为未检测，可再次检测" : "检测结束；仅抽查首页及前三个分类，不代表全部影片均可播放"
    }

    private func inspect(_ source: SourceBean, budget: HomeLoadBudget) async -> SourceVerificationStore.HomeState {
        do {
            let result = try await budget.run { try await self.home(source) }
            if !result.homeVideos.isEmpty { return .content }
            let sorts = Array(result.sorts.filter { !$0.isRecommendation }.prefix(Self.maxCategorySamples))
            guard !sorts.isEmpty else { return .empty }
            // 并行抽查前若干分类：任一分类有内容即判定可用并取消其余请求，
            // 否则记录首个失败态（超时/错误），全部为空则视为 .empty。
            return await withTaskGroup(of: SourceVerificationStore.HomeState?.self) { group in
                for sort in sorts {
                    group.addTask { @MainActor in
                        do {
                            let videos = try await budget.run { try await self.category(source, sort, 1, [:]) }
                            return videos.isEmpty ? nil : SourceVerificationStore.HomeState.content
                        } catch {
                            return Self.failureState(error)
                        }
                    }
                }
                var failure: SourceVerificationStore.HomeState?
                for await state in group {
                    guard let state else { continue }
                    if state == .content {
                        group.cancelAll()
                        return .content
                    }
                    if failure == nil { failure = state }
                }
                return failure ?? .empty
            }
        } catch { return Self.failureState(error) }
    }

    private static func failureState(_ error: Error) -> SourceVerificationStore.HomeState {
        if error is HomeLoadBudget.Failure || (error as? URLError)?.code == .timedOut { return .timedOut }
        return .failed
    }
}


/// App 启动后自动检测一次：首页首屏加载完成后由 HomeView 触发，
/// 后台跑、不弹 UI；同一接口配置本次启动只测一次，切换接口后
/// 新配置可再测。结果写入 SourceVerificationStore 供搜索排序。
@MainActor
final class AutoSourceVerification {
    static let shared = AutoSourceVerification()
    private var checkedConfigIDs: Set<String> = []
    private var task: Task<Void, Never>?

    func scheduleAfterHomeLoad(configURL: String, sources: [SourceBean]) {
        guard !configURL.isEmpty, !sources.isEmpty else { return }
        let configID = SourceVerificationStore.configID(configURL)
        guard checkedConfigIDs.insert(configID).inserted else { return }
        task?.cancel()
        task = Task { @MainActor in
            await SourceVerificationProbe.shared.check(
                configURL: configURL, sources: sources)
        }
    }
}
