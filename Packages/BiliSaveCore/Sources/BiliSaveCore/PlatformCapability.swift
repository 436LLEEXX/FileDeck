import Foundation

/// 平台能力矩阵。
///
/// 这是「不虚报可行性」的唯一事实来源：UI 直接渲染这张表。
/// 任何未实测跑通的能力都标成 `.experimental` 或 `.notImplemented`，
/// 而不是在详情页里画一个能点的 4K 按钮。
public struct PlatformCapability: Identifiable, Codable, Hashable, Sendable {

    public enum Level: String, Codable, Sendable {
        case ready
        case experimental
        case loginRequired
        case notImplemented
        case unavailable

        public var label: String {
            switch self {
            case .ready: return "可用"
            case .experimental: return "实验性"
            case .loginRequired: return "需登录"
            case .notImplemented: return "未实现"
            case .unavailable: return "不可用"
            }
        }
    }

    public let platform: Platform
    public let detection: Level
    public let metadata: Level
    public let download: Level
    public let qualityCeiling: String
    public let notes: [String]

    public var id: String { platform.rawValue }

    public static let current: [PlatformCapability] = [
        PlatformCapability(
            platform: .wechatChannels, detection: .ready, metadata: .loginRequired,
            download: .experimental, qualityCeiling: "以腾讯网页返回的画质为准",
            notes: ["分享链接使用腾讯元宝的网页账号解析。网页登录在「设置 → 账号」。",
                    "支持网页公开提供的视频和图集，下载权限由腾讯接口决定。"]
        ),
        PlatformCapability(
            platform: .bilibili,
            detection: .ready,
            metadata: .ready,
            download: .ready,
            qualityCeiling: "未登录 480P；登录后 1080P；4K/HDR 需大会员",
            notes: [
                "使用公开的 view / playurl 接口读取元数据与播放地址，不破解、不去 DRM。",
                "画质上限取决于服务端按当前账号返回的 dash 流，App 不会伪造不存在的档位。",
                "遇到 -352 / -403 风控时会在详情页提示，需在官方客户端完成验证后重试。"
            ]
        ),
        PlatformCapability(
            platform: .xiaohongshu,
            detection: .ready,
            metadata: .ready,
            download: .experimental,
            qualityCeiling: "取决于笔记原始上传档位，含无水印原画直链",
            notes: [
                "小红书按 TLS 指纹拦截非浏览器客户端：纯 HTTP 请求会被 302 到 /404/sec_...。",
                "因此改用 WKWebView（系统浏览器内核）加载笔记页，再读取 __INITIAL_STATE__ 里的 noteDetailMap——用真实浏览器访问公开页面，不伪造指纹。",
                "解析约需 3–8 秒；链接需带新鲜的 xsec_token（App 分享出来的链接都带）。",
                "图文笔记只提供封面保存，不会伪造视频档位。"
            ]
        ),
        PlatformCapability(
            platform: .x,
            detection: .ready,
            metadata: .experimental,
            download: .experimental,
            qualityCeiling: "最高 720P（取决于原视频转码档位）",
            notes: [
                "主路径用 X 官方嵌入组件的数据接口（tweet-result），公开推文无需登录即可读取。",
                "X 对未登录访客不返回「受限内容」的媒体地址，统一返回 TweetTombstone——已删除、受保护账号、敏感媒体标记共用这一个返回值，无法从响应里区分。",
                "yt-dlp 的 twitter 解析器只用访客 token，不接受 Cookie，所以「登录后再试」在 X 上不成立。",
                "兜底：可关闭的第三方嵌入镜像（只传推文 ID，不带任何 Cookie），仅在官方接口失败后使用。"
            ]
        ),
        PlatformCapability(
            platform: .instagram,
            detection: .ready,
            metadata: .loginRequired,
            download: .loginRequired,
            qualityCeiling: "登录后取决于原贴上传档位",
            notes: [
                "Instagram 已全面强制登录：匿名请求 /reel/ 会 302 到 /accounts/login，随后 429。",
                "现已接入内嵌 yt-dlp 引擎；在 App 内登录 Instagram 后会自动带上你的 Cookie 重试。",
                "未登录时会明确提示「需要登录」，不会假装能下载。"
            ]
        ),
        PlatformCapability(
            platform: .douyin,
            detection: .ready,
            metadata: .unavailable,
            download: .unavailable,
            qualityCeiling: "—",
            notes: [
                "Web 详情接口要求 a_bogus 签名，内嵌引擎不生成该签名，实测带 Cookie 仍返回空详情。",
                "页面播放使用 MSE（blob: 流），HTML 与 DOM 里都拿不到 mp4 直链。",
                "结论：v0.2 仍不支持。要突破需要逆向其签名算法并随平台更新维护，风险与成本都过高。"
            ]
        ),
        PlatformCapability(
            platform: .tiktok,
            detection: .ready,
            metadata: .ready,
            download: .ready,
            qualityCeiling: "匿名实测 576×1024 多档；登录后可能更高",
            notes: [
                "已接入内嵌 yt-dlp 引擎，匿名实测可拿到 13 条流（含 1 条独立音轨）。",
                "部分视频只提供 HLS（m3u8），由 AVFoundation 在线封装为 MP4，无需 FFmpeg。",
                "需要登录才能看的内容会返回「需要登录」而不是含糊的解析失败。"
            ]
        )
    ]

    public static func capability(for platform: Platform) -> PlatformCapability {
        current.first { $0.platform == platform } ?? PlatformCapability(
            platform: platform,
            detection: .ready,
            metadata: .notImplemented,
            download: .notImplemented,
            qualityCeiling: "—",
            notes: ["暂无能力信息。"]
        )
    }
}
