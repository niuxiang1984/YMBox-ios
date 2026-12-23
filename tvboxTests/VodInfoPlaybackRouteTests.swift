import XCTest
@testable import TVBox

final class VodInfoPlaybackRouteTests: XCTestCase {
    func testDirectHLSRouteIsPreferredOverSharePageRoute() {
        let info = VodInfo.from(
            video: Movie.Video(id: "1"),
            playFrom: "liangzi$$$lzm3u8",
            playUrl: "第1集$https://example.com/share/abc$$$第1集$https://cdn.example.com/video/index.m3u8"
        )

        XCTAssertEqual(info.playFlags, ["liangzi", "lzm3u8"])
        XCTAssertEqual(info.playFlag, "lzm3u8")
        XCTAssertEqual(info.currentEpisode?.url, "https://cdn.example.com/video/index.m3u8")
    }

    func testAllRoutesPreservedInOrderDefaultDirect() {
        // 咕噜秒播形态：多线集地址为不透明 id（无
        // 直连分），一条直连 m3u8 线。全部保留原序，
        // 默认选直连线，自动换线环绕能试到前面的线。
        let info = VodInfo.from(
            video: Movie.Video(id: "1"),
            playFrom: "咕噜4K$$$旋风VIP$$$追剧1$$$蚂蚁资源$$$爱奇艺",
            playUrl: "第1集$id-a$$$第1集$id-b$$$第1集$https://cdn.example.com/v/index.m3u8$$$第1集$id-c$$$第1集$id-d")
        XCTAssertEqual(info.playFlags,
                       ["咕噜4K", "旋风VIP", "追剧1", "蚂蚁资源", "爱奇艺"])
        XCTAssertEqual(info.playFlag, "追剧1")
        XCTAssertEqual(
            VodInfo.autoSwitchOrder(
                flags: info.playFlags, current: "追剧1",
                tried: ["追剧1"]),
            ["蚂蚁资源", "爱奇艺", "咕噜4K", "旋风VIP"])
    }

    func testUnknownOnlyRouteIsPreserved() {
        let info = VodInfo.from(
            video: Movie.Video(id: "1"),
            playFrom: "default",
            playUrl: "第1集$https://example.com/play/opaque-id"
        )

        XCTAssertEqual(info.playFlags, ["default"])
        XCTAssertEqual(info.currentEpisode?.url, "https://example.com/play/opaque-id")
    }

    func testDollarCharactersInsidePlaybackURLArePreserved() {
        let info = VodInfo.from(
            video: Movie.Video(id: "1"),
            playFrom: "m3u8",
            playUrl: "第1集$https://example.com/index.m3u8?token=a$b$c"
        )

        XCTAssertEqual(info.currentEpisode?.url, "https://example.com/index.m3u8?token=a$b$c")
    }
}
