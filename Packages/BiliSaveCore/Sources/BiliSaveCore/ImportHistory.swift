import Foundation

/// 导入历史条目。只保存脱敏后的 URL 与片段，不保存原始 Cookie / 签名地址。
public struct ImportHistoryEntry: Identifiable, Codable, Hashable, Sendable {

    public enum Outcome: Codable, Hashable, Sendable {
        case imported
        case resolved
        case downloaded
        case failed(String)

        public var label: String {
            switch self {
            case .imported: return "已导入"
            case .resolved: return "已解析"
            case .downloaded: return "已保存"
            case .failed: return "失败"
            }
        }
    }

    public let id: UUID
    public let platform: Platform
    /// 形如 `https://www.bilibili.com/video/BV1xx***`，query 值已抹除
    public let redactedURL: String
    public let snippet: String
    public let contentId: String?
    public let detectedAt: Date
    public var outcome: Outcome

    public init(
        id: UUID = UUID(),
        platform: Platform,
        redactedURL: String,
        snippet: String,
        contentId: String?,
        detectedAt: Date = Date(),
        outcome: Outcome = .imported
    ) {
        self.id = id
        self.platform = platform
        self.redactedURL = redactedURL
        self.snippet = snippet
        self.contentId = contentId
        self.detectedAt = detectedAt
        self.outcome = outcome
    }

    public init(link: DetectedLink, outcome: Outcome = .imported) {
        self.init(
            platform: link.platform,
            redactedURL: link.redactedURLString,
            snippet: link.snippet,
            contentId: link.contentId,
            detectedAt: link.detectedAt,
            outcome: outcome
        )
    }
}

/// 从剪贴板/文本框拿到的一次识别批次
public struct DetectionBatch: Codable, Hashable, Sendable {
    public let links: [DetectedLink]
    public let rawTextLength: Int
    public let detectedAt: Date
    /// 是否来自剪贴板自动读取（用于「禁止自动读取」验收）
    public let fromClipboard: Bool

    public init(links: [DetectedLink], rawTextLength: Int, detectedAt: Date = Date(), fromClipboard: Bool) {
        self.links = links
        self.rawTextLength = rawTextLength
        self.detectedAt = detectedAt
        self.fromClipboard = fromClipboard
    }

    public var isEmpty: Bool { links.isEmpty }
}
