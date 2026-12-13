import XCTest
@testable import TVBox

/// 徽章候选生成与行稳定键：AE 运行时事实（HDR10+/Atmos/
/// 遥测码率抖动）不能让徽章命不中或反复重启匹配。
final class BadgeCandidateTests: XCTestCase {
    func testHDR10PlusAndHDR10NotDegradedToHDR() {
        var facts = BadgeRuntimeFacts()
        facts.width = 3840
        facts.height = 2160
        facts.dynamicRangeRaw = "HDR10+"
        XCTAssertTrue(
            BadgeRuntimeSources.candidates(facts: facts, urlString: "")
                .contains("HDR10+"))
        facts.dynamicRangeRaw = "HDR10"
        let candidates = BadgeRuntimeSources.candidates(
            facts: facts, urlString: "")
        XCTAssertTrue(candidates.contains("HDR10"))
        XCTAssertTrue(candidates.contains("4K 2160p"))
    }

    func testAtmosPreservedWithEAC3() {
        XCTAssertEqual(
            BadgeRuntimeSources.audioCodecLabel("eac3 Atmos"),
            "E-AC-3 Dolby Atmos")
        XCTAssertEqual(
            BadgeRuntimeSources.audioCodecLabel("atmos"),
            "Dolby Atmos")
    }

    func testStableKeyIgnoresVolatileTelemetry() {
        let a = BadgeRowView.stableTaskKey(
            sources: ["4K 2160p", "18Mbps", "24fps",
                      "E-AC-3 48kHz 640kbps", "5.1"],
            revision: 1)
        let b = BadgeRowView.stableTaskKey(
            sources: ["4K 2160p", "21Mbps", "25fps",
                      "E-AC-3 48kHz 768kbps", "5.1"],
            revision: 1)
        XCTAssertEqual(a, b)
        let c = BadgeRowView.stableTaskKey(
            sources: ["1080p", "18Mbps", "24fps",
                      "E-AC-3 48kHz 640kbps", "5.1"],
            revision: 1)
        XCTAssertNotEqual(a, c)
    }
}
