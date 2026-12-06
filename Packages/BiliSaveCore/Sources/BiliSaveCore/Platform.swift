import Foundation

/// 支持解析的平台。检测层与解析层共用此枚举。
public enum Platform: String, Codable, CaseIterable, Sendable, Identifiable {
    case bilibili
    case xiaohongshu
    case x
    case instagram
    case douyin
    case tiktok
    case wechatChannels

    public var id: String { rawValue }

    /// 界面展示名
    public var displayName: String {
        switch self {
        case .bilibili: return "哔哩哔哩"
        case .xiaohongshu: return "小红书"
        case .x: return "X"
        case .instagram: return "Instagram"
        case .douyin: return "抖音"
        case .tiktok: return "TikTok"
        case .wechatChannels: return "微信视频号"
        }
    }

    /// 文件名前缀用短名，避免中文/空格带来的路径问题
    public var fileTag: String {
        switch self {
        case .bilibili: return "bilibili"
        case .xiaohongshu: return "xiaohongshu"
        case .x: return "x"
        case .instagram: return "instagram"
        case .douyin: return "douyin"
        case .tiktok: return "tiktok"
        case .wechatChannels: return "wxchannels"
        }
    }

    /// 站点主域。用于检测、Cookie 归属判断。
    public var primaryHost: String {
        switch self {
        case .bilibili: return "bilibili.com"
        case .xiaohongshu: return "xiaohongshu.com"
        case .x: return "x.com"
        case .instagram: return "instagram.com"
        case .douyin: return "douyin.com"
        case .tiktok: return "tiktok.com"
        case .wechatChannels: return "channels.weixin.qq.com"
        }
    }

    /// 主机规格：识别规则与白名单的唯一事实来源。
    /// `isShortLink` 决定是否需要先展开重定向，以及置信度。
    public struct HostSpec: Sendable, Hashable {
        public let host: String
        public let isShortLink: Bool

        public init(host: String, isShortLink: Bool) {
            self.host = host
            self.isShortLink = isShortLink
        }
    }

    public var hostSpecs: [HostSpec] {
        switch self {
        case .bilibili:
            return [
                .init(host: "b23.tv", isShortLink: true),
                .init(host: "bili2233.cn", isShortLink: true),
                .init(host: "bilibili.com", isShortLink: false),
                .init(host: "bilibili.tv", isShortLink: false)
            ]
        case .xiaohongshu:
            return [
                .init(host: "xhslink.com", isShortLink: true),
                // 2026 年分享面板开始下发 .cn 域名，实测与 .com 行为一致
                .init(host: "xhslink.cn", isShortLink: true),
                .init(host: "xiaohongshu.com", isShortLink: false)
            ]
        case .x:
            return [
                .init(host: "t.co", isShortLink: true),
                .init(host: "x.com", isShortLink: false),
                .init(host: "twitter.com", isShortLink: false)
            ]
        case .instagram:
            return [
                .init(host: "instagr.am", isShortLink: true),
                .init(host: "instagram.com", isShortLink: false)
            ]
        case .douyin:
            return [
                .init(host: "v.douyin.com", isShortLink: true),
                .init(host: "iesdouyin.com", isShortLink: false),
                .init(host: "douyin.com", isShortLink: false)
            ]
        case .tiktok:
            return [
                .init(host: "vm.tiktok.com", isShortLink: true),
                .init(host: "vt.tiktok.com", isShortLink: true),
                .init(host: "tiktok.com", isShortLink: false)
            ]
        case .wechatChannels:
            return [.init(host: "channels.weixin.qq.com", isShortLink: false),
                    .init(host: "weixin.qq.com", isShortLink: false)]
        }
    }

    /// 短链域名（需要展开）
    public var shortLinkHosts: [String] {
        hostSpecs.filter(\.isShortLink).map(\.host)
    }

    /// 可安全携带该平台会话 Cookie 的主机（白名单，精确匹配或子域）。
    /// 注意：媒体 CDN 不在此列，绝不向 CDN 发送平台 Cookie。
    public var apiHosts: [String] {
        // 一定要包含所有短链域名，否则短链展开会被 URLGuard 拦截
        let base = hostSpecs.map(\.host)
        switch self {
        case .bilibili:
            return base + ["biligame.com"]
        case .xiaohongshu:
            return base
        case .x:
            return base + ["api.x.com", "api.twitter.com"]
        case .instagram:
            return base + ["i.instagram.com", "api.instagram.com"]
        case .douyin:
            return base + ["douyinpic.com"]
        case .tiktok:
            return base + ["tiktokv.com", "byteoversea.com"]
        case .wechatChannels:
            return ["yuanbao.tencent.com", "channels.weixin.qq.com"]
        }
    }

