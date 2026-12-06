import XCTest
@testable import BiliSaveCore

final class URLGuardTests: XCTestCase {

    private let guardrail = URLGuard(maxRedirects: 3)

    func testRejectsFileAndJavaScript() {
        XCTAssertThrowsError(try guardrail.validate(URL(string: "file:///etc/passwd")!))
        XCTAssertThrowsError(try guardrail.validate(URL(string: "javascript:alert(1)")!))
        XCTAssertThrowsError(try guardrail.validate(URL(string: "data:text/html;base64,AAAA")!))
        XCTAssertThrowsError(try guardrail.validate(URL(string: "ftp://example.com/a.mp4")!))
    }

    func testRejectsPrivateAddress() {
        XCTAssertThrowsError(try guardrail.validate(URL(string: "http://127.0.0.1:8080/a")!))
        XCTAssertThrowsError(try guardrail.validate(URL(string: "http://192.168.1.10/a.mp4")!))
        XCTAssertThrowsError(try guardrail.validate(URL(string: "http://169.254.1.1/a")!))
        XCTAssertThrowsError(try guardrail.validate(URL(string: "http://localhost/a")!))
        XCTAssertNoThrow(try guardrail.validate(URL(string: "https://upos-sz-mirror.bilivideo.com/a.m4s")!))
    }

    func testHostAllowlist() {
        let hosts = Platform.bilibili.trustedMediaHosts
        XCTAssertNoThrow(try guardrail.validate(URL(string: "https://upos-sz-mirror.bilivideo.com/x.m4s")!, allowedHosts: hosts))
        XCTAssertThrowsError(try guardrail.validate(URL(string: "https://evil.example.com/x.m4s")!, allowedHosts: hosts))
        // 点边界：fakebilivideo.com 不应命中 bilivideo.com
        XCTAssertThrowsError(try guardrail.validate(URL(string: "https://fakebilivideo.com/x.m4s")!, allowedHosts: hosts))
    }

    func testRedirectLimit() {
        let target = URL(string: "https://www.bilibili.com/video/BV1xx")!
        XCTAssertNoThrow(try guardrail.validateRedirect(to: target, hop: 1, allowedHosts: ["bilibili.com"]))
        XCTAssertThrowsError(try guardrail.validateRedirect(to: target, hop: 4, allowedHosts: ["bilibili.com"]))
    }

    func testCredentialsInURLRejected() {
        XCTAssertThrowsError(try guardrail.validate(URL(string: "https://user:pass@x.com/a")!))
    }
}

final class FilenameSanitizerTests: XCTestCase {

    func testChineseTitlePreserved() {
        let name = FilenameSanitizer.make(
            platform: .bilibili,
            author: "影视飓风",
            title: "【4K】这可能是今年最好看的旅行短片",
            contentId: "BV1GJ411x7h7",
            quality: "1080P+",
            fileExtension: "mp4"
        )
        XCTAssertTrue(name.hasPrefix("bilibili-影视飓风-"))
        XCTAssertTrue(name.contains("BV1GJ411x7h7"))
        XCTAssertTrue(name.contains("1080P+"))
        XCTAssertTrue(name.hasSuffix(".mp4"))
        XCTAssertFalse(name.contains("/"))
    }

    func testIllegalCharactersRemoved() {
        let name = FilenameSanitizer.make(
            platform: .x,
            author: "a/b",
            title: "标题:带*非法?字符\"和<尖括号>|竖线",
            contentId: "123",
            quality: nil
        )
        for bad in ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"] {
            XCTAssertFalse(name.contains(bad), "文件名不应包含 \(bad)：\(name)")
        }
    }

    func testLongTitleTruncatedWithinByteLimit() {
        let longTitle = String(repeating: "超长标题测试", count: 60)
        let name = FilenameSanitizer.make(
            platform: .xiaohongshu,
            author: "作者",
            title: longTitle,
            contentId: "66f0a1b2c3d4e5f60718293a",
            quality: "720P"
        )
        XCTAssertLessThanOrEqual(name.utf8.count, FilenameSanitizer.maxTotalBytes)
        XCTAssertTrue(name.hasSuffix(".mp4"))
    }

    func testEmptyTitleFallsBack() {
        let name = FilenameSanitizer.make(
            platform: .instagram,
            author: nil,
            title: "   ",
            contentId: nil,
            quality: nil
        )
        XCTAssertTrue(name.hasPrefix("instagram-untitled"))
    }

    func testUniquify() {
        let existing: Set<String> = ["bilibili-a-b-1-1080p.mp4"]
        let first = FilenameSanitizer.uniquify("bilibili-a-b-1-1080p.mp4", existingLowercased: existing)
        XCTAssertEqual(first, "bilibili-a-b-1-1080p (2).mp4")

        let both: Set<String> = existing.union([first.lowercased()])
        XCTAssertEqual(FilenameSanitizer.uniquify("bilibili-a-b-1-1080p.mp4", existingLowercased: both), "bilibili-a-b-1-1080p (3).mp4")
    }

    func testExtensionNormalization() {
        XCTAssertEqual(FilenameSanitizer.normalizedExtension("JPEG"), "jpg")
        XCTAssertEqual(FilenameSanitizer.normalizedExtension(""), "mp4")
        XCTAssertEqual(FilenameSanitizer.normalizedExtension("m4a"), "m4a")
        XCTAssertEqual(FilenameSanitizer.normalizedExtension("../../etc"), "mp4")
    }
}

