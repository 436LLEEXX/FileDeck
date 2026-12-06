import Foundation

public struct WeChatShare: Sendable {
    public let contentID: String

    public init?(_ url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.port == nil || url.port == 443 || url.port == 80,
              url.user == nil, url.password == nil else { return nil }
        let candidate: String?
        switch (url.host?.lowercased(), url.pathComponents) {
        case ("weixin.qq.com", let path) where path.count == 3 && path[1] == "sph":
            candidate = path[2]
        case ("channels.weixin.qq.com", let path) where path == ["/", "finder-preview", "pages", "sph"]:
            candidate = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
        default: candidate = nil
        }
        guard let candidate, (1...128).contains(candidate.utf8.count),
              candidate.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 95 || $0 == 45 }) else { return nil }
        contentID = candidate
    }

    public var canonicalURL: URL {
        URL(string: "https://weixin.qq.com/sph/")!.appendingPathComponent(contentID)
    }
}

/// Converts the first-party web player response into FileDeck's existing media model.
public enum WeChatPlayback {
    public static func previewTokens(_ address: String) throws -> (token: String, identifier: String) {
        guard let components = URLComponents(string: address), components.scheme == "https",
              components.host?.lowercased() == "channels.weixin.qq.com",
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              components.path.hasPrefix("/finder-preview/"),
              let token = components.queryItems?.first(where: { $0.name == "token" })?.value, !token.isEmpty,
              let identifier = components.queryItems?.first(where: { $0.name == "eid" })?.value, !identifier.isEmpty else {
            throw SourceFailure.parseFailed("腾讯元宝未返回有效的腾讯视频号播放页")
        }
        return (token, identifier)
    }

    public static func media(from data: Data, contentID: String, fallbackTitle: String?, fallbackCover: String?) throws -> ResolvedMedia {
        let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let envelope, (envelope["errCode"] as? NSNumber)?.intValue == 0,
              let body = envelope["data"] as? [String: Any], let feed = body["feedInfo"] as? [String: Any] else {
            throw SourceFailure.noPlayableStream("视频号网页没有返回可播放的内容，请检查分享权限")
        }
        if let error = body["errMsg"] as? [String: Any],
           nonempty(error["title"]) != nil || nonempty(error["content"]) != nil {
            throw SourceFailure.permissionDenied(platform: .wechatChannels, detail: "该分享当前无法播放")
        }

        let author = body["authorInfo"] as? [String: Any]
        let title = nonempty(feed["description"]) ?? nonempty(fallbackTitle) ?? "微信视频号"
        let images = (feed["picInfo"] as? [[String: Any]] ?? []).compactMap { assetURL($0["url"]) }
        let cover = assetURL(feed["coverUrl"]) ?? assetURL(fallbackCover) ?? images.first

        // Keep only media the web player supplies in clear form and do not fabricate quality levels.
        let candidates: [(String, [String: Any])] = [
            ("H.264", feed["h264VideoInfo"] as? [String: Any] ?? [:]),
            ("原始画质", feed),
            ("H.265", feed["h265VideoInfo"] as? [String: Any] ?? [:])
        ]
        var seen: Set<URL> = []
        var streams: [StreamInfo] = []
        var qualities: [QualityOption] = []
        var hasProtectedMedia = false
        let globalKey = nonempty(feed["decodeKey"]) ?? nonempty(feed["decode_key"])
        for (label, object) in candidates {
            guard let url = assetURL(object["videoUrl"]) else { continue }
            if globalKey != nil || nonempty(object["decodeKey"]) != nil || nonempty(object["decode_key"]) != nil {
                hasProtectedMedia = true
                continue
            }
            guard seen.insert(url).inserted else { continue }
            let height = (object["height"] as? NSNumber)?.intValue
            let length = ((object["fileSize"] ?? object["file_size"]) as? NSNumber)?.int64Value
            let isHLS = url.pathExtension.lowercased() == "m3u8"
            let id = "wechat-\(streams.count)"
            streams.append(StreamInfo(kind: .muxed, url: url,
                                      mimeType: isHLS ? "application/vnd.apple.mpegurl" : "video/mp4",
                                      contentLength: length.flatMap { $0 > 0 ? $0 : nil }, height: height,
                                      qualityId: id, qualityLabel: label, isHLS: isHLS))
            qualities.append(QualityOption(id: id, label: label, shortLabel: label,
                                           height: height, availability: .available))
        }

        guard !streams.isEmpty || !images.isEmpty else {
            if hasProtectedMedia { throw SourceFailure.drmProtected(platform: .wechatChannels) }
            throw SourceFailure.noPlayableStream("视频号分享中没有可下载的视频或图片")
        }
        let parts = streams.isEmpty ? [] : [MediaPart(id: contentID, index: 0, title: title, coverURL: cover,
                                                    videoStreams: streams)]
        return ResolvedMedia(platform: .wechatChannels, contentId: contentID, title: title,
                             author: nonempty(author?["nickname"]), coverURL: cover, qualities: qualities, parts: parts,
                             imageURLs: streams.isEmpty ? images : nil,
                             accessNote: "下载内容以腾讯网页播放器提供的媒体为准。",
                             sourceNote: "腾讯元宝 · 视频号", isExperimental: true)
    }

    private static func nonempty(_ value: Any?) -> String? {
        let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    private static func assetURL(_ value: Any?) -> URL? {
        guard let text = nonempty(value) else { return nil }
        let raw = text.hasPrefix("//") ? "https:" + text : text
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              let host = url.host, HostMatcher.hostMatchesAny(host, domains: Platform.wechatChannels.trustedMediaHosts) else { return nil }
        return url
    }
}
