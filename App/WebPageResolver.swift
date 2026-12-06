import Foundation

/// 通用网页解析器（当前**未注册**，保留作为备选实现）。
///
/// 历史：v0.1 曾用它解析 X 与小红书，但两者都已迁移——
/// X 改用官方嵌入接口（`XResolver`），小红书改用 WKWebView（`XHSResolver`）。
/// 保留原因：将来若接入 Instagram 等仍走 meta 标签的平台，可直接复用。
///
/// 只依赖服务端返回的公开 HTML 元数据（og: / 内嵌状态），
/// 不模拟 App 私有接口、不绕过登录墙。拿不到就明确报错。
struct WebPageResolver: MediaResolving {

    let platform: Platform
    let client: HTTPClient

    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia {
        var targetURL = link.url
        if link.isShortLink {
            targetURL = try await client.expandShortLink(targetURL, platform: platform, cookieHeader: cookieHeader)
            AppLog.info(AppLog.media, "短链展开：\(link.url.host ?? "-") -> \(targetURL.host ?? "-")")
        }

        let response = try await client.fetch(
            targetURL,
            platform: platform,
            allowedHosts: platform.apiHosts + platform.trustedMediaHosts,
            cookieHeader: cookieHeader,
            extraHeaders: ["Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"],
            maxBytes: 6 * 1024 * 1024
        )
        // 平台拦截识别要早于状态码判断：
        // 小红书会 302 到 /404/sec_xxx，Instagram 会 302 到 /accounts/login，
        // 两者最终都是 200/404 的普通页面，只看状态码会把风控误报成「解析失败」。
        let finalPath = response.finalURL.path.lowercased()
        if finalPath.contains("/404/sec") || response.finalURL.absoluteString.contains("xhs_sec_server") {
            throw SourceFailure.riskControl(
                platform: platform,
                detail: "命中平台安全校验（xhs_sec_server）。匿名访问已被拦截，登录后再试"
            )
        }
        if finalPath.contains("/accounts/login") || finalPath == "/challenge" {
            throw SourceFailure.needsLogin(platform: platform)
        }

        guard response.isSuccess else {
            if response.statusCode == 403 {
                throw SourceFailure.riskControl(platform: platform, detail: "页面返回 403，被反爬策略拦截")
            }
            throw SourceFailure.http(status: response.statusCode, host: response.finalURL.host ?? "-")
        }

        guard let html = String(data: response.data, encoding: .utf8)
                ?? String(data: response.data, encoding: .isoLatin1) else {
            throw SourceFailure.parseFailed("页面编码无法识别")
        }

        let meta = HTMLMetaParser(html: html).parse()
        let title = cleanTitle(meta.title ?? fallbackTitle(from: html))
        let author = meta.author ?? firstMatch(in: html, pattern: "\"nickname\"\\s*:\\s*\"([^\"]{1,40})\"")
        let cover = secureURL(meta.image)
        let videoURL = resolveVideoURL(meta: meta, html: html, pageURL: targetURL)

        guard let videoURL else {
            // 没有媒体地址时才判断是不是登录墙，避免误伤
            if looksLikeLoginWall(html) {
                throw SourceFailure.needsLogin(platform: platform)
            }
            if meta.video?.contains(".m3u8") == true {
                throw SourceFailure.noPlayableStream("页面只暴露 HLS(m3u8) 播放列表，v0.1 不支持 HLS 合并")
            }
            throw SourceFailure.noPlayableStream("页面未返回可下载的视频地址（可能为图文内容、已被删除，或需登录）")
        }

        if videoURL.pathExtension.lowercased() == "m3u8" {
            throw SourceFailure.noPlayableStream("该内容只提供 HLS(m3u8) 播放列表，v0.1 不支持合并为 MP4")
        }

        let duration = meta.duration ?? firstMatch(in: html, pattern: "\"duration\"\\s*:\\s*(\\d{1,6})").flatMap(Double.init)

        let streams = [StreamInfo(
            kind: .muxed,
            url: videoURL,
            mimeType: "video/mp4",
            codecs: nil,
            bitrateKbps: nil,
            contentLength: nil,
            width: nil,
            height: nil,
            qualityId: "source",
            qualityLabel: "原画",
            audioChannels: nil,
            isHDR: false
        )]

        let quality = QualityOption(
            id: "source",
            label: "原画（页面提供，未分级）",
            shortLabel: "原画",
            height: nil,
            isHDR: false,
            availability: .experimental("地址来自公开页面元数据，可能随时失效；未做码率分级")
        )

        let part = MediaPart(
            id: link.contentId ?? "0",
            index: 0,
            title: title,
            durationSeconds: duration,
            coverURL: cover,
            videoStreams: streams,
            audioStreams: [],
            sourceRef: nil
        )

        return ResolvedMedia(
            platform: platform,
            contentId: link.contentId,
            title: title,
            author: author,
            coverURL: cover,
            durationSeconds: duration,
            qualities: [quality],
            parts: [part],
            accessNote: "仅解析公开可访问的页面；未使用官方授权接口，登录墙与反爬可能导致失败。",
            sourceNote: "页面 meta / 内嵌状态（实验性）",
            isExperimental: true
        )
    }

