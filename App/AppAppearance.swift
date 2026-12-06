import SwiftUI
import UIKit

/// 全局调色板。
///
/// 为什么要这一层：之前只把首页做成了终端墙，其它页面仍在读 `Theme` 的靛青常量，
/// 结果一个 App 里两套皮。现在 `Theme` 的所有颜色都改成读 `AppAppearance.current`，
/// 一次切换就能覆盖磁力 / 队列 / 资料库 / 设置 / 弹窗 / 浏览器等**全部页面**。
struct AppPalette {

    let isTerminal: Bool
    var isCharcoal: Bool = false
    let accent: Color
    let accentSolid: Color
    let accentSoft: Color
    let accentMuted: Color
    let amber: Color
    let pageBackground: Color
    let card: Color
    let field: Color
    let textPrimary: Color
    let textSecondary: Color
    let hairline: Color
    let warning: Color
    let danger: Color
    let success: Color
    let info: Color

    /// 琥珀单色终端：固定深色，只有一个主色相 + 两个语义色
    static let terminal = AppPalette(
        isTerminal: true,
        accent: Color(red: 0.878, green: 0.663, blue: 0.231),
        accentSolid: Color(red: 0.878, green: 0.663, blue: 0.231),
        accentSoft: Color(red: 0.165, green: 0.184, blue: 0.122),
        accentMuted: Color(red: 0.207, green: 0.239, blue: 0.153),
        amber: Color(red: 0.878, green: 0.663, blue: 0.231),
        pageBackground: Color(red: 0.071, green: 0.082, blue: 0.059),
        card: Color(red: 0.110, green: 0.129, blue: 0.094),
        field: Color(red: 0.090, green: 0.106, blue: 0.075),
        textPrimary: Color(red: 0.780, green: 0.816, blue: 0.737),
        textSecondary: Color(red: 0.545, green: 0.592, blue: 0.494),
        hairline: Color(red: 0.224, green: 0.259, blue: 0.184),
        warning: Color(red: 0.878, green: 0.659, blue: 0.282),
        danger: Color(red: 0.910, green: 0.416, blue: 0.384),
        success: Color(red: 0.369, green: 0.800, blue: 0.596),
        info: Color(red: 0.478, green: 0.698, blue: 0.855)
    )

    /// 桌面版：靛青单色阶，跟随系统深浅
    static let desktop = AppPalette(
        isTerminal: false,
        accent: adaptive(rgb(36, 82, 174), rgb(142, 182, 242)),
        accentSolid: adaptive(rgb(36, 82, 174), rgb(47, 99, 196)),
        accentSoft: adaptive(rgb(238, 243, 251), rgb(28, 46, 74)),
        accentMuted: adaptive(rgb(216, 229, 248), rgb(36, 58, 92)),
        amber: adaptive(rgb(184, 115, 34), rgb(224, 164, 84)),
        pageBackground: Color(uiColor: .systemGroupedBackground),
        card: Color(uiColor: .secondarySystemGroupedBackground),
        field: Color(uiColor: .tertiarySystemGroupedBackground),
        textPrimary: Color(uiColor: .label),
        textSecondary: Color(uiColor: .secondaryLabel),
        hairline: Color(uiColor: .separator),
        warning: adaptive(rgb(176, 118, 12), rgb(224, 168, 72)),
        danger: adaptive(rgb(190, 54, 48), rgb(232, 106, 98)),
        success: adaptive(rgb(28, 128, 88), rgb(94, 204, 152)),
        info: adaptive(rgb(30, 108, 178), rgb(112, 176, 232))
    )

    static let charcoal = AppPalette(
        isTerminal: false, isCharcoal: true,
        accent: Color(uiColor: rgb(237, 151, 104)),
        accentSolid: Color(uiColor: rgb(241, 237, 231)),
        accentSoft: Color(uiColor: rgb(47, 36, 31)),
        accentMuted: Color(uiColor: rgb(78, 53, 40)),
        amber: Color(uiColor: rgb(237, 151, 104)),
        pageBackground: Color(uiColor: rgb(19, 19, 20)),
        card: Color(uiColor: rgb(30, 29, 29)),
        field: Color(uiColor: rgb(25, 24, 25)),
        textPrimary: Color(uiColor: rgb(241, 237, 231)),
        textSecondary: Color(uiColor: rgb(170, 161, 154)),
        hairline: Color(uiColor: rgb(57, 50, 47)),
        warning: Color(uiColor: rgb(234, 169, 111)),
        danger: Color(uiColor: rgb(241, 143, 134)),
        success: Color(uiColor: rgb(177, 201, 164)),
        info: Color(uiColor: rgb(193, 183, 172))
    )

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UIColor {
        UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
    }

