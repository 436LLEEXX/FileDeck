import SwiftUI
import UniformTypeIdentifiers

/// 磁力 / 种子下载视图：导入入口 + 任务列表 + 边下边播。
struct BTView: View {

    @EnvironmentObject private var bt: BTDownloadManager

    @State private var showMagnetSheet = false
    @State private var showFilePicker = false
    @State private var magnetText = ""
    /// 调试用：BS_AUTOPLAY=1 时自动播第一个任务的第一个文件（验证 VLC 渲染链路）
    @State private var autoPlayTarget: BTPlayTarget?

    var body: some View {
        NavigationStack {
            Group {
                if bt.ready {
                    if bt.torrents.isEmpty && bt.jobs.isEmpty {
                        emptyState
                    } else {
                        taskList
                    }
                } else if let error = bt.errorMessage {
                    errorState(error)
                } else {
                    placeholder
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.pageBackground.ignoresSafeArea())
            .navigationTitle("磁力 / 种子")
            .toolbarBackground(Theme.pageBackground, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            magnetText = ""
                            showMagnetSheet = true
                        } label: {
                            Label("粘贴磁力链接", systemImage: "link")
                        }
                        Button {
                            showFilePicker = true
                        } label: {
                            Label("选择 .torrent 文件", systemImage: "doc")
                        }
                    } label: {
                        CircleIconLabel(icon: "plus", size: 32)
                    }
                }
            }
            .sheet(isPresented: $showMagnetSheet) {
                magnetSheet
            }
            // 新任务元数据就绪：先勾选文件，确认后才开始下载
            .sheet(item: $bt.pendingSelectionTorrent) { torrent in
                BTSelectionSheet(torrent: torrent)
                    .environmentObject(bt)
            }
            .alert("磁力 / 种子", isPresented: Binding(
                get: { bt.ready && bt.errorMessage != nil },
                set: { if !$0 { bt.errorMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(bt.errorMessage ?? "")
            }
            .fileImporter(
                isPresented: $showFilePicker,
                allowedContentTypes: [.data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    bt.addTorrentFile(url)
                }
            }
            .onAppear { bt.ensureEngine() }
            // 调试用：BS_AUTOPLAY=1 时自动播第一个任务的第一个文件（验证 VLC 渲染链路）
            .videoPlayer(item: $autoPlayTarget) { ($0.url, $0.name) }
            .task {
                guard ProcessInfo.processInfo.environment["BS_AUTOPLAY"] == "1" else { return }
                dlog("自动播放钩子已触发")
                for _ in 0..<20 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if let torrent = bt.torrents.first,
                       let file = bt.files(for: torrent.id).first,
                       let url = bt.playURL(torrentId: torrent.id, fileId: file.id) {
                        dlog("自动播放：\(file.name)")
                        autoPlayTarget = BTPlayTarget(url: url, name: file.name)
                        return
                    }
                }
                dlog("没找到可播文件")
            }
        }
    }

    // MARK: - 子视图

