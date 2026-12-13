import XCTest
@testable import TVBox

final class OnlineSubtitleTests: XCTestCase {
    func testParseSRTAndActiveText() {
        let cues = ExternalSubtitleParser.parse(text: """
        1
        00:00:01,000 --> 00:00:03,000
        你好

        2
        00:00:04,500 --> 00:00:06,000
        <i>世界</i>
        """)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(ExternalSubtitleParser.activeText(in: cues, at: 2), "你好")
        XCTAssertEqual(ExternalSubtitleParser.activeText(in: cues, at: 5), "世界")
        XCTAssertNil(ExternalSubtitleParser.activeText(in: cues, at: 10))
        XCTAssertEqual(
            ExternalSubtitleParser.activeText(in: cues, at: 2.5, delay: 1),
            "你好")
    }

    func testParseASSStripsTags() {
        let cues = ExternalSubtitleParser.parse(text: """
        [Events]
        Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\pos(10,10)}第一行\\N第二行
        """)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues.first?.text, "第一行\n第二行")
    }
}
