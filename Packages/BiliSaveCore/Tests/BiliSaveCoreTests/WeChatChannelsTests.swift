import XCTest
@testable import BiliSaveCore

final class WeChatChannelsTests: XCTestCase {
    func testClassifiesOnlyRealShareShapesAndKeepsPreviewID() {
        let detector = LinkDetector()
        for address in [
            "https://weixin.qq.com/sph/Fixture_123",
            "https://channels.weixin.qq.com/finder-preview/pages/sph?from=share&id=Fixture_123"
        ] {
            let link = detector.detect(in: "视频号分享 \(address)").first
            XCTAssertEqual(link?.platform, .wechatChannels)
            XCTAssertEqual(link?.contentId, "Fixture_123")
            XCTAssertEqual(link.flatMap { WeChatShare($0.url)?.canonicalURL.absoluteString }, "https://weixin.qq.com/sph/Fixture_123")
        }
        for address in [
            "https://mp.weixin.qq.com/s/Fixture_123",
            "https://weixin.qq.com/sph/",
            "https://weixin.qq.com.example.org/sph/Fixture_123",
            "https://weixin.qq.com/sph/%2e%2e",
            "https://channels.weixin.qq.com/finder-preview/pages/feed?id=Fixture_123"
        ] {
            XCTAssertNotEqual(detector.classify(URL(string: address)!), .wechatChannels)
        }
    }

    func testPreviewOnlyAcceptsTencentPlayerURL() throws {
        let response = try WeChatPlayback.previewTokens("https://channels.weixin.qq.com/finder-preview/pages/feed?token=abc%2Bdef&eid=vid")
        XCTAssertEqual(response.token, "abc+def")
        XCTAssertEqual(response.identifier, "vid")
        XCTAssertThrowsError(try WeChatPlayback.previewTokens("https://example.org/finder-preview/pages/feed?token=nonce&eid=vid"))
        XCTAssertThrowsError(try WeChatPlayback.previewTokens("https://channels.weixin.qq.com/finder-preview/pages/feed?token=nonce"))
    }

    func testVideoVariantsAndCatalog() throws {
        let result = try parse([
            "description": "测试视频", "coverUrl": "//wx.qlogo.cn/cover",
            "videoUrl": "https://vweixinf.tc.qq.com/original",
            "h264VideoInfo": ["videoUrl": "https://vweixinf.tc.qq.com/clear.mp4", "height": 1080, "fileSize": 4_200],
            "h265VideoInfo": ["videoUrl": "https://vweixinf.tc.qq.com/clear.m3u8", "decodeKey": "protected"]
        ])
        XCTAssertEqual(result.author, "测试发布者")
        XCTAssertEqual(result.coverURL?.scheme, "https")
        XCTAssertEqual(result.parts.first?.videoStreams.map(\.url.lastPathComponent), ["clear.mp4", "original"])
        XCTAssertEqual(result.parts.first?.videoStreams.first?.contentLength, 4_200)
        XCTAssertEqual(result.qualities.count, 2)
    }

    func testImageGalleryOmitsUntrustedHosts() throws {
        let result = try parse(["picInfo": [
            ["url": "https://wx.qpic.cn/1"],
            ["url": "https://wx.qpic.cn/2"],
            ["url": "https://qq.com.example.org/3"],
            ["url": "https://wx.qpic.cn:8443/4"]
        ]])
        XCTAssertTrue(result.parts.isEmpty)
        XCTAssertEqual(result.imageURLs?.map(\.lastPathComponent), ["1", "2"])
    }

    func testProtectedAndInaccessibleMediaReturnSpecificFailures() throws {
        XCTAssertThrowsError(try parse(["videoUrl": "https://vweixinf.tc.qq.com/coded", "decodeKey": "protected"])) {
            guard case SourceFailure.drmProtected(platform: .wechatChannels) = $0 else {
                return XCTFail("Unexpected error: \($0)")
            }
        }
        XCTAssertThrowsError(try parse(["videoUrl": "https://wx.qq.com/file"], error: ["title": "访问受限"])) {
            guard case SourceFailure.permissionDenied(platform: .wechatChannels, detail: _) = $0 else {
                return XCTFail("Unexpected error: \($0)")
            }
        }
    }

    private func parse(_ feed: [String: Any], error: [String: String] = [:]) throws -> ResolvedMedia {
        let json = try JSONSerialization.data(withJSONObject: [
            "errCode": 0, "data": ["feedInfo": feed, "errMsg": error, "authorInfo": ["nickname": "测试发布者"]]
        ])
        return try WeChatPlayback.media(from: json, contentID: "Fixture", fallbackTitle: nil, fallbackCover: nil)
    }
}
