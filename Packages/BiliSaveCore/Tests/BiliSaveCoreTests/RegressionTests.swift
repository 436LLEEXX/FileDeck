import XCTest
@testable import BiliSaveCore

/// 真机测试暴露的第一个问题：短链域名不在白名单，导致 `b23.tv` 被 URLGuard 拦掉。
/// 这里把「识别规则」与「白名单」绑成同一条不变量。
final class PlatformAllowlistTests: XCTestCase {

    func testEveryShortLinkHostIsAllowlisted() {
        let guardrail = URLGuard()
        for platform in Platform.allCases {
            let allowed = platform.apiHosts + platform.trustedMediaHosts
            for host in platform.shortLinkHosts {
                let url = URL(string: "https://\(host)/abc123")!
                XCTAssertNoThrow(
                    try guardrail.validate(url, allowedHosts: allowed),
                    "\(platform.displayName) 的短链域名 \(host) 不在白名单，短链展开会被拦截"
                )
            }
        }
    }

    /// 识别规则与白名单同源：每个可识别的主机，识别后都能通过该平台的白名单
    func testDetectorHostsAreAllowlisted() {
        let detector = LinkDetector()
        for platform in Platform.allCases {
            let allowed = platform.apiHosts + platform.trustedMediaHosts
            for spec in platform.hostSpecs {
                let path: String
                if platform == .wechatChannels {
                    path = spec.host == "weixin.qq.com" ? "/sph/abc123" : "/finder-preview/pages/sph?id=abc123"
                } else {
                    path = "/abc123"
                }
                let text = "https://\(spec.host)\(path)"
                let links = detector.detect(in: text)
                XCTAssertEqual(links.first?.platform, platform, "\(spec.host) 未识别为 \(platform.displayName)")
                if let host = links.first?.url.host {
                    XCTAssertTrue(
                        HostMatcher.hostMatchesAny(host, domains: allowed),
                        "\(spec.host) 解析出的主机 \(host) 不在白名单"
                    )
                }
            }
        }
    }

    /// 2026 年小红书分享面板下发的是 xhslink.cn，漏配会导致「点识别没反应」
    func testXhslinkCnIsRecognized() {
        let text = "和我下地狱也算上天堂了 https://xhslink.cn/o/BYyhkcz058 复制一下，跳转【小红书】即刻浏览笔记。"
        let link = LinkDetector().detect(in: text).first
        XCTAssertEqual(link?.platform, .xiaohongshu, "xhslink.cn 必须被识别为小红书")
        XCTAssertEqual(link?.url.host, "xhslink.cn")
        XCTAssertTrue(link?.isShortLink ?? false)
    }

    /// b23.tv 这类短链必须能在识别阶段被正确归类
    func testB23IsRecognized() {
        let link = LinkDetector().detect(in: "【标题】https://b23.tv/yruth7").first
        XCTAssertEqual(link?.platform, .bilibili)
        XCTAssertTrue(link?.isShortLink ?? false)
    }
}

/// 真机测试暴露的第二个问题：`accept_quality` 声称有 4K，`dash` 实际只有 480P。
/// 可用性只能以真实存在的流为准。
final class BilibiliQualityRegressionTests: XCTestCase {

    /// 实测数据：未登录请求 fnval=4048&qn=127 的返回
    private let declared: Set<Int> = [120, 116, 80, 64, 32, 16]
    private let anonymousPlayable: Set<Int> = [32, 16]

    func testAnonymousNeverOffers4K() {
        let options = BilibiliQuality.map(
            declared: declared, playable: anonymousPlayable, isLoggedIn: false
        )
        let selectableHeights = Set(options.filter(\.isSelectable).compactMap(\.height))
        XCTAssertEqual(selectableHeights, Set([480, 360]), "未登录时只有 480P/360P 可选")

        let fourK = options.first { $0.height == 2160 }
        XCTAssertNotNil(fourK, "4K 应作为禁用项展示，让用户知道差距")
        XCTAssertFalse(fourK?.isSelectable ?? true)
        XCTAssertEqual(fourK?.availability, .requiresLogin)

        let p1080 = options.first { $0.height == 1080 }
        XCTAssertNotNil(p1080)
        XCTAssertFalse(p1080?.isSelectable ?? true)
    }

    func testBestAvailableIsARealStream() {
        let options = BilibiliQuality.map(
            declared: declared, playable: anonymousPlayable, isLoggedIn: false
        )
        let best = options.filter(\.isSelectable).max { ($0.height ?? 0) < ($1.height ?? 0) }
        XCTAssertEqual(best?.height, 480)
        XCTAssertEqual(best?.id, "32")
    }

    func testLoggedInWithRealStreamIsAvailable() {
        let options = BilibiliQuality.map(
            declared: declared, playable: [80, 64, 32, 16], isLoggedIn: true
        )
        // 1080P 与 1080P60 同高，必须按 id 断言，不能只按 height 取第一个
        XCTAssertTrue(options.first { $0.id == "80" }?.isSelectable ?? false, "有真实 1080P 流时应可选")
        XCTAssertFalse(options.first { $0.id == "116" }?.isSelectable ?? true, "没有 1080P60 流时不可选")
        XCTAssertEqual(options.first { $0.id == "120" }?.availability, .unavailableForSession)
    }

    func testLoggedInCanSelect4KWhenPlatformReturnsIt() {
        let options = BilibiliQuality.map(
            declared: declared, playable: [120, 80, 32, 16], isLoggedIn: true
        )
        XCTAssertEqual(options.first { $0.id == "120" }?.availability, .available)
    }

    /// 视频本身没有 4K 时不能给「需要登录」的暗示
    func testUndeclaredQualityIsNotOffered() {
        let options = BilibiliQuality.map(declared: [32, 16], playable: [32, 16], isLoggedIn: false)
        XCTAssertFalse(options.contains { $0.height == 2160 })
        XCTAssertFalse(options.contains { $0.height == 1080 })
    }

    func testAudioLabel() {
        XCTAssertEqual(BilibiliQuality.audioLabel(id: 30280), "192K")
        XCTAssertEqual(BilibiliQuality.audioLabel(id: 30216), "64K")
    }

    /// 同一清晰度有 avc1/hvc1/av01 时，H.264 应该排在前面
    func testCodecPreference() {
        XCTAssertLessThan(
            BilibiliQuality.prefersCodec("avc1.64001F"),
            BilibiliQuality.prefersCodec("hvc1.1.6.L120.90")
        )
        XCTAssertLessThan(
            BilibiliQuality.prefersCodec("avc1.64001F"),
            BilibiliQuality.prefersCodec("av01.0.08M.08.0.110.01.01.01.0")
        )
    }
}

final class ShortLinkFailureTests: XCTestCase {

    func testInvalidShortLinkIsActionable() {
        let failure = SourceFailure.invalidShortLink
        XCTAssertEqual(failure.code, "invalid_short_link")
        XCTAssertTrue(failure.errorDescription?.contains("短链") ?? false)
        XCTAssertTrue(failure.recoverySuggestion?.contains("重新") ?? false)
        XCTAssertFalse(failure.isRetryable, "失效短链重试也没用，不该给重试按钮")
    }

    func testBlockedURLExplainsPolicy() {
        let failure = SourceFailure.blockedURL("主机 example.com 不在白名单")
        XCTAssertEqual(failure.code, "blocked_url")
        XCTAssertTrue(failure.errorDescription?.contains("安全策略") ?? false)
        XCTAssertTrue(failure.recoverySuggestion?.contains("官方分享链接") ?? false)
    }
}
