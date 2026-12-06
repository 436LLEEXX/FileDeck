import CloudnWorkspace
import SwiftUI

enum QueueFilter: String, CaseIterable {
    case active = "进行中"
    case completed = "已完成"
    case failed = "失败"
}

struct TransferActivity: Identifiable {
    enum Source: Hashable {
        case platform(UUID), direct(UUID), remote(UUID), magnet(Int), magnetImport(String), local(UUID)
    }

    struct Group {
        let id: UUID
        let title: String
        let source: String
        let directory: String
        let completed: Int
        let total: Int
    }

    var id: Source { source }
    let source: Source
    let title: String
    let icon: String
    let category: String
    let status: String
    var progress: Double? = nil
    var received: Int64? = nil
    var metrics: String? = nil
    var speed: String? = nil
    var remaining: String? = nil
    var failure: String? = nil
    var moving = true
    var folder: Group?
    var canRefreshLink = false
    var delivery: String? = nil

    @MainActor
    static func snapshot(_ downloads: DownloadManager, _ direct: DirectDownloader,
                         _ bt: BTDownloadManager, _ work: WorkStore) -> [TransferActivity] {
        let platform = downloads.jobs.reversed().compactMap { job -> TransferActivity? in
            guard job.state != .completed else { return nil }
            let downloading = job.state == .downloading
            let merging = job.state == .remuxing
            let failure = job.state.isTerminal ? (job.errorMessage ?? job.state.label) : nil
            return TransferActivity(source: .platform(job.id), title: job.displayTitle, icon: "play.rectangle",
                                    category: "\(job.media.platform.displayName) · \(job.quality.shortLabel)",
                                    status: job.isRefreshingSource ? "正在更新下载地址" : job.state.label, progress: downloading ? job.progress : nil,
                                    received: downloading ? job.receivedBytes : nil,
                                    metrics: downloading || merging ? job.byteLabel : nil,
                                    failure: failure, moving: downloading || merging, delivery: "在 FileDeck 内下载和合成")
        }

        let directGroups = Dictionary(grouping: direct.tasks.filter { $0.group != nil }, by: { $0.group!.id })
            .compactMapValues { tasks -> Group? in
                guard let group = tasks.first?.group else { return nil }
                let completed = tasks.count { task in
                    if case .finished = task.state { return true }
                    return false
                }
                return Group(id: group.id, title: group.title, source: group.source, directory: group.directory,
                             completed: completed, total: tasks.count)
            }
        let directItems = direct.tasks.reversed().compactMap { task -> TransferActivity? in
            if case .finished = task.state { return nil }
            var failure: String?
            if case .failed(let message) = task.state { failure = message }
            let running = task.state == .running
            let received = task.receivedBytes > 0 ? MediaToolkit.sizeLabel(task.receivedBytes) : nil
            let metrics = if let received, task.totalBytes > 0 {
                "\(received) / \(MediaToolkit.sizeLabel(task.totalBytes))"
            } else {
                received
            }
            return TransferActivity(source: .direct(task.id), title: task.name, icon: "link", category: task.category,
                                    status: running && task.systemBackground ? "系统后台下载" : (task.detail.isEmpty ? (running ? "下载中" : "待下载") : task.detail),
                                    progress: (running || task.state == .paused) && (task.totalBytes > 0 || task.progress > 0) ? task.progress : nil,
                                    received: running ? task.receivedBytes : nil, metrics: metrics,
                                    failure: failure, moving: running, folder: task.group.flatMap { directGroups[$0.id] })
        }

        let magnets = bt.torrents.reversed().compactMap { torrent -> TransferActivity? in
            let state = torrent.stats
            guard !state.finished else { return nil }
            let pending = bt.pendingSelectionTorrent?.id == torrent.id
            let status = pending ? "待选文件" : bt.transferStatus(torrent)
            let received = Int64(clamping: state.progressBytes)
            let bytes = MediaToolkit.sizeLabel(received)
            let total = state.totalBytes > 0 ? " / \(MediaToolkit.sizeLabel(Int64(clamping: state.totalBytes)))" : ""
            return TransferActivity(source: .magnet(torrent.id), title: torrent.name.isEmpty ? "磁力下载" : torrent.name,
                                    icon: "bolt.horizontal", category: "磁力下载", status: status, progress: state.progress,
                                    received: received, metrics: bytes + total, speed: state.downloadSpeed,
                                    remaining: state.timeRemaining, failure: state.state == "error" ? (state.error ?? "下载失败") : nil,
                                    moving: !pending && state.state != "paused")
        }
        let importing = bt.jobs.map { job in
            TransferActivity(source: .magnetImport(job.id), title: "磁力链接", icon: "bolt.horizontal",
                             category: "磁力下载", status: job.status == "failed" ? "解析失败" : "获取种子信息", failure: job.status == "failed" ? (job.error ?? "解析失败") : nil)
        }

        let local = work.local.compactMap { job -> TransferActivity? in
            if job.phase == .done { return nil }
            let error: String? = if case .failed(let message) = job.phase { message } else { nil }
            return TransferActivity(source: .local(job.id), title: job.title, icon: job.kind.icon,
                                    category: job.kind.title, status: job.status, progress: job.progress,
                                    failure: error, moving: job.phase == .running)
        }
        let remote = FileDeckDownloadServices.transfers.map { transfer in
            let status: String = switch transfer.state {
            case .waiting: "排队中"
            case .downloading: transfer.backgrounded ? "系统后台下载" : "下载中"
            case .paused: "已暂停"
            case .preparing: "正在合并"
            case .failed: "下载失败"
            }
            let running = transfer.state == .downloading || transfer.state == .preparing
            let received = MediaToolkit.sizeLabel(transfer.received)
            let metrics = transfer.total > 0 ? received + " / " + MediaToolkit.sizeLabel(transfer.total) : received
            let folder = transfer.group.map {
                Group(id: $0.id, title: $0.title, source: transfer.source, directory: $0.id.uuidString,
                      completed: $0.completed, total: $0.total)
            }
            return TransferActivity(source: .remote(transfer.id), title: transfer.title, icon: "arrow.down.to.line",
                                    category: transfer.source, status: status, progress: transfer.progress,
                                    received: transfer.received, metrics: metrics,
                                    failure: transfer.state == .failed ? (transfer.error ?? status) : nil,
                                    moving: running, folder: folder, canRefreshLink: transfer.canRefresh,
                                    delivery: (transfer.state == .downloading && !transfer.backgrounded) ? (
                                        transfer.isSingleFile ? "切到后台时，符合条件的分片会交给系统下载"
                                            : "切到后台后可短时继续，重新打开 FileDeck 会接着下载"
                                    ) : nil)
        }

        return (platform + directItems + remote + magnets + importing + local).sorted { $0.moving && !$1.moving }
    }

