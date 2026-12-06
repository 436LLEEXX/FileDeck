import CloudnWorkspace
import Foundation

/// 平台解析器统一协议。
///
/// 约定：
/// - 不联网的识别阶段由 `LinkDetector` 负责，解析器只在用户确认后调用；
/// - 解析器必须如实返回服务端给出的清晰度，不得补全不存在的档位；
/// - 失败一律抛 `SourceFailure`，并携带可展示的具体原因。
protocol MediaResolving {
    var platform: Platform { get }
    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia
}

/// 解析器注册表：按平台分发，未实现的平台返回明确原因。
@MainActor
final class MediaResolverRegistry {

    private let client: HTTPClient
    private let auth: AuthSessionStore
    private let settings: AppSettings
    private let xResolver: XResolver
    private let xMirror: XMirrorResolver
    private let ytDlp: [Platform: YtDlpResolver]
    private var resolvers: [Platform: MediaResolving] = [:]

    init(client: HTTPClient, auth: AuthSessionStore, settings: AppSettings) {
        self.client = client
        self.auth = auth
        self.settings = settings
        self.xResolver = XResolver(client: client)
        self.xMirror = XMirrorResolver(client: client)
        self.ytDlp = Dictionary(uniqueKeysWithValues: Platform.allCases.map {
            ($0, YtDlpResolver(platform: $0))
        })

        // 自研解析器在各自平台上语义更准（能拿原画直链、能带登录态），
        // 排在最前；yt-dlp 作为兜底，负责自研没覆盖或已失效的情况。
        resolvers[.bilibili] = FallbackResolver(
            platform: .bilibili,
            chain: [BilibiliResolver(client: client), ytDlpResolver(.bilibili)]
        )
        resolvers[.xiaohongshu] = FallbackResolver(
            platform: .xiaohongshu,
            chain: [XHSResolver(client: client, loader: XHSWebLoader()), ytDlpResolver(.xiaohongshu)]
        )
        // 这三个平台自研接口都已被封死，完全交给 yt-dlp：
        // TikTok 已实测可用；Instagram / 抖音需要用户在 App 内登录后带 Cookie。
        resolvers[.tiktok] = ytDlpResolver(.tiktok)
        resolvers[.instagram] = ytDlpResolver(.instagram)
        resolvers[.douyin] = ytDlpResolver(.douyin)
        resolvers[.wechatChannels] = WeChatChannelsResolver(client: client)
    }

    /// 每次解析时现算：X 的第三方兜底受「设置 → 隐私」开关控制，不能在建表时定死。
    private func resolver(for platform: Platform) -> MediaResolving? {
        if platform == .x {
            var chain: [MediaResolving] = [xResolver]
            if settings.allowThirdPartyMirror { chain.append(xMirror) }
            chain.append(ytDlpResolver(.x))
            return FallbackResolver(platform: .x, chain: chain)
        }
        return resolvers[platform]
    }

    private func ytDlpResolver(_ platform: Platform) -> MediaResolving {
        ytDlp[platform] ?? YtDlpResolver(platform: platform)
    }

    func resolve(link: DetectedLink, pageIndex: Int = 0) async throws -> ResolvedMedia {
        guard let resolver = resolver(for: link.platform) else {
            throw SourceFailure.adapterNotEnabled(platform: link.platform, reason: "该平台适配器未注册")
        }
        let sessionHost: String
        switch link.platform {
        case .bilibili: sessionHost = BilibiliResolver.apiHost
        case .wechatChannels: sessionHost = "yuanbao.tencent.com"
        default: sessionHost = link.url.host ?? ""
        }
        let accountSession = await FileDeckDownloadServices.platformSession(accountID: link.platform.accountID, host: sessionHost)
        let cookie = accountSession ?? auth.cookieHeader(for: link.platform, host: sessionHost)
        do {
            return try await resolver.resolve(link: link, pageIndex: pageIndex, cookieHeader: cookie)
        } catch let failure as SourceFailure {
            AppLog.error(AppLog.media, "解析失败 [\(link.platform.fileTag)] \(failure.code)：\(failure.errorDescription ?? "")")
            throw failure
        } catch let guardError as URLGuardError {
            // 明确区分「被安全策略拦截」和「页面解析失败」，避免误导排查方向
            AppLog.error(AppLog.media, "URL 被拦截 [\(link.platform.fileTag)]：\(guardError.localizedDescription)")
            throw SourceFailure.blockedURL(guardError.localizedDescription)
        } catch {
            AppLog.error(AppLog.media, "解析异常 [\(link.platform.fileTag)]：\(error.localizedDescription)")
            throw SourceFailure.parseFailed(error.localizedDescription)
        }
    }

