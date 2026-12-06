import SwiftUI

/// 桌面式首页。
///
/// 设计依据（Apple HIG + 配色方案技能）：
/// - 内容层用**实色**卡片，不叠毛玻璃；材质只留给导航/工具栏。
/// - 一屏只有 靛青（主色）+ 琥珀（唯一强调）+ 中性 三个色相，
///   方块不再一格一色，靠自绘线性图标 + 文字区分。
/// - 点击目标 ≥44pt，按压反馈 scale(0.97)，弹簧为临界阻尼。
/// - 状态一律「图标 + 文字 + 颜色」三重表达，不只靠颜色。
/// - 渐进式披露：经典导入面板收进 sheet，默认路径一步可见。
struct DesktopHomeView: View {

    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var direct: DirectDownloader
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var settings: AppSettings
    @StateObject private var motion = DownloadMotion()

    let onOpenImport: () -> Void
    let onOpenBrowser: () -> Void
    let onSwitchTab: (String) -> Void

    private struct Tile: Identifiable {
        let id = UUID()
        let title: String
        let icon: LinearIconKind
        let action: TileAction
    }

    private enum TileAction {
        case importSheet
        case tab(String)
        case browser
        case clipboard
        case pasteMagnet
    }

    private var tiles: [Tile] {
        [
            Tile(title: "导入链接", icon: .download, action: .importSheet),
            Tile(title: "磁力种子", icon: .magnet, action: .tab("bt")),
            Tile(title: "内置浏览器", icon: .browser, action: .browser),
            Tile(title: "资料库", icon: .folder, action: .tab("library")),
            Tile(title: "下载队列", icon: .queue, action: .tab("queue")),
            Tile(title: "设置", icon: .settings, action: .tab("settings")),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            statusCard
            mainAction
            sectionLabel("功能")
            tileGrid
            sectionLabel("快捷指令")
            shortcutGrid
            sectionLabel("下载活动")
            activityCard
        }
        .task {
            motion.start { [weak direct, weak downloads] in
                let a = direct?.tasks.reduce(Int64(0)) { $0 + $1.receivedBytes } ?? 0
                let b = downloads?.jobs.reduce(Int64(0)) { $0 + $1.receivedBytes } ?? 0
                return a + b
            }
        }
        .onDisappear { motion.stop() }
    }

