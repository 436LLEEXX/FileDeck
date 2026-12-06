import Foundation

// MARK: - 流信息

/// 单条媒体流（视频轨 / 音频轨）。DASH 场景下音视频分离。
public struct StreamInfo: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case video
        case audio
        case muxed
    }

    public let kind: Kind
    public let url: URL
    public let mimeType: String?
    public let codecs: String?
    public let bitrateKbps: Int?
    /// 服务端给出的大小；没有则为 nil（UI 不显示预计大小，不假装知道）
    public let contentLength: Int64?
    public let width: Int?
    public let height: Int?
    public let qualityId: String?
    public let qualityLabel: String?
    public let audioChannels: Int?
    public let isHDR: Bool

    /// 该条流专属的请求头。
    ///
    /// B 站/小红书/X 的直链基本靠 Referer 就够，但 TikTok、抖音、部分 IG CDN 会校验
    /// UA 甚至 `X-Requested-With`。这些值只能由解析层原样带下来，不能自己拼。
    public let headers: [String: String]?

    /// 是否为 m3u8 播放列表。
    ///
    /// HLS 不能用 URLSession 直接下载（拿到的是一份文本清单），必须交给 AVFoundation
    /// 做在线封装。X 的 GIF、多数短视频平台的原生流都属于这一类。
    /// 存储为可选值是为了兼容旧版本写下的 metadata JSON。
    private let hlsFlag: Bool?
    public var isHLS: Bool { hlsFlag ?? false }

    public var id: String { "\(kind.rawValue)-\(qualityId ?? "na")-\(bitrateKbps ?? 0)-\(url.lastPathComponent)" }

    public init(
        kind: Kind,
        url: URL,
        mimeType: String? = nil,
        codecs: String? = nil,
        bitrateKbps: Int? = nil,
        contentLength: Int64? = nil,
        width: Int? = nil,
        height: Int? = nil,
        qualityId: String? = nil,
        qualityLabel: String? = nil,
        audioChannels: Int? = nil,
        isHDR: Bool = false,
        isHLS: Bool = false,
        headers: [String: String]? = nil
    ) {
        self.kind = kind
        self.url = url
        self.mimeType = mimeType
        self.codecs = codecs
        self.bitrateKbps = bitrateKbps
        self.contentLength = contentLength
        self.width = width
        self.height = height
        self.qualityId = qualityId
        self.qualityLabel = qualityLabel
        self.audioChannels = audioChannels
        self.isHDR = isHDR
        self.hlsFlag = isHLS
        self.headers = headers
    }
}

// MARK: - 清晰度选项

/// 清晰度条目。**只来自服务端真实返回**，绝不凭空造 4K。
public struct QualityOption: Identifiable, Codable, Hashable, Sendable {

    public enum Availability: Codable, Hashable, Sendable {
        case available
        /// 需要登录（账号权限不足）
        case requiresLogin
        /// 需要大会员 / 订阅
        case requiresSubscription
        /// 平台未向本次会话返回该档视频流
        case unavailableForSession
        /// 服务端对该内容不提供此档
        case notOffered
        /// 受 DRM 保护
        case drmProtected
        /// 可尝试但有已知风险（例如需要网页会话、可能被风控）
        case experimental(String)
    }

    public let id: String
    /// 完整名称，如「1080P 高码率」
    public let label: String
    /// 短名称，用于文件名，如「1080P+」
    public let shortLabel: String
    public let height: Int?
    public let isHDR: Bool
    public let availability: Availability

    public init(
        id: String,
        label: String,
        shortLabel: String,
        height: Int? = nil,
        isHDR: Bool = false,
        availability: Availability
    ) {
        self.id = id
        self.label = label
        self.shortLabel = shortLabel
        self.height = height
        self.isHDR = isHDR
        self.availability = availability
    }

    public var isSelectable: Bool {
        switch availability {
        case .available, .experimental: return true
        default: return false
        }
    }

    /// 不可用原因，直接展示给用户（需求：禁用必须解释原因）
    public var unavailableReason: String? {
        switch availability {
        case .available:
            return nil
        case .requiresLogin:
            return "需要登录该平台账号，当前未登录或不具备权限"
        case .requiresSubscription:
            return "需要大会员 / 订阅权限"
        case .unavailableForSession:
            return "B 站未向本次登录会话提供此画质"
        case .notOffered:
            return "该视频未提供此清晰度"
        case .drmProtected:
            return "受 DRM 保护，不提供下载"
        case .experimental(let note):
            return note
        }
    }

    public var warningNote: String? {
        if case .experimental(let note) = availability { return note }
        return nil
    }
}

// MARK: - 分 P / 轮播项

