import Foundation

struct HTTPResponse {
    let data: Data
    let finalURL: URL
    let statusCode: Int

    var isSuccess: Bool { (200..<300).contains(statusCode) }
}

/// 轻量 HTTP 客户端。
///
/// 安全约束（对应需求「下载规则」）：
/// - 每次请求与每次重定向都过 `URLGuard`；
/// - Cookie 只在目标主机属于平台 apiHosts 时注入（由调用方通过 AuthSessionStore 取）；
/// - 不落盘、不缓存、不记录完整 URL。
final class HTTPClient {

    private let policy: URLGuard
    private let userAgent: String
    private let timeout: TimeInterval

    init(policy: URLGuard, timeout: TimeInterval = 20) {
        self.policy = policy
        self.timeout = timeout
        self.userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    }

    func fetch(
        _ url: URL,
        method: String = "GET",
        platform: Platform? = nil,
        allowedHosts: [String]? = nil,
        cookieHeader: String? = nil,
        extraHeaders: [String: String] = [:],
        body: Data? = nil,
        allowRedirects: Bool = true,
        maxBytes: Int = 12 * 1024 * 1024
    ) async throws -> HTTPResponse {

        try policy.validate(url, allowedHosts: allowedHosts)

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if let platform, let referer = platform.requiredReferer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let cookieHeader, !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 3
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 解析请求也走代理（墙外站点的解析接口在这条路径上）
        ProxyStore.current.apply(to: configuration)

        let redirectGuard = RedirectGuard(policy: policy, allowedHosts: allowedHosts, allowsRedirects: allowRedirects)
        let session = URLSession(configuration: configuration, delegate: redirectGuard, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let started = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            AppLog.error(AppLog.network, "请求失败 \(url.host ?? "-")：\(error.localizedDescription)")
            throw SourceFailure.network(error.localizedDescription)
        } catch {
            throw SourceFailure.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw SourceFailure.parseFailed("响应不是 HTTP 响应")
        }

        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        AppLog.request(host: http.url?.host ?? url.host ?? "-", path: http.url?.path ?? url.path, status: http.statusCode, milliseconds: elapsed)

        if data.count > maxBytes {
            throw SourceFailure.parseFailed("响应体超过 \(maxBytes / 1024)KB 上限，已中止")
        }
        if (300..<400).contains(http.statusCode) {
            throw SourceFailure.http(status: http.statusCode, host: http.url?.host ?? url.host ?? "-")
        }

        return HTTPResponse(data: data, finalURL: http.url ?? url, statusCode: http.statusCode)
    }

    /// 展开短链。
    ///
    /// 注意：B 站短链失效时不会返回 404，而是 `200 + {"code":-404,"message":"啥都木有"}`。
    /// 只判断状态码会把失效短链当成正常落地页，所以还要检查「是否真的发生了跳转」。
    func expandShortLink(
        _ url: URL,
        platform: Platform,
        cookieHeader: String? = nil
    ) async throws -> URL {
        let hosts = platform.apiHosts + platform.trustedMediaHosts
        let response = try await fetch(
            url,
            platform: platform,
            allowedHosts: hosts,
            cookieHeader: cookieHeader,
            maxBytes: 512 * 1024
        )

        let originalHost = url.host?.lowercased()
        let finalHost = response.finalURL.host?.lowercased()
        let didRedirect = originalHost != finalHost || response.finalURL.path != url.path

        if didRedirect, response.isSuccess || (300..<400).contains(response.statusCode) {
            return response.finalURL
        }

        // 没有跳转：可能短链已失效，服务端返回的是错误 JSON
        if let object = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any] {
            let code = (object["code"] as? NSNumber)?.intValue ?? 0
            if code != 0 {
                let message = object["message"] as? String ?? "未知错误"
                AppLog.error(AppLog.network, "短链展开失败 \(platform.fileTag) code=\(code)：\(message)")
                throw SourceFailure.invalidShortLink
            }
        }

        return response.finalURL
    }

        func decodeJSON(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceFailure.parseFailed("返回内容不是合法 JSON")
        }
        return object
    }
}

/// 重定向守卫：限制跳转次数、逐跳校验目标主机。
private final class RedirectGuard: NSObject, URLSessionTaskDelegate {

    private let policy: URLGuard
    private let allowedHosts: [String]?
    private let allowsRedirects: Bool
    private var hops: [Int: Int] = [:]
    private let lock = NSLock()

    init(policy: URLGuard, allowedHosts: [String]?, allowsRedirects: Bool) {
        self.policy = policy
        self.allowedHosts = allowedHosts
        self.allowsRedirects = allowsRedirects
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard allowsRedirects, let target = request.url else {
            completionHandler(nil)
            return
        }
        lock.lock()
        let hop = (hops[task.taskIdentifier] ?? 0) + 1
        hops[task.taskIdentifier] = hop
        lock.unlock()

        do {
            try policy.validateRedirect(to: target, hop: hop, allowedHosts: allowedHosts)
            completionHandler(request)
        } catch {
            AppLog.error(AppLog.network, "已拦截重定向到 \(target.host ?? "-")：\(error.localizedDescription)")
            completionHandler(nil)
        }
    }
}
