import SwiftUI

/// 终端主题的「圆」语言。
///
/// 规则：**容器保持直角（0 圆角），控件一律用圆** —— 硬框 + 圆钮形成对比，
/// 比全直角耐看，也比全圆角更像仪表。所有控件点击目标 ≥44pt。

// MARK: - 圆形开关

/// 圆形开关：轨道是空心描边胶囊，把手是实心圆，开启时轨道内泛琥珀色。
/// 比系统 UISwitch 更圆、更贴终端风，但形状仍是「开关」，不需要学习。
struct TerminalToggleStyle: ToggleStyle {

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 10) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 1.0)) {
                    configuration.isOn.toggle()
                }
            } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule(style: .continuous)
                        .fill(configuration.isOn ? Theme.accentSoft : Color.clear)
                    Capsule(style: .continuous)
                        .stroke(configuration.isOn ? Theme.accent : Theme.hairline, lineWidth: 1)
                    Circle()
                        .fill(configuration.isOn ? Theme.accent : Color.clear)
                        .overlay(
                            Circle().stroke(configuration.isOn ? Theme.accent : Theme.textSecondary,
                                            lineWidth: 1.5)
                        )
                        .frame(width: 20, height: 20)
                        .padding(4)
                }
                .frame(width: 46, height: 28)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .frame(width: 46, height: 44)   // 命中区域够 44
            .accessibilityValue(configuration.isOn ? "开" : "关")
        }
    }
}

// MARK: - 圆形图标按钮

/// 圆形描边图标按钮：按下整圆填充琥珀、图标反色。
struct TerminalCircleButton: View {

    let icon: String
    var size: CGFloat = 34
    var active: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            CircleIconLabel(icon: icon, size: size, active: active)
        }
        .buttonStyle(TerminalCirclePressStyle())
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityHidden(false)
    }
}

/// 只负责外观，供 NavigationLink / Menu 之类的 label 复用。
struct CircleIconLabel: View {

    let icon: String
    var size: CGFloat = 34
    var active: Bool = false

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: size * 0.4, weight: .regular))
            .foregroundStyle(active ? Theme.pageBackground : Theme.accent)
            .frame(width: size, height: size)
            .background(
                Circle().fill(active ? Theme.accent : Color.clear)
            )
            .overlay(
                Circle().stroke(active ? Theme.accent : Theme.hairline, lineWidth: 1)
            )
            .contentShape(Circle())
    }
}

private struct TerminalCirclePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 直角描边按钮：**带文字的宽按钮一律用它，不用圆**。
/// 圆只留给正方形图标按钮和开关，混用就会出现「椭圆」这种畸形。
struct TerminalRectButtonStyle: ButtonStyle {

    var primary: Bool = false
    var destructive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.isCharcoal ? 9 : 0)
        return configuration.label
            .font(Theme.isCharcoal ? .subheadline.weight(.medium) : .system(.caption, design: .monospaced))
            .foregroundStyle(primary ? Theme.pageBackground
                             : (destructive ? Theme.danger : Theme.textPrimary))
            .padding(.horizontal, 10)
            .frame(minHeight: Theme.isCharcoal ? 44 : 32)
            .background(
                shape.fill(primary ? Theme.accentSolid
                                 : (configuration.isPressed ? Theme.accentSoft : Color.clear))
            )
            .overlay(
                shape.strokeBorder(primary ? Theme.accentSolid
                                   : (destructive ? Theme.danger.opacity(0.55) : Theme.hairline),
                                   lineWidth: 1)
            )
            .contentShape(Rectangle())
    }
}

// MARK: - 圆形状态点

/// 状态圆点：实心=进行中/成功，空心=空闲，叉=失败。配文字用，不单靠颜色。
struct StatusDot: View {

    enum Kind { case on, idle, error, done }

    let kind: Kind
    var size: CGFloat = 7

    private var color: Color {
        switch kind {
        case .on: return Theme.accent
        case .idle: return Theme.textSecondary
        case .error: return Theme.danger
        case .done: return Theme.success
        }
    }