    private static func adaptive(_ light: UIColor, _ dark: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }
}

enum AppAppearance {

    private static let lock = NSLock()
    private static var _current: AppPalette = .charcoal

    static var current: AppPalette {
        lock.lock()
        defer { lock.unlock() }
        return _current
    }

    /// 由 AppSettings 在初始化与切换时调用。
    /// 切完发通知，RootView 用 `.id()` 重建整棵视图树，让所有页面重新读 Theme。
    static func apply(_ style: AppSettings.HomeStyle, notify: Bool = false) {
        let next: AppPalette = switch style {
        case .charcoal: .charcoal
        case .terminal: .terminal
        case .desktop, .classic: .desktop
        }
        lock.lock()
        _current = next
        lock.unlock()
        configureSystemChrome(next)
        if notify {
            NotificationCenter.default.post(name: .appearanceChanged, object: nil)
        }
    }

    /// 导航栏大标题、Tab Bar、开关等系统控件也统一到终端风。
    private static func configureSystemChrome(_ palette: AppPalette) {
        let fg = UIColor(palette.textPrimary)
        let accent = UIColor(palette.accent)
        let dim = UIColor(palette.textSecondary)

        let largeFont: UIFont = palette.isTerminal
            ? UIFont.monospacedSystemFont(ofSize: 30, weight: .medium)
            : UIFont.systemFont(ofSize: 34, weight: .bold)
        let smallFont: UIFont = palette.isTerminal
            ? UIFont.monospacedSystemFont(ofSize: 16, weight: .medium)
            : UIFont.systemFont(ofSize: 17, weight: .semibold)

        UINavigationBar.appearance().largeTitleTextAttributes = [
            .font: largeFont, .foregroundColor: fg,
        ]
        UINavigationBar.appearance().titleTextAttributes = [
            .font: smallFont, .foregroundColor: fg,
        ]
        UINavigationBar.appearance().tintColor = accent

        let tab = UITabBarAppearance()
        tab.configureWithOpaqueBackground()
        tab.backgroundColor = UIColor(palette.card)
        tab.shadowColor = UIColor(palette.hairline)
        let normal = UITabBarItemAppearance()
        normal.normal.iconColor = dim
        normal.normal.titleTextAttributes = [
            .foregroundColor: dim,
            .font: palette.isTerminal
                ? UIFont.monospacedSystemFont(ofSize: 10, weight: .regular)
                : UIFont.systemFont(ofSize: 10, weight: .medium),
        ]
        normal.selected.iconColor = accent
        normal.selected.titleTextAttributes = [.foregroundColor: accent]
        tab.stackedLayoutAppearance = normal
        tab.inlineLayoutAppearance = normal
        tab.compactInlineLayoutAppearance = normal
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab

        // Form / List 的系统分组单元格也统一（设置页、资料库、队列都吃这一条）
        UITableView.appearance().backgroundColor = UIColor(palette.pageBackground)
        UITableViewCell.appearance().backgroundColor = UIColor(palette.card)
        UITableView.appearance().separatorColor = UIColor(palette.hairline)

        // Form / List 的系统分组单元格也统一（设置页、资料库、队列都吃这一条）
        UITableView.appearance().backgroundColor = UIColor(palette.pageBackground)
        UITableViewCell.appearance().backgroundColor = UIColor(palette.card)
        UITableView.appearance().separatorColor = UIColor(palette.hairline)

        UISwitch.appearance().onTintColor = accent
        UISlider.appearance().tintColor = accent
        UIProgressView.appearance().progressTintColor = accent
        UIProgressView.appearance().trackTintColor = UIColor(palette.hairline)
    }
}

extension Notification.Name {
    /// 首页风格切换后，强制整棵视图树刷新
    static let appearanceChanged = Notification.Name("com.bilisave.appearanceChanged")
}
