import Foundation

/// 由内嵌 yt-dlp 驱动的通用解析器。
///
/// 定位：**兜底解析层**。平台有自研解析器（B 站、小红书、X）时优先走自研，
/// 因为那些实现更贴合平台语义（例如小红书能拿到原画直链）；自研覆盖不到、
/// 或平台改版失效时，交给 yt-dlp 的 1754 个 extractor 中的对应实现。
///
/// 不变量（与需求一致，改这里时不要破坏）：
/// - 清晰度只来自真实 format，不按平台「应该」有的档位补全；
/// - 只有视频轨、拿不到任何音轨时直接失败，绝不产出无声视频；
/// - m3u8 流标记 `isHLS`，交给 AVFoundation 在线封装，不走 URLSession。
struct YtDlpResolver: MediaResolving {

    let platform: Platform

    /// 下行直链用的兜底 UA。
    ///
    /// 刻意用桌面 Safari：TikTok 等平台对移动端 UA 会走另一套（更严格的）页面逻辑，
    /// 实测直接把视频判成 "Video not available"。yt-dlp 内部默认也是桌面 UA，
    /// 保持一致才能真正复用它的解析结果。
    static let defaultUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia {
        let cookies = CookieHeaderParser.cookies(from: cookieHeader, domain: platform.primaryHost)

        var options: [String: Any] = [
            "timeout": 25,
            "retries": 2,
            "allow_playlist": platform.allowsPlaylist,
            "referer": platform.requiredReferer ?? "https://\(platform.primaryHost)/"
        ]
        if !cookies.isEmpty {
            options["cookies"] = cookies
        }

        let result = try await YtDlpRuntime.probe(url: link.url.absoluteString, options: options)

        let parts = try result.allParts.map { try Self.makePart($0) }
        guard !parts.isEmpty else {
            throw SourceFailure.noPlayableStream("解析到了内容，但没有可下载的媒体流")
        }

        // 清晰度取所有分集的并集，按高度去重——同一合集内各集档位可能不同
        let qualities = Self.mergeQualities(from: parts)
        guard !qualities.isEmpty else {
            throw SourceFailure.audioTrackMissing
        }

        let usingLogin = !cookies.isEmpty
        let accessNote: String
        if usingLogin {
            accessNote = "已使用你保存的\(platform.displayName)登录状态解析"
        } else if platform.requiresLoginForFullQuality {
            accessNote = "未登录：只能看到匿名可见的档位，登录后可能有更高清晰度"
        } else {
            accessNote = "公开内容，未使用登录状态"
        }

        let extractor = result.extractor.map { "（\($0)）" } ?? ""
        return ResolvedMedia(
            platform: platform,
            contentId: result.id ?? link.contentId,
            title: result.title?.isEmpty == false ? result.title! : (parts.first?.title ?? "未命名内容"),
            author: result.uploader,
            coverURL: secureURL(result.thumbnail),
            durationSeconds: result.duration,
            qualities: qualities,
            parts: parts,
            accessNote: accessNote,
            sourceNote: "内嵌 yt-dlp 引擎\(extractor)",
            isExperimental: !usingLogin && platform.requiresLoginForFullQuality
        )
    }

    // MARK: - 单个分集