    /// 允许下载媒体的 CDN 主机（不含会话 Cookie）。
    public var trustedMediaHosts: [String] {
        switch self {
        case .bilibili:
            return [
                "bilivideo.com", "bilivideo.cn", "hdslb.com", "szbdyd.com",
                "bilibili.com", "akamaized.net", "mcdn.bilivideo.cn"
            ]
        case .xiaohongshu:
            return ["xhscdn.com", "xhsimg.com", "xiaohongshu.com", "sns-video-bd.xhscdn.com"]
        case .x:
            return ["video.twimg.com", "pbs.twimg.com", "twimg.com", "t.co"]
        case .instagram:
            return ["cdninstagram.com", "fbcdn.net", "instagram.com"]
        case .douyin:
            return ["douyinvod.com", "douyinpic.com", "bytecdn.cn", "byteimg.com", "zjcdn.com", "douyin.com"]
        case .tiktok:
            return ["tiktokcdn.com", "tiktokcdn-us.com", "byteoversea.com", "tiktok.com", "ibytedtos.com"]
        case .wechatChannels:
            return ["qq.com", "qpic.cn", "qlogo.cn", "gtimg.cn"]
        }
    }

    /// 网页登录入口。仅在使用「网页会话」模式时打开。
    public var webLoginURL: URL? {
        switch self {
        case .bilibili: return URL(string: "https://passport.bilibili.com/login")
        case .xiaohongshu: return URL(string: "https://www.xiaohongshu.com/login")
        case .x: return URL(string: "https://x.com/i/flow/login")
        case .instagram: return URL(string: "https://www.instagram.com/accounts/login/")
        case .douyin: return URL(string: "https://www.douyin.com/")
        case .tiktok: return URL(string: "https://www.tiktok.com/login")
        case .wechatChannels: return URL(string: "https://yuanbao.tencent.com/")
        }
    }

    /// 下载媒体时服务端可能要求的 Referer。
    public var requiredReferer: String? {
        switch self {
        case .bilibili: return "https://www.bilibili.com/"
        case .xiaohongshu: return "https://www.xiaohongshu.com/"
        case .douyin: return "https://www.douyin.com/"
        case .tiktok: return "https://www.tiktok.com/"
        case .x: return "https://x.com/"
        case .instagram: return "https://www.instagram.com/"
        case .wechatChannels: return "https://channels.weixin.qq.com/"
        }
    }

    /// 是否允许把一次解析展开成多集（B 站多 P / 图文轮播 / 推文多视频）。
    ///
    /// 小红书笔记的图文轮播在 yt-dlp 里拿不到独立的媒体流，
    /// 强行展开只会得到一堆空条目，所以这里关掉。
    public var allowsPlaylist: Bool {
        switch self {
        case .xiaohongshu, .wechatChannels: return false
        default: return true
        }
    }

    /// 匿名访问是否能拿到该平台的完整清晰度。
    ///
    /// 只用于「如实告知」——未登录时不谎报高画质，登录后也不承诺一定有。
    public var requiresLoginForFullQuality: Bool {
        switch self {
        case .instagram, .douyin, .tiktok, .bilibili, .wechatChannels: return true
        case .xiaohongshu, .x: return false
        }
    }

    /// 第三方解析源的主机白名单。
    ///
    /// 与 `apiHosts` **刻意分开**：白名单用于放行请求，但绝不向这些域注入任何平台 Cookie。
    /// 只在自研接口与官方接口都拿不到媒体时才会被用到，正常内容不会经过第三方。
    public var mirrorHosts: [String] {
        switch self {
        case .x:
            // X 对未登录访客不返回部分账号的媒体地址（syndication 直接给 TweetTombstone，
            // 而 yt-dlp 的 twitter extractor 只用访客 token、不接受 Cookie），
            // 所以留一个可关闭的第三方兜底。
            return ["api.fxtwitter.com"]
        default:
            return []
        }
    }
}

/// 主机名匹配工具。全部采用「精确或点边界后缀」规则，避免 notx.com 命中 x.com。
public enum HostMatcher {
    public static func matches(_ host: String, domain: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let d = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !h.isEmpty, !d.isEmpty else { return false }
        if h == d { return true }
        return h.hasSuffix("." + d)
    }

    public static func hostMatchesAny(_ host: String, domains: [String]) -> Bool {
        domains.contains { matches(host, domain: $0) }
    }

    /// 平台归属判定：按 primaryHost + apiHosts 判断。
    public static func platform(forHost host: String) -> Platform? {
        for platform in Platform.allCases {
            if matches(host, domain: platform.primaryHost) { return platform }
            if hostMatchesAny(host, domains: platform.apiHosts) { return platform }
        }
        return nil
    }
}
