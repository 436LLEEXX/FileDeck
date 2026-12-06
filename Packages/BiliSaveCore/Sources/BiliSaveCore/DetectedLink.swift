import Foundation

/// 一次链接识别的结果。注意 `snippet` 已经过脱敏，可安全写入历史与日志。
public struct DetectedLink: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let platform: Platform
    /// 规范化后的 URL（https、去跟踪参数、保留平台必需参数）
    public let url: URL
    public let contentId: String?
    public let isShortLink: Bool
    /// 0...1，仅表示「归类把握」，不代表内容可下载
    public let confidence: Double
    public let matchedHost: String
    public let snippet: String
    public let detectedAt: Date

    public init(
        id: UUID = UUID(),
        platform: Platform,
        url: URL,
        contentId: String?,
        isShortLink: Bool,
        confidence: Double,
        matchedHost: String,
        snippet: String,
        detectedAt: Date = Date()
    ) {
        self.id = id
        self.platform = platform
        self.url = url
        self.contentId = contentId
        self.isShortLink = isShortLink
        self.confidence = confidence
        self.matchedHost = matchedHost
        self.snippet = snippet
        self.detectedAt = detectedAt
    }

    /// 短链需要一次网络跳转才能拿到真实 ID。UI 必须提示这一点。
    public var needsExpansion: Bool { isShortLink && contentId == nil }

    public var displayHost: String { url.host ?? matchedHost }

    public var redactedURLString: String { Redactor.redactURL(url) }

    /// 置信度文案，避免给用户「一定成功」的错觉
    public var confidenceLabel: String {
        switch confidence {
        case 1.0...: return "确定"
        case 0.9..<1.0: return "高"
        case 0.75..<0.9: return "中"
        default: return "低"
        }
    }
}