    @MainActor
    func actions(_ app: AppEnvironment) -> some View {
        HStack(spacing: 12) {
            switch source {
            case .platform(let id):
                if failure != nil {
                    Button("重试") { app.downloads.retry(jobID: id) }
                    Button("移除", role: .destructive) { app.downloads.remove(jobID: id) }
                } else {
                    Button("取消下载", role: .destructive) { app.downloads.cancel(jobID: id) }
                }
            case .direct(let id):
                if failure != nil {
                    if app.directDownloader.tasks.first(where: { $0.id == id })?.browserSession == false {
                        Button("重试") { app.directDownloader.retry(id) }
                    }
                    Button("移除", role: .destructive) { app.directDownloader.dismissFailure(id) }
                } else {
                    if let task = app.directDownloader.tasks.first(where: { $0.id == id }), task.systemBackground {
                        if task.state == .paused {
                            Button("继续") { app.directDownloader.retry(id) }
                        } else if task.state == .running {
                            Button("暂停") { app.directDownloader.pause(id) }
                        }
                    }
                    Button("取消下载", role: .destructive) { app.directDownloader.cancel(id) }
                }
            case .remote(let id):
                if failure != nil {
                    Button("重试") { FileDeckDownloadServices.resume(id) }
                    if canRefreshLink {
                        Button("重新取链") {
                            Task {
                                do { try await FileDeckDownloadServices.refreshLink(id) }
                                catch { app.toast = error.localizedDescription }
                            }
                        }
                    }
                    Button("移除", role: .destructive) { FileDeckDownloadServices.remove(id) }
                } else {
                    if status == "已暂停" {
                        Button("继续") { FileDeckDownloadServices.resume(id) }
                    } else {
                        Button("暂停") { FileDeckDownloadServices.pause(id) }
                    }
                    Button("取消下载", role: .destructive) { FileDeckDownloadServices.remove(id) }
                }
            case .magnet(let id):
                if status == "待选文件" || failure != nil {
                    Button("打开磁力") { app.dispatch(.tab("bt")) }
                } else if moving {
                    Button("暂停") { app.bt.pause(id) }
                } else {
                    Button("继续") { app.bt.resume(id) }
                }
                Button("移除任务", role: .destructive) { app.bt.delete(id, deleteFiles: false) }
            case .magnetImport(let key):
                if failure != nil, app.bt.canRetryJob(key) {
                    Button("重新解析") { app.bt.retryJob(key) }
                }
                Button(failure == nil ? "取消解析" : "移除任务", role: .destructive) { app.bt.forgetJob(key) }
            case .local(let id):
                if failure != nil {
                    Button("移除", role: .destructive) { app.work.removeLocal(id) }
                } else if !moving {
                    Button("取消处理", role: .destructive) { app.work.removeLocal(id) }
                }
            }
        }
        .buttonStyle(FlowButtonStyle())
    }
}

