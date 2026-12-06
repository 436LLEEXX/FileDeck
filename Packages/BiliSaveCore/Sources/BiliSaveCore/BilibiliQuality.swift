import Foundation

/// B 站清晰度映射。
///
/// **这条规则来自真机测试暴露的问题**：
/// `accept_quality` 表示「该视频存在哪些清晰度」，但**不代表当前账号能拿到流**。
/// 未登录请求 `fnval=4048&qn=127` 时，服务端返回
/// `accept_quality: [120, 116, 80, 64, 32, 16]`，而 `dash.video` 实际只有 `[32, 16]`。
///
/// 所以「可用」只能以 `dash.video` 里真实存在的 id 为准，其余一律标为权限不足。
/// 否则用户会看到一个能点的 1080P，点下去却无流可下——这正是需求禁止的虚报。
public enum BilibiliQuality {

    public struct Meta: Sendable, Hashable {
        public let label: String
        public let short: String
        public let height: Int
        public let needsVIP: Bool
    }

    /// B 站公开的清晰度编号定义
    public static let table: [Int: Meta] = [
        127: Meta(label: "8K 超高清", short: "8K", height: 4320, needsVIP: true),
        126: Meta(label: "杜比视界", short: "Dolby", height: 2160, needsVIP: true),
        125: Meta(label: "HDR 真彩", short: "HDR", height: 2160, needsVIP: true),
        120: Meta(label: "4K 超清", short: "4K", height: 2160, needsVIP: true),
        116: Meta(label: "1080P60 高帧率", short: "1080P60", height: 1080, needsVIP: true),
        112: Meta(label: "1080P+ 高码率", short: "1080P+", height: 1080, needsVIP: true),
        80: Meta(label: "1080P 高清", short: "1080P", height: 1080, needsVIP: false),
        74: Meta(label: "720P60 高帧率", short: "720P60", height: 720, needsVIP: false),
        64: Meta(label: "720P 高清", short: "720P", height: 720, needsVIP: false),
        32: Meta(label: "480P 清晰", short: "480P", height: 480, needsVIP: false),
        16: Meta(label: "360P 流畅", short: "360P", height: 360, needsVIP: false),
        6: Meta(label: "240P 极速", short: "240P", height: 240, needsVIP: false)
    ]

    /// 生成清晰度列表
    /// - Parameters:
    ///   - declared: `accept_quality`，视频声称支持的档位
    ///   - playable: `dash.video` 里真实存在的 qualityId
    ///   - isLoggedIn: 当前是否带登录态
    public static func map(declared: Set<Int>, playable: Set<Int>, isLoggedIn: Bool) -> [QualityOption] {
        var result: [QualityOption] = []

        for (id, meta) in table.sorted(by: { $0.value.height > $1.value.height }) {
            if playable.contains(id) {
                result.append(option(id: id, meta: meta, availability: .available))
                continue
            }

            let availability: QualityOption.Availability
            if declared.contains(id) {
                // 视频确实有这档，但当前账号拿不到流
                availability = isLoggedIn ? .unavailableForSession : .requiresLogin
            } else {
                availability = .notOffered
            }

            // 视频本身就没有这档 → 直接不显示，避免制造「登录就有 4K」的错觉
            guard declared.contains(id) else { continue }

            // 视频有这档但当前账号拿不到 → 禁用并说明原因
            if !isLoggedIn {
                guard id == 80 || id == 120 else { continue }
            }
            result.append(option(id: id, meta: meta, availability: availability))
        }

        return result
    }

    private static func option(id: Int, meta: Meta, availability: QualityOption.Availability) -> QualityOption {
        QualityOption(
            id: "\(id)",
            label: meta.label,
            shortLabel: meta.short,
            height: meta.height,
            isHDR: id == 125 || id == 126,
            availability: availability
        )
    }

    /// DASH 音频流 id → 展示名
    public static func audioLabel(id: Int) -> String {
        switch id {
        case 30216: return "64K"
        case 30232: return "132K"
        case 30280: return "192K"
        case 30250: return "杜比全景声"
        case 30251: return "Hi-Res 无损"
        default: return "音轨 \(id)"
        }
    }

    /// 同一清晰度可能有 avc1 / hvc1 / av01 多个编码版本。
    /// H.264 兼容性最好（AVAssetExportSession 处理最稳），优先选它。
    public static func prefersCodec(_ codecs: String?) -> Int {
        guard let codecs = codecs?.lowercased() else { return 1 }
        if codecs.hasPrefix("avc1") { return 0 }
        if codecs.hasPrefix("hvc1") || codecs.hasPrefix("hev1") { return 1 }
        return 2
    }
}
