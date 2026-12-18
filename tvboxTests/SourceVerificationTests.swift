import XCTest
@testable import TVBox

@MainActor
final class SourceVerificationTests: XCTestCase {
    private let url = "https://config.example/one.json"
    private func source(_ key: String, api: String = "https://source.example/api") -> SourceBean {
        .init(key: key, name: key, api: api, type: 1)
    }

    func testProtocolInspectionDoesNotClaimNetworkOrPlaybackAvailability() {
        let result = SettingsViewModel.inspectLoadedConfig(entryURL: url, sources: [source("one")])
        XCTAssertEqual(result.supportedSourceCount, 1)
        XCTAssertTrue(result.message.contains("协议支持：1 / 1"))
        XCTAssertFalse(result.message.contains("检测首页"))
        XCTAssertFalse(result.message.contains("可用 1"))
    }

    func testOldSavedConfigurationDecodesWithoutNewTimestamp() throws {
        let config = SavedVodConfig(name: "Old", url: url, configurationProtocol: "TVBox JSON", compatibility: .compatible, supportedSourceCount: 29, totalSourceCount: 29)
        let encoded = try SavedVodConfig.encode([config])
        XCTAssertFalse(encoded.contains("protocolCheckedAt"))
        let old = try XCTUnwrap(SavedVodConfig.decode(from: encoded).first)
        XCTAssertEqual(old.supportedSourceCount, 29)
        XCTAssertNil(old.protocolCheckedAt)
    }

    func testPlaybackEvidenceRoundTripsWithoutURLs() throws {
        var persisted = ""
        let store = SourceVerificationStore(persist: { persisted = $0 })
        let one = source("one")
        store.register(configURL: url, sources: [one, source("two")])
        store.recordPlayback(context: store.context(configURL: url, source: one))
        let restored = SourceVerificationStore(persisted: persisted)
        let report = try XCTUnwrap(restored.report(for: url))
        XCTAssertEqual(report.playedCount, 1)
        XCTAssertFalse(persisted.contains("https://"))
    }

    /// 旧版本存档带首页检测字段：解码忽略，旧检测结论不进搜索排序，
    /// 只有实际播放成功才靠前。
    func testLegacyHomeEvidenceDecodesButDoesNotRank() throws {
        let one = source("one")
        let two = source("two")
        let configID = SourceVerificationStore.configID(url)
        let oneID = SourceVerificationStore.sourceID(one)
        let twoID = SourceVerificationStore.sourceID(two)
        let persisted = """
        [{"configID":"\(configID)","sites":[{"id":"\(oneID)","name":"one"},{"id":"\(twoID)","name":"two"}],\
        "evidence":{"\(oneID)":{"home":"failed","homeCheckedAt":123456},\
        "\(twoID)":{"home":"content","homeCheckedAt":123456,"playedAt":123456}},\
        "updatedAt":123456,"lastCheckCompletedAt":123456}]
        """
        let store = SourceVerificationStore(persisted: persisted)
        XCTAssertEqual(store.report(for: url)?.playedCount, 1)
        XCTAssertEqual(store.searchRanks(configURL: url, sources: [one, two]), ["two": 0])
    }

    func testEndpointChangeInvalidatesOldEvidenceAndLateResult() throws {
        let store = SourceVerificationStore()
        let old = source("same")
        store.register(configURL: url, sources: [old])
        let context = store.context(configURL: url, source: old)
        store.recordPlayback(context: context)
        store.register(configURL: url, sources: [source("same", api: "https://new.example/api")])
        store.recordPlayback(context: context)
        let report = try XCTUnwrap(store.report(for: url))
        XCTAssertEqual(report.playedCount, 0)
    }

    func testPlaybackRemainsAttributedToCapturedConfiguration() {
        let store = SourceVerificationStore()
        let one = source("one")
        let otherURL = "https://config.example/two.json"
        store.register(configURL: url, sources: [one])
        let context = store.context(configURL: url, source: one)
        store.register(configURL: otherURL, sources: [one])
        store.recordPlayback(context: context)
        XCTAssertEqual(store.report(for: url)?.playedCount, 1)
        XCTAssertEqual(store.report(for: otherURL)?.playedCount, 0)
    }

    func testPlaybackRequiresSustainedAdvancementAndDoesNotCountSeekOrPause() {
        var tracker = PlaybackProgressEvidence()
        let start = Date(timeIntervalSince1970: 100)
        XCTAssertFalse(tracker.observe(playbackID: "one", seconds: 120, playing: true, at: start))
        XCTAssertFalse(tracker.observe(playbackID: "one", seconds: 500, playing: true, at: start.addingTimeInterval(1)))
        XCTAssertFalse(tracker.observe(playbackID: "one", seconds: 501, playing: false, at: start.addingTimeInterval(2)))
        for i in 0..<3 {
            XCTAssertFalse(tracker.observe(playbackID: "one", seconds: Double(501 + i), playing: true, at: start.addingTimeInterval(Double(3 + i))))
        }
        XCTAssertTrue(tracker.observe(playbackID: "one", seconds: 504, playing: true, at: start.addingTimeInterval(6)))
        XCTAssertFalse(tracker.observe(playbackID: "one", seconds: 505, playing: true, at: start.addingTimeInterval(7)))
        XCTAssertFalse(tracker.observe(playbackID: "two", seconds: 505, playing: true, at: start.addingTimeInterval(8)))
    }
}
