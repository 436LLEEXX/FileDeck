import Foundation

enum RemoteCatalogError: LocalizedError {
    case invalidAddress
    case unauthenticated
    case denied
    case notFound
    case rateLimited
    case unexpectedResponse
    case largeDirectory
    case batchTooLarge
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidAddress: "地址无效或超出此连接的目录范围。"
        case .unauthenticated: "认证失败，请在设置中检查账号或应用密码。"
        case .denied: "此目录禁止访问，请检查分享权限。"
        case .notFound: "找不到此目录或文件。请检查路径、分支或分享权限。"
        case .rateLimited: "GitHub 的匿名访问次数已用完，请稍后重试。"
        case .unexpectedResponse: "服务器没有返回可识别的目录。"
        case .largeDirectory: "此目录超出 GitHub 列表上限，可以在 GitHub 中浏览。"
        case .batchTooLarge: "这次选择包含超过 2,000 个文件或子目录，请分批加入。"
        case .http(let code): "服务器暂时无法读取目录（HTTP \(code)）。"
        }
    }
}

enum RemoteAccess: Equatable, Sendable {
    case gitHub
    case wechatImages
    case dropbox(folder: Bool)
    case webDAV(root: URL, authorization: String?)

    private static let githubHosts: Set<String> = [
        "api.github.com", "github.com", "raw.githubusercontent.com",
        "release-assets.githubusercontent.com", "objects.githubusercontent.com",
        "github-releases.githubusercontent.com", "codeload.github.com"
    ]

    var title: String {
        switch self {
        case .gitHub: "GitHub"
        case .wechatImages: "微信视频号"
        case .dropbox: "Dropbox"
        case .webDAV: "WebDAV"
        }
    }

    func permits(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.user == nil, parts.password == nil,
              let host = parts.host?.lowercased(), let scheme = parts.scheme?.lowercased(),
              let components = Self.pathComponents(url) else { return false }
        switch self {
        case .gitHub:
            return scheme == "https" && (parts.port == nil || parts.port == 443) && Self.githubHosts.contains(host)
        case .wechatImages:
            return scheme == "https" && (parts.port == nil || parts.port == 443) &&
                HostMatcher.hostMatchesAny(host, domains: Platform.wechatChannels.trustedMediaHosts)
        case .dropbox:
            return scheme == "https" && (parts.port == nil || parts.port == 443) &&
                HostMatcher.hostMatchesAny(host, domains: ["dropbox.com", "dropboxusercontent.com"])
        case .webDAV(let root, let authorization):
            guard scheme == root.scheme?.lowercased(), host == root.host?.lowercased(),
                  (parts.port ?? (scheme == "https" ? 443 : 80)) == (root.port ?? (scheme == "https" ? 443 : 80)),
                  authorization == nil || scheme == "https",
                  let prefix = Self.pathComponents(root) else { return false }
            return components.starts(with: prefix)
        }
    }

    func request(_ url: URL) throws -> URLRequest {
        guard permits(url) else { throw RemoteCatalogError.invalidAddress }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        applyAuthorization(to: &request)
        return request
    }

    func applyAuthorization(to request: inout URLRequest) {
        if case .webDAV(_, let authorization) = self {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
    }

    static func pathComponents(_ url: URL) -> [String]? {
        guard let path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath else { return nil }
        var result: [String] = []
        for component in path.split(separator: "/") {
            guard let raw = component.removingPercentEncoding,
                  raw != ".", raw != "..", !raw.contains("/"), !raw.contains("\\"),
                  raw.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            result.append(raw)
        }
        return result
    }
}

final class RemoteRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let access: RemoteAccess
    init(access: RemoteAccess) { self.access = access }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, access.permits(url) else { completionHandler(nil); return }
        var allowed = request
        // Keep DAV enumeration a read-only PROPFIND on same-root canonical redirects.
        if let original = task.originalRequest, original.httpMethod == "PROPFIND" {
            allowed.httpMethod = original.httpMethod
            allowed.httpBody = original.httpBody
            allowed.setValue(original.value(forHTTPHeaderField: "Depth"), forHTTPHeaderField: "Depth")
            allowed.setValue(original.value(forHTTPHeaderField: "Content-Type"), forHTTPHeaderField: "Content-Type")
        }
        access.applyAuthorization(to: &allowed)
        completionHandler(allowed)
    }
}

struct GitHubCatalogLink: Identifiable, Hashable {
    enum View: Hashable {
        case contents(path: [String], ref: String?)
        case releases(tag: String?)
    }

    let owner: String
    let repository: String
    let view: View
    let webURL: URL