final class RedactorTests: XCTestCase {

    func testCookieHeaderRedacted() {
        let text = "请求头 Cookie: SESSDATA=abc123def456; bili_jct=xyz789; DedeUserID=12345"
        let redacted = Redactor.redact(text)
        XCTAssertFalse(redacted.contains("abc123def456"))
        XCTAssertFalse(redacted.contains("xyz789"))
        XCTAssertTrue(redacted.contains("<redacted-cookie>"))
    }

    func testAuthorizationRedacted() {
        let redacted = Redactor.redact("Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig")
        XCTAssertFalse(redacted.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertTrue(redacted.contains("<redacted-auth>"))
    }

    func testSignedURLQueryRedacted() {
        let url = URL(string: "https://upos-sz.bilivideo.com/v.mp4?deadline=1730000000&sig=abcdef&token=zzz")!
        let redacted = Redactor.redactURL(url)
        XCTAssertFalse(redacted.contains("abcdef"))
        XCTAssertFalse(redacted.contains("zzz"))
        XCTAssertTrue(redacted.contains("upos-sz.bilivideo.com"))
        XCTAssertTrue(redacted.contains("/v.mp4"))
    }

    func testPhoneAndEmailRedacted() {
        let text = "联系 13812345678 或 zhang.san@example.com"
        let redacted = Redactor.redact(text)
        XCTAssertFalse(redacted.contains("13812345678"))
        XCTAssertFalse(redacted.contains("zhang.san@example.com"))
        XCTAssertTrue(redacted.contains("138****5678"))
    }

    func testNormalTextUntouched() {
        let text = "这期视频标题是《上海婚礼场地怎么选》"
        XCTAssertEqual(Redactor.redact(text), text)
    }
}

final class MediaModelTests: XCTestCase {

    private func quality(_ height: Int, availability: QualityOption.Availability = .available) -> QualityOption {
        QualityOption(id: "q\(height)", label: "\(height)P", shortLabel: "\(height)P", height: height, availability: availability)
    }

    func testUnavailableQualityNotSelectable() {
        let option = quality(2160, availability: .requiresSubscription)
        XCTAssertFalse(option.isSelectable)
        XCTAssertNotNil(option.unavailableReason)
        XCTAssertTrue(option.unavailableReason?.contains("大会员") ?? false)
    }

    func testBestAvailableSkipsLocked() {
        let media = ResolvedMedia(
            platform: .bilibili,
            contentId: "BV1xx",
            title: "t",
            qualities: [quality(2160, availability: .requiresSubscription), quality(1080), quality(720)],
            accessNote: "",
            sourceNote: ""
        )
        XCTAssertEqual(media.bestAvailableQuality?.height, 1080)
    }

    func testPreferenceFallback() {
        let qualities = [quality(480), quality(360)]
        let (picked, didFallback) = QualityPreference.p1080.pick(from: qualities)
        XCTAssertEqual(picked?.height, 480)
        XCTAssertTrue(didFallback, "选不到 1080P 时必须回退并告知用户")

        let (exact, noFallback) = QualityPreference.p720.pick(from: [quality(1080), quality(720)])
        XCTAssertEqual(exact?.height, 720)
        XCTAssertFalse(noFallback)
    }

    func testRemuxDetection() {
        let video = StreamInfo(kind: .video, url: URL(string: "https://a.com/v.m4s")!, qualityId: "80")
        let audio = StreamInfo(kind: .audio, url: URL(string: "https://a.com/a.m4s")!, qualityId: "30280")
        let part = MediaPart(id: "1", index: 1, title: "P1", videoStreams: [video], audioStreams: [audio])
        XCTAssertTrue(part.requiresRemux)
        XCTAssertTrue(part.hasPlayableVideo)

        let muxed = MediaPart(id: "2", index: 1, title: "P1", videoStreams: [video])
        XCTAssertFalse(muxed.requiresRemux)
    }

    func testDurationLabel() {
        let media = ResolvedMedia(platform: .x, contentId: "1", title: "t", durationSeconds: 3725, accessNote: "", sourceNote: "")
        XCTAssertEqual(media.durationLabel, "1:02:05")
        let short = ResolvedMedia(platform: .x, contentId: "2", title: "t", durationSeconds: 65, accessNote: "", sourceNote: "")
        XCTAssertEqual(short.durationLabel, "1:05")
        let none = ResolvedMedia(platform: .x, contentId: "3", title: "t", accessNote: "", sourceNote: "")
        XCTAssertEqual(none.durationLabel, "—")
    }

    func testFailureCarriesActionableReason() {
        let failure = SourceFailure.needsLogin(platform: .bilibili)
        XCTAssertTrue(failure.isLoginRelated)
        XCTAssertTrue(failure.isRetryable == false)
        XCTAssertNotNil(failure.recoverySuggestion)
        XCTAssertEqual(failure.code, "needs_login")

        let audio = SourceFailure.audioTrackMissing
        XCTAssertTrue(audio.errorDescription?.contains("音轨") ?? false)
    }
}
