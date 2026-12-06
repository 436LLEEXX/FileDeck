import Foundation

/// yt-dlp 侧返回的格式条目（字段与 `bilisave/extract.py` 的 `_pick_format` 一一对应）。
struct YtDlpFormat: Decodable {
    let formatId: String
    let ext: String
    let protocolName: String?
    let vcodec: String
    let acodec: String
    let hasVideo: Bool
    let hasAudio: Bool
    let width: Int?
    let height: Int?
    let fps: Double?
    let tbr: Double?
    let abr: Double?
    let filesize: Int?
    let formatNote: String?
    let dynamicRange: String?
    let url: String?
    let httpHeaders: [String: String]?

    enum CodingKeys: String, CodingKey {
        case formatId = "format_id"
        case ext
        case protocolName = "protocol"
        case vcodec, acodec
        case hasVideo = "has_video"
        case hasAudio = "has_audio"
        case width, height, fps, tbr, abr, filesize
        case formatNote = "format_note"
        case dynamicRange = "dynamic_range"
        case url
        case httpHeaders = "http_headers"
    }

    /// m3u8 播放列表：URLSession 直接下只会拿到清单文本，必须走 AVFoundation
    var isHLS: Bool {
        let proto = (protocolName ?? "").lowercased()
        return proto.contains("m3u8") || proto.contains("hls")
    }

    /// 编码器偏好：iOS 上 H.264 兼容性最好，AV1/HEVC 在某些机型上无法硬解
    var codecRank: Int {
        let codec = vcodec.lowercased()
        if codec.hasPrefix("avc1") || codec.hasPrefix("h264") { return 0 }
        if codec.hasPrefix("hev1") || codec.hasPrefix("hvc1") { return 1 }
        if codec.hasPrefix("vp9") || codec.hasPrefix("vp09") { return 2 }
        if codec.hasPrefix("av01") { return 3 }
        return 4
    }

    /// 给人看的清晰度标签。严格按真实流给，不补档。
    ///
    /// 关键点：竖屏视频（1080×1920）必须按**短边**判档，否则 1920 会被算成 2K，
    /// 属于虚报。短边落在标准档 ±40 像素内就吸附到标准档，避免出现 576P 这种怪值。
    var qualityLabel: String {
        guard let h = height, h > 0 else {
            if let note = formatNote, !note.isEmpty { return note }
            return ext.isEmpty ? formatId : ext.uppercased()
        }
        let shortSide = min(width ?? h, h)
        let buckets = [2160, 1440, 1080, 720, 540, 480, 360, 240]
        let snapped = buckets.first { abs($0 - shortSide) <= 40 }

        let base: String
        switch snapped ?? shortSide {
        case 2160...: base = "4K"
        case 1440..<2160: base = "2K"
        default: base = "\(snapped ?? shortSide)P"
        }
        let highFPS = (fps ?? 0) > 30
        return highFPS ? base + "\(Int((fps ?? 60).rounded()))" : base
    }

    /// 估算码率（kbps），用于同等清晰度下的取舍与 UI 展示
    var bitrateKbps: Int? {
        if let tbr, tbr > 0 { return Int(tbr.rounded()) }
        if let abr, abr > 0 { return Int(abr.rounded()) }
        return nil
    }
}

/// 一条分集：单视频、B 站多 P 的一集、IG 轮播的一张。
struct YtDlpPart: Decodable {
    let index: Int
    let id: String
    let title: String
    let duration: Double?
    let thumbnail: String?
    let webpageURL: String?
    let formats: [YtDlpFormat]

    enum CodingKeys: String, CodingKey {
        case index, id, title, duration, thumbnail, formats
        case webpageURL = "webpage_url"
    }
}

struct YtDlpError: Decodable {
    let kind: String
    let message: String
    let log: [String]?
}

/// `bilisave.extract.probe()` 的返回体。
struct YtDlpResult: Decodable {
    let ok: Bool
    let error: YtDlpError?
    let platformGuess: String?
    let extractor: String?
    let id: String?
    let title: String?
    let uploader: String?
    let uploaderId: String?
    let description: String?
    let duration: Double?
    let thumbnail: String?
    let webpageURL: String?
    let isLive: Bool?
    let isPlaylist: Bool?
    let partCount: Int?
    let parts: [YtDlpPart]?

    enum CodingKeys: String, CodingKey {
        case ok, error, extractor, id, title, uploader, description
        case duration, thumbnail, parts
        case platformGuess = "platform_guess"
        case uploaderId = "uploader_id"
        case webpageURL = "webpage_url"
        case isLive = "is_live"
        case isPlaylist = "is_playlist"
        case partCount = "part_count"
    }

    var allParts: [YtDlpPart] { parts ?? [] }

    /// 把一段 JSON 文本解成模型。失败时把 `DecodingError` 一并带出来，方便定位是哪个字段。
    static func decode(_ raw: String) -> (result: YtDlpResult?, error: String?) {
        guard let data = raw.data(using: .utf8) else { return (nil, "非 UTF-8 文本") }
        do {
            return (try JSONDecoder().decode(YtDlpResult.self, from: data), nil)
        } catch let error as DecodingError {
            return (nil, Self.describe(error))
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .typeMismatch(let type, let context):
            return "类型不匹配 \(type) @ \(Self.path(context.codingPath))：\(context.debugDescription)"
        case .valueNotFound(let type, let context):
            return "缺值 \(type) @ \(Self.path(context.codingPath))"
        case .keyNotFound(let key, let context):
            return "缺字段 \(key.stringValue) @ \(Self.path(context.codingPath))"
        case .dataCorrupted(let context):
            return "数据损坏 @ \(Self.path(context.codingPath))：\(context.debugDescription)"
        @unknown default:
            return "未知解码错误"
        }
    }