    var id: URL { webURL }
    var title: String { owner + "/" + repository }

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              ["github.com", "www.github.com"].contains(url.host?.lowercased() ?? ""),
              url.port == nil || url.port == 443,
              let parts = RemoteAccess.pathComponents(url), parts.count >= 2 else { return nil }
        let repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard [parts[0], repo].allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
            $0.unicodeScalars.allSatisfy(allowed.contains) }) else { return nil }
        owner = parts[0]
        repository = repo
        webURL = url

        switch parts.dropFirst(2).first {
        case nil:
            view = .contents(path: [], ref: nil)
        case "tree", "blob":
            guard parts.count >= 4 else { return nil }
            view = .contents(path: Array(parts.dropFirst(4)), ref: parts[3])
        case "releases":
            if parts.count == 3 {
                view = .releases(tag: nil)
            } else if parts.count >= 5, parts[3] == "tag" {
                view = .releases(tag: parts.dropFirst(4).joined(separator: "/"))
            } else if parts.count == 4, parts[3] == "latest" {
                view = .releases(tag: "latest")
            } else { return nil }
        default: return nil
        }
    }

    var catalog: RemoteCatalog {
        let api = URL(string: "https://api.github.com/repos")!
            .appendingPathComponent(owner).appendingPathComponent(repository)
        switch view {
        case .contents(let path, let ref):
            let base = api.appendingPathComponent("contents")
            let directory = path.reduce(base) { $0.appendingPathComponent($1) }
            var parts = URLComponents(url: directory, resolvingAgainstBaseURL: false)!
            if let ref { parts.queryItems = [URLQueryItem(name: "ref", value: ref)] }
            return RemoteCatalog(title: path.last ?? repository, subtitle: title, access: .gitHub,
                                 root: .init(url: parts.url ?? directory, kind: .githubContents), website: webURL)
        case .releases(let tag):
            let base = api.appendingPathComponent("releases")
            let folder = tag.map { $0 == "latest" ? base.appendingPathComponent("latest")
                : base.appendingPathComponent("tags").appendingPathComponent($0) }
            var parts = URLComponents(url: folder ?? base, resolvingAgainstBaseURL: false)!
            if tag == nil { parts.queryItems = [URLQueryItem(name: "per_page", value: "100")] }
            return RemoteCatalog(title: tag ?? "发行版", subtitle: title, access: .gitHub,
                                 root: .init(url: parts.url ?? base, kind: .githubReleases), website: webURL)
        }
    }

    var releasesURL: URL? {
        guard case .contents = view else { return nil }
        return URL(string: "https://github.com")?.appendingPathComponent(owner)
            .appendingPathComponent(repository).appendingPathComponent("releases")
    }
}

struct RemoteCatalog: Sendable {
    struct Folder: Hashable, Sendable {
        enum Kind: Hashable, Sendable { case webDAV, githubContents, githubReleases, githubAssets }
        let url: URL
        let kind: Kind
    }

    struct Entry: Identifiable, Sendable {
        enum Target: Sendable { case folder(Folder), file(URL) }
        let name: String
        let size: Int64?
        let target: Target

        var id: URL {
            switch target {
            case .folder(let folder): folder.url
            case .file(let url): url
            }
        }

        var isFolder: Bool {
            if case .folder = target { return true }
            return false
        }
    }

    let title: String
    let subtitle: String
    let access: RemoteAccess
    let root: Folder
    let website: URL?

