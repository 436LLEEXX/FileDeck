import Foundation

/// X（Twitter）适配器。
///
/// 数据来源：`cdn.syndication.twimg.com/tweet-result`——X 官方嵌入组件使用的接口，
/// 返回公开推文的结构化 JSON（含 `mediaDetails[].video_info.variants`）。
/// 相比解析 SPA 的 HTML：
/// - 不需要执行 JavaScript，也不依赖 og 标签；
/// - 能拿到全部 MP4 变体与分辨率，不必在 m3u8 上卡住；
/// - 不要求登录，也不碰私有 GraphQL。
///
/// 已知限制：受保护推文、已删除推文会返回空对象或 404；接口本身不是公开文档 API，可能变更。
struct XResolver: MediaResolving {

    let platform: Platform = .x
    let client: HTTPClient

    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia {
        var targetURL = link.url
        if link.isShortLink {
            targetURL = try await client.expandShortLink(targetURL, platform: .x, cookieHeader: cookieHeader)
            AppLog.info(AppLog.media, "t.co 展开：\(link.url.host ?? "-") -> \(targetURL.host ?? "-")")
        }

        guard let tweetID = ContentIDExtractor.extract(from: targetURL, platform: .x) else {
            throw SourceFailure.unsupportedLink("没能从链接里解析出推文 ID，请确认是 /status/<id> 形式的链接")
        }

        let payload = try await fetchTweet(id: tweetID)
        return try buildMedia(tweetID: tweetID, payload: payload)
    }

    // MARK: - 官方嵌入接口

    private func fetchTweet(id: String) async throws -> [String: Any] {
        let token = XSyndication.token(for: id)
        guard !token.isEmpty,
              let url = URL(string: "https://cdn.syndication.twimg.com/tweet-result?id=\(id)&token=\(token)&lang=zh")
        else {
            throw SourceFailure.unsupportedLink("推文 ID 格式异常")
        }

        let response = try await client.fetch(
            url,
            platform: .x,
            allowedHosts: Platform.x.apiHosts + Platform.x.trustedMediaHosts,
            extraHeaders: ["Accept": "application/json"],
            maxBytes: 3 * 1024 * 1024
        )

        guard response.isSuccess else {
            switch response.statusCode {
            case 404:
                throw SourceFailure.parseFailed("推文不存在或已删除")
            case 403, 429:
                throw SourceFailure.riskControl(platform: .x, detail: "嵌入接口返回 \(response.statusCode)")
            default:
                throw SourceFailure.http(status: response.statusCode, host: "cdn.syndication.twimg.com")
            }
        }

        // 不带 token 时接口同样返回 200，但 mediaDetails 为空，所以这里要判空
        guard let object = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any],
              !object.isEmpty else {
            throw SourceFailure.parseFailed("嵌入接口返回空数据，推文可能受保护、需要登录，或接口已变更")
        }