public struct MediaPart: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let index: Int
    public let title: String
    public let durationSeconds: Double?
    public let coverURL: URL?
    public let videoStreams: [StreamInfo]
    public let audioStreams: [StreamInfo]
    /// 服务端返回的原始标识（B 站 cid 等），下次刷新流地址时使用
    public let sourceRef: String?

    /// 源内容本身就没有音轨（GIF、部分静音直播切片）。
    ///
    /// 需求里的「绝不能产出无声视频」针对的是「本来有声、但我们漏了音轨」。
    /// 对 GIF 这类天生无声的内容，允许静音导出，但要在 UI 上如实说明，
    /// 不能把两者混为一谈。存储为可选值以兼容旧 metadata。
    private let silentOK: Bool?
    public var allowsSilentOutput: Bool { silentOK ?? false }

    public init(
        id: String,
        index: Int,
        title: String,
        durationSeconds: Double? = nil,
        coverURL: URL? = nil,
        videoStreams: [StreamInfo] = [],
        audioStreams: [StreamInfo] = [],
        sourceRef: String? = nil,
        allowsSilentOutput: Bool = false
    ) {
        self.id = id
        self.index = index
        self.title = title
        self.durationSeconds = durationSeconds
        self.coverURL = coverURL
        self.videoStreams = videoStreams
        self.audioStreams = audioStreams
        self.sourceRef = sourceRef
        self.silentOK = allowsSilentOutput
    }

    /// 音视频分离，需要本地封装
    public var requiresRemux: Bool { !audioStreams.isEmpty }

    public var hasPlayableVideo: Bool { !videoStreams.isEmpty }
}

// MARK: - 解析结果

public struct ResolvedMedia: Identifiable, Codable, Hashable, Sendable {
    public let platform: Platform
    public let contentId: String?
    public let title: String
    public let author: String?
    public let coverURL: URL?
    public let durationSeconds: Double?
    public let qualities: [QualityOption]
    public let parts: [MediaPart]
    public let imageURLs: [URL]?
    public let resolvedAt: Date
    /// 权限/来源说明，直接显示给用户，避免「以为能下 4K」
    public let accessNote: String
    /// 解析方式说明，例如「公开接口」「页面元数据（实验性）」
    public let sourceNote: String
    public let isExperimental: Bool

    public var id: String { "\(platform.rawValue)-\(contentId ?? title)" }

    public init(
        platform: Platform,
        contentId: String?,
        title: String,
        author: String? = nil,
        coverURL: URL? = nil,
        durationSeconds: Double? = nil,
        qualities: [QualityOption] = [],
        parts: [MediaPart] = [],
        imageURLs: [URL]? = nil,
        resolvedAt: Date = Date(),
        accessNote: String,
        sourceNote: String,
        isExperimental: Bool = false
    ) {
        self.platform = platform
        self.contentId = contentId
        self.title = title
        self.author = author
        self.coverURL = coverURL
        self.durationSeconds = durationSeconds
        self.qualities = qualities
        self.parts = parts
        self.imageURLs = imageURLs
        self.resolvedAt = resolvedAt
        self.accessNote = accessNote
        self.sourceNote = sourceNote
        self.isExperimental = isExperimental
    }

    public var durationLabel: String {
        guard let seconds = durationSeconds, seconds > 0 else { return "—" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// 默认选中「最高可用画质」
    public var bestAvailableQuality: QualityOption? {
        qualities.filter(\.isSelectable).max { ($0.height ?? 0) < ($1.height ?? 0) }
            ?? qualities.first(where: \.isSelectable)
    }
}

// MARK: - 质量选择策略

public enum QualityPreference: String, Codable, CaseIterable, Sendable, Identifiable {
    case best
    case p1080
    case p720
    case p480

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .best: return "最高可用"
        case .p1080: return "1080P"
        case .p720: return "720P"
        case .p480: return "480P"
        }
    }

    /// 在可选集合里挑选；挑不到时回退到最高可用，并返回是否发生了回退
    public func pick(from qualities: [QualityOption]) -> (option: QualityOption?, didFallback: Bool) {
        let selectable = qualities.filter(\.isSelectable)
        guard !selectable.isEmpty else { return (nil, false) }
        switch self {
        case .best:
            return (selectable.max { ($0.height ?? 0) < ($1.height ?? 0) }, false)
        case .p1080:
            if let exact = selectable.first(where: { $0.height == 1080 }) { return (exact, false) }
        case .p720:
            if let exact = selectable.first(where: { $0.height == 720 }) { return (exact, false) }
        case .p480:
            if let exact = selectable.first(where: { $0.height == 480 }) { return (exact, false) }
        }
        return (selectable.max { ($0.height ?? 0) < ($1.height ?? 0) }, true)
    }
}
