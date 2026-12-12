import Foundation
import SwiftUI

enum ResourceStatusFilter: String, CaseIterable, Identifiable {
    case all = "全部状态"
    case ready = "已找到剧集"
    case pending = "待确认"
    case issues = "检查未通过"
    var id: Self { self }

    func includes(_ state: ResourceCheckState?) -> Bool {
        switch self {
        case .all: return true
        case .ready: return state?.detail != nil
        case .pending:
            switch state {
            case nil, .checking: return true
            default: return false
            }
        case .issues:
            switch state {
            case .empty, .failed: return true
            default: return false
            }
        }
    }
}

enum ResourceCheckState {
    case checking
    case ready(VodInfo, checkedAt: Date)
    case empty
    case failed(String)

    var detail: VodInfo? {
        if case .ready(let info, _) = self { return info }
        return nil
    }

    var checkedAt: Date? {
        if case .ready(_, let date) = self { return date }
        return nil
    }

    var displayPriority: Int {
        switch self {
        case .ready: return 0
        case .checking: return 1
        case .empty, .failed: return 2
        }
    }

    var isComplete: Bool {
        if case .checking = self { return false }
        return true
    }

    var label: String {
        switch self {
        case .checking: return "正在检查剧集…"
        case .ready(let info, _):
            return "已找到剧集 · \(info.currentEpisodes.count) 集"
        case .empty: return "未找到剧集，可重试或换一个资源"
        case .failed(let message): return "检查未通过：\(message)"
        }
    }
}

/// 仅检查用户打开的剧目，每次最多三路请求；读取目录不代表播放鉴权已通过。
@MainActor
final class ResourceListViewModel: ObservableObject {
    typealias DetailLoader = @MainActor (Movie.Video) async throws -> VodInfo?
    @Published private(set) var states: [String: ResourceCheckState] = [:]
    @Published private(set) var isChecking = false
    @Published private(set) var completedCount = 0
    @Published private(set) var totalCount = 0
    private let loadDetail: DetailLoader
    private let now: @MainActor () -> Date
    private let resourceTimeout: Double
    private var generation = UUID()
    private var ownedTask: Task<Void, Never>?

    init(now: @escaping @MainActor () -> Date = Date.init, resourceTimeout: Double = 12,
         loadDetail: @escaping DetailLoader = ResourceListViewModel.fetchDetail) {
        self.loadDetail = loadDetail
        self.now = now
        self.resourceTimeout = resourceTimeout
    }

    func sortedResources(_ resources: [Movie.Video]) -> [Movie.Video] {
        resources.enumerated().sorted { lhs, rhs in
            let left = states[lhs.element.resourceID]?.displayPriority ?? 1
            let right = states[rhs.element.resourceID]?.displayPriority ?? 1
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }


    func startChecking(_ resources: [Movie.Video], refresh: Bool = false) {
        cancelChecking()
        ownedTask = Task { [weak self] in
            await self?.check(resources, refresh: refresh)
        }
    }

    func cancelChecking() {
        ownedTask?.cancel()
        ownedTask = nil
        generation = UUID()
        states = states.filter { $0.value.isComplete }
        isChecking = false
    }

    func retainResults(_ resources: [Movie.Video]) {
        if resources.isEmpty { cancelChecking() }
        let ids = Set(resources.map(\.resourceID))
        states = states.filter { ids.contains($0.key) }
    }

    static func fetchDetail(_ video: Movie.Video) async throws -> VodInfo? {
        guard let source = ApiConfig.shared.getSource(key: video.sourceKey) else {
            throw SourceError.parseError("该来源已移除，请重新搜索")
        }
        return try await SourceService.shared.getDetail(sourceBean: source, vodId: video.id, verifyResource: true)
    }

    func check(_ resources: [Movie.Video], refresh: Bool = false) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        generation = token
        isChecking = true
        var seen = Set<String>()
        let unique = resources.filter { seen.insert($0.resourceID).inserted }
        let previous = states
        let pending = unique.filter {
            guard !refresh, let state = states[$0.resourceID], let date = state.checkedAt else { return true }
            return self.now().timeIntervalSince(date) >= 60
        }
        totalCount = unique.count
        completedCount = unique.count - pending.count
        for video in pending { states[video.resourceID] = .checking }
        let loader = loadDetail
        let now = now
        let timeout = resourceTimeout
        await withTaskGroup(of: (String, ResourceCheckState).self) { group in
            var iterator = pending.makeIterator()
            func enqueue(_ video: Movie.Video) {
                group.addTask {
                    let budget = await HomeLoadBudget(seconds: timeout, requestSeconds: timeout)
                    let state: ResourceCheckState
                    do {
                        try Task.checkCancellation()
                        let cached = previous[video.resourceID]
                        let timestamp = await now()
                        let canReuse = !refresh && cached?.checkedAt.map { timestamp.timeIntervalSince($0) < 60 } == true
                        let info: VodInfo?
                        if canReuse { info = cached?.detail }
                        else { info = try await budget.run { try await loader(video) } }
                        if let info, info.playFlags.contains(where: { !(info.playUrlMap[$0] ?? []).isEmpty }) {
                            state = .ready(info, checkedAt: await now())
                        } else {
                            state = .empty
                        }
                    } catch {
                        // 超时、登录失效、提取码错误均不等同于分享过期。
                        state = .failed(error is HomeLoadBudget.Failure ? "读取剧集超时，可重新检查" : error.localizedDescription)
                    }
                    await budget.cancel()
                    return (video.resourceID, state)
                }
            }
            for _ in 0..<3 {
                if let video = iterator.next() { enqueue(video) }
            }
            for await (id, state) in group {
                guard !Task.isCancelled, generation == token else {
                    group.cancelAll()
                    break
                }
                states[id] = state
                completedCount += 1
                if let video = iterator.next() { enqueue(video) }
            }
        }
        guard generation == token else { return }
        if Task.isCancelled {
            for video in pending {
                if states[video.resourceID]?.isComplete == false { states[video.resourceID] = nil }
            }
        }
        isChecking = false
    }
}
