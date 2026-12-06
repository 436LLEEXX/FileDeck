import SwiftUI

/// 视觉常量（**全局唯一入口**）。
///
/// 所有颜色都读 `AppAppearance.current`，因此首页风格一换，磁力 / 队列 / 资料库 /
/// 设置 / 浏览器 / 弹窗 / 系统控件全部跟着变，不会出现「只换了封面」的割裂。
/// 配色骨架仍是「中性 60% / 主色 30% / 强调 10%」，一屏色相 ≤3。
enum Theme {

    static let appDisplayName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "FileDeck"

    /// 当前是否为终端墙风格
    static var isCharcoal: Bool { AppAppearance.current.isCharcoal }
    static var isTerminal: Bool { AppAppearance.current.isTerminal }

    static var accent: Color { AppAppearance.current.accent }
    static var accentSolid: Color { AppAppearance.current.accentSolid }
    static var accentSoft: Color { AppAppearance.current.accentSoft }
    static var accentMuted: Color { AppAppearance.current.accentMuted }
    static var amber: Color { AppAppearance.current.amber }

    static var pageBackground: Color { AppAppearance.current.pageBackground }
    static var card: Color { AppAppearance.current.card }
    static var field: Color { AppAppearance.current.field }
    static var textPrimary: Color { AppAppearance.current.textPrimary }
    static var textSecondary: Color { AppAppearance.current.textSecondary }
    static var hairline: Color { AppAppearance.current.hairline }

    static var warning: Color { AppAppearance.current.warning }
    static var danger: Color { AppAppearance.current.danger }
    static var success: Color { AppAppearance.current.success }
    static var info: Color { AppAppearance.current.info }

    /// 苹果 HIG：默认弹簧为临界阻尼，可打断、从当前值起播
    static let spring = Animation.spring(response: 0.35, dampingFraction: 1.0)

    /// 卡片圆角：终端墙直角，桌面版 14pt
    static var cornerRadius: CGFloat { isTerminal ? 0 : 14 }

    /// 主按钮文字：琥珀底上必须用深色字（白字对比仅约 2.2:1，不达标）
    static var prominentText: Color { (isTerminal || isCharcoal) ? pageBackground : .white }


    /// 区块标题字体：终端墙等宽，桌面版系统字
    static func sectionFont(_ text: String) -> some View {
        Text(isTerminal ? "[\(text)]" : text)
            .font(isTerminal ? .system(.caption, design: .monospaced) : .footnote.weight(.semibold))
            .foregroundStyle(textSecondary)
    }
}

extension Platform {
    /// 终端墙是单色体系：平台图标统一用琥珀，靠字母缩写区分而不是靠品牌色。
    var tintColor: Color {
        if Theme.isTerminal || Theme.isCharcoal { return Theme.accent }
        switch self {
        case .bilibili: return Color(red: 0.96, green: 0.42, blue: 0.58)
        case .xiaohongshu: return Color(red: 0.93, green: 0.20, blue: 0.22)
        case .x: return Color(uiColor: .label)
        case .instagram: return Color(red: 0.78, green: 0.26, blue: 0.62)
        case .douyin: return Color(red: 0.16, green: 0.17, blue: 0.20)
        case .tiktok: return Color(red: 0.10, green: 0.10, blue: 0.12)
        case .wechatChannels: return Color(red: 0.30, green: 0.23, blue: 0.15)
        }
    }

    /// 终端墙下用文字缩写代替 SF Symbol，保持一种笔画
    var terminalTag: String {
        switch self {
        case .bilibili: return "B"
        case .xiaohongshu: return "R"
        case .x: return "X"
        case .instagram: return "IG"
        case .douyin: return "D"
        case .tiktok: return "TK"
        case .wechatChannels: return "视频号"
        }
    }

    var symbolName: String {
        switch self {
        case .bilibili: return "play.rectangle.fill"
        case .xiaohongshu: return "book.fill"
        case .x: return "xmark"
        case .instagram: return "camera.fill"
        case .douyin: return "music.note"
        case .tiktok: return "music.note.list"
        case .wechatChannels: return "play.square"
        }
    }
}

// MARK: - 通用组件

struct PlatformGlyph: View {
    let platform: Platform
    var size: CGFloat = 34

    var body: some View {
        ZStack {
            if Theme.isTerminal {
                Rectangle().stroke(Theme.hairline, lineWidth: 1)
                Text(platform.terminalTag)
                    .font(.system(size: size * 0.36, design: .monospaced))
                    .foregroundStyle(Theme.accent)
            } else {
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .fill(platform.tintColor.opacity(0.14))
                Image(systemName: platform.symbolName)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(platform.tintColor)
            }
        }
        .frame(width: size, height: size)
    }
}

struct StatusChip: View {
    let text: String
    var tint: Color = Theme.textSecondary
    var filled: Bool = false

    var body: some View {
        Group {
            if Theme.isTerminal {
                Text("[\(text)]")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(tint)
            } else {
                Text(text)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(filled ? tint.opacity(0.16) : Color.clear))
                    .overlay(Capsule().stroke(tint.opacity(filled ? 0 : 0.35), lineWidth: filled ? 0 : 1))
                    .foregroundStyle(tint)
            }
        }
    }
}

struct SectionCard<Content: View>: View {
    let title: String?
    var systemImage: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, systemImage: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.isTerminal ? 10 : 12) {
            if let title {
                HStack(spacing: 6) {
                    if let systemImage, !Theme.isTerminal {
                        Image(systemName: systemImage)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Theme.sectionFont(title)
                }
            }
            content
        }
        .padding(Theme.isTerminal ? 12 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Theme.card,
            in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .stroke((Theme.isTerminal || Theme.isCharcoal) ? Theme.hairline : Color.clear, lineWidth: 1)
        )
    }
}

struct EmptyHint: View {
    let title: String
    let detail: String
    let systemImage: String

    var body: some View {
        VStack(spacing: Theme.isTerminal ? 10 : 8) {
            if Theme.isTerminal {
                Text("[ -- ]")
                    .font(.system(.title2, design: .monospaced))
                    .foregroundStyle(Theme.accent)
                Text(title)
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                Text(detail)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(Theme.textSecondary.opacity(0.7))
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
    }
}

/// 失败原因卡片：错误 + 可执行建议 + 重试入口
struct FailureCard: View {
    let failure: SourceFailure
    var onRetry: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.warning)
                Text(failure.errorDescription ?? "未知错误")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let suggestion = failure.recoverySuggestion {
                Text(suggestion)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Text(failure.code)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                if failure.isRetryable, let onRetry {
                    Button("重试", action: onRetry)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(Theme.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
    }
}
