import Foundation

struct WeChatChannelsResolver: MediaResolving {
    let platform = Platform.wechatChannels
    let client: HTTPClient

    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia {
        guard let share = WeChatShare(link.url) else { throw SourceFailure.unsupportedLink("无效的视频号分享链接") }
        guard let cookieHeader else { throw SourceFailure.needsLogin(platform: platform) }
        let names = Set(cookieHeader.split(separator: ";").compactMap {
            $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
        })
        guard names.isSuperset(of: ["hy_user", "hy_token"]) else { throw SourceFailure.needsLogin(platform: platform) }

        // Send account credentials only to the Tencent Yuanbao origin that issued them.
        let yuanbaoHost = "yuanbao.tencent.com"
        let origin = "https://" + yuanbaoHost
        let endpoint = URL(string: origin + "/api/weixin/get_parse_result")!
        let body = try JSONSerialization.data(withJSONObject: [
            "scene": 1, "url": share.canonicalURL.absoluteString, "type": "video_channel_url"
        ])
        let reply = try await client.fetch(endpoint, method: "POST", allowedHosts: [yuanbaoHost],
                                           cookieHeader: cookieHeader, extraHeaders: jsonHeaders(origin: origin),
                                           body: body, allowRedirects: false, maxBytes: 512 * 1024)
        let envelope = (try? JSONSerialization.jsonObject(with: reply.data)) as? [String: Any]
        let error = envelope?["error"] as? [String: Any]
        let code = error?["code"].map { String(describing: $0) }
        if reply.statusCode == 401 || code == "20000" {
            throw SourceFailure.needsLogin(platform: platform)
        }
        guard reply.isSuccess else { throw SourceFailure.http(status: reply.statusCode, host: yuanbaoHost) }
        guard envelope?.intValue("code") == 0, let fields = envelope?["data"] as? [String: Any],
              let playback = fields["playable_url"] as? String else {
            throw SourceFailure.noPlayableStream("腾讯元宝未能解析该分享，请检查链接是否有效或入口权限")
        }

        let playerOrigin = "https://channels.weixin.qq.com"
        let tokens = try WeChatPlayback.previewTokens(playback)
        var api = URLComponents(string: playerOrigin + "/finder-preview/api/feed/get_feed_info")!
        let stamp = String(Int64(Date().timeIntervalSince1970), radix: 16)
        let nonce = String(UUID().uuidString.lowercased().prefix(8))
        api.queryItems = [URLQueryItem(name: "_pageUrl", value: playerOrigin + "/finder-preview/pages/feed"),
                          URLQueryItem(name: "_rid", value: stamp + "-" + nonce)]
        let query = try JSONSerialization.data(withJSONObject: [
            "exportId": tokens.identifier, "baseReq": ["generalToken": tokens.token]
        ])
        let metadata = try await client.fetch(api.url!, method: "POST", allowedHosts: ["channels.weixin.qq.com"],
                                              extraHeaders: jsonHeaders(origin: playerOrigin, referer: playback),
                                              body: query, allowRedirects: false, maxBytes: 2 * 1024 * 1024)
        guard metadata.isSuccess else { throw SourceFailure.http(status: metadata.statusCode, host: "channels.weixin.qq.com") }
        return try WeChatPlayback.media(from: metadata.data, contentID: share.contentID,
                                        fallbackTitle: fields["desc"] as? String, fallbackCover: fields["cover_url"] as? String)
    }

    private func jsonHeaders(origin: String, referer: String? = nil) -> [String: String] {
        ["Origin": origin, "Referer": referer ?? origin + "/", "Content-Type": "application/json",
         "Accept": "application/json",
         "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/144.0.0.0 Safari/537.36"]
    }
}
