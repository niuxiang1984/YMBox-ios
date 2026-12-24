import XCTest
@testable import TVBox

final class CloudShareLinkTests: XCTestCase {
    func testQuarkLinkWithPasswordInText() throws {
        let link = try XCTUnwrap(CloudShareLink.parse(
            "分享链接 https://pan.quark.cn/s/abc123 提取码：x9y8"))
        XCTAssertEqual(link.provider, "quark")
        XCTAssertEqual(link.password, "x9y8")
        XCTAssertTrue(link.isSupported)
        let vodId = try link.vodId(password: link.password)
        var base64 = vodId.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        let data = try XCTUnwrap(Data(base64Encoded: base64))
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(payload["provider"], "quark")
        XCTAssertEqual(payload["password"], "x9y8")
        XCTAssertTrue(payload["url"]?.contains("pwd=x9y8") == true)
    }

    func testAliyunRecognizedButUnsupported() throws {
        let link = try XCTUnwrap(CloudShareLink.parse(
            "https://www.alipan.com/s/xyz"))
        XCTAssertEqual(link.provider, "aliyun")
        XCTAssertFalse(link.isSupported)
    }

    func testUnknownHostRejected() {
        XCTAssertNil(CloudShareLink.parse("https://example.com/s/xyz"))
    }
}