    func contents(of folder: Folder) async throws -> [Entry] {
        var request = try access.request(folder.url)
        if folder.kind == .webDAV {
            request.httpMethod = "PROPFIND"
            request.setValue("1", forHTTPHeaderField: "Depth")
            request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <d:propfind xmlns:d="DAV:">
                <d:prop><d:resourcetype/><d:getcontentlength/></d:prop>
            </d:propfind>
            """.utf8)
        } else {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            request.setValue("FileDeck", forHTTPHeaderField: "User-Agent")
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 40
        ProxyStore.current.apply(to: config)
        let session = URLSession(configuration: config, delegate: RemoteRedirectDelegate(access: access), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, let url = http.url, access.permits(url) else {
            throw RemoteCatalogError.unexpectedResponse
        }
        switch http.statusCode {
        case 200..<300: break
        case 401: throw RemoteCatalogError.unauthenticated
        case 403 where http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0": throw RemoteCatalogError.rateLimited
        case 403: throw RemoteCatalogError.denied
        case 404: throw RemoteCatalogError.notFound
        case 429: throw RemoteCatalogError.rateLimited
        default: throw RemoteCatalogError.http(http.statusCode)
        }
        try Task.checkCancellation()
        let entries: [Entry]
        switch folder.kind {
        case .webDAV:
            guard http.statusCode == 207, data.count <= 12 * 1024 * 1024 else {
                throw RemoteCatalogError.unexpectedResponse
            }
            entries = try DAVListing.parse(data, directory: url, access: access)
        case .githubContents:
            entries = try gitHubContents(data)
        case .githubReleases:
            entries = try gitHubReleases(data)
        case .githubAssets:
            entries = try gitHubAssets(JSONDecoder().decode([GitHubAsset].self, from: data))
        }
        var unique: Set<URL> = []
        return entries.filter { unique.insert($0.id).inserted }.sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedAscending || (comparison == .orderedSame && $0.id.absoluteString < $1.id.absoluteString)
        }
    }

    private struct GitHubFile: Decodable {
        let name: String
        let type: String
        let url: URL
        let size: Int64?
        let download_url: URL?
    }

    private struct GitHubRelease: Decodable {
        let tag_name: String
        let assets_url: URL
        let assets: [GitHubAsset]
    }

    private struct GitHubAsset: Decodable {
        let name: String
        let size: Int64
        let browser_download_url: URL
    }

    private func gitHubContents(_ data: Data) throws -> [Entry] {
        let decoder = JSONDecoder()
        let files: [GitHubFile]
        if let list = try? decoder.decode([GitHubFile].self, from: data) {
            guard list.count < 1_000 else { throw RemoteCatalogError.largeDirectory }
            files = list
        } else {
            files = [try decoder.decode(GitHubFile.self, from: data)]
        }
        return files.compactMap { file in
            if file.type == "dir", access.permits(file.url) {
                return Entry(name: file.name, size: nil, target: .folder(.init(url: file.url, kind: .githubContents)))
            }
            guard file.type == "file", let url = file.download_url, access.permits(url) else { return nil }
            return Entry(name: file.name, size: file.size, target: .file(url))
        }
    }

    private func gitHubReleases(_ data: Data) throws -> [Entry] {
        let decoder = JSONDecoder()
        if let releases = try? decoder.decode([GitHubRelease].self, from: data) {
            // Fetch assets only for the release the user opens.
            return releases.compactMap { release in
                guard access.permits(release.assets_url) else { return nil }
                var parts = URLComponents(url: release.assets_url, resolvingAgainstBaseURL: false)
                parts?.queryItems = [URLQueryItem(name: "per_page", value: "100")]
                guard let url = parts?.url else { return nil }
                return Entry(name: release.tag_name, size: nil, target: .folder(.init(url: url, kind: .githubAssets)))
            }
        }
        return gitHubAssets(try decoder.decode(GitHubRelease.self, from: data).assets)
    }

    private func gitHubAssets(_ assets: [GitHubAsset]) -> [Entry] {
        assets.compactMap { asset in
            guard access.permits(asset.browser_download_url) else { return nil }
            return Entry(name: asset.name, size: asset.size, target: .file(asset.browser_download_url))
        }
    }
}

private final class DAVListing: NSObject, XMLParserDelegate {
    private struct Resource {
        var href = ""
        var collection = false
        var bytes: Int64?
        var hasProperties = false
    }
    private var resources: [Resource] = []
    private var resource: Resource?
    private var property: (collection: Bool, size: Int64?, status: Int)?
    private var stack: [String] = []
    private var value = ""
    private var validMultistatus = false

    static func parse(_ data: Data, directory: URL, access: RemoteAccess) throws -> [RemoteCatalog.Entry] {
        let listing = DAVListing()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = listing
        guard parser.parse(), listing.validMultistatus,
              let directoryPath = RemoteAccess.pathComponents(directory) else { throw RemoteCatalogError.unexpectedResponse }

        let base = directory.hasDirectoryPath ? directory : directory.appendingPathComponent("", isDirectory: true)
        return listing.resources.compactMap { item in
            guard let url = URL(string: item.href, relativeTo: base)?.absoluteURL,
                  access.permits(url), let path = RemoteAccess.pathComponents(url),
                  path.count == directoryPath.count + 1, path.starts(with: directoryPath),
                  let name = path.last else { return nil }
            if item.collection {
                let folderURL = url.hasDirectoryPath ? url : url.appendingPathComponent("", isDirectory: true)
                return .init(name: name, size: nil, target: .folder(.init(url: folderURL, kind: .webDAV)))
            }
            return .init(name: name, size: item.bytes, target: .file(url))
        }
    }

    func parser(_ parser: XMLParser, didStartElement node: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let name = namespaceURI == "DAV:" || namespaceURI == nil || namespaceURI == "" ? node.lowercased() : ""
        stack.append(name)
        value = ""
        switch stack.suffix(2) {
        case ["multistatus"]: validMultistatus = true
        case ["multistatus", "response"]: resource = Resource()
        case ["response", "propstat"]: property = (false, nil, 0)
        case ["resourcetype", "collection"]: property?.collection = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { value += string }

    func parser(_ parser: XMLParser, didEndElement node: String, namespaceURI: String?, qualifiedName: String?) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch stack.suffix(2) {
        case ["response", "href"]: resource?.href = normalized
        case ["prop", "getcontentlength"]: property?.size = Int64(normalized)
        case ["propstat", "status"]:
            property?.status = normalized.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
        case ["response", "propstat"]:
            if let property, (200..<300).contains(property.status) {
                resource?.hasProperties = true
                if property.collection { resource?.collection = true }
                if let size = property.size, size >= 0 { resource?.bytes = size }
            }
            property = nil
        case ["multistatus", "response"]:
            if let resource, resource.hasProperties, !resource.href.isEmpty { resources.append(resource) }
            resource = nil
        default: break
        }
        _ = stack.popLast()
        value = ""
    }
}
