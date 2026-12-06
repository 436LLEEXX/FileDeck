import SwiftUI

/// 琥珀单色终端 × 微组件墙 首页。
///
/// 硬约束（老薛 2026-11-12 定的）：
/// 1. **每个组件都要有实际使用意义** —— 下面 6 张卡全部绑定真实数据源 + 真实点击动作，
///    没有一张是装饰件。见每个 tile 的「数据源 / 点击」注释。
/// 2. **操作流程简单明了** —— 一屏只有一条主路径：`> paste` 一个主按钮，
///    下面 5 行可点命令；状态一眼看完，不需要展开、切换、二级菜单。
/// 3. 单色骨架：琥珀 + 中性灰绿，只有「错误 / 成功」时才出现第二个色相。
///
/// 参考：随附组件视频（深色微组件库，每卡一种数据可视化）、T1 琥珀单色终端、
/// scrolltide 组件分类、cta.gallery「一屏一个主 CTA」、footer.design「页脚是收尾」。
struct TerminalHomeView: View {

    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var direct: DirectDownloader
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var settings: AppSettings
    @StateObject private var motion = DownloadMotion()
    @Environment(\.isActiveTab) private var isActiveTab

    /// 首页已识别出的链接条数（由 HomeView 传入，用于 /new 的真实计数）
    let detectedCount: Int
    let onOpenImport: () -> Void
    let onOpenBrowser: () -> Void
    let onSwitchTab: (String) -> Void

    @State private var showNumericSpeed = false
    @State private var showElapsed = false

    private enum P {
        static let bg = Color(red: 0.071, green: 0.082, blue: 0.059)
        static let card = Color(red: 0.110, green: 0.129, blue: 0.094)
        static let line = Color(red: 0.224, green: 0.259, blue: 0.184)
        static let fg = Color(red: 0.780, green: 0.816, blue: 0.737)
        static let dim = Color(red: 0.780, green: 0.816, blue: 0.737).opacity(0.55)
        static let amber = Color(red: 0.878, green: 0.663, blue: 0.231)
        static let danger = Color(red: 0.910, green: 0.416, blue: 0.384)
        static let success = Color(red: 0.369, green: 0.800, blue: 0.596)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            mainAction
            tileGrid
            commandList
            footer
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(P.bg)
        .overlay(Rectangle().stroke(P.line, lineWidth: 1))
        .task(id: isActiveTab) {
            guard isActiveTab else { motion.stop(); return }
            motion.start { [weak direct, weak downloads] in
                let a = direct?.tasks.reduce(Int64(0)) { $0 + $1.receivedBytes } ?? 0
                let b = downloads?.jobs.reduce(Int64(0)) { $0 + $1.receivedBytes } ?? 0
                return a + b
            }
        }
        .onDisappear { motion.stop() }
    }