    // MARK: - 状态卡

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(greeting)
                        .font(.footnote)
                        .foregroundStyle(Theme.textSecondary)
                    Text(Theme.appDisplayName)
                        .font(.largeTitle.weight(.regular))
                        .foregroundStyle(Theme.textPrimary)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 5) {
                        LinearIcon(kind: .download, size: 15, color: Theme.accent)
                        Text("\(activeCount)")
                            .font(.title2.weight(.medium).monospacedDigit())
                    }
                    Text("正在下载")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }

            HStack(spacing: 10) {
                metric(label: "实时速度", value: activeCount > 0 ? motion.speedLabel : "空闲", icon: .waveform)
                metric(label: "今日完成", value: "\(finishedCount) 个文件", icon: .check)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Theme.hairline.opacity(0.5), lineWidth: 0.5)
        )
    }

    private func metric(label: String, value: String, icon: LinearIconKind) -> some View {
        HStack(spacing: 8) {
            LinearIcon(kind: icon, size: 16, color: Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                Text(value)
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
    }

    // MARK: - 主按钮（全屏唯一实心主色块）

    private var mainAction: some View {
        Button(action: onOpenImport) {
            HStack(spacing: 10) {
                LinearIcon(kind: .paste, size: 20, color: .white)
                Text("粘贴链接并识别")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                LinearIcon(kind: .sparkles, size: 18, color: Theme.amber)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Theme.accentSolid, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        }
        .buttonStyle(TilePressStyle())
    }

    // MARK: - 功能网格

    private var tileGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 14) {
            ForEach(tiles) { tile in
                Button {
                    perform(tile.action)
                } label: {
                    VStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                                .fill(Theme.card)
                            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                                .stroke(Theme.hairline.opacity(0.55), lineWidth: 0.5)
                            LinearIcon(kind: tile.icon, size: 30, color: Theme.accent)
                        }
                        .frame(height: 76)
                        Text(tile.title)
                            .font(.footnote)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(TilePressStyle())
                .accessibilityLabel(tile.title)
            }
        }
    }

    // MARK: - 快捷指令方格

    private var shortcutGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2), spacing: 10) {
            shortcut(title: "保存链接", subtitle: "粘贴后自动解析", icon: .link) { onOpenImport() }
            shortcut(title: "磁力下载", subtitle: "复制磁力后一键解析", icon: .bolt) { app.dispatch(.paste) }
            shortcut(title: "读剪贴板", subtitle: "一键丢进来", icon: .paste) { app.dispatch(.paste) }
            shortcut(title: "打开网盘", subtitle: "带起始地址", icon: .browser) { onOpenBrowser() }
        }
    }

    private func shortcut(title: String, subtitle: String, icon: LinearIconKind,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Theme.accentSoft)
                    LinearIcon(kind: icon, size: 17, color: Theme.accent)
                }
                .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                    .stroke(Theme.hairline.opacity(0.5), lineWidth: 0.5)
            )
        }
        .buttonStyle(TilePressStyle())
    }

    // MARK: - 下载活动（进度环 + 液体填充 + 速度曲线）

    private var activityCard: some View {
        let item = activeItem
        return HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Theme.field)
                LiquidFill(progress: item.progress, tint: Theme.accent)
                    .clipShape(Circle())
                ProgressRing(progress: item.progress, size: 62, tint: Theme.accent)
            }
            .frame(width: 62, height: 62)

            VStack(alignment: .leading, spacing: 5) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    LinearIcon(kind: item.done ? .check : .waveform, size: 12,
                               color: item.done ? Theme.success : Theme.textSecondary)
                    Text(item.detail)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                SpeedSparkline(history: motion.speedHistory, tint: Theme.accent, height: 26)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .stroke(Theme.hairline.opacity(0.5), lineWidth: 0.5)
        )
    }

    // MARK: - 辅助

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.textSecondary)
            .padding(.leading, 2)
    }

    private func perform(_ action: TileAction) {
        switch action {
        case .importSheet: onOpenImport()
        case .tab(let name): onSwitchTab(name)
        case .browser: onOpenBrowser()
        case .clipboard, .pasteMagnet: app.dispatch(.paste)
        }
    }

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<11: return "早上好，老薛"
        case 11..<18: return "下午好，老薛"
        default: return "晚上好，老薛"
        }
    }

    private var activeCount: Int {
        direct.tasks.filter { if case .running = $0.state { return true }; return false }.count
            + downloads.jobs.filter { $0.state == .downloading || $0.state == .remuxing }.count
    }

    private var finishedCount: Int {
        direct.tasks.filter { if case .finished = $0.state { return true }; return false }.count
            + downloads.jobs.filter { $0.state == .completed }.count
    }

    private struct Activity {
        let title: String
        let detail: String
        let progress: Double
        let done: Bool
    }

    private var activeItem: Activity {
        if let task = direct.tasks.first(where: {
            if case .running = $0.state { return true }; return false
        }) {
            return Activity(title: task.name,
                            detail: "分段 \(settings.segmentCount) · \(motion.speedLabel)",
                            progress: task.progress, done: false)
        }
        if let job = downloads.jobs.first(where: { $0.state == .downloading || $0.state == .remuxing }) {
            return Activity(title: job.displayTitle,
                            detail: job.byteLabel + " · " + motion.speedLabel,
                            progress: job.progress ?? 0, done: false)
        }
        if let last = direct.tasks.last(where: {
            if case .finished = $0.state { return true }; return false
        }) {
            return Activity(title: last.name, detail: "已完成 · 保存在资料库", progress: 1, done: true)
        }
        return Activity(title: "暂无下载", detail: "粘贴链接或打开网页嗅探", progress: 0, done: false)
    }
}

/// 按压反馈：按下即缩放，100ms 缓出，可打断。
struct TilePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