    private static func makePart(_ part: YtDlpPart) throws -> MediaPart {
        let videos = part.formats.filter { $0.hasVideo && $0.url != nil }
        guard !videos.isEmpty else {
            throw SourceFailure.noPlayableStream("《\(part.title)》没有视频流")
        }

        let audios = part.formats
            .filter { $0.hasAudio && !$0.hasVideo && $0.url != nil }
            .sorted { audioScore($0) > audioScore($1) }
        let bestAudio = audios.first
        // 整个分集里是否存在任何音轨（含封装在视频流里的）
        let hasAnyAudio = bestAudio != nil || videos.contains { $0.hasAudio }

        var streams: [StreamInfo] = []
        var audioStreams: [StreamInfo] = []
        var silent = false

        // 按高度分组，每组取兼容性最好的编码
        let grouped = Dictionary(grouping: videos) { $0.height ?? 0 }
        for (height, group) in grouped.sorted(by: { $0.key > $1.key }) {
            let sorted = group.sorted {
                if $0.codecRank != $1.codecRank { return $0.codecRank < $1.codecRank }
                return ($0.tbr ?? 0) > ($1.tbr ?? 0)
            }
            // 优先取自带音轨的封装流；没有才用分离轨 + 最佳音频
            if let muxed = sorted.first(where: { $0.hasAudio }) {
                streams.append(stream(from: muxed, kind: .muxed, height: height))
            } else if let videoOnly = sorted.first, let audio = bestAudio {
                streams.append(stream(from: videoOnly, kind: .video, height: height))
                if !audioStreams.contains(where: { $0.qualityId == audio.formatId }) {
                    audioStreams.append(stream(from: audio, kind: .audio, height: nil))
                }
            } else if let videoOnly = sorted.first, !hasAnyAudio {
                // 源内容本身无声（GIF 等）：允许导出，但标记出来
                streams.append(stream(from: videoOnly, kind: .video, height: height))
                silent = true
            } else {
                // 有音轨但这一档拿不到——跳过，绝不产出无声视频
                AppLog.debug(AppLog.media, "跳过无声档位 height=\(height) format=\(sorted.first?.formatId ?? "-")")
            }
        }

        guard !streams.isEmpty else {
            throw SourceFailure.audioTrackMissing
        }
        // 只要有任意一档拿到了音轨，就不该整体按静音处理
        if !audioStreams.isEmpty { silent = false }

        return MediaPart(
            id: part.id,
            index: part.index,
            title: part.title,
            durationSeconds: part.duration,
            coverURL: secureURL(part.thumbnail),
            videoStreams: streams,
            audioStreams: audioStreams,
            sourceRef: part.webpageURL,
            allowsSilentOutput: silent
        )
    }

    private static func stream(from format: YtDlpFormat, kind: StreamInfo.Kind, height: Int?) -> StreamInfo {
        StreamInfo(
            kind: kind,
            url: URL(string: format.url ?? "") ?? URL(string: "https://invalid.local")!,
            mimeType: mimeType(ext: format.ext),
            codecs: format.vcodec == "none" ? format.acodec : "\(format.vcodec),\(format.acodec)",
            bitrateKbps: format.bitrateKbps,
            contentLength: format.filesize.map(Int64.init),
            width: format.width,
            height: height ?? format.height,
            qualityId: format.formatId,
            qualityLabel: format.qualityLabel,
            audioChannels: format.hasAudio ? 2 : nil,
            isHDR: (format.dynamicRange ?? "").uppercased().contains("HDR"),
            isHLS: format.isHLS,
            headers: format.httpHeaders
        )
    }

    private static func audioScore(_ format: YtDlpFormat) -> Double {
        // m4a/aac 在 AVFoundation 里最稳，opus/webm 需要转码
        let containerBonus: Double = format.ext == "m4a" ? 60 : format.ext == "mp4" ? 50 : 0
        return (format.abr ?? format.tbr ?? 0) + containerBonus
    }

    private static func mimeType(ext: String) -> String? {
        switch ext.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "m4a": return "audio/mp4"
        case "webm": return "video/webm"
        case "mp3": return "audio/mpeg"
        case "m3u8": return "application/vnd.apple.mpegurl"
        default: return ext.isEmpty ? nil : "application/octet-stream"
        }
    }

    // MARK: - 清晰度合并

    private static func mergeQualities(from parts: [MediaPart]) -> [QualityOption] {
        var seen: [String: QualityOption] = [:]

        for part in parts {
            for stream in part.videoStreams {
                let label = stream.qualityLabel ?? "未知"
                guard seen[label] == nil else { continue }
                seen[label] = QualityOption(
                    id: label,
                    label: label,
                    shortLabel: label,
                    height: numericHeight(label) ?? stream.height,
                    isHDR: stream.isHDR,
                    availability: .available
                )
            }
        }

        return seen.values.sorted { ($0.height ?? 0) > ($1.height ?? 0) }
    }

    /// 从标签反推像素高度，供 `QualityPreference` 的 1080P/720P 选择使用
    private static func numericHeight(_ label: String) -> Int? {
        switch label {
        case "4K": return 2160
        case "2K": return 1440
        default:
            let digits = label.prefix { $0.isNumber }
            return digits.isEmpty ? nil : Int(digits)
        }
    }
}