    var body: some View {
        Group {
            switch kind {
            case .idle:
                Circle().stroke(color, lineWidth: 1)
            case .on, .done:
                Circle().fill(color)
            case .error:
                ZStack {
                    Circle().fill(color)
                    Text("×")
                        .font(.system(size: size * 1.1, weight: .bold))
                        .foregroundStyle(Theme.pageBackground)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 带圆点的终端状态标签：`● [RUN 2]`。圆点承担状态，方括号承担可读性。
struct TerminalStatusChip: View {

    let text: String
    var kind: StatusDot.Kind = .idle
    var tint: Color?

    var body: some View {
        HStack(spacing: 4) {
            StatusDot(kind: kind)
            Text("[\(text)]")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(tint ?? (kind == .idle ? Theme.textSecondary : Theme.accent))
                .lineLimit(1)
        }
    }
}

// MARK: - 圆形计数徽标

/// 圆形角标：命令列表右侧、Tab 上的数量都用它。
struct CircleBadge: View {

    let value: Int
    var active: Bool = true

    var body: some View {
        Text("\(min(value, 99))")
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(active ? Theme.pageBackground : Theme.textSecondary)
            .frame(minWidth: 18, minHeight: 18)
            .background(
                Circle().fill(active ? Theme.accent : Color.clear)
            )
            .overlay(
                Circle().stroke(active ? Theme.accent : Theme.hairline, lineWidth: 1)
            )
            .opacity(value > 0 ? 1 : 0.35)
    }
}

// MARK: - 自绘 Tab Bar

/// 底部标签：统一用**不带外圈**的线性图标（之前磁力用 bolt.horizontal.circle，
/// 自带一个圆，跟其它裸图标不是一个体系 —— 这就是「闪电 UI 不一套」的根源）。
enum AppTab: Hashable, CaseIterable {
    case home, bt, tools, queue, library, settings, drives

    var title: String {
        switch self {
        case .home: return "导入"
        case .bt: return "磁力"
        case .tools: return "工具"
        case .queue: return "队列"
        case .library: return "资料库"
        case .settings: return "设置"
        case .drives: return "网盘"
        }
    }

    /// 全部裸图标，笔宽一致
    var icon: String {
        switch self {
        case .home: return "square.and.arrow.down"
        case .bt: return "bolt.horizontal"
        case .tools: return "wrench.and.screwdriver"
        case .queue: return "arrow.down"
        case .library: return "folder"
        case .settings: return "gearshape"
        case .drives: return "cloud"
        }
    }
}

struct TerminalTabBar: View {

    @Binding var selection: AppTab
    var queueBadge: Int = 0

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases, id: \.self) { tab in
                Button {
                    selection = tab
                } label: {
                    VStack(spacing: 3) {
                        ZStack {
                            if selection == tab {
                                Circle()
                                    .fill(Theme.accent)
                                    .frame(width: 26, height: 26)
                            }
                            Image(systemName: tab.icon)
                                .font(.system(size: 15, weight: .regular))
                                .foregroundStyle(selection == tab ? Theme.pageBackground : Theme.textSecondary)
                                .frame(height: 26)
                        }
                        Text(tab.title)
                            .font(.system(size: 9, weight: .regular, design: .monospaced))
                            .foregroundStyle(selection == tab ? Theme.accent : Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .overlay(alignment: .top) {
                    if tab == .queue, queueBadge > 0 {
                        Text("\(min(queueBadge, 99))")
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(Theme.pageBackground)
                            .frame(minWidth: 15, minHeight: 15)
                            .background(Circle().fill(Theme.accent))
                            .offset(x: 14, y: -1)
                    }
                }
            }
        }
        .padding(.top, 5)
        .background(Theme.card.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
    }
}

// MARK: - 自绘分段控件

/// 直角分段条：1px 外框 + 选中琥珀块。替掉系统的圆角胶囊 Picker。
struct TerminalSegmented<Value: Hashable>: View {

    struct Option {
        let value: Value
        let label: String
    }

    let options: [Option]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                Button {
                    selection = option.value
                } label: {
                    Text(option.label)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(selection == option.value ? Theme.pageBackground : Theme.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .background(selection == option.value ? Theme.accent : Color.clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .overlay(Rectangle().stroke(Theme.hairline, lineWidth: 1))
    }
}

// MARK: - 终端风分组卡片

/// 设置页 / 工具页共用：方括号标题 + 直角描边卡片 + 可选说明。
/// 替掉系统 Form 的圆角分组 —— 那套跟首页/队列/资料库不是一套语言。
struct TerminalSection<Content: View>: View {

    let title: String?
    let footer: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(Theme.isTerminal ? "[\(title)]" : title)
                    .font(Theme.isTerminal ? .system(.caption, design: .monospaced) : .subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(FlowSurface(radius: Theme.cornerRadius))

            if let footer {
                Text(footer)
                    .font(Theme.isTerminal ? .system(.caption2, design: .monospaced) : .caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 设置页里那些「一行选项 → 跳到下级页」的入口，自己画右箭头，
/// 不依赖 List 的行样式。
struct TerminalNavRow<Destination: View>: View {

    let title: String
    let subtitle: String?
    let icon: String
    @ViewBuilder let destination: Destination

    var body: some View {
        NavigationLink {
            destination
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .light))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(Theme.isTerminal ? .system(.subheadline, design: .monospaced) : .subheadline)
                        .foregroundStyle(Theme.textPrimary)
                    if let subtitle {
                        Text(subtitle)
                            .font(Theme.isTerminal ? .system(.caption2, design: .monospaced) : .caption)
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
