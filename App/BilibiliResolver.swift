import Foundation

/// 哔哩哔哩适配器。
///
/// 数据来源：`x/web-interface/view`（元数据） + `x/player/playurl`（播放地址）。
/// 不使用任何绕过付费/DRM 的手段：清晰度完全由服务端按当前账号返回。
struct BilibiliResolver: MediaResolving {

    let platform: Platform = .bilibili
    let client: HTTPClient

    static let apiHost = "api.bilibili.com"

    func resolve(link: DetectedLink, pageIndex: Int, cookieHeader: String?) async throws -> ResolvedMedia {
        let targetURL = try await resolveTargetURL(link: link)

        guard let bvid = ContentIDExtractor.extract(from: targetURL, platform: .bilibili),
              bvid.hasPrefix("BV") else {
            throw SourceFailure.unsupportedLink("没能从链接里解析出 BV 号，请确认是视频播放页")
        }

        let view = try await fetchView(bvid: bvid, cookieHeader: cookieHeader)
        let data = view

        guard let title = data.stringValue("title"), !title.isEmpty else {
            throw SourceFailure.parseFailed("接口未返回视频标题")
        }
        let author = data.dictValue("owner")?.stringValue("name")
        let cover = secureURL(data.stringValue("pic"))
        let duration = data.doubleValue("duration")
        let pages = data.arrayValue("pages")

        guard let page = pages[safe: pageIndex] ?? pages.first,
              let cid = page.intValue("cid") else {
            throw SourceFailure.parseFailed("接口未返回分 P 信息")
        }
        let pageTitle = page.stringValue("part") ?? title

        let playInfo = try await fetchPlayURL(
            bvid: bvid, cid: cid, cookieHeader: cookieHeader
        )

        var parts: [MediaPart] = []
        for (index, item) in pages.enumerated() {
            let itemCid = item.intValue("cid") ?? 0
            let isCurrent = index == pageIndex || (pages.count == 1 && index == 0)
            parts.append(MediaPart(
                id: "\(itemCid)",
                index: index,
                title: item.stringValue("part") ?? "P\(index + 1)",
                durationSeconds: item.doubleValue("duration"),
                coverURL: cover,
                videoStreams: isCurrent ? playInfo.videoStreams : [],
                audioStreams: isCurrent ? playInfo.audioStreams : [],
                sourceRef: "\(itemCid)"
            ))
        }

        let accessNote: String
        if Self.hasSession(cookieHeader) {
            accessNote = "已使用保存的 B 站会话，平台返回的最高可用清晰度为 \(playInfo.maxQualityLabel)。"
        } else {
            accessNote = "未登录：服务端仅返回 \(playInfo.maxQualityLabel) 及以下；1080P 及以上需要登录账号。"
        }

        return ResolvedMedia(
            platform: .bilibili,
            contentId: bvid,
            title: pages.count > 1 ? "\(title) · \(pageTitle)" : title,
            author: author,
            coverURL: cover,
            durationSeconds: duration,
            qualities: playInfo.qualities,
            parts: parts,
            accessNote: accessNote,
            sourceNote: "Bilibili 公开接口 view + playurl（DASH）",
            isExperimental: false
        )
    }

    // MARK: - 短链展开

    private func resolveTargetURL(link: DetectedLink) async throws -> URL {
        if link.contentId?.hasPrefix("BV") == true { return link.url }
        guard link.isShortLink else {
            // av 号链接：交给 view 接口用 aid 查询暂不支持，明确告知
            if link.contentId?.hasPrefix("av") == true {
                throw SourceFailure.unsupportedLink("暂不支持 av 号，请使用 BV 号或完整播放页链接")
            }
            return link.url
        }
        // b23.tv 只用于展开链接，登录凭据只发给视频 API。
        let expanded = try await client.expandShortLink(link.url, platform: .bilibili)
        AppLog.info(AppLog.media, "短链展开：\(link.url.host ?? "-") -> \(expanded.host ?? "-")")
        return expanded
    }

    private static func hasSession(_ header: String?) -> Bool {
        header?.split(separator: ";").contains { cookie in
            let pair = cookie.split(separator: "=", maxSplits: 1)
            return pair.count == 2 && pair[0].trimmingCharacters(in: .whitespaces) == "SESSDATA"
        } ?? false
    }