    func capability(for platform: Platform) -> PlatformCapability {
        PlatformCapability.capability(for: platform)
    }
}

/// 未实现平台的占位解析器：直接给出事实，不假装可用。
struct DisabledResolver: MediaResolving {
    let platform: Platform
    let reason: String

    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia {
        throw SourceFailure.adapterNotEnabled(platform: platform, reason: reason)
    }
}

/// 串行解析链：按顺序尝试，第一个成功的胜出。
///
/// 这样做的理由很实际：平台改版是常态，自研实现会先失效；
/// 只要链路里还有一条能通，用户就不该看到「不支持」。
/// 全部失败时抛**信息量最大**的那个错误——「需要登录」比「解析失败」有用得多。
struct FallbackResolver: MediaResolving {
    let platform: Platform
    let chain: [MediaResolving]

    init(platform: Platform, chain: [MediaResolving]) {
        self.platform = platform
        self.chain = chain
    }

    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia {
        var best: SourceFailure?

        for (index, resolver) in chain.enumerated() {
            do {
                return try await resolver.resolve(link: link, pageIndex: pageIndex, cookieHeader: cookieHeader)
            } catch let failure as SourceFailure {
                AppLog.debug(AppLog.media, "\(platform.fileTag) 第 \(index + 1) 条解析路径失败（\(failure.code)）")
                best = Self.better(failure, than: best)
            } catch let guardError as URLGuardError {
                best = Self.better(.blockedURL(guardError.localizedDescription), than: best)
            } catch {
                best = Self.better(.parseFailed(error.localizedDescription), than: best)
            }
        }

        throw best ?? .adapterNotEnabled(platform: platform, reason: "该平台没有可用解析路径")
    }

    /// 保留更能解释问题的那个错误
    private static func better(_ candidate: SourceFailure, than current: SourceFailure?) -> SourceFailure {
        guard let current else { return candidate }
        let informative: (SourceFailure) -> Bool = { failure in
            switch failure {
            case .needsLogin, .permissionDenied, .regionRestricted, .riskControl, .drmProtected:
                return true
            default:
                return false
            }
        }
        if informative(candidate) && !informative(current) { return candidate }
        if informative(current) && !informative(candidate) { return current }
        // 同为普通错误时，后一个通常更接近真实原因（链路越往后越具体）
        return candidate
    }
}

// MARK: - JSON 取值辅助

extension Dictionary where Key == String, Value == Any {
    func intValue(_ key: String) -> Int? {
        if let value = self[key] as? Int { return value }
        if let value = self[key] as? NSNumber { return value.intValue }
        if let value = self[key] as? String { return Int(value) }
        return nil
    }

    func doubleValue(_ key: String) -> Double? {
        if let value = self[key] as? Double { return value }
        if let value = self[key] as? NSNumber { return value.doubleValue }
        if let value = self[key] as? String { return Double(value) }
        return nil
    }

    func stringValue(_ key: String) -> String? {
        if let value = self[key] as? String { return value }
        if let value = self[key] as? NSNumber { return value.stringValue }
        return nil
    }

    func dictValue(_ key: String) -> [String: Any]? {
        self[key] as? [String: Any]
    }

    func arrayValue(_ key: String) -> [[String: Any]] {
        self[key] as? [[String: Any]] ?? []
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// http → https，并拒绝非法地址
func secureURL(_ raw: String?) -> URL? {
    guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    if text.hasPrefix("//") { text = "https:" + text }
    if text.hasPrefix("http://") { text = "https://" + String(text.dropFirst("http://".count)) }
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
          scheme == "https" || scheme == "http" else { return nil }
    return url
}
