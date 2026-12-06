import Foundation

/// 具体失败原因。
///
/// 需求原文：「提取失败必须给出具体原因」「不要为了进度虚报可行性」。
/// 因此这里不使用笼统的「解析失败」，每个 case 都带可执行的下一步提示。
public enum SourceFailure: Error, LocalizedError, Codable, Hashable, Sendable {

    case unsupportedLink(String)
    /// 短链无法展开（已过期、被回收，或返回了错误 JSON）
    case invalidShortLink
    /// 被 URLGuard 拦截（协议、内网地址、域名白名单）
    case blockedURL(String)
    case adapterNotEnabled(platform: Platform, reason: String)
    case needsLogin(platform: Platform)
    case permissionDenied(platform: Platform, detail: String)
    case regionRestricted(platform: Platform)
    /// 风控 / 验证码 / 设备校验
    case riskControl(platform: Platform, detail: String)
    case http(status: Int, host: String)
    case network(String)
    case parseFailed(String)
    case drmProtected(platform: Platform)
    case noPlayableStream(String)
    /// 成品缺音轨 —— 绝不允许静默成功
    case audioTrackMissing
    case remuxFailed(String)
    case cancelled

    public var code: String {
        switch self {
        case .unsupportedLink: return "unsupported_link"
        case .invalidShortLink: return "invalid_short_link"
        case .blockedURL: return "blocked_url"
        case .adapterNotEnabled: return "adapter_not_enabled"
        case .needsLogin: return "needs_login"
        case .permissionDenied: return "permission_denied"
        case .regionRestricted: return "region_restricted"
        case .riskControl: return "risk_control"
        case .http: return "http_error"
        case .network: return "network_error"
        case .parseFailed: return "parse_failed"
        case .drmProtected: return "drm_protected"
        case .noPlayableStream: return "no_playable_stream"
        case .audioTrackMissing: return "audio_track_missing"
        case .remuxFailed: return "remux_failed"
        case .cancelled: return "cancelled"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unsupportedLink(let detail):
            return "无法识别的链接：\(detail)"
        case .invalidShortLink:
            return "短链已失效，或无法解析出真实地址"
        case .blockedURL(let detail):
            return "链接被安全策略拦截：\(detail)"
        case .adapterNotEnabled(let platform, let reason):
            return "\(platform.displayName) 适配器未启用：\(reason)"
        case .needsLogin(let platform):
            if platform == .wechatChannels { return "需要登录腾讯元宝账号才能解析该视频号分享" }
            return "需要登录\(platform.displayName)账号"
        case .permissionDenied(let platform, let detail):
            return "\(platform.displayName) 权限不足：\(detail)"
        case .regionRestricted(let platform):
            return "\(platform.displayName) 内容在当前网络所属地区不可用"
        case .riskControl(let platform, let detail):
            return "\(platform.displayName) 触发了风控或验证：\(detail)"
        case .http(let status, let host):
            return "请求 \(host) 返回 HTTP \(status)"
        case .network(let detail):
            return "网络错误：\(detail)"
        case .parseFailed(let detail):
            return "页面结构解析失败：\(detail)"
        case .drmProtected(let platform):
            return "\(platform.displayName) 内容受 DRM 保护，不提供下载"
        case .noPlayableStream(let detail):
            return "没有可播放的媒体流：\(detail)"
        case .audioTrackMissing:
            return "成品缺少音轨"
        case .remuxFailed(let detail):
            return "音视频封装失败：\(detail)"
        case .cancelled:
            return "已取消"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .unsupportedLink:
            return "请粘贴平台分享面板生成的完整链接文本，或改用完整播放页地址。"
        case .invalidShortLink:
            return "短链可能已过期或被平台回收。请回到平台 App 重新点「复制链接」再试，或直接粘贴完整视频页地址。"
        case .blockedURL:
            return "该链接指向不受支持的域名。请确认复制的是平台官方分享链接，而不是跳转页或第三方短链。"
        case .adapterNotEnabled(_, let reason):
            return "\(reason)。可在「设置 → 平台能力」查看当前版本的支持范围。"
        case .needsLogin(let platform):
            if platform == .wechatChannels { return "前往「设置 → 账号 → 微信视频号」登录腾讯元宝，然后重试。" }
            return "前往「设置 → 账号」用\(platform.displayName)官方网页登录后重试；未登录时不会显示高清晰度选项。"
        case .permissionDenied:
            return "该内容需要作者授权或更高级别账号权限，本 App 不会绕过平台权限。"
        case .regionRestricted:
            return "切换网络后重试；本 App 不提供任何绕过地区限制的手段。"
        case .riskControl:
            return "请在该平台官方 App 内完成验证后重试。频繁重试可能加重风控，建议稍后再试。"
        case .http(let status, _):
            if status == 403 { return "可能被反爬策略拦截。这类页面没有稳定公开接口，属于已知限制。" }
            if status == 404 { return "内容可能已删除或链接已失效。" }
            if status == 429 { return "请求过于频繁，请稍后再试。" }
            return "稍后重试；若持续失败，请换用官方 App 查看。"
        case .network:
            return "检查网络连接后重试。"
        case .parseFailed:
            return "平台可能已改版。可复制链接到浏览器确认内容是否仍可访问。"
        case .drmProtected:
            return "受版权保护的内容不在本 App 支持范围内。"
        case .noPlayableStream:
            return "可能是图文内容、直播回放或需要登录才能观看。"
        case .audioTrackMissing:
            return "已中止保存，避免产生无声视频。请改用其他清晰度或反馈问题。"
        case .remuxFailed:
            return "可尝试选择其他清晰度，或仅保存分离的视频/音频文件。"
        case .cancelled:
            return nil
        }
    }

    /// 是否值得让用户重试
    public var isRetryable: Bool {
        switch self {
        case .network, .http, .riskControl, .remuxFailed, .parseFailed:
            return true
        default:
            return false
        }
    }

    public var isLoginRelated: Bool {
        switch self {
        case .needsLogin, .permissionDenied:
            return true
        default:
            return false
        }
    }
}

/// 单个任务的状态机。
public enum TaskState: Codable, Hashable, Sendable {
    case pending
    case resolving
    case awaitingLogin
    case ready
    case downloading
    case remuxing
    case completed
    case failed(SourceFailure)
    case cancelled

    public var label: String {
        switch self {
        case .pending: return "待解析"
        case .resolving: return "解析中"
        case .awaitingLogin: return "等待登录"
        case .ready: return "可下载"
        case .downloading: return "下载中"
        case .remuxing: return "合并中"
        case .completed: return "完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    public var isActive: Bool {
        switch self {
        case .resolving, .downloading, .remuxing: return true
        default: return false
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled: return true
        default: return false
        }
    }

    public var failure: SourceFailure? {
        if case .failed(let reason) = self { return reason }
        return nil
    }

    public var sortOrder: Int {
        switch self {
        case .downloading: return 0
        case .remuxing: return 1
        case .resolving: return 2
        case .ready: return 3
        case .awaitingLogin: return 4
        case .pending: return 5
        case .failed: return 6
        case .completed: return 7
        case .cancelled: return 8
        }
    }
}