    // MARK: - view

    private func fetchView(bvid: String, cookieHeader: String?) async throws -> [String: Any] {
        guard let url = URL(string: "https://\(Self.apiHost)/x/web-interface/view?bvid=\(bvid)") else {
            throw SourceFailure.unsupportedLink("BV 号格式异常")
        }
        let response = try await client.fetch(
            url, platform: .bilibili, allowedHosts: [Self.apiHost], cookieHeader: cookieHeader,
            allowRedirects: false
        )
        guard response.isSuccess else {
            throw SourceFailure.http(status: response.statusCode, host: "api.bilibili.com")
        }
        let json = try client.decodeJSON(response.data)
        let code = json.intValue("code") ?? -1
        if code != 0 {
            throw Self.mapAPIError(code: code, message: json.stringValue("message") ?? "未知错误")
        }
        guard let data = json.dictValue("data") else {
            throw SourceFailure.parseFailed("接口返回缺少 data 字段")
        }
        return data
    }

    // MARK: - playurl

    private struct PlayInfo {
        let videoStreams: [StreamInfo]
        let audioStreams: [StreamInfo]
        let qualities: [QualityOption]
        let maxQualityLabel: String
    }

    private func fetchPlayURL(bvid: String, cid: Int, cookieHeader: String?) async throws -> PlayInfo {
        // fnval=4048 请求 dash + HDR + 4K + 杜比 + 8K + AV1
        let raw = "https://\(Self.apiHost)/x/player/playurl?bvid=\(bvid)&cid=\(cid)&qn=127&fnval=4048&fourk=1"
        guard let url = URL(string: raw) else {
            throw SourceFailure.unsupportedLink("播放地址请求构造失败")
        }
        let response = try await client.fetch(
            url, platform: .bilibili, allowedHosts: [Self.apiHost], cookieHeader: cookieHeader,
            allowRedirects: false
        )
        guard response.isSuccess else {
            throw SourceFailure.http(status: response.statusCode, host: "api.bilibili.com")
        }
        let json = try client.decodeJSON(response.data)
        let code = json.intValue("code") ?? -1
        if code != 0 {
            throw Self.mapAPIError(code: code, message: json.stringValue("message") ?? "未知错误")
        }
        guard let data = json.dictValue("data") else {
            throw SourceFailure.parseFailed("playurl 返回缺少 data 字段")
        }

        let isLoggedIn = Self.hasSession(cookieHeader)

        // accept_quality 只说明「视频有这些档」，不代表当前账号能拿到流。
        // 真机实测：未登录时它返回 [120,116,80,64,32,16]，而 dash 只有 [32,16]。
        let declared = Set((data["accept_quality"] as? [Any] ?? []).compactMap { value -> Int? in
            if let intValue = value as? Int { return intValue }
            if let number = value as? NSNumber { return number.intValue }
            return nil
        })

        var videoStreams: [StreamInfo] = []
        var audioStreams: [StreamInfo] = []
        var usedMuxedFallback = false

        if let dash = data.dictValue("dash") {
            for item in dash.arrayValue("video") {
                guard let id = item.intValue("id"),
                      let rawURL = item.stringValue("baseUrl") ?? item.stringValue("base_url"),
                      let streamURL = secureURL(rawURL) else { continue }
                let meta = BilibiliQuality.table[id]
                videoStreams.append(StreamInfo(
                    kind: .video,
                    url: streamURL,
                    mimeType: item.stringValue("mimeType") ?? item.stringValue("mime_type"),
                    codecs: item.stringValue("codecs"),
                    bitrateKbps: (item.intValue("bandwidth") ?? 0) / 1000,
                    contentLength: nil,
                    width: item.intValue("width"),
                    height: item.intValue("height") ?? meta?.height,
                    qualityId: "\(id)",
                    qualityLabel: meta?.short ?? "\(id)",
                    audioChannels: nil,
                    isHDR: id == 125 || id == 126
                ))
            }

            for item in dash.arrayValue("audio") {
                guard let id = item.intValue("id"),
                      let rawURL = item.stringValue("baseUrl") ?? item.stringValue("base_url"),
                      let streamURL = secureURL(rawURL) else { continue }
                audioStreams.append(StreamInfo(
                    kind: .audio,
                    url: streamURL,
                    mimeType: item.stringValue("mimeType") ?? item.stringValue("mime_type"),
                    codecs: item.stringValue("codecs"),
                    bitrateKbps: (item.intValue("bandwidth") ?? 0) / 1000,
                    contentLength: nil,
                    width: nil,
                    height: nil,
                    qualityId: "\(id)",
                    qualityLabel: BilibiliQuality.audioLabel(id: id),
                    audioChannels: item.intValue("channels"),
                    isHDR: false
                ))
            }
        }

        // 非 DASH（老视频 / 低清）：durl 是已封装的单文件
        if videoStreams.isEmpty,
           let durl = data["durl"] as? [[String: Any]],
           let first = durl.first,
           let rawURL = first.stringValue("url"),
           let streamURL = secureURL(rawURL) {
            usedMuxedFallback = true
            videoStreams.append(StreamInfo(
                kind: .muxed,
                url: streamURL,
                mimeType: "video/mp4",
                codecs: nil,
                bitrateKbps: nil,
                contentLength: first.doubleValue("size").map { Int64($0) },
                width: nil,
                height: nil,
                qualityId: "durl",
                qualityLabel: "原画（未分级）",
                audioChannels: nil,
                isHDR: false
            ))
        }

        guard !videoStreams.isEmpty else {
            throw SourceFailure.noPlayableStream("playurl 未返回可用的视频流，可能需要登录或该视频受限")
        }

        // 清晰度从高到低；同清晰度把 H.264 排在前面，本地合并最稳
        videoStreams.sort { lhs, rhs in
            let left = Int(lhs.qualityId ?? "") ?? 0
            let right = Int(rhs.qualityId ?? "") ?? 0
            if left != right { return left > right }
            return BilibiliQuality.prefersCodec(lhs.codecs) < BilibiliQuality.prefersCodec(rhs.codecs)
        }

        // DASH 必须有音频，否则宁可失败也不产出无声视频
        let expectsSeparateAudio = videoStreams.contains { $0.kind == .video }
        if expectsSeparateAudio, audioStreams.isEmpty {
            throw SourceFailure.noPlayableStream("服务端返回了 DASH 视频流但没有音频流，已中止以免生成无声视频")
        }
        if let bestAudio = audioStreams.max(by: { ($0.bitrateKbps ?? 0) < ($1.bitrateKbps ?? 0) }) {
            audioStreams = [bestAudio]
        }

        let qualities: [QualityOption]
        if usedMuxedFallback {
            qualities = [QualityOption(
                id: "durl",
                label: "原画（未分级）",
                shortLabel: "原画",
                height: nil,
                isHDR: false,
                availability: .available
            )]
        } else {
            let playable = Set(videoStreams.compactMap { $0.qualityId.flatMap(Int.init) })
            qualities = BilibiliQuality.map(declared: declared, playable: playable, isLoggedIn: isLoggedIn)
        }

        let maxLabel = qualities.filter(\.isSelectable)
            .max { ($0.height ?? 0) < ($1.height ?? 0) }?.shortLabel ?? "未知"

        return PlayInfo(
            videoStreams: videoStreams,
            audioStreams: audioStreams,
            qualities: qualities,
            maxQualityLabel: maxLabel
        )
    }

    // MARK: - 错误映射

    private static func mapAPIError(code: Int, message: String) -> SourceFailure {
        switch code {
        case -400, -404:
            return .parseFailed("视频不存在或已删除（\(code)）")
        case -403:
            return .permissionDenied(platform: .bilibili, detail: "接口返回 \(code)：\(message)")
        case -352:
            return .riskControl(platform: .bilibili, detail: "接口返回 -352，需要先在官方客户端完成验证")
        case -10403:
            return .regionRestricted(platform: .bilibili)
        case -104003:
            return .needsLogin(platform: .bilibili)
        default:
            return .parseFailed("接口返回 \(code)：\(message)")
        }
    }
}
