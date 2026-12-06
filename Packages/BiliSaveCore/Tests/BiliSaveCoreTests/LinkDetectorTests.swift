import XCTest
@testable import BiliSaveCore

/// 对应需求「验收例子」。这些用例是识别层的回归基线。
final class LinkDetectorTests: XCTestCase {

    private let detector = LinkDetector()

    // 1. 中文小红书分享文案含短链，离线识别为小红书
    func testXiaohongshuShareCopyWithShortLink() {
        let text = """
        32 小鹿发布了一篇小红书笔记，快来看吧！ 😆 3kQ9xZ8fLmN 😆 http://xhslink.com/a/9Jk2mQ，复制本条信息，打开【小红书】App查看精彩内容！
        """
        let links = detector.detect(in: text)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links.first?.platform, .xiaohongshu)
        XCTAssertEqual(links.first?.isShortLink, true)
        XCTAssertEqual(links.first?.url.host, "xhslink.com")
        // 短链没有真实 noteId，必须要求展开
        XCTAssertNil(links.first?.contentId)
        XCTAssertTrue(links.first?.needsExpansion ?? false)
    }

    // 2. b23.tv 与 www.bilibili.com/video/BV... 都能归类为 B 站
    func testBilibiliBothForms() {
        let short = detector.detect(in: "【标题】 https://b23.tv/AbCdEf1")
        XCTAssertEqual(short.first?.platform, .bilibili)
        XCTAssertEqual(short.first?.isShortLink, true)

        let full = detector.detect(in: "看看这个 https://www.bilibili.com/video/BV1GJ411x7h7?spm_id_from=333.999.0.0&vd_source=abc")
        XCTAssertEqual(full.first?.platform, .bilibili)
        XCTAssertEqual(full.first?.contentId, "BV1GJ411x7h7")
        XCTAssertEqual(full.first?.isShortLink, false)
        // 跟踪参数应被剥离
        XCTAssertFalse(full.first?.url.absoluteString.contains("spm_id_from") ?? true)
        XCTAssertFalse(full.first?.url.absoluteString.contains("vd_source") ?? true)
    }

    // 3. x.com 与 twitter.com 归类为 X；notx.com 不得误判
    func testXAndTwitterButNotNotx() {
        let x = detector.detect(in: "https://x.com/elonmusk/status/1234567890123456789")
        XCTAssertEqual(x.first?.platform, .x)
        XCTAssertEqual(x.first?.contentId, "1234567890123456789")

        let twitter = detector.detect(in: "https://twitter.com/jack/status/20")
        XCTAssertEqual(twitter.first?.platform, .x)
        XCTAssertEqual(twitter.first?.contentId, "20")

        let notx = detector.detect(in: "https://notx.com/user/status/123")
        XCTAssertTrue(notx.isEmpty, "notx.com 不应被识别为 X，实际得到 \(notx.map(\.platform))")

        let fake = detector.detect(in: "https://x.com.evil.example/user/status/123")
        XCTAssertTrue(fake.isEmpty)
    }

    // 4. Instagram reel 与抖音短链
    func testInstagramAndDouyin() {
        let ig = detector.detect(in: "https://www.instagram.com/reel/C9xYzAbCdEf/")
        XCTAssertEqual(ig.first?.platform, .instagram)
        XCTAssertEqual(ig.first?.contentId, "C9xYzAbCdEf")

        let dy = detector.detect(in: "7.43 复制打开抖音，看看【作品】 https://v.douyin.com/iRNBho6G/ 复制此链接")
        XCTAssertEqual(dy.first?.platform, .douyin)
        XCTAssertEqual(dy.first?.isShortLink, true)
        XCTAssertEqual(dy.first?.url.host, "v.douyin.com")
    }

    // 无协议 + 中文紧贴 + 尾部标点
    func testBareHostAndChinesePunctuation() {
        let links = detector.detect(in: "去bilibili.com/video/BV1GJ411x7h7看看吧，挺好。")
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links.first?.contentId, "BV1GJ411x7h7")
        XCTAssertFalse(links.first?.url.absoluteString.hasSuffix("。") ?? true)
    }

    // 多平台混合文案
    func testMultiplePlatformsInOneText() {
        let text = "A https://b23.tv/aaa B https://xhslink.com/a/bbb C https://x.com/a/status/42"
        let links = detector.detect(in: text)
        XCTAssertEqual(links.count, 3)
        XCTAssertEqual(links.map(\.platform), [.bilibili, .xiaohongshu, .x])
    }

    // 裸 BV 号兜底
    func testBareBVID() {
        let links = detector.detect(in: "这期视频 BV1GJ411x7h7 讲得不错")
        XCTAssertEqual(links.first?.platform, .bilibili)
        XCTAssertEqual(links.first?.contentId, "BV1GJ411x7h7")
    }

    // 空文本 / 无关文本
    func testNoLink() {
        XCTAssertTrue(detector.detect(in: "").isEmpty)
        XCTAssertTrue(detector.detect(in: "今天上海下雨了，记得带伞").isEmpty)
    }

    // 同一链接重复出现只保留一条
    func testDeduplication() {
        let text = "https://x.com/a/status/42 还有 https://x.com/a/status/42"
        XCTAssertEqual(detector.detect(in: text).count, 1)
    }

    // 小红书必须保留 xsec_token
    func testXiaohongshuKeepsXsecToken() {
        let text = "https://www.xiaohongshu.com/explore/66f0a1b2c3d4e5f60718293a?xsec_token=ABCdef123&xsec_source=pc_feed&utm_source=share"
        let link = detector.detect(in: text).first
        XCTAssertEqual(link?.contentId, "66f0a1b2c3d4e5f60718293a")
        XCTAssertTrue(link?.url.absoluteString.contains("xsec_token=ABCdef123") ?? false)
        XCTAssertFalse(link?.url.absoluteString.contains("utm_source") ?? true)
    }
}
