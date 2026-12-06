import Foundation

/// X 的第三方解析兜底。
///
/// 为什么需要它：X 对**未登录访客**只返回公开嵌入数据（`tweet-result`）。遇到作者被标记为
/// 敏感媒体、或内容需要年龄确认时，该接口直接返回 `TweetTombstone`，页面里也没有
/// `og:video`。yt-dlp 的 twitter extractor 走的是访客 token 的 GraphQL，**不接受 Cookie**，
/// 所以「登录后再试」这条路在 X 上根本不成立。
///
/// 这个解析器只做一件事：把推文 ID 交给公开的嵌入镜像服务，读回它已经拿到的 mp4 变体。
///
/// 边界（不要破坏）：
/// - 只在自研接口与官方接口都失败后调用，正常推文不会经过第三方；
/// - **不携带任何 Cookie**，`mirrorHosts` 与 `apiHosts` 分开就是为了这一点；
/// - 用户可在「设置 → 隐私」里整体关闭。
struct XMirrorResolver: MediaResolving {

    let platform: Platform = .x
    let client: HTTPClient

    private static let endpointTemplate = "https://api.fxtwitter.com/i/status/%@"

    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia {
        guard let id = Self.tweetID(from: link) else {
            throw SourceFailure.unsupportedLink("没有解析到推文 ID")
        }
        guard let url = URL(string: String(format: Self.endpointTemplate, id)) else {
            throw SourceFailure.unsupportedLink("推文 ID 无法组成地址")
        }

        let response = try await client.fetch(
            url,
            platform: nil,                       // 不注入 Referer / Cookie
            allowedHosts: platform.mirrorHosts,
            cookieHeader: nil,
            extraHeaders: ["Accept": "application/json"],
            maxBytes: 4 * 1024 * 1024
        )
        guard response.isSuccess else {
            throw SourceFailure.http(status: response.statusCode, host: url.host ?? "mirror")
        }

        let payload: FXResponse
        do {
            payload = try JSONDecoder.fx.decode(FXResponse.self, from: response.data)
        } catch {
            throw SourceFailure.parseFailed("第三方解析源返回了无法识别的内容")
        }
        guard payload.code == 200, let tweet = payload.tweet else {
            throw SourceFailure.parseFailed(payload.message ?? "第三方解析源未返回推文")
        }

        let videos = tweet.media?.videos ?? []
        let photos = tweet.media?.photos ?? []
        guard !videos.isEmpty || !photos.isEmpty else {
            throw SourceFailure.noPlayableStream("这条推文没有视频或图片")
        }

        var parts: [MediaPart] = []
        for (index, video) in videos.enumerated() {
            let streams = Self.streams(from: video)
            guard !streams.isEmpty else { continue }
            parts.append(MediaPart(
                id: video.id ?? "\(tweet.id ?? id)-\(index)",
                index: parts.count,
                title: Self.title(from: tweet, index: index, total: videos.count),
                durationSeconds: video.duration,
                coverURL: secureURL(video.thumbnailUrl),
                videoStreams: streams,
                audioStreams: [],
                sourceRef: tweet.url
            ))
        }

        guard !parts.isEmpty else {
            throw SourceFailure.noPlayableStream("第三方解析源只拿到了图片，没有可下载的视频流")
        }

        let first = videos.first
        return ResolvedMedia(
            platform: .x,
            contentId: tweet.id ?? id,
            title: Self.title(from: tweet, index: 0, total: videos.count),
            author: tweet.author?.name ?? tweet.author?.screenName,
            coverURL: secureURL(first?.thumbnailUrl ?? photos.first?.url),
            durationSeconds: first?.duration,
            qualities: Self.qualities(from: parts),
            parts: parts,
            accessNote: "通过第三方嵌入服务读取公开媒体地址（未携带你的任何 Cookie）",
            sourceNote: "第三方嵌入镜像",
            isExperimental: true
        )
    }

    // MARK: - 映射

    private static func tweetID(from link: DetectedLink) -> String? {
        if let id = link.contentId, !id.isEmpty { return id }
        // /status/123 或 /status/123/video/1
        let parts = link.url.pathComponents
        if let index = parts.firstIndex(of: "status"), let value = parts[safe: index + 1],
           value.allSatisfy(\.isNumber) {
            return value
        }
        return nil
    }