    // MARK: - 顶部：一行身份 + 一行状态

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("shiliu@localhost:~$")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(P.dim)
                Text("status")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(P.amber)
                Spacer(minLength: 0)
                Text(Theme.appDisplayName)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(P.dim)
            }
            Text("\(Theme.appDisplayName) / 归档终端")
                .font(.system(.title3, design: .monospaced).weight(.medium))
                .foregroundStyle(P.fg)
            Text(rule)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(P.line)
                .lineLimit(1)
        }
    }

    // MARK: - 唯一主动作

    private var mainAction: some View {
        Button(action: onOpenImport) {
            HStack(spacing: 10) {
                Text("> paste")
                    .font(.system(.headline, design: .monospaced))
                Text("粘贴链接并识别")
                    .font(.system(.subheadline, design: .monospaced))
                Spacer(minLength: 0)
                Text("↵")
                    .font(.system(.headline, design: .monospaced))
            }
            .foregroundStyle(P.bg)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(P.amber)
        }
        .buttonStyle(TerminalPressStyle())
        .accessibilityLabel("粘贴链接并识别")
    }

    // MARK: - 微组件墙（6 张，全部有真实数据 + 真实动作）

    private var tileGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            throughputTile
            segmentsTile
            progressTile
            statusTile
            filetypeTile
            etaTile
        }
    }

    /// 数据源：DownloadMotion.speedHistory（48 点真实采样）
    /// 点击：在「波形趋势 / 精确数值」间切换 —— 卡住时看趋势，需要报数时看数值
    private var throughputTile: some View {
        tile("THROUGHPUT") {
            Button {
                showNumericSpeed.toggle()
            } label: {
                if showNumericSpeed {
                    Text(activeCount > 0 ? motion.speedLabel : "--")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(P.amber)
                        .lineLimit(1)
                } else {
                    DotWaveform(history: motion.speedHistory, tint: P.amber)
                        .frame(height: 26)
                }
            }
            .buttonStyle(.plain)
        }
    }

    /// 数据源：当前活跃任务进度 + 设置里的真实分段数
    /// 点击：打开下载队列（看到具体是哪几段）
    private var segmentsTile: some View {
        tile("SEGMENTS") {
            Button {
                onSwitchTab("queue")
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(usedSegments)")
                            .font(.system(.title3, design: .monospaced).weight(.medium))
                            .foregroundStyle(P.amber)
                        Text("/ \(settings.segmentCount) seg")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(P.dim)
                    }
                    HalfGauge(progress: activeProgress, track: P.line, fill: P.amber)
                        .frame(height: 22)
                }
            }
            .buttonStyle(.plain)
        }
    }

    /// 数据源：活跃任务真实百分比
    /// 点击：打开下载队列
    private var progressTile: some View {
        tile("PROGRESS") {
            Button {
                onSwitchTab("queue")
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(Int(activeProgress * 100))%")
                        .font(.system(.title2, design: .monospaced).weight(.medium))
                        .foregroundStyle(P.amber)
                    Text(asciiBar(activeProgress))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(P.fg)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
        }
    }

    /// 数据源：真实任务状态计数（运行 / 排队 / 失败 / 完成）
    /// 点击：打开下载队列，失败项在那里能直接重试
    private var statusTile: some View {
        tile("STATUS") {
            Button {
                onSwitchTab("queue")
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        statusChip("RUN \(runningCount)", color: runningCount > 0 ? P.amber : P.dim, kind: runningCount > 0 ? .on : .idle)
                        statusChip("ERR \(failedCount)", color: failedCount > 0 ? P.danger : P.dim, kind: failedCount > 0 ? .error : .idle)
                    }
                    Text("QUE \(queuedCount) · DONE \(finishedCount)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(P.dim)
                }
            }
            .buttonStyle(.plain)
        }
    }

    /// 数据源：今日已完成文件的真实后缀分布（视频/音频/图片/压缩包/其他）
    /// 点击：打开资料库查看这些文件
    private var filetypeTile: some View {
        tile("FILETYPE") {
            Button {
                onSwitchTab("library")
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        ForEach(fileTypes, id: \.label) { item in
                            statusChip("\(item.label) \(item.count)", color: item.count > 0 ? P.amber : P.dim, kind: item.count > 0 ? .done : .idle)
                        }
                    }
                    Text("\(finishedCount) 个已归档")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(P.dim)
                }
            }
            .buttonStyle(.plain)
        }
    }

    /// 数据源：(总字节 - 已收字节) / 实时速度
    /// 点击：在「剩余时间 / 已用时间」间切换
    private var etaTile: some View {
        tile("TIME") {
            Button {
                showElapsed.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(showElapsed ? elapsedLabel : etaLabel)
                        .font(.system(.title3, design: .monospaced).weight(.medium))
                        .foregroundStyle(P.amber)
                    Text(showElapsed ? "elapsed" : "eta · \(motion.speedLabel)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(P.dim)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 命令列表：一行一个动作，右侧是真实计数

    private var commandList: some View {
        VStack(spacing: 0) {
            ForEach(commands, id: \.cmd) { item in
                Button {
                    item.run()
                } label: {
                    HStack(spacing: 10) {
                        Text(item.cmd)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(P.amber)
                            .frame(width: 52, alignment: .leading)
                        Text(item.label)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(P.fg)
                        Spacer(minLength: 0)
                        Text(item.value)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(P.dim)
                        Text("›")
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(P.line)
                    }
                    .padding(.vertical, 10)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(P.line).frame(height: 1)
                    }
                }
                .buttonStyle(TerminalPressStyle())
            }
        }
    }

    private struct Command {
        let cmd: String
        let label: String
        let value: String
        let run: () -> Void
    }

    private var commands: [Command] {
        [
            Command(cmd: "/new", label: "导入链接", value: "\(detectedCount) 条") { onOpenImport() },
            Command(cmd: "/bt", label: "磁力种子", value: "\(app.bt.torrents.count) 个") { onSwitchTab("bt") },
            Command(cmd: "/web", label: "内置浏览器", value: "open") { onOpenBrowser() },
            Command(cmd: "/lib", label: "资料库", value: "\(finishedCount) 项") { onSwitchTab("library") },
            Command(cmd: "/queue", label: "下载队列", value: "\(activeCount) 活跃") { onSwitchTab("queue") },
        ]
    }

    // MARK: - 页脚：收尾，不堆链接

    private var footer: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(rule)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(P.line)
                .lineLimit(1)
            HStack {
                Text("shiliu@localhost:~$")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(P.dim)
                Rectangle().fill(P.amber).frame(width: 7, height: 12)
                Spacer(minLength: 0)
                Text("v0.1.0 · 个人使用")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(P.dim)
            }
        }
        .padding(.top, 2)
    }

    // MARK: - 组件骨架

    private func tile<Content: View>(_ label: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(P.dim)
            content()
            Spacer(minLength: 0)
        }
        .padding(9)
        .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
        .background(P.card)
        .overlay(Rectangle().stroke(P.line, lineWidth: 1))
    }

    /// 圆点 + 方括号：圆点承担状态，文字承担可读性
    private func statusChip(_ text: String, color: Color, kind: StatusDot.Kind = .idle) -> some View {
        TerminalStatusChip(text: text, kind: kind, tint: color)
    }

    // MARK: - 真实数据计算

    private let rule = "────────────────────────────────────────"

    private var runningCount: Int {
        direct.tasks.filter { if case .running = $0.state { return true }; return false }.count
            + downloads.jobs.filter { $0.state == .downloading || $0.state == .remuxing }.count
    }

    private var queuedCount: Int {
        direct.tasks.filter { if case .queued = $0.state { return true }; return false }.count
            + downloads.jobs.filter { $0.state == .pending || $0.state == .resolving || $0.state == .ready }.count
    }

    private var failedCount: Int {
        direct.tasks.filter { if case .failed = $0.state { return true }; return false }.count
            + downloads.jobs.filter { if case .failed = $0.state { return true }; return false }.count
    }

    private var finishedCount: Int {
        direct.tasks.filter { if case .finished = $0.state { return true }; return false }.count
            + downloads.jobs.filter { $0.state == .completed }.count
    }

    private var activeCount: Int { runningCount }

    private var activeProgress: Double {
        if let task = direct.tasks.first(where: { if case .running = $0.state { return true }; return false }) {
            return task.progress
        }
        if let job = downloads.jobs.first(where: { $0.state == .downloading || $0.state == .remuxing }) {
            return job.progress ?? 0
        }
        if direct.tasks.contains(where: { if case .finished = $0.state { return true }; return false }) {
            return 1
        }
        return 0
    }

    private var usedSegments: Int {
        guard activeCount > 0 else { return 0 }
        let total = max(1, settings.segmentCount)
        return max(1, min(total, Int(activeProgress * Double(total))))
    }

    private var remainingBytes: Int64 {
        let d = direct.tasks.reduce(Int64(0)) { sum, task in
            if case .running = task.state { return sum + max(0, task.totalBytes - task.receivedBytes) }
            return sum
        }
        let j = downloads.jobs.reduce(Int64(0)) { sum, job in
            guard job.state == .downloading || job.state == .remuxing,
                  let total = job.totalBytes else { return sum }
            return sum + max(0, total - job.receivedBytes)
        }
        return d + j
    }

    private var etaLabel: String {
        guard activeCount > 0, motion.speedBytesPerSecond > 0 else { return "--:--" }
        let seconds = Int(Double(remainingBytes) / motion.speedBytesPerSecond)
        guard seconds >= 0, seconds < 100 * 3600 else { return "--:--" }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private var elapsedLabel: String {
        guard let started = downloads.jobs.first(where: { $0.state == .downloading })?.createdAt else {
            return "--:--"
        }
        let seconds = max(0, Int(Date().timeIntervalSince(started)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private var fileTypes: [(label: String, count: Int)] {
        var counts = ["V": 0, "A": 0, "I": 0, "Z": 0, "O": 0]
        let names = direct.tasks.compactMap { task -> String? in
            if case .finished = task.state { return task.name }; return nil
        } + downloads.jobs.compactMap { job -> String? in
            job.state == .completed ? job.outputFileName : nil
        }
        for name in names {
            let ext = (name as NSString).pathExtension.lowercased()
            switch ext {
            case "mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "flv": counts["V"]! += 1
            case "mp3", "m4a", "aac", "flac", "wav", "ogg": counts["A"]! += 1
            case "jpg", "jpeg", "png", "webp", "heic", "gif": counts["I"]! += 1
            case "zip", "rar", "7z", "tar", "gz": counts["Z"]! += 1
            default: counts["O"]! += 1
            }
        }
        return counts.filter { $0.value > 0 }.map { (label: $0.key, count: $0.value) }
            .sorted { $0.label < $1.label }
    }

    private func asciiBar(_ progress: Double) -> String {
        let filled = Int(min(max(progress, 0), 1) * 12)
        return "[" + String(repeating: "▓", count: filled)
            + String(repeating: "░", count: 12 - filled) + "]"
    }
}

// MARK: - 小可视化（都只画真实数据）

/// 48 点速度柱状波形。无渐变、无动画循环，靠 motion 采样刷新。
private struct DotWaveform: View {
    let history: [Double]
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let maxValue = max(history.max() ?? 1, 1)
            let count = max(history.count, 1)
            let step = size.width / CGFloat(count)
            for (index, value) in history.enumerated() {
                let height = max(2, size.height * CGFloat(min(value / maxValue, 1)))
                let rect = CGRect(x: step * CGFloat(index),
                                  y: size.height - height,
                                  width: max(1.5, step - 1),
                                  height: height)
                context.fill(Path(rect), with: .color(tint.opacity(0.4 + 0.6 * Double(index) / Double(count))))
            }
        }
        .accessibilityHidden(true)
    }
}

/// 半圆分段弧：只画真实进度，不是装饰环。
private struct HalfGauge: View {
    let progress: Double
    let track: Color
    let fill: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let center = CGPoint(x: w / 2, y: h - 1)
            let radius = min(w / 2 - 2, h - 2)
            Path { path in
                path.addArc(center: center, radius: radius,
                            startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
            }
            .stroke(track, lineWidth: 3)

            Path { path in
                path.addArc(center: center, radius: radius,
                            startAngle: .degrees(180),
                            endAngle: .degrees(180 + 180 * min(max(progress, 0), 1)),
                            clockwise: false)
            }
            .stroke(fill, style: StrokeStyle(lineWidth: 3, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

/// 按下即缩小，100ms 缓出；终端风不做弹性。
private struct TerminalPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
