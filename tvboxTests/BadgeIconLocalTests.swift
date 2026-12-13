import XCTest
@testable import TVBox

/// 徽章图标本地优先（78 枚通用图标随包内置）：文件名提取与
/// 内置资源可读性。未命中的文件名走联网原口径。
final class BadgeIconLocalTests: XCTestCase {
    func testLocalIconFileNameExtractsFromURL() {
        XCTAssertEqual(
            BadgeSVGRenderer.localIconFileName(
                from: "https://cdn.jsdelivr.net/gh/6otho/Epx-Badge@main/Badges/4Kx-1.svg"),
            "4Kx-1.svg")
        XCTAssertEqual(
            BadgeSVGRenderer.localIconFileName(
                from: "https://example.com/icons/dolby-vision-x.svg?v=2#frag"),
            "dolby-vision-x.svg")
        XCTAssertEqual(
            BadgeSVGRenderer.localIconFileName(
                from: " https://example.com/5.1-d.svg "),
            "5.1-d.svg")
    }

    func testLocalIconFileNameRejectsNonSVG() {
        XCTAssertNil(BadgeSVGRenderer.localIconFileName(
            from: "https://example.com/logo.png"))
        XCTAssertNil(BadgeSVGRenderer.localIconFileName(
            from: "https://example.com/"))
        XCTAssertNil(BadgeSVGRenderer.localIconFileName(from: ""))
    }

    func testBundledCommonIconsAreReadable() {
        // 抽查分辨率/动态范围/音频/字幕/容器各类常用徽章随包
        // 可读（zhcn/three/mp4 为真机命中却曾缺失的自绘枚）。
        for name in ["4Kx-1.svg", "1080p-a.svg", "dolby-vision-x.svg",
                     "hdr10-c.svg", "hevc-1.svg", "dolby-atmos-x.svg",
                     "5.1-d.svg", "zhcn.svg", "three.svg", "mp4.svg",
                     "mkv.svg", "webdl.svg", "av1.svg", "aac.svg"] {
            let data = BadgeSVGRenderer.bundledIconData(fileName: name)
            XCTAssertNotNil(data, "内置图标缺失: \(name)")
            XCTAssertGreaterThan(data?.count ?? 0, 0)
        }
    }

    func testBundledIconMissReturnsNilForRemoteOnlyIcon() {
        // 发布组长尾图标未内置，应走联网口径。
        XCTAssertNil(BadgeSVGRenderer.bundledIconData(fileName: "rg_cmct.svg"))
    }

    func testBundledIconNamesMatchPackagedFiles() {
        // 名单 78 枚与包内文件一一对应，防名单/文件漂移后
        // 诊断口径与实际可读数对不上。
        XCTAssertEqual(BadgeSVGRenderer.bundledIconNames.count, 78)
        XCTAssertEqual(Set(BadgeSVGRenderer.bundledIconNames).count, 78)
        for name in BadgeSVGRenderer.bundledIconNames {
            XCTAssertNotNil(BadgeSVGRenderer.bundledIconData(fileName: name),
                            "内置图标缺失: \(name)")
        }
        XCTAssertEqual(BadgeSVGRenderer.bundledIconCount, 78)
    }
}