    // MARK: - 视频地址提取

    private func resolveVideoURL(meta: HTMLMeta, html: String, pageURL: URL) -> URL? {
        let candidates: [String?] = [
            meta.video,
            meta.videoSecure,
            meta.twitterStream,
            firstMatch(in: html, pattern: "\"masterUrl\"\\s*:\\s*\"([^\"]+)\""),
            firstMatch(in: html, pattern: "\"backupUrls\"\\s*:\\s*\\[\\s*\"([^\"]+)\""),
            firstMatch(in: html, pattern: "\"(?:playAddr|playUrl|videoUrl)\"\\s*:\\s*\"([^\"]+)\"")
        ]
        for candidate in candidates {
            guard let raw = candidate else { continue }
            let decoded = decodeJSEscaping(raw)
            guard let url = secureURL(decoded), url.host != nil else { continue }
            if url.pathExtension.lowercased() == "m3u8" { continue }
            // 只接受看起来像视频资源的扩展名，避免把图片当视频
            let ext = url.pathExtension.lowercased()
            if ["mp4", "mov", "m4v"].contains(ext) || url.absoluteString.contains("/video/") {
                return url
            }
        }
        return nil
    }

    // MARK: - 文本清洗

    private func cleanTitle(_ raw: String?) -> String {
        guard var title = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return "未命名内容"
        }
        let suffixes = [" - 小红书", " - Instagram", " / X", " | 小红书"]
        for suffix in suffixes where title.hasSuffix(suffix) {
            title = String(title.dropLast(suffix.count))
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fallbackTitle(from html: String) -> String? {
        firstMatch(in: html, pattern: "\"title\"\\s*:\\s*\"([^\"]{1,120})\"")
    }

    private func looksLikeLoginWall(_ html: String) -> Bool {
        let markers = ["登录后查看", "请先登录", "Log in to X", "Sign in to confirm", "登录知乎"]
        return markers.contains { html.contains($0) }
    }

    private func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let capture = Range(match.range(at: 1), in: text) else { return nil }
        return decodeJSEscaping(String(text[capture]))
    }

    private func decodeJSEscaping(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(of: "\\/", with: "/")
        text = text.replacingOccurrences(of: "\\u002F", with: "/")
        text = text.replacingOccurrences(of: "\\u0026", with: "&")
        text = text.replacingOccurrences(of: "\\\"", with: "\"")
        return text
    }
}

// MARK: - meta 解析

struct HTMLMeta {
    var title: String?
    var image: String?
    var video: String?
    var videoSecure: String?
    var twitterStream: String?
    var duration: Double?
    var author: String?
}

/// 极简 meta 解析：不引入第三方 HTML 解析器，只处理 <meta> 标签。
struct HTMLMetaParser {

    let html: String

    init(html: String) {
        self.html = html
    }

    func parse() -> HTMLMeta {
        HTMLMeta(
            title: content(for: ["og:title", "twitter:title"]) ?? titleTag(),
            image: content(for: ["og:image", "twitter:image", "og:image:secure_url"]),
            video: content(for: ["og:video", "og:video:url"]),
            videoSecure: content(for: ["og:video:secure_url"]),
            twitterStream: content(for: ["twitter:player:stream"]),
            duration: content(for: ["og:video:duration", "video:duration"]).flatMap(Double.init),
            author: content(for: ["og:site_name", "author", "twitter:creator"])
        )
    }

    private func content(for keys: [String]) -> String? {
        for key in keys {
            if let value = content(forKey: key) { return value }
        }
        return nil
    }

    private func content(forKey key: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: key)
        let patterns = [
            "<meta[^>]*(?:property|name)\\s*=\\s*[\"']\(escaped)[\"'][^>]*>",
            "<meta[^>]*content\\s*=\\s*[\"'][^\"']*[\"'][^>]*(?:property|name)\\s*=\\s*[\"']\(escaped)[\"'][^>]*>"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            guard let match = regex.firstMatch(in: html, options: [], range: range),
                  let tagRange = Range(match.range, in: html) else { continue }
            if let content = Self.attribute("content", in: String(html[tagRange])) {
                return Self.decodeEntities(content)
            }
        }
        return nil
    }

    private func titleTag() -> String? {
        guard let regex = try? NSRegularExpression(pattern: "<title[^>]*>([^<]*)</title>", options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, options: [], range: range),
              match.numberOfRanges > 1,
              let capture = Range(match.range(at: 1), in: html) else { return nil }
        return Self.decodeEntities(String(html[capture]))
    }

    static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = "\(name)\\s*=\\s*[\"']([^\"']*)[\"']"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(tag.startIndex..<tag.endIndex, in: tag)
        guard let match = regex.firstMatch(in: tag, options: [], range: range),
              match.numberOfRanges > 1,
              let capture = Range(match.range(at: 1), in: tag) else { return nil }
        return String(tag[capture])
    }

    static func decodeEntities(_ text: String) -> String {
        var result = text
        let map = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"]
        for (key, value) in map {
            result = result.replacingOccurrences(of: key, with: value)
        }
        return result
    }
}