    private static func path(_ codingPath: [CodingKey]) -> String {
        let parts = codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }
        return parts.isEmpty ? "<root>" : parts.joined(separator: ".")
    }
}

// MARK: - 异步桥接

/// 把同步的 CPython 调用包成 async，并且放到后台线程执行。
///
/// `PythonBridge.call` 内部持锁且会阻塞（网络请求在 Python 里跑），
/// 直接在 MainActor 上调会卡住整个界面。
enum YtDlpRuntime {

    /// 起一个协程让 Python 在后台线程解析；返回解码后的结果。
    static func probe(url: String, options: [String: Any]) async throws -> YtDlpResult {
        let optionsJSON: String = {
            guard !options.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: options),
                  let text = String(data: data, encoding: .utf8) else { return "{}" }
            return text
        }()

        let raw = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let value = PythonBridge.call(module: "bilisave.extract",
                                              function: "probe",
                                              args: [url, optionsJSON])
                continuation.resume(returning: value)
            }
        }

        guard let raw else {
            throw SourceFailure.parseFailed("内嵌解析引擎无响应（Python 侧异常，详见日志）")
        }

        let (decoded, failure) = YtDlpResult.decode(raw)
        guard let result = decoded else {
            throw SourceFailure.parseFailed("解析结果无法识别：\(failure ?? "未知")")
        }

        guard result.ok else {
            let kind = result.error?.kind ?? "extractor_failed"
            let message = result.error?.message ?? "未知原因"
            if let log = result.error?.log, !log.isEmpty {
                AppLog.debug(AppLog.media, "yt-dlp 日志：\(log.joined(separator: " / "))")
            }
            throw Self.failure(kind: kind, message: message)
        }
        return result
    }

    /// 把 Python 侧的 `error.kind` 翻成带可执行建议的 `SourceFailure`
    static func failure(kind: String, message: String) -> SourceFailure {
        switch kind {
        case "login_required":
            return .needsLogin(platform: .instagram)
        case "geo_blocked":
            return .regionRestricted(platform: .instagram)
        case "not_visible":
            return .noPlayableStream("这条内容对外不可见：可能已删除、账号受保护，或需要登录才能查看")
        case "unsupported":
            return .unsupportedLink(message)
        case "network":
            return .network(message)
        case "no_playable_stream":
            return .noPlayableStream(message)
        default:
            return .parseFailed(message)
        }
    }
}

// MARK: - Cookie 转换

enum CookieHeaderParser {

    /// 把 `k=v; k2=v2` 拆成 yt-dlp 需要的 cookie 列表。
    ///
    /// 只在目标平台自己的域上生效，不会把 A 站的 Cookie 带到 B 站。
    static func cookies(from header: String?, domain: String) -> [[String: Any]] {
        guard let header, !header.isEmpty else { return [] }
        return header.split(separator: ";").compactMap { item -> [String: Any]? in
            let trimmed = item.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { return nil }
            let name = String(trimmed[trimmed.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return [
                "name": name,
                "value": value,
                "domain": domain.hasPrefix(".") ? domain : "." + domain,
                "path": "/",
                "secure": true
            ]
        }
    }
}

// MARK: - 诊断摘要

/// 调试与真机验证用的摘要输出。
enum YtDlpProbe {

    static func summarize(_ raw: String) -> String {
        let (decoded, failure) = YtDlpResult.decode(raw)
        guard let result = decoded else {
            return "JSON 解析失败（\(raw.count) 字节）：\(failure ?? "未知")"
        }
        guard result.ok else {
            let err = result.error
            return "失败[\(err?.kind ?? "unknown")] \(err?.message ?? "无消息")"
        }

        var parts: [String] = []
        parts.append("平台=\(result.platformGuess ?? "?")")
        parts.append("解析器=\(result.extractor ?? "?")")
        parts.append("标题=\(result.title ?? "无")")
        if let uploader = result.uploader { parts.append("作者=\(uploader)") }
        if let duration = result.duration { parts.append("时长=\(Int(duration))s") }
        if result.isPlaylist == true { parts.append("分集=\(result.partCount ?? 0)") }

        let allFormats = result.allParts.flatMap(\.formats)
        let videos = allFormats.filter(\.hasVideo)
        if videos.isEmpty {
            parts.append("视频流=无")
        } else {
            let heights = Set(videos.compactMap(\.height)).sorted(by: >)
            parts.append("视频流=\(videos.count) 个，最高 \(heights.first.map { "\($0)P" } ?? "未知")")
            parts.append("档位=\(heights.map { "\($0)P" }.joined(separator: "/"))")
            let codecs = Set(videos.map(\.vcodec)).sorted()
            parts.append("编码=\(codecs.joined(separator: ","))")
            let hls = videos.filter(\.isHLS).count
            if hls > 0 { parts.append("HLS=\(hls)") }
        }
        parts.append("纯音频流=\(allFormats.filter { $0.hasAudio && !$0.hasVideo }.count)")
        return parts.joined(separator: " | ")
    }
}
