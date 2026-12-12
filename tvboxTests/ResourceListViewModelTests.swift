import XCTest
@testable import TVBox

@MainActor
final class ResourceListViewModelTests: XCTestCase {
    func testReadyResourcesSortBeforePendingAndFailuresWithStableTies() async {
        let videos = ["failed", "good", "empty", "good2", "unseen"].map { Movie.Video(id: $0) }
        let model = ResourceListViewModel(loadDetail: { video in
            if video.id == "failed" { throw URLError(.timedOut) }
            return video.id == "empty" ? nil : self.info(for: video)
        })
        await model.check(Array(videos.dropLast()))
        XCTAssertEqual(model.sortedResources(videos).map(\.id), ["good", "good2", "unseen", "failed", "empty"])
    }

    func testDuplicateSearchHitsAreCheckedOnce() async {
        let video = Movie.Video(id: "1")
        var calls = 0
        let model = ResourceListViewModel(loadDetail: { video in
            calls += 1
            return self.info(for: video)
        })
        await model.check([video, video])
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(model.totalCount, 1)
        XCTAssertEqual(model.completedCount, 1)
        XCTAssertNotNil(model.states[video.resourceID]?.detail)
        model.retainResults([])
        XCTAssertTrue(model.states.isEmpty)
    }

    func testStatusAndProviderFiltersDoNotClassifyPendingAsFailed() {
        XCTAssertFalse(ResourceStatusFilter.issues.includes(nil))
        XCTAssertFalse(ResourceStatusFilter.issues.includes(.checking))
        XCTAssertTrue(ResourceStatusFilter.issues.includes(.failed("超时")))
        XCTAssertTrue(ResourceStatusFilter.issues.includes(.empty))
        let video = Movie.Video(id: "1", sourceKey: "cloud")
        XCTAssertTrue(ResourceKindFilter.cloud.includes(video, cloudSourceKeys: ["cloud"]))
        XCTAssertFalse(ResourceKindFilter.online.includes(video, cloudSourceKeys: ["cloud"]))
        XCTAssertTrue(ResourceKindFilter.all.includes(video, cloudSourceKeys: []))
    }

    private func info(for video: Movie.Video) -> VodInfo {
        VodInfo.from(video: video, playFrom: "直连", playUrl: "第1集$https://example.com/test.mp4")
    }

    func testChecksEveryResourceWithoutTreatingErrorsAsExpiry() async {
        let videos = (0..<4).map { Movie.Video(id: "\($0)", name: "测试剧", sourceKey: "source") }
        let model = ResourceListViewModel { video in
            switch video.id {
            case "0": return self.info(for: video)
            case "1": return nil
            case "2": throw URLError(.timedOut)
            default: return VodInfo(id: video.id)
            }
        }
        await model.check(videos)
        XCTAssertEqual(model.states.count, 4)
        XCTAssertNotNil(model.states[videos[0].resourceID]?.detail)
        if case .empty = model.states[videos[1].resourceID] {} else { XCTFail("Missing details must be explicit") }
        if case .failed(let message) = model.states[videos[2].resourceID] {
            XCTAssertFalse(message.contains("过期"))
        } else { XCTFail("Timeout must remain retryable") }
        if case .empty = model.states[videos[3].resourceID] {} else { XCTFail("Empty episodes are not ready") }
        XCTAssertFalse(model.isChecking)
    }

    func testRefreshRechecksPreviouslyReadyResourcesAndBoundsConcurrency() async {
        var active = 0
        var peak = 0
        var calls = 0
        var shouldFail = false
        let model = ResourceListViewModel { video in
            active += 1
            calls += 1
            peak = max(peak, active)
            defer { active -= 1 }
            try await Task.sleep(nanoseconds: 1_000_000)
            return shouldFail ? nil : self.info(for: video)
        }
        let videos = (0..<8).map { Movie.Video(id: "\($0)", sourceKey: "source") }
        await model.check(videos)
        XCTAssertLessThanOrEqual(peak, 3)
        XCTAssertEqual(calls, 8)
        await model.check(videos)
        XCTAssertEqual(calls, 8)
        shouldFail = true
        await model.check(videos, refresh: true)
        XCTAssertEqual(calls, 16)
        XCTAssertTrue(model.states.values.allSatisfy { $0.detail == nil })
    }

    func testCancelledCheckDoesNotPublishReadyState() async {
        let video = Movie.Video(id: "1", sourceKey: "source")
        let model = ResourceListViewModel { video in
            try? await Task.sleep(nanoseconds: 100_000_000)
            return self.info(for: video)
        }
        let task = Task { await model.check([video]) }
        await Task.yield()
        task.cancel()
        await task.value
        XCTAssertNil(model.states[video.resourceID])
        XCTAssertFalse(model.isChecking)
    }

    func testOldDirectoryChecksAreRefreshedWhenReturningToResources() async {
        var date = Date(timeIntervalSince1970: 100)
        var calls = 0
        let video = Movie.Video(id: "1", sourceKey: "source")
        let model = ResourceListViewModel(now: { date }) { video in
            calls += 1
            return calls == 1 ? self.info(for: video) : nil
        }
        await model.check([video])
        date += 61
        await model.check([video])
        XCTAssertEqual(calls, 2)
        XCTAssertNil(model.states[video.resourceID]?.detail)
    }

    func testDetailUsesCheckedEpisodesWithoutRequestingAnotherSource() async {
        let video = Movie.Video(id: "1", sourceKey: "test-only-source")
        let detail = DetailViewModel()
        await detail.loadDetail(video: video, initialInfo: info(for: video))
        XCTAssertEqual(detail.currentEpisodes.count, 1)
        XCTAssertEqual(detail.vodInfo?.sourceKey, video.sourceKey)
        XCTAssertNil(detail.errorMessage)
    }

    func testDetailReportsMissingSourceAndEmptyEpisodes() async {
        let video = Movie.Video(id: "1", sourceKey: "test-only-missing-source")
        let detail = DetailViewModel()
        await detail.loadDetail(video: video)
        XCTAssertEqual(detail.errorMessage, "该来源已移除，请重新搜索并选择其他资源")
        await detail.loadDetail(video: video, initialInfo: VodInfo(id: video.id))
        XCTAssertEqual(detail.errorMessage, "该资源未返回剧集，请返回资源列表重试或选择其他来源")
        XCTAssertFalse(detail.isLoading)
    }
}