        // X 对「未登录访客看不到的推文」统一返回墓碑对象，而不是 404。
        // 实测：已删除 / 受保护 / 作者被标记为敏感媒体的推文，共用这一个返回值，
        // 所以这里不能断言「已删除」，只能说清「匿名视角看不到」，并交给后续路径继续试。
        if let typename = object.stringValue("__typename"), typename == "TweetTombstone" {
            throw SourceFailure.permissionDenied(
                platform: .x,
                detail: "X 没有向未登录访客返回这条推文的媒体地址（常见于敏感内容标记、受保护账号或已删除）"
            )
        }
        return object
    }

    // MARK: - 组装结果

    private func buildMedia(tweetID: String, payload: [String: Any]) throws -> ResolvedMedia {
        let text = payload.stringValue("text") ?? ""
        let user = payload.dictValue("user")
        let author = user?.stringValue("name") ?? user?.stringValue("screen_name")
        let title = XSyndication.title(from: text, tweetID: tweetID)

        var videos: [[String: Any]] = []
        var photos: [URL] = []

        for item in payload.arrayValue("mediaDetails") {
            switch item.stringValue("type") ?? "" {
            case "video", "animated_gif":
                videos.append(item)
            case "photo":
                if let url = secureURL(item.stringValue("media_url_https")) {
                    photos.append(url)
                }
            default:
                break
            }
        }

        let isMultiVideo = videos.count > 1
        var parts: [MediaPart] = []

        for (index, video) in videos.enumerated() {
            let info = video.dictValue("video_info")
            let variants = info?.arrayValue("variants") ?? []
            // X 的 GIF 不是真的 .gif，而是**无声 MP4**（animated_gif）。
            // 不标记这一条，合并完的音轨复查会把它判成「漏了音轨」而整个下载失败。
            let isAnimatedGIF = (video.stringValue("type") ?? "") == "animated_gif"
            var streams: [StreamInfo] = []

            for variant in variants {
                guard variant.stringValue("content_type") == "video/mp4",
                      let raw = variant.stringValue("url"),
                      let streamURL = secureURL(raw) else { continue }

                let resolution = XSyndication.resolution(from: streamURL)
                let bitrate = variant.intValue("bitrate") ?? 0

                let qualityID: String
                let qualityLabel: String
                if isAnimatedGIF {
                    // 通常只有一个版本；给固定 id 以便精确命中，标签写明无音轨
                    qualityID = "best"
                    qualityLabel = "GIF 原画（无声）"
                } else if isMultiVideo {
                    // 多视频推文各分集分辨率不同，不给用户制造「选了 720P 但某集没有」的困惑
                    qualityID = "best"
                    qualityLabel = "最高可用"
                } else if let height = resolution?.height {
                    qualityID = "\(height)p"
                    qualityLabel = "\(height)P"
                } else {
                    qualityID = "b\(bitrate)"
                    qualityLabel = "\(bitrate / 1000)kbps"
                }

                streams.append(StreamInfo(
                    kind: .muxed,
                    url: streamURL,
                    mimeType: "video/mp4",
                    codecs: nil,
                    bitrateKbps: bitrate / 1000,
                    contentLength: nil,
                    width: resolution?.width,
                    height: resolution?.height,
                    qualityId: qualityID,
                    qualityLabel: qualityLabel,
                    audioChannels: nil,
                    isHDR: false
                ))
            }

            guard !streams.isEmpty else { continue }
            streams.sort { ($0.bitrateKbps ?? 0) > ($1.bitrateKbps ?? 0) }

            let durationMillis = info?.doubleValue("duration_millis") ?? 0
            parts.append(MediaPart(
                id: "\(index)",
                index: index,
                title: isMultiVideo ? "视频 \(index + 1)" : title,
                durationSeconds: durationMillis > 0 ? durationMillis / 1000 : nil,
                coverURL: secureURL(video.stringValue("media_url_https")) ?? photos.first,
                videoStreams: streams,
                audioStreams: [],
                sourceRef: nil,
                // GIF 天生无声：允许静音导出，但不能和「有音轨却漏了」混为一谈
                allowsSilentOutput: isAnimatedGIF
            ))
        }

        // 明确区分「没有视频」和「有视频但只提供 HLS」——GIF 常见这种情况
        if parts.isEmpty, !videos.isEmpty {
            throw SourceFailure.noPlayableStream(
                "这条推文含视频/GIF，但只提供 HLS 播放列表（m3u8），当前版本不支持合并为 MP4"
            )
        }

        let qualities = makeQualities(parts: parts)
        let accessNote: String
        if parts.isEmpty {
            accessNote = photos.isEmpty
                ? "这条推文没有可下载的媒体（纯文字）。"
                : "这条推文没有视频，包含 \(photos.count) 张图片；可用「仅保存封面」保存首图。"
        } else if parts.allSatisfy({ $0.allowsSilentOutput }) {
            accessNote = "这条是 GIF：X 用无声 MP4 承载动画图，所以导出文件是 .mp4 且没有音轨 —— 这是源本身的特性，不是漏拿。"
        } else if isMultiVideo {
            accessNote = "公开推文，含 \(parts.count) 个视频。多视频推文的各分集分辨率不同，统一按「最高可用」下载。"
        } else {
            accessNote = "公开推文，来自 X 官方嵌入接口，无需登录。"
        }

        return ResolvedMedia(
            platform: .x,
            contentId: tweetID,
            title: title,
            author: author,
            coverURL: parts.first?.coverURL ?? photos.first,
            durationSeconds: parts.first?.durationSeconds,
            qualities: qualities,
            parts: parts,
            accessNote: accessNote,
            sourceNote: "X syndication tweet-result（官方嵌入数据）",
            isExperimental: true
        )
    }

    private func makeQualities(parts: [MediaPart]) -> [QualityOption] {
        guard !parts.isEmpty else { return [] }

        // GIF（X 用无声 MP4 承载动画图）只有一个版本，档位就给一档，
        // 标签如实写明「无声」，别让用户以为是我们漏了音轨。
        if parts.count == 1, parts[0].allowsSilentOutput {
            return [QualityOption(
                id: "best",
                label: "GIF 原画（源无音轨，导出为无声 MP4）",
                shortLabel: "GIF",
                height: nil,
                availability: .available
            )]
        }

        if parts.count == 1 {
            let heights = Set(parts[0].videoStreams.compactMap(\.height))
            if heights.isEmpty {
                return [QualityOption(
                    id: "best", label: "原画（码率最高）", shortLabel: "原画",
                    height: nil, availability: .available
                )]
            }
            return heights.sorted(by: >).map { height in
                QualityOption(
                    id: "\(height)p",
                    label: "\(height)P",
                    shortLabel: "\(height)P",
                    height: height,
                    availability: .available
                )
            }
        }

        return [QualityOption(
            id: "best", label: "最高可用（各分集自动取最高）", shortLabel: "最高",
            height: nil, availability: .available
        )]
    }
}