    private var placeholder: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("正在启动下载引擎…")
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
            Text("通常几秒内完成。若弹出「本地网络」权限请点允许，否则找不到节点。")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
    }

    /// 引擎起不来时明确告诉用户原因，而不是一直转圈
    private func errorState(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 42))
                .foregroundStyle(Theme.warning)
            Text("下载引擎没能启动")
                .font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
            Button {
                bt.retryEngine()
            } label: {
                Label("重试", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(Theme.prominentText)
            .tint(Theme.accent)
            .padding(.top, 4)
        }
        .padding(24)
    }

    private var emptyState: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 12) {
                    HStack(spacing: 9) {
                        MagnetGlyph().frame(width: 28, height: 28)
                        Text("节点连接").font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                        Spacer(minLength: 8)
                        Label(bt.canListen ? "监听正常" : "仅主动连接",
                              systemImage: bt.canListen ? "circle.fill" : "exclamationmark.circle")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(bt.canListen ? Theme.success : Theme.warning)
                    }

                    RadarView(peers: totalPeers, listening: bt.canListen)
                        .frame(maxWidth: .infinity)
                }
                .padding(16)
                .modifier(FlowSurface(radius: 14))

                VStack(alignment: .leading, spacing: 6) {
                    Text("暂无磁力任务").font(.headline).foregroundStyle(Theme.textPrimary)
                    Text("导入磁力链接或种子，解析后可选择要下载的文件。")
                        .font(.footnote).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { magnetImportButton; seedImportButton }
                    VStack(spacing: 8) { magnetImportButton; seedImportButton }
                }
            }
            .padding(18)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
    }

    private var magnetImportButton: some View {
        Button {
            magnetText = ""
            showMagnetSheet = true
        } label: {
            Label("导入磁力链接", systemImage: "link").frame(maxWidth: .infinity)
        }
        .buttonStyle(FlowButtonStyle(primary: true))
    }

    private var seedImportButton: some View {
        Button {
            showFilePicker = true
        } label: {
            Label("选择种子", systemImage: "doc").frame(maxWidth: .infinity)
        }
        .buttonStyle(FlowButtonStyle())
    }

    /// 真实节点数：所有任务上报的 peerCount 之和
    private var totalPeers: Int {
        bt.torrents.compactMap { $0.stats.peerCount }.reduce(0, +)
    }

    private var taskList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if !bt.canListen {
                    Label("当前仅能主动连接节点", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(Theme.warning)
                }

                ForEach(bt.jobs.filter { $0.status != "done" }) { job in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            if job.status != "failed" { ProgressView().controlSize(.small) }
                            Text(job.status == "failed" ? "解析失败" : "正在解析种子信息")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(Int(bt.jobElapsed(job.key))) 秒")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Theme.textSecondary)
                        }
                        HStack(spacing: 16) {
                            Button(job.status == "failed" ? "移除任务" : "取消解析", role: .destructive) {
                                bt.forgetJob(job.key)
                            }
                            if job.status == "failed", bt.canRetryJob(job.key) {
                                Button("重新解析") { bt.retryJob(job.key) }
                            }
                        }
                        if let error = job.error, !error.isEmpty {
                            Text(error).font(.footnote).foregroundStyle(Theme.danger).lineLimit(3)
                        } else if bt.jobElapsed(job.key) > 25 {
                            Text("仍在等待节点。也可以从右上角导入种子文件。")
                                .font(.footnote)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .padding(13)
                    .modifier(FlowSurface())
                }

                ForEach(bt.torrents) { torrent in
                    BTTorrentRow(torrent: torrent)
                }
            }
            .frame(maxWidth: 600)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.pageBackground)
    }

    // MARK: - 添加磁力

    private var magnetSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("magnet:?xt=urn:btih:…", text: $magnetText, axis: .vertical)
                        .lineLimit(3...6)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("磁力链接")
                } footer: {
                    Text("会自动追加一组公共 tracker，避免纯 DHT 在部分网络下找不到节点。解析出文件列表后会先让你勾选要下载的内容，确认后才开始下载。")
                }
            }
            .navigationTitle("添加磁力")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showMagnetSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("解析文件") {
                        let text = magnetText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            bt.addMagnet(text)
                        }
                        showMagnetSheet = false
                    }
                    .disabled(magnetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - 新任务文件勾选面板

/// 磁力/种子解析出文件列表后弹出：手动勾选要下载的文件，确认后才开始下载。
/// 取消 = 整个任务删掉。
struct BTSelectionSheet: View {

    let torrent: BTTorrent

    @EnvironmentObject private var bt: BTDownloadManager
    @State private var selected: Set<Int> = []
    @State private var initialized = false
    @State private var selectionFailed = false

    private var files: [BTFile] { bt.files(for: torrent.id) }

    private var selectedBytes: UInt64 {
        files.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.size }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                TorrentFilesView(torrentID: torrent.id, files: files, thumbnail: { _ in nil }) {
                    Button(selected.count == files.count ? "全不选" : "全选") {
                        selected = selected.count == files.count ? [] : Set(files.map(\.id))
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
                } row: { file, title, _ in
                    row(file, title: title)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .background(Theme.pageBackground)
            .navigationTitle("选择下载内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消任务", role: .destructive) {
                        bt.cancelSelection(torrentId: torrent.id)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    selectionFailed = !bt.confirmSelection(torrentId: torrent.id, selected: selected)
                } label: {
                    Label(
                        "开始下载（已选 \(ByteCountFormatter.string(fromByteCount: Int64(selectedBytes), countStyle: .file))）",
                        systemImage: "arrow.down.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(FlowButtonStyle(primary: true))
                .disabled(selected.isEmpty)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
            }
            .alert("无法保存文件选择", isPresented: $selectionFailed) {
                Button("知道了", role: .cancel) {}
            }
            .onAppear { initializeSelectionIfNeeded() }
            .onChange(of: files.map(\.id)) { _, _ in initializeSelectionIfNeeded() }
        }
        .interactiveDismissDisabled()
    }

    private func initializeSelectionIfNeeded() {
        guard !initialized, !files.isEmpty else { return }
        selected = Set(files.map(\.id))
        initialized = true
    }

    private func row(_ file: BTFile, title: String) -> some View {
        Button {
            if selected.contains(file.id) {
                selected.remove(file.id)
            } else {
                selected.insert(file.id)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected.contains(file.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected.contains(file.id) ? Theme.accent : Theme.textSecondary.opacity(0.6))
                    .frame(width: 34, height: 42)
                FileRowThumbnail(source: nil, icon: file.kind.systemImage)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(Theme.textPrimary)
                    HStack(spacing: 6) {
                        Text(file.sizeLabel)
                        Text("·")
                        Text(file.kind.label)
                    }
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected.contains(file.id) ? .isSelected : [])
        .padding(.vertical, 3)
    }
}

// MARK: - 任务行

private struct BTTorrentRow: View {

    let torrent: BTTorrent

    @EnvironmentObject private var bt: BTDownloadManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var expanded = false
    @State private var playing: BTPlayTarget?
    @State private var selectedFiles: Set<Int> = []
    @State private var selectionInitialized = false
    @State private var shareRequest: FileShareRequest?
    @State private var shareUnavailable = false
    @State private var previewFile: LocalFileItem?
    @State private var showTrackers = false
    @State private var priorityUnavailable = false
    private var files: [BTFile] { bt.files(for: torrent.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            progressBlock
            actionBar
            if expanded {
                fileSection
            }
        }
        .padding(14)
        .modifier(FlowSurface())
        .videoPlayer(item: $playing) { ($0.url, $0.name) }
        .sheet(item: $shareRequest) { ShareSheet(items: $0.urls) }
        .sheet(item: $previewFile) { item in
            let group: [LocalFileItem] = item.kind == .image ? imageItems() : [item]
            FilePreviewSheet(items: group, startID: item.id)
        }
        .sheet(isPresented: $showTrackers) { trackerDetails }
        .alert("无法优先下载", isPresented: $priorityUnavailable) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请确认任务仍在下载，并且已勾选这个文件。")
        }
        .alert("无法分享文件", isPresented: $shareUnavailable) {
            Button("好", role: .cancel) {}
        } message: {
            Text("文件已移走或无法读取。")
        }
    }

    private func share(_ url: URL) {
        if let request = FileShareRequest([url]) {
            shareRequest = request
        } else {
            shareUnavailable = true
        }
    }

    // MARK: 标题

    private var header: some View {
        let title = torrent.name.isEmpty ? "未命名任务" : torrent.name
        let cover = files.lazy.filter { $0.kind == .image || $0.kind == .gif }.compactMap(thumbnail).first
            ?? files.lazy.filter { $0.kind == .video }.compactMap(thumbnail).first
        return Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { expanded.toggle() }
        } label: {
            FileFolderLabel(title: title, detail: bt.transferStatus(torrent), count: files.count,
                            size: Int64(clamping: torrent.stats.totalBytes), thumbnail: cover, expanded: expanded)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("torrent-folder-\(torrent.id)")
    }

    // MARK: 进度

    private var progressBlock: some View {
        VStack(spacing: 7) {
            WorkProgressTrack(progress: torrent.stats.finished ? 1 : torrent.stats.progress,
                              moving: torrent.stats.state == "live")

            HStack(spacing: 8) {
                if !torrent.stats.finished, let speed = torrent.stats.downloadSpeed {
                    Label(speed, systemImage: "arrow.down")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.success)
                }
                if let peers = torrent.stats.peerCount {
                    Text("\(peers) 节点")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Text(BTView.sizeLabel(torrent.stats.progressBytes, total: torrent.stats.totalBytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    // MARK: 操作栏（主操作给足空间，次要的收进菜单）

    private var actionBar: some View {
        HStack(spacing: 10) {
            // 主操作：播放（已完成）或暂停/继续（进行中）
            if torrent.stats.finished, let file = bt.primaryPlayableFile(torrentId: torrent.id) {
                Button {
                    openFile(file)
                } label: {
                    Label("播放", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(TerminalRectButtonStyle(primary: true))
            } else if torrent.stats.state == "paused" {
                Button {
                    bt.resume(torrent.id)
                } label: {
                    Label("继续", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(TerminalRectButtonStyle(primary: true))
            } else {
                Button {
                    bt.pause(torrent.id)
                } label: {
                    Label("暂停", systemImage: "pause.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(TerminalRectButtonStyle())
            }

            // 更多：分享文件夹 / 删除
            Menu {
                if let folder = bt.torrentFolderURL(torrentId: torrent.id) {
                    Button {
                        share(folder)
                    } label: {
                        Label("分享整个文件夹", systemImage: "square.and.arrow.up")
                    }
                }
                if (torrent.stats.finished || torrent.stats.state == "live"),
                   let file = bt.primaryPlayableFile(torrentId: torrent.id) {
                    Button {
                        openFile(file)
                    } label: {
                        Label(torrent.stats.finished ? "播放" : "边下边播", systemImage: "play.fill")
                    }
                }
                Button {
                    showTrackers = true
                } label: {
                    Label("连接与 Tracker", systemImage: "point.3.connected.trianglepath.dotted")
                }
                if torrent.priorityFile != nil {
                    Button("取消文件优先下载") {
                        BittorrentEngine.clearPriority(torrentId: torrent.id)
                    }
                }
                Divider()
                Button("仅移除任务", role: .destructive) { bt.delete(torrent.id, deleteFiles: false) }
                Button(role: .destructive) {
                    bt.delete(torrent.id, deleteFiles: true)
                } label: {
                    Label("删除任务和文件", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.bordered)
            .tint(Theme.textSecondary)
            .accessibilityLabel("种子任务更多操作")
        }
    }

    private var trackerDetails: some View {
        let current = bt.torrents.first { $0.id == torrent.id } ?? torrent
        let hosts = current.trackerHosts ?? []
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SectionCard("连接状态", systemImage: "network") {
                        LabeledContent("任务", value: bt.transferStatus(current))
                        LabeledContent("已连接节点", value: current.stats.peerCount.map(String.init) ?? "—")
                        LabeledContent("入站连接", value: bt.canListen ? "正在监听" : "不可用")
                    }
                    SectionCard("Tracker 地址", systemImage: "list.bullet") {
                        if hosts.isEmpty {
                            Text("这个种子没有 Tracker 地址。")
                        } else {
                            ForEach(hosts, id: \.self) { host in
                                Text(host)
                                    .font(.footnote.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .background(Theme.pageBackground)
            .navigationTitle("连接与 Tracker")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showTrackers = false }
                }
            }
        }
    }

    // MARK: 文件区

    @ViewBuilder
    private var fileSection: some View {
        if files.isEmpty {
            Text("正在读取种子文件列表")
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
        } else {
            TorrentFilesView(torrentID: torrent.id, files: files, thumbnail: thumbnail) {
                Button("全选") {
                    updateSelection(Set(files.map(\.id)))
                }
                .font(.footnote.weight(.medium))
                .frame(minHeight: 44)
                .disabled(selectedFiles.count == files.count)
            } row: { file, title, preview in
                fileRow(file, title: title, thumbnail: preview)
            }
            .onAppear(perform: initializeSelectionIfNeeded)
            .onChange(of: files.map(\.id)) { _, _ in initializeSelectionIfNeeded() }
        }
    }

    private func thumbnail(_ file: BTFile) -> FileThumbnailSource? {
        bt.thumbnail(torrentId: torrent.id, fileId: file.id)
    }

    private func fileRow(_ file: BTFile, title: String, thumbnail: FileThumbnailSource?) -> some View {
        let selected = selectedFiles.contains(file.id)
        let prioritized = torrent.priorityFile == file.id
        return HStack(spacing: 8) {
            Button {
                var next = selectedFiles
                if selected { next.remove(file.id) }
                else { next.insert(file.id) }
                updateSelection(next)
            } label: {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(selected ? Theme.accent : Theme.textSecondary)
                    .frame(width: 40, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(selected && selectedFiles.count == 1)
            .accessibilityLabel("\(selected ? "取消下载" : "选择下载") \(title)")
            .accessibilityAddTraits(selected ? .isSelected : [])

            Button { openFile(file) } label: {
                HStack(spacing: 8) {
                    FileRowThumbnail(source: thumbnail, icon: file.kind.systemImage)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(2)
                        Text(prioritized ? "优先下载中 · \(file.sizeLabel)" : "\(file.kind.label) · \(file.sizeLabel)")
                            .font(.caption)
                            .foregroundStyle(prioritized ? Theme.accent : Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: file.isVideo ? "play.circle" : (file.isPreviewable ? "eye" : "square.and.arrow.up"))
                        .font(.subheadline)
                        .foregroundStyle(Theme.accent)
                }
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!file.isVideo && thumbnail == nil && bt.localFileURL(torrentId: torrent.id, fileId: file.id) == nil)
            .accessibilityIdentifier("torrent-file-\(torrent.id)-\(file.id)")

            if selected && torrent.stats.state == "live" && !torrent.stats.finished && file.size > 0 {
                Button {
                    if prioritized {
                        BittorrentEngine.clearPriority(torrentId: torrent.id)
                    } else if !BittorrentEngine.prioritizeFile(torrentId: torrent.id, fileId: file.id) {
                        priorityUnavailable = true
                    }
                } label: {
                    Image(systemName: prioritized ? "arrow.up.circle.fill" : "arrow.up.circle")
                        .foregroundStyle(prioritized ? Theme.accent : Theme.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(prioritized ? "取消优先下载 \(title)" : "优先下载 \(title)")
                .accessibilityIdentifier("torrent-priority-\(torrent.id)-\(file.id)")
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: 辅助

    /// 该任务里所有图片（已落盘的），用于预览时左右翻页
    private func imageItems() -> [LocalFileItem] {
        files
            .filter { $0.kind == .image }
            .compactMap { file in
                guard let url = bt.localFileURL(torrentId: torrent.id, fileId: file.id) else { return nil }
                return LocalFileItem(
                    id: url.path,
                    url: url,
                    displayName: file.name,
                    size: Int64(file.size),
                    modified: Date(),
                    origin: .bt,
                    kind: .image
                )
            }
    }


    private func initializeSelectionIfNeeded() {
        guard !selectionInitialized, !files.isEmpty else { return }
        selectedFiles = bt.selectedFileIDs(for: torrent.id)
        selectionInitialized = true
    }

    private func updateSelection(_ next: Set<Int>) {
        if bt.applyFileSelection(torrentId: torrent.id, selected: next, totalFiles: files.count) {
            selectedFiles = next
        }
    }

    /// 打开一个文件：视频走播放器，图片/文本/PDF 走预览，其它走分享
    private func openFile(_ file: BTFile) {
        if file.isVideo {
            if let url = bt.completedLocation(torrentId: torrent.id, fileId: file.id)
                ?? bt.playURL(torrentId: torrent.id, fileId: file.id) {
                playing = BTPlayTarget(url: url, name: file.name)
            }
            return
        }
        guard let url = bt.completedLocation(torrentId: torrent.id, fileId: file.id)
            ?? bt.localFileURL(torrentId: torrent.id, fileId: file.id) else { return }
        if file.isPreviewable {
            previewFile = LocalFileItem(
                id: url.path,
                url: url,
                displayName: file.name,
                size: Int64(file.size),
                modified: Date(),
                origin: .bt,
                kind: file.kind
            )
        } else {
            share(url)
        }
    }

}

private struct BTPlayTarget: Identifiable {
    let url: URL
    let name: String
    var id: String { url.absoluteString }
}

// MARK: - 颜色与文案

private extension BTView {
    static func stateColor(_ state: String) -> Color {
        switch state {
        case "error": return Color.red
        case "paused": return Theme.textSecondary
        case "live": return Theme.success
        case "initializing": return Theme.warning
        default: return Theme.textSecondary
        }
    }

    static func sizeLabel(_ bytes: UInt64, total: UInt64) -> String {
        let b = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        let t = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
        return total > 0 ? "\(b) / \(t)" : b
    }
}
