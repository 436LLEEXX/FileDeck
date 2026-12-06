import SwiftUI

struct CharcoalHome: View {
    let onImport: () -> Void
    let onBrowser: () -> Void
    let onHistory: () -> Void
    let onPlatforms: () -> Void

    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var direct: DirectDownloader
    @EnvironmentObject private var bt: BTDownloadManager
    @EnvironmentObject private var work: WorkStore
    @Environment(\.isActiveTab) private var isActive
    @StateObject private var motion = DownloadMotion()
    @State private var inspecting: TransferActivity.Source?

    private var active: [TransferActivity] {
        TransferActivity.snapshot(downloads, direct, bt, work).filter { $0.failure == nil }
    }

    private var primary: TransferActivity? { active.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            header
            Text("工作台")
                .font(.largeTitle.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            importRow
            taskSection
            shortcuts
        }
        .onAppear(perform: updateSampling)
        .onDisappear { motion.stop() }
        .onChange(of: primary?.id) { _, _ in updateSampling() }
        .onChange(of: primary?.received != nil) { _, _ in updateSampling() }
        .onChange(of: isActive) { _, _ in updateSampling() }
        .sheet(isPresented: Binding(get: { inspecting != nil }, set: { if !$0 { inspecting = nil } })) {
            if let item = active.first(where: { $0.id == inspecting }) {
                TransferDetail(item: item) { inspecting = nil }
            } else {
                Button("查看已完成") { inspecting = nil; work.openQueue(.completed) }
                    .buttonStyle(FlowButtonStyle(primary: true))
                    .presentationDetents([.medium])
                    .presentationBackground(Theme.card)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image("FileDeckMark")
                .resizable()
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            Text(Theme.appDisplayName).font(.headline.weight(.semibold))
            Spacer()
            Button(action: onBrowser) {
                Image(systemName: "globe").font(.system(size: 16)).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textSecondary)
            .accessibilityLabel("内置浏览器")
            Menu {
                Button("链接解析与收藏", systemImage: "link") { app.openDownloadWorkspace() }
                Button("导入历史", systemImage: "clock", action: onHistory)
                Button("平台能力", systemImage: "list.bullet.rectangle", action: onPlatforms)
                Button("设置", systemImage: "gearshape") { app.dispatch(.tab("settings")) }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
                    .foregroundStyle(Theme.textSecondary)
            }
            .accessibilityLabel("更多")
        }
    }

    private var importRow: some View {
        HStack(spacing: 8) {
            Button(action: onImport) {
                HStack {
                    Label("导入链接", systemImage: "link")
                    Spacer()
                    Image(systemName: "arrow.right").font(.footnote)
                }
                .frame(minHeight: 48)
            }
            .buttonStyle(FlowButtonStyle(primary: true))
            .accessibilityIdentifier("home-import")
            Button {
                app.dispatch(.tab("bt"))
            } label: {
                MagnetGlyph().frame(width: 24, height: 48)
            }
            .buttonStyle(FlowButtonStyle())
            .accessibilityLabel("磁力与种子")
            .accessibilityIdentifier("home-magnet")
        }
    }

    private var taskSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("任务").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                inlineLink("查看队列") { work.openQueue() }
            }
            if let item = primary {
                Button {
                    inspecting = item.id
                } label: {
                    activity(item)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    work.openQueue()
                } label: {
                    HStack(spacing: 12) {
                        FlowIcon(symbol: "tray", size: 38)
                        Text("暂无进行中的任务")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    .frame(minHeight: 68)
                    .padding(.horizontal, 13)
                    .modifier(FlowSurface())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 0) {
                stat("已完成", icon: "checkmark", count: work.receipts.count) { work.openQueue(.completed) }
                Rectangle().fill(Theme.hairline).frame(width: 1, height: 24)
                stat("待处理", icon: "clock", count: active.filter { !$0.moving }.count) { work.openQueue() }
            }
            .modifier(FlowSurface(radius: 11))
        }
    }

    private func activity(_ item: TransferActivity) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                FlowIcon(symbol: item.icon, size: 26, emphasized: true)
                Text(item.status).font(.caption.weight(.medium)).foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 2)
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Text(item.title).font(.footnote).foregroundStyle(Theme.textPrimary).lineLimit(1)
            if let progress = item.progress, progress.isFinite {
                HStack(alignment: .bottom, spacing: 18) {
                    VStack(alignment: .leading, spacing: 2) {
                        let percent = max(0, min(99, Int(min(1, progress) * 100)))
                        Text("\(percent)%")
                            .font(.system(size: 40, weight: .medium).monospacedDigit())
                            .foregroundStyle(Theme.textPrimary)
                            .contentTransition(.numericText())
                        if item.received != nil && item.moving {
                            Text(item.speed ?? motion.speedLabel)
                                .font(.caption.monospacedDigit()).foregroundStyle(Theme.accent)
                        }
                    }
                    if item.received != nil && item.moving {
                        TransferBars(samples: Array(motion.speedHistory.suffix(12)), height: 46)
                            .frame(maxWidth: 152)
                    }
                }
            }
            WorkProgressTrack(progress: item.progress, moving: item.moving, height: 6)
            if item.metrics != nil || item.remaining != nil {
                HStack {
                    Text(item.metrics ?? "")
                    Spacer(minLength: 8)
                    Text(item.remaining ?? "")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(13)
        .modifier(FlowSurface(radius: 15))
    }

    private func inlineLink(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.footnote)
                Image(systemName: "chevron.right").font(.caption2)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.textSecondary)
    }

    private func stat(_ name: String, icon: String, count: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.caption)
                Text(name).font(.footnote)
                Spacer(minLength: 2)
                Text(count.formatted()).font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(Theme.textPrimary)
            }
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 11)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("常用工具").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                inlineLink("全部工具") { app.dispatch(.tab("tools")) }
            }
            ForEach([ToolKind.imageTargetSize, .videoToGIF, .zipExtract]) { tool in
                Button {
                    work.openTool(tool)
                } label: {
                    HStack(spacing: 9) {
                        FlowIcon(symbol: tool.icon, size: 33)
                        Text(tool.title).font(.subheadline.weight(.medium))
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Theme.textSecondary)
                    }
                    .foregroundStyle(Theme.textPrimary)
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                    .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func updateSampling() {
        motion.stop()
        guard isActive, let item = primary, item.received != nil, item.moving else { return }
        let id = item.id
        motion.start {
            TransferActivity.snapshot(downloads, direct, bt, work).first { $0.id == id }?.received ?? 0
        }
    }
}