    private static func streams(from video: FXVideo) -> [StreamInfo] {
        let variants = video.variants ?? []
        let mp4 = variants
            .filter { ($0.contentType ?? "").contains("mp4") && $0.url != nil }
            .sorted { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) }

        if let best = mp4.first, let raw = best.url, let url = secureURL(raw) {
            return [StreamInfo(
                kind: .muxed,
                url: url,
                mimeType: "video/mp4",
                codecs: "avc1",
                bitrateKbps: best.bitrate.map { $0 / 1000 },
                contentLength: nil,
                width: video.width,
                height: video.height,
                qualityId: label(for: video),
                qualityLabel: label(for: video)
            )]
        }

        // 兜底：只有 HLS 时交给 AVFoundation 在线封装
        if let hls = variants.first(where: { ($0.contentType ?? "").contains("mpegURL") }),
           let raw = hls.url, let url = secureURL(raw) {
            return [StreamInfo(
                kind: .muxed,
                url: url,
                mimeType: "application/vnd.apple.mpegurl",
                codecs: nil,
                bitrateKbps: nil,
                contentLength: nil,
                width: video.width,
                height: video.height,
                qualityId: label(for: video),
                qualityLabel: label(for: video),
                isHLS: true
            )]
        }
        return []
    }

    /// X 一条视频通常只有一个分辨率、多档码率。UI 上按分辨率呈现，内部取最高码率。
    private static func label(for video: FXVideo) -> String {
        guard let h = video.height, h > 0 else { return "原始画质" }
        let shortSide = min(video.width ?? h, h)
        let buckets = [2160, 1440, 1080, 720, 540, 480, 360]
        let snapped = buckets.first { abs($0 - shortSide) <= 40 }
        if let snapped {
            return snapped >= 2160 ? "4K" : snapped >= 1440 ? "2K" : "\(snapped)P"
        }
        return "\(shortSide)P"
    }

    private static func qualities(from parts: [MediaPart]) -> [QualityOption] {
        var seen: [String: QualityOption] = [:]
        for part in parts {
            for stream in part.videoStreams {
                let text = stream.qualityLabel ?? "原始画质"
                guard seen[text] == nil else { continue }
                let height = Int(text.prefix { $0.isNumber })
                seen[text] = QualityOption(
                    id: text,
                    label: text,
                    shortLabel: text,
                    height: height,
                    availability: .available
                )
            }
        }
        return seen.values.sorted { ($0.height ?? 0) > ($1.height ?? 0) }
    }

    private static func title(from tweet: FXTweet, index: Int, total: Int) -> String {
        let raw = (tweet.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = raw.split(separator: "\n").first.map(String.init) ?? ""
        let cleaned = firstLine
            .replacingOccurrences(of: "https://t.co/", with: "")
            .trimmingCharacters(in: .whitespaces)
        let base = cleaned.isEmpty ? "X 视频" : String(cleaned.prefix(80))
        return total > 1 ? "\(base)（\(index + 1)/\(total)）" : base
    }
}

// MARK: - 响应模型

private struct FXResponse: Decodable {
    let code: Int
    let message: String?
    let tweet: FXTweet?
}

private struct FXTweet: Decodable {
    let id: String?
    let url: String?
    let text: String?
    let author: FXAuthor?
    let media: FXMedia?
}

private struct FXAuthor: Decodable {
    let name: String?
    let screenName: String?
}

private struct FXMedia: Decodable {
    let videos: [FXVideo]?
    let photos: [FXPhoto]?
}

private struct FXVideo: Decodable {
    let id: String?
    let url: String?
    let thumbnailUrl: String?
    let width: Int?
    let height: Int?
    let duration: Double?
    let variants: [FXVariant]?
}

private struct FXPhoto: Decodable {
    let url: String?
}

private struct FXVariant: Decodable {
    let contentType: String?
    let bitrate: Int?
    let url: String?
}

private extension JSONDecoder {
    /// 这套接口用 snake_case，统一转换避免逐字段写 CodingKeys
    static var fx: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
