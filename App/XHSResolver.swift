import Foundation

/// 小红书适配器。
///
/// 数据来源：`WKWebView` 渲染笔记页后读取 `window.__INITIAL_STATE__.note.noteDetailMap`。
/// 字段结构与桌面端工具一致：`video.media.stream[codec][]` 提供 `masterUrl`，
/// `video.consumer.originVideoKey` 可拼出无水印原画直链。
struct XHSResolver: MediaResolving {

    let platform: Platform = .xiaohongshu
    let client: HTTPClient
    let loader: XHSWebLoader

    /// 原画直链的前缀（与桌面端工具一致）
    private static let originBase = "https://sns-video-bd.xhscdn.com/"

    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia {
        // 短链不预展开：xhslink.com 的跳转目标会带上 xsec_token，
        // 用 URLSession 自己跟跳转容易丢掉这个参数，交给 WebView 跟随浏览器跳转最稳。
        let note = try await loader.loadNote(url: link.url)
        return Self.buildMedia(note: note, link: link, targetURL: link.url)
    }

    // MARK: - 组装

    static func buildMedia(note: [String: Any], link: DetectedLink, targetURL: URL) -> ResolvedMedia {
        let noteId = note.stringValue("noteId") ?? link.contentId
        let type = note.stringValue("type") ?? "normal"
        let desc = note.stringValue("desc") ?? ""
        let rawTitle = (note.stringValue("title") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? firstLine(of: desc) : rawTitle
        let author = note.dictValue("user")?.stringValue("nickname")
        let images = note.arrayValue("imageList")
        let cover = secureURL(images.first?.stringValue("urlDefault"))
            ?? secureURL(images.first?.stringValue("urlPre"))

        let video = note.dictValue("video")
        var streams: [StreamInfo] = []
        var qualityOptions: [QualityOption] = []
        var usedOrigin = false

        if let video {
            // stream 的结构是 { "h264": [档位...], "h265": [...], "av1": [...] }
            var bestByHeight: [Int: StreamInfo] = [:]
            var unranked: [StreamInfo] = []

            if let streamDict = video.dictValue("media")?.dictValue("stream") {
                for (_, value) in streamDict {
                    guard let items = value as? [[String: Any]] else { continue }
                    for item in items {
                        guard let raw = item.stringValue("masterUrl") ?? item.stringValue("master_url"),
                              let url = secureURL(raw) else { continue }
                        let height = item.intValue("height") ?? 0
                        let bitrate = (item.intValue("avgBitrate") ?? item.intValue("videoBitrate") ?? 0) / 1000
                        let stream = StreamInfo(
                            kind: .muxed,
                            url: url,
                            mimeType: "video/mp4",
                            codecs: item.stringValue("videoCodec"),
                            bitrateKbps: bitrate,
                            contentLength: item.intValue("size").map(Int64.init),
                            width: item.intValue("width"),
                            height: height > 0 ? height : nil,
                            qualityId: height > 0 ? "\(height)p" : "b\(bitrate)",
                            qualityLabel: height > 0 ? "\(height)P" : "\(bitrate)kbps",
                            audioChannels: nil,
                            isHDR: false
                        )
                        if height > 0 {
                            // 同一分辨率可能有 h264/h265/av1/h266 多个版本。
                            // iOS 对 h266 无解码能力，优先保留 h264，其次 h265。
                            if let existing = bestByHeight[height] {
                                let existingRank = Self.codecRank(existing.codecs)
                                let newRank = Self.codecRank(stream.codecs)
                                if existingRank < newRank { continue }
                                if existingRank == newRank, (existing.bitrateKbps ?? 0) >= bitrate { continue }
                            }
                            bestByHeight[height] = stream
                        } else {
                            unranked.append(stream)
                        }
                    }
                }
            }

            // 原画直链（无水印）。桌面端工具会先探测可用性，这里直接给出但标注为实验性。
            if let originKey = video.dictValue("consumer")?.stringValue("originVideoKey"),
               !originKey.isEmpty,
               let originURL = secureURL(Self.originBase + originKey) {
                let originStream = StreamInfo(
                    kind: .muxed,
                    url: originURL,
                    mimeType: "video/mp4",
                    codecs: nil,
                    bitrateKbps: nil,
                    contentLength: nil,
                    width: nil,
                    height: nil,
                    qualityId: "origin",
                    qualityLabel: "原画",
                    audioChannels: nil,
                    isHDR: false
                )
                streams.append(originStream)
                qualityOptions.append(QualityOption(
                    id: "origin",
                    label: "原画（无水印直链）",
                    shortLabel: "原画",
                    height: nil,
                    availability: .experimental("平台直链，若失效请改用其它档位")
                ))
                usedOrigin = true
            }

            for stream in bestByHeight.values.sorted(by: { ($0.height ?? 0) > ($1.height ?? 0) }) {
                streams.append(stream)
                qualityOptions.append(QualityOption(
                    id: stream.qualityId ?? "unknown",
                    label: stream.qualityLabel ?? "未知",
                    shortLabel: stream.qualityLabel ?? "未知",
                    height: stream.height,
                    availability: .available
                ))
            }
            for stream in unranked {
                streams.append(stream)
                qualityOptions.append(QualityOption(
                    id: stream.qualityId ?? "unknown",
                    label: stream.qualityLabel ?? "未知",
                    shortLabel: stream.qualityLabel ?? "未知",
                    height: nil,
                    availability: .available
                ))
            }
        }

        // 小红书的时长不一定在 video 层，实测多数放在每个 stream 的 duration（毫秒）里
        var durationMillis: Double?
        if let value = video?.doubleValue("duration"), value > 0 {
            durationMillis = value
        } else if let streamDict = video?.dictValue("media")?.dictValue("stream") {
            for (_, value) in streamDict {
                if let items = value as? [[String: Any]],
                   let first = items.first,
                   let ms = first.doubleValue("duration"), ms > 0 {
                    durationMillis = ms
                    break
                }
            }
        }
        let duration: Double? = durationMillis.map { $0 > 1000 ? $0 / 1000 : $0 }

        let parts: [MediaPart]
        if streams.isEmpty {
            parts = []
        } else {
            parts = [MediaPart(
                id: noteId ?? "0",
                index: 0,
                title: title,
                durationSeconds: duration,
                coverURL: cover,
                videoStreams: streams,
                audioStreams: [],
                sourceRef: noteId
            )]
        }

        let imageCount = images.count
        let accessNote: String
        if type != "video" || streams.isEmpty {
            accessNote = imageCount > 0
                ? "这条笔记是图文内容（\(imageCount) 张图片），没有视频；可用「仅保存封面」保存首图。"
                : "这条笔记没有可下载的媒体。"
        } else {
            accessNote = "通过内置浏览器加载公开笔记页取得数据（未登录），画质取决于笔记原始上传档位。"
                + (usedOrigin ? "「原画」为平台直链，可能随时失效。" : "")
        }

        return ResolvedMedia(
            platform: .xiaohongshu,
            contentId: noteId,
            title: title,
            author: author,
            coverURL: cover,
            durationSeconds: duration,
            qualities: qualityOptions,
            parts: parts,
            accessNote: accessNote,
            sourceNote: "小红书 noteDetailMap（WKWebView 渲染后读取）",
            isExperimental: true
        )
    }

    /// 编码兼容性排序：数字越小越优先（iOS 对 h266 无解码能力）
    static func codecRank(_ codec: String?) -> Int {
        guard let codec = codec?.lowercased() else { return 9 }
        if codec.contains("264") { return 0 }
        if codec.contains("265") || codec.contains("hevc") { return 1 }
        if codec.contains("av1") { return 2 }
        if codec.contains("266") { return 3 }
        return 4
    }

    private static func firstLine(of text: String) -> String {
        let first = text.split(separator: "\n").first.map(String.init) ?? text
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 60 else { return trimmed.isEmpty ? "小红书笔记" : trimmed }
        return String(trimmed.prefix(60)) + "…"
    }
}
