import XCTest
@testable import CloudnKit

final class FileDeckIntegrationTests: XCTestCase {
    func testCredentialsStayOnTheOriginAcrossRedirects() throws {
        let root = URL(string: "https://drive.example.net/file")!
        let cdn = URL(string: "https://cdn.example.net/file")!
        var request = URLRequest(url: root)
        request.setValue("session=fixture", forHTTPHeaderField: "Cookie")
        request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        request.setValue("fixture", forHTTPHeaderField: "X-Session-Token")
        request.setValue("bytes=0-32", forHTTPHeaderField: "Range")
        XCTAssertEqual(HTTPClient.scopedRedirect(request, from: request), request)
        var redirect = request
        redirect.url = cdn
        let safe = try XCTUnwrap(HTTPClient.scopedRedirect(redirect, from: request))
        XCTAssertNil(safe.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(safe.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(safe.value(forHTTPHeaderField: "X-Session-Token"))
        XCTAssertEqual(safe.value(forHTTPHeaderField: "Range"), "bytes=0-32")
        redirect.httpMethod = "POST"
        redirect.httpBody = Data("secret".utf8)
        XCTAssertNil(HTTPClient.scopedRedirect(redirect, from: request))
    }

    func testConfiguredRepositoryAndPikPakOfflineWireFlow() async throws {
        guard let base = ProcessInfo.processInfo.environment["CLOUDN_TEST_SERVER"] else {
            throw XCTSkip("Local fixture server is not configured")
        }
        let release = try await UpdateChecker.check(current: "0.6.0", apiBase: base, repository: "filedeck-fixture/release")
        XCTAssertEqual(release?.version, "0.6.1")
        XCTAssertNil(UpdateChecker.validRepository("https://example.org/a"))
        XCTAssertNil(UpdateChecker.validRepository("owner/.."))

        let data = PikPakCredential(refreshToken: "filedeck-fixture-refresh", accessToken: "filedeck-fixture-access",
                                    expiresAt: Int64(Date().timeIntervalSince1970) + 3600,
                                    deviceId: "filedeck-fixture-device", captchaToken: "filedeck-fixture-challenge",
                                    userId: "filedeck-fixture-user", client: "web")
        let resolver = PikPakResolver(credentials: FixtureCredential(raw: data.serialized), api: base)
        let ed2k = "ed2k://|file|filedeck-fixture.mp4|2048|0123456789abcdef0123456789abcdef|/"
        let name = try await resolver.addOfflineTask(ed2k, to: "test-folder")
        XCTAssertEqual(name, "filedeck-fixture.mp4")
        let tasks = try await resolver.offlineTasks()
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks.first?.name, name)
        XCTAssertEqual(tasks.first?.progress, 1)
        XCTAssertEqual(tasks.first?.folderId, "test-folder")
    }
}

private struct FixtureCredential: CredentialStore {
    let raw: String
    func cookie(for kind: AccountKind) async -> String? { kind == .pikpak ? raw : nil }
    func updateCookie(_ new: String, replacing old: String, for kind: AccountKind) async {}
}