struct QueueView: View {
    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var direct: DirectDownloader
    @EnvironmentObject private var bt: BTDownloadManager
    @EnvironmentObject private var work: WorkStore
    @Environment(\.isActiveTab) private var isActiveTab

    @State private var filter = QueueFilter.active
    @State private var query = ""
    @State private var confirmClear = false
    @State private var detailID: TransferActivity.Source?
    @State private var openedFolders: Set<UUID> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var all: [TransferActivity] { TransferActivity.snapshot(downloads, direct, bt, work) }
    private var active: [TransferActivity] { all.filter { $0.failure == nil } }
    private var failed: [TransferActivity] { all.filter { $0.failure != nil } }
    private var matchingReceipts: [WorkReceipt] {
        work.receipts.filter { matches([$0.title, $0.detail] + $0.paths) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                FlowSearchField(prompt: "搜索任务或文件名", query: $query)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        option(.active, active.count)
                        option(.completed, work.receipts.count)
                        option(.failed, failed.count)
                    }
                }
                if filter == .completed {
                    completionList
                } else {
                    activityList(filter == .active ? active : failed)
                }
            }
            .frame(maxWidth: 600)
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.pageBackground)
        .onAppear(perform: applyRequest)
        .onChange(of: work.queueRequest) { _, _ in applyRequest() }
        .onChange(of: isActiveTab) { _, visible in if visible { applyRequest() } }
        .confirmationDialog("清空完成记录？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空记录", role: .destructive) {
                let count = work.receipts.count
                work.clearHistory()
                downloads.clearFinished()
                direct.clearFinished()
                TransferFeedback.shared.removed(count: count, history: true)
            }
        } message: {
            Text("已保存的文件仍可在「文件」查看。")
        }
        .sheet(isPresented: Binding(get: { detailID != nil }, set: { if !$0 { detailID = nil } })) {
            if let item = all.first(where: { $0.id == detailID }) {
                TransferDetail(item: item) { detailID = nil }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    Text("任务列表已更新").font(.title2.weight(.semibold))
                    Button("查看已完成") {
                        detailID = nil
                        filter = .completed
                    }
                    .buttonStyle(FlowButtonStyle(primary: true))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
                .presentationDetents([.medium])
                .presentationBackground(Theme.card)
            }
        }
    }

    private var header: some View {
        HStack {
            Text("任务")
                .font(.largeTitle.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Menu {
                Button("暂停远程下载", systemImage: "pause") { FileDeckDownloadServices.pauseAll() }
                    .disabled(!all.contains { if case .remote = $0.source { return $0.moving || $0.status == "排队中" }; return false })
                Button("继续远程下载", systemImage: "play") { FileDeckDownloadServices.resumeAll() }
                    .disabled(!all.contains { if case .remote = $0.source { return $0.status == "已暂停" || $0.failure != nil }; return false })
                Button("打开磁力下载", systemImage: "bolt.horizontal") { app.dispatch(.tab("bt")) }
                Button("清空完成记录", systemImage: "trash", role: .destructive) { confirmClear = true }
                    .disabled(work.receipts.isEmpty)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .foregroundStyle(Theme.textSecondary)
            }
            .accessibilityLabel("任务菜单")
        }
    }

    private func option(_ option: QueueFilter, _ count: Int) -> some View {
        FlowFilterChip(title: option.rawValue, count: count, selected: filter == option) { filter = option }
            .accessibilityIdentifier("queue-filter-\(option)")
    }

    @ViewBuilder
    private var completionList: some View {
        if matchingReceipts.isEmpty {
            EmptyHint(title: query.isEmpty ? "暂无完成记录" : "没有找到任务",
                      detail: query.isEmpty ? "下载和处理完成后，可从这里定位文件。" : "试试文件名或任务名称。",
                      systemImage: "checkmark.circle")
        } else {
            LazyVStack(spacing: 0) {
                ForEach(matchingReceipts) { receipt in
                    receiptRow(receipt)
                }
            }
        }
    }

    @ViewBuilder
    private func activityList(_ items: [TransferActivity]) -> some View {
        let visible = items.filter { matches([$0.title, $0.category, $0.status, $0.folder?.title ?? ""]) }
        if visible.isEmpty {
            EmptyHint(title: query.isEmpty ? (filter == .failed ? "暂无失败任务" : "暂无进行中的任务") : "没有找到任务",
                      detail: query.isEmpty && filter == .active ? "导入链接或选一个工具开始。" : "",
                      systemImage: filter == .failed ? "exclamationmark.circle" : "tray")
        } else {
            let folders = Dictionary(grouping: visible.filter { $0.folder != nil }, by: { $0.folder!.id })
            let first = Set(folders.values.compactMap { $0.first?.id })
            LazyVStack(spacing: 10) {
                ForEach(visible) { item in
                    if let folder = item.folder, let members = folders[folder.id] {
                        if first.contains(item.id) { transferFolder(folder, members: members) }
                    } else {
                        activityRow(item)
                    }
                }
            }
        }
    }

    private func transferFolder(_ folder: TransferActivity.Group, members: [TransferActivity]) -> some View {
        let opened = openedFolders.contains(folder.id) || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    if !openedFolders.insert(folder.id).inserted { openedFolders.remove(folder.id) }
                }
            } label: {
                HStack(spacing: 11) {
                    FlowIcon(symbol: "folder", emphasized: true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(folder.title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(2)
                        Text(filter == .failed ? "\(folder.source) · \(members.count) 个文件失败"
                             : "\(folder.source) · \(folder.completed) / \(folder.total) 已保存")
                            .font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(opened ? 90 : 0))
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(13)
                .frame(minHeight: 58)
                .modifier(FlowSurface())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("queue-folder:" + folder.directory)
            .accessibilityValue(opened ? "已展开" : "已折叠")
            if opened {
                ForEach(members) { activityRow($0).padding(.leading, 12) }
            }
        }
    }

    private func activityRow(_ item: TransferActivity) -> some View {
        Button { detailID = item.id } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    FlowIcon(symbol: item.icon, emphasized: item.failure == nil)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text(item.category).font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer(minLength: 2)
                    Image(systemName: "arrow.up.right")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                if let error = item.failure {
                    Text(error).font(.footnote).foregroundStyle(Theme.danger).lineLimit(3)
                } else {
                    WorkProgressReadout(status: item.status, progress: item.progress,
                                        secondary: [item.metrics, item.speed, item.remaining].compactMap { $0 }.joined(separator: " · "),
                                        moving: item.moving)
                }
            }
            .padding(14)
            .foregroundStyle(Theme.textPrimary)
            .modifier(FlowSurface())
        }
        .buttonStyle(.plain)
    }

    private func receiptRow(_ receipt: WorkReceipt) -> some View {
        let found = work.available(receipt.paths)
        let zip = found.first { work.paths.url($0).flatMap(ArchiveTool.suffix) != nil }
        return HStack(spacing: 9) {
            Button {
                work.locate(title: receipt.title, paths: found, expandArchive: receipt.archive ?? zip)
            } label: {
                HStack(spacing: 10) {
                    FlowIcon(symbol: receipt.source.icon, size: 34)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(receipt.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(2)
                        Text(found.isEmpty ? "文件已移走或删除" : "\(receipt.detail) · \(receipt.finished.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    if !found.isEmpty {
                        Image(systemName: "folder")
                            .font(.footnote)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .frame(minHeight: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(found.isEmpty)
            .accessibilityHint(found.isEmpty ? "" : "在文件中查看")
            .accessibilityIdentifier("task-receipt-\(receipt.id)")
            if let zip { ZipShortcut(archive: zip, title: receipt.title) }
            Menu {
                Button("移除记录", systemImage: "trash", role: .destructive) { work.forget(receipt) }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.footnote)
                    .frame(width: 44, height: 44)
                    .foregroundStyle(Theme.textSecondary)
            }
            .accessibilityLabel("管理记录")
        }
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private func matches(_ items: [String]) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || items.contains { $0.localizedStandardContains(term) }
    }

    private func applyRequest() {
        guard isActiveTab, let request = work.queueRequest else { return }
        filter = request
        query = ""
        work.queueRequest = nil
    }
}

struct ZipShortcut: View {
    let archive: String
    let title: String
    var showResults: (() -> Void)? = nil

    @EnvironmentObject private var work: WorkStore

    @State private var askingPassword = false
    @State private var password = ""

    var body: some View {
        if let extracting = work.activeExtraction(for: archive) {
            Button(extracting.phase == .queued ? "待解压" : "解压中") { work.openQueue() }
                .buttonStyle(FlowButtonStyle())
        } else if let result = work.extraction(for: archive) {
            Button("产物") {
                if let showResults {
                    showResults()
                } else {
                    work.locate(title: title, paths: [archive] + result.paths, expandArchive: archive)
                }
            }
            .buttonStyle(FlowButtonStyle())
            .accessibilityLabel("查看解压产物")
        } else if let file = work.paths.url(archive) {
            Button("解压") { password = ""; askingPassword = true }
                .buttonStyle(FlowButtonStyle())
                .accessibilityLabel("解压 \(file.lastPathComponent)")
                .alert("解压压缩包", isPresented: $askingPassword) {
                    SecureField("解压密码（如有）", text: $password)
                    Button("解压") {
                        var options = ToolOptions()
                        options.archivePassword = password
                        password = ""
                        work.start(.zipExtract, inputs: [file], options: options)
                    }
                    Button("取消", role: .cancel) { password = "" }
                }
        }
    }
}

struct TransferDetail: View {
    let item: TransferActivity
    let close: () -> Void

    @EnvironmentObject private var app: AppEnvironment
    @StateObject private var motion = DownloadMotion()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("任务详情").font(.title2.weight(.semibold))
                    Spacer()
                    Button(action: close) {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }
                HStack(spacing: 10) {
                    FlowIcon(symbol: item.icon, emphasized: true)
                    Text(item.category).font(.footnote).foregroundStyle(Theme.textSecondary)
                }
                Text(item.title).font(.title3.weight(.semibold))
                if let failure = item.failure {
                    Text(failure).foregroundStyle(Theme.danger)
                } else {
                    if let progress = item.progress {
                        Text("\(min(99, Int(max(0, min(1, progress)) * 100)))%")
                            .font(.system(size: 44, weight: .medium).monospacedDigit())
                    }
                    WorkProgressReadout(status: item.status, progress: item.progress, secondary: item.metrics,
                                        moving: item.moving, showsPercent: false)
                    if let delivery = item.delivery {
                        Text(delivery).font(.footnote).foregroundStyle(Theme.textSecondary)
                    }
                    if item.moving, item.received != nil {
                        HStack {
                            Text("下载速度 · 最近 12 秒").foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Text(item.speed ?? motion.speedLabel).foregroundStyle(Theme.accent).monospacedDigit()
                        }
                        .font(.caption)
                        TransferBars(samples: Array(motion.speedHistory.suffix(15)))
                    }
                    if let remaining = item.remaining {
                        LabeledContent("预计剩余", value: remaining).font(.footnote)
                    }
                }
                item.actions(app)
            }
            .frame(maxWidth: 580, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.card)
        .onAppear {
            if item.received != nil {
                let id = item.id
                motion.start {
                    TransferActivity.snapshot(app.downloads, app.directDownloader, app.bt, app.work)
                        .first { $0.id == id }?.received ?? 0
                }
            }
        }
        .onDisappear { motion.stop() }
    }
}
