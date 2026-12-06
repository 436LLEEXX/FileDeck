import XCTest
@testable import BiliSaveCore

/// X 的嵌入接口对 token 很敏感：算错时接口仍返回 200，但 mediaDetails 为空。
/// 这种「成功了但没有视频」最难排查，所以把算法钉死在这里。
final class XSyndicationTests: XCTestCase {

    /// 该 token 已用 curl 实测：带上它能拿到 3 个视频，不带则 mediaDetails 为空
    func testTokenMatchesVerifiedValue() {
        XCTAssertEqual(
            XSyndication.token(for: "2112743174120911277"),
            "54ddmg91lvf2veen5bchaor"
        )
    }

    func testTokenIsNotEmptyForNormalIDs() {
        for id in ["20", "1234567890", "2112743174120911277"] {
            XCTAssertFalse(XSyndication.token(for: id).isEmpty, "推文 \(id) 的 token 不应为空")
        }
        XCTAssertTrue(XSyndication.token(for: "not-a-number").isEmpty)
        XCTAssertTrue(XSyndication.token(for: "0").isEmpty)
    }

    /// X 的路径命名是「宽x高」，竖屏视频不能把 720 当高度
    func testResolutionParsing() {
        let vertical = URL(string: "https://video.twimg.com/amplify_video/1/vid/avc1/720x1280/abc.mp4")!
        XCTAssertEqual(XSyndication.resolution(from: vertical)?.width, 720)
        XCTAssertEqual(XSyndication.resolution(from: vertical)?.height, 1280)

        let landscape = URL(string: "https://video.twimg.com/amplify_video/2/vid/avc1/1280x720/abc.mp4")!
        XCTAssertEqual(XSyndication.resolution(from: landscape)?.width, 1280)
        XCTAssertEqual(XSyndication.resolution(from: landscape)?.height, 720)

        let unknown = URL(string: "https://video.twimg.com/amplify_video/3/pl/abc.m3u8")!
        XCTAssertNil(XSyndication.resolution(from: unknown))
    }

    func testTitleFromText() {
        let text = "我想了三天三夜都没想明白！\n都喝酒了为什么不叫个代驾"
        let title = XSyndication.title(from: text, tweetID: "1")
        XCTAssertFalse(title.contains("\n"))
        XCTAssertTrue(title.hasPrefix("我想了三天三夜"))
    }

    func testTitleFallbacks() {
        XCTAssertEqual(XSyndication.title(from: "   ", tweetID: "42"), "X 推文 42")

        let long = String(repeating: "字", count: 100)
        let truncated = XSyndication.title(from: long, tweetID: "1")
        XCTAssertTrue(truncated.hasSuffix("…"))
        XCTAssertLessThanOrEqual(truncated.count, 61)
    }
}
