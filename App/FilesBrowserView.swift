import SwiftUI
import QuickLook
import UIKit

struct FilesBrowserView: View {
    @EnvironmentObject private var library: FilesLibrary
    @EnvironmentObject private var metadata: LibraryStore
    @EnvironmentObject private var work: WorkStore
    @EnvironmentObject private var assets: AssetCatalog
    @Environment(\.isActiveTab) private var isActiveTab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("files.grouping") private var grouping = LibraryGrouping.downloads
    @AppStorage("files.order") private var order = FileSortOrder.recent

    @State private var showingMaterials = false
    @State private var openedDownload: FileFolderName?
    @State private var filter: LocalFileItem.Kind?
    @State private var query = ""
    @State private var focus: FileJump?
    @State private var expanded: Set<String> = []
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var pendingDelete: Deletion?
    @State private var failedDeletions = 0
    @State private var preview: LocalFileItem?
    @State private var playing: LocalFileItem?
    @State private var shareRequest: FileShareRequest?
    @State private var shareUnavailable = false
    @State private var showDelete = false
    @State private var toolFile: LocalFileItem?
    @State private var archiveToExtract: LocalFileItem?
    @State private var archivePassword = ""
    @State private var nextTool: ToolLaunch?

    private typealias Node = FileFolderNode<LocalFileItem>

    private struct Deletion {
        let items: [LocalFileItem]
        var folder: String? = nil

        var title: String { folder == nil ? "删除 \(items.count) 个文件？" : "删除整个文件夹？" }
    }

    private var currentGrouping: LibraryGrouping { focus == nil ? grouping : .downloads }

    private var completedArchives: Set<String> {
        Set(work.local.compactMap { $0.phase == .done ? $0.archive : nil })
    }

    private func outputPaths(in folders: LibraryFolders) -> Set<String>? {
        focus.map { jump in
            let targets = jump.paths + [jump.expandArchive].compactMap { $0 }
            return folders.relatedFiles(to: Set(targets + targets.flatMap { work.extraction(for: $0)?.paths ?? [] }))
        }
    }

    private var folders: LibraryFolders { LibraryFolders(files: library, library: metadata, work: work) }

    private func catalogFiles(in folders: LibraryFolders) -> [FolderFile<LocalFileItem>] {
        library.items.compactMap { item in
            let download = folders.videoDownload(for: item)
            let path = folders.folders(for: item, grouping: currentGrouping)
            guard item.kind == .video || download == nil || focus?.paths.contains(item.id) == true else { return nil }
            let displayFolders: [FileFolderName]
            if let download, currentGrouping != .type {
                displayFolders = currentGrouping == .source ? Array(path.prefix(1)) : []
                return FolderFile(id: item.id, title: item.kind == .video ? download.title : item.displayName,
                                  kind: item.kind, size: item.size, modified: item.modified, thumbnail: item.thumbnailSource,
                                  item: item, folders: displayFolders)
            }
            return FolderFile(id: item.id, title: download?.title ?? item.displayName, kind: item.kind, size: item.size,
                       modified: item.modified, thumbnail: item.thumbnailSource, item: item,
                       folders: path)
        }
    }

    private func visibleFiles(_ files: [FolderFile<LocalFileItem>], in folders: LibraryFolders) -> [FolderFile<LocalFileItem>] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = outputPaths(in: folders)
        return files.filter { file in
            guard scope?.contains(file.id) ?? true, filter.map({ file.kind == $0 }) ?? true else { return false }
            return keyword.isEmpty || file.id.localizedStandardContains(keyword) ||
                file.title.localizedStandardContains(keyword) ||
                file.folders.contains { $0.title.localizedStandardContains(keyword) }
        }
    }

    var body: some View {
        let directory = folders
        let catalog = catalogFiles(in: directory)
        let files = visibleFiles(catalog, in: directory)
        let members = Node.membership(catalog)
        let rows = Node.tree(files, sort: order).flatMap { $0.visibleRows(expanded: expanded) }
        return VStack(spacing: 0) {
            if let openedDownload {
                let contents = library.items.filter { directory.videoDownload(for: $0)?.id == openedDownload.id }
                downloadDirectory(openedDownload, contents: contents)
            } else {
            header(hasFiles: !files.isEmpty)
                .frame(maxWidth: 600)
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity)
                .background(Theme.pageBackground)
            if showingMaterials {
                ScrollView {
                    AssetLibraryView(folders: directory, failedDeletions: failedDeletions,
                                     onDelete: { askToDelete([$0]) },
                                     onOpenDirectory: { openedDownload = directory.videoDownload(for: $0) })
                        .frame(maxWidth: 600)
                        .padding(.horizontal, 18)
                        .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { library.refresh() }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let focus { focusBar(focus) }
                        FlowSearchField(prompt: "搜索文件或文件夹", query: $query)
                        optionsBar
                        FileTypeChips(kinds: presentKinds(in: catalog, folders: directory), selection: $filter)
                        if failedDeletions > 0 {
                            Label("\(failedDeletions) 个文件未能删除，可刷新后重试。", systemImage: "exclamationmark.circle")
                                .font(.footnote)
                                .foregroundStyle(Theme.warning)
                                .padding(.vertical, 6)
                        }

                        if rows.isEmpty {
                            EmptyHint(title: emptyTitle,
                                      detail: library.items.isEmpty ? "下载、处理和解压结果会出现在这里。" : "",
                                      systemImage: "folder")
                        } else {
                            LazyVStack(spacing: 0) {
                                ForEach(rows) { row in
                                    if let file = row.node.file?.item {
                                        fileRow(file, download: directory.videoDownload(for: file))
                                            .modifier(FileBranchInset(depth: row.depth))
                                    } else {
                                        folderRow(row.node, members: members[row.id] ?? [])
                                            .modifier(FileBranchInset(depth: row.depth))
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 600)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { library.refresh() }
            }
            }
        }
        .background(Theme.pageBackground)
        .safeAreaInset(edge: .bottom) {
            if selecting { selectionBar }
        }
        .onAppear(perform: enter)
        .onChange(of: isActiveTab) { _, active in if active { enter() } }
        .onChange(of: work.fileJump) { _, _ in applyJump() }
        .onChange(of: completedArchives) { before, after in
            guard isActiveTab else { return }
            let archives = after.subtracting(before)
            reveal(archives.union(archives.flatMap { work.extraction(for: $0)?.paths ?? [] }))
        }
        .sheet(item: $preview) { item in
            let contents = openedDownload.map { download in
                library.items.filter { directory.videoDownload(for: $0)?.id == download.id }
            } ?? files.map(\.item)
            let images = contents.filter { $0.kind == .image }
            FilePreviewSheet(items: item.kind == .image && !images.isEmpty ? images : [item], startID: item.id)
        }
        .videoPlayer(item: $playing) { ($0.url, $0.displayName) }
        .sheet(item: $shareRequest) { ShareSheet(items: $0.urls) }
        .sheet(item: $toolFile, onDismiss: launchSelectedTool) { item in
            fileTools(item)
        }
        .alert("解压压缩包", isPresented: Binding(
            get: { archiveToExtract != nil },
            set: { if !$0 { archiveToExtract = nil } }
        ), presenting: archiveToExtract) { item in
            SecureField("解压密码（如有）", text: $archivePassword)
            Button("解压") {
                var options = ToolOptions()
                options.archivePassword = archivePassword
                archivePassword = ""
                work.start(.zipExtract, inputs: [item.url], options: options)
            }
            Button("取消", role: .cancel) { archivePassword = "" }
        }
        .alert("无法分享文件", isPresented: $shareUnavailable) {
            Button("好", role: .cancel) {}
        } message: {
            Text("所选文件已移走或无法读取。")
        }
        .alert(pendingDelete?.title ?? "删除文件", isPresented: $showDelete, presenting: pendingDelete) { request in
            Button("删除", role: .destructive) {
                let removed = library.delete(request.items)
                if !removed.isEmpty {
                    metadata.reload()
                    do { try assets.removeFileNotes(removed) }
                    catch { AppLog.error(AppLog.app, "无法清理素材标签：\(error.localizedDescription)") }
                }
                selected.subtract(removed)
                failedDeletions = request.items.count - removed.count
                if selected.isEmpty && failedDeletions == 0 { selecting = false }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { request in
            if let name = request.folder {
                Text("「\(name)」内的 \(request.items.count) 个文件将被删除，包括子文件夹和筛选后未显示的文件。")
            } else if let item = request.items.first, request.items.count == 1 {
                Text("「\(item.displayName)」将从 FileDeck 删除。")
            }
        }
    }

    private func presentKinds(in catalog: [FolderFile<LocalFileItem>], folders: LibraryFolders) -> [LocalFileItem.Kind] {
        let scope = outputPaths(in: folders)
        let kinds = Set(catalog.lazy.filter { scope?.contains($0.id) ?? true }.map(\.kind))
        return [.video, .image] + LocalFileItem.Kind.allCases.filter {
            $0 != .video && $0 != .image && (kinds.contains($0) || filter == $0)
        }
    }

    private var emptyTitle: String {
        if library.items.isEmpty { return "暂无文件" }
        if focus != nil, filter == nil, query.isEmpty { return "文件已移走或删除" }
        return "没有找到文件"
    }

    private func header(hasFiles: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("文件").font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("files-page-heading")
                Spacer()
                Button(selecting ? "完成" : "选择") {
                    selecting.toggle()
                    if !selecting { selected = [] }
                }
                .font(.subheadline.weight(.medium))
                .frame(minWidth: 44, minHeight: 44)
                .disabled(!selecting && !hasFiles)
                .opacity(showingMaterials ? 0 : 1)
                .allowsHitTesting(!showingMaterials)
                .accessibilityHidden(showingMaterials)

                Menu {
                    Button("刷新", systemImage: "arrow.clockwise") { library.refresh() }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                        .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityLabel("文件菜单")
            }
            HStack(spacing: 6) {
                FlowFilterChip(title: "文件夹", selected: !showingMaterials) { showingMaterials = false }
                    .accessibilityIdentifier("files-mode-folders")
                FlowFilterChip(title: "素材", selected: showingMaterials) {
                    selecting = false
                    selected = []
                    showingMaterials = true
                }
                .accessibilityIdentifier("files-mode-assets")
            }
        }
    }

    private var optionsBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                groupingControl
                Spacer(minLength: 12)
                FileSortMenu(order: $order)
            }
            VStack(alignment: .leading, spacing: 0) {
                groupingControl
                FileSortMenu(order: $order)
            }
        }
    }

    private var groupingControl: some View {
        Menu {
            Picker("文件分组", selection: $grouping) {
                ForEach(LibraryGrouping.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }
        } label: {
            Label(currentGrouping.rawValue, systemImage: "folder")
                .font(.footnote.weight(.medium))
                .frame(minHeight: 44)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize()
        }
        .disabled(focus != nil)
        .accessibilityLabel("文件分组")
        .accessibilityValue(currentGrouping.rawValue)
    }

    private func focusBar(_ focus: FileJump) -> some View {
        HStack(spacing: 10) {
            FlowIcon(symbol: "scope", size: 33, emphasized: true)
            Text(focus.title).font(.footnote.weight(.semibold)).lineLimit(2)
            Spacer(minLength: 2)
            Button("显示全部") { self.focus = nil }
                .font(.footnote.weight(.medium))
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 10)
        .modifier(FlowSurface(radius: 10))
    }

    private func folderRow(_ node: Node, members: [LocalFileItem]) -> some View {
        let selectedCount = selecting ? members.lazy.filter { selected.contains($0.id) }.count : 0
        let allSelected = selectedCount == members.count && selectedCount > 0
        return HStack(spacing: 2) {
            if selecting {
                Button {
                    let ids = members.map(\.id)
                    if allSelected { selected.subtract(ids) }
                    else { selected.formUnion(ids) }
                } label: {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : selectedCount > 0 ? "minus.circle" : "circle")
                        .foregroundStyle(selectedCount > 0 ? Theme.accent : Theme.textSecondary)
                        .frame(width: 44, height: 56)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("整选 \(node.title)")
                .accessibilityValue("已选 \(selectedCount) / \(members.count)")
                .accessibilityIdentifier("select-" + node.id)
            }
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    if expanded.contains(node.id) { expanded.remove(node.id) }
                    else { expanded.insert(node.id) }
                }
            } label: {
                FileFolderLabel(title: node.title, detail: node.detail, count: node.count, size: node.size,
                                thumbnail: node.thumbnail, expanded: expanded.contains(node.id))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(node.id)
            if !selecting {
                Menu {
                    Button("打包组内文件", systemImage: "archivebox") {
                        work.openTool(.zipCompress, inputs: members.map(\.url))
                    }
                    Button("删除文件夹", systemImage: "trash", role: .destructive) {
                        askToDelete(members, folder: node.title)
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("管理文件夹 \(node.title)")
                .accessibilityIdentifier("manage-" + node.id)
            }
        }
        .padding(.vertical, 2)
    }

    private func downloadDirectory(_ folder: FileFolderName, contents: [LocalFileItem]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { openedDownload = nil } label: {
                    Image(systemName: "chevron.left").font(.headline)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("返回文件")
                .accessibilityIdentifier("video-download-back")
                VStack(alignment: .leading, spacing: 3) {
                    Text(folder.title).font(.headline).lineLimit(2)
                    Text([folder.detail, "\(contents.count) 项"].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("video-download-directory")
                Spacer(minLength: 0)
                Menu {
                    Button("打包组内文件", systemImage: "archivebox") {
                        work.openTool(.zipCompress, inputs: contents.map(\.url))
                    }
                    Button("删除文件夹", systemImage: "trash", role: .destructive) {
                        askToDelete(contents, folder: folder.title)
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }
                .accessibilityLabel("管理下载目录")
                .disabled(contents.isEmpty)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            ScrollView {
                LazyVStack(spacing: 0) {
                    if failedDeletions > 0 {
                        Label("\(failedDeletions) 个文件未能删除，可刷新后重试。", systemImage: "exclamationmark.circle")
                            .font(.footnote).foregroundStyle(Theme.warning)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                    }
                    if contents.isEmpty {
                        EmptyHint(title: "暂无文件", detail: "下载文件已移走或删除。", systemImage: "folder")
                    }
                    ForEach(contents.sorted {
                        $0.kind == $1.kind ? $0.id.localizedStandardCompare($1.id) == .orderedAscending : $0.kind.order < $1.kind.order
                    }) { item in
                        fileRow(item)
                            .modifier(FileBranchInset(depth: 0))
                    }
                }
                .frame(maxWidth: 600)
                .padding(.horizontal, 18)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .refreshable { library.refresh() }
        }
    }

    private func fileRow(_ item: LocalFileItem, download: FileFolderName? = nil) -> some View {
        let isArchive = ArchiveTool.suffix(item.url) != nil
        let title = item.kind == .video ? (download?.title ?? item.displayName) : item.displayName
        let details = [download?.detail, item.kind.label, item.sizeLabel].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 3) {
            Group {
                if !selecting && item.kind == .video, let download {
                    fileLabel(item, title: title, details: details)
                        .modifier(VideoDownloadRowPress(open: { playing = item }, directory: { openedDownload = download }))
                } else {
                    Button {
                        if selecting {
                            if selected.contains(item.id) { selected.remove(item.id) }
                            else { selected.insert(item.id) }
                        } else if item.kind == .video {
                            playing = item
                        } else if isArchive {
                            if let result = work.extraction(for: item.id) {
                                work.locate(title: item.displayName, paths: [item.id] + result.paths, expandArchive: item.id)
                            } else if work.activeExtraction(for: item.id) != nil {
                                work.openQueue()
                            } else {
                                archivePassword = ""
                                archiveToExtract = item
                            }
                        } else if item.isPreviewable {
                            preview = item
                        } else {
                            share([item])
                        }
                    } label: {
                        fileLabel(item, title: title, details: details)
                    }
                    .buttonStyle(.plain)
                }
            }
            .accessibilityIdentifier("local-file:" + item.id)
            .accessibilityAddTraits(selecting && selected.contains(item.id) ? .isSelected : [])
            if !selecting {
                if item.kind == .video { SaveVideoToPhotosButton(file: item) }
                if isArchive && (currentGrouping == .type || work.extraction(for: item.id) == nil) {
                    ZipShortcut(archive: item.id, title: item.displayName)
                }
                Menu {
                    if item.kind == .video, let download {
                        Button("打开下载目录", systemImage: "folder") { openedDownload = download }
                    }
                    Button("分享", systemImage: "square.and.arrow.up") { share([item]) }
                    Button("用工具处理", systemImage: "slider.horizontal.3") { toolFile = item }
                    Button("删除文件", systemImage: "trash", role: .destructive) {
                        askToDelete([item])
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("管理 \(title)")
            }
        }
        .padding(.vertical, 2)
    }

    private func fileLabel(_ item: LocalFileItem, title: String, details: String) -> some View {
        HStack(spacing: 10) {
            if selecting {
                Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected.contains(item.id) ? Theme.accent : Theme.textSecondary)
                    .frame(width: 22)
                    .accessibilityHidden(true)
            }
            FileRowThumbnail(source: item.thumbnailSource, icon: item.kind.systemImage)
                .overlay {
                    if item.kind == .video {
                        Image(systemName: "play.fill").font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(.black.opacity(0.64), in: Circle())
                            .accessibilityHidden(true)
                    }
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textPrimary).lineLimit(2)
                Text(details).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }

    private func fileTools(_ item: LocalFileItem) -> some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ToolKind.allCases.filter { $0 != .audioJoin && $0.accepts(item.url) }) { tool in
                        Button {
                            nextTool = ToolLaunch(kind: tool, inputs: [item.url])
                            toolFile = nil
                        } label: {
                            Label {
                                Text(tool.title).foregroundStyle(Theme.textPrimary)
                            } icon: {
                                Image(systemName: tool.icon).foregroundStyle(Theme.accent)
                            }
                            .frame(minHeight: 34, alignment: .leading)
                        }
                        .listRowBackground(Theme.card)
                    }
                } header: {
                    Text(item.displayName).lineLimit(2)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.pageBackground)
            .navigationTitle("用工具处理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { toolFile = nil } }
            }
        }
    }

    private func launchSelectedTool() {
        guard let nextTool else { return }
        self.nextTool = nil
        work.openTool(nextTool.kind, inputs: nextTool.inputs)
    }

    private var selectionBar: some View {
        let targets = library.items.filter { selected.contains($0.id) }
        return HStack {
            Button("分享 \(targets.count)") { share(targets) }
            Spacer()
            Button("打包") { work.openTool(.zipCompress, inputs: targets.map(\.url)) }
            Button("删除", role: .destructive) { askToDelete(targets) }
        }
        .buttonStyle(FlowButtonStyle())
        .disabled(targets.isEmpty)
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .background(Theme.pageBackground)
    }

    private func askToDelete(_ items: [LocalFileItem], folder: String? = nil) {
        guard !items.isEmpty else { return }
        pendingDelete = Deletion(items: items, folder: folder)
        showDelete = true
    }

    private func share(_ items: [LocalFileItem]) {
        if let request = FileShareRequest(items.map(\.url)) {
            shareRequest = request
        } else {
            shareUnavailable = true
        }
    }

    private func enter() {
        failedDeletions = 0
        library.refresh()
        applyJump()
    }

    private func applyJump() {
        guard isActiveTab, let jump = work.fileJump else { return }
        showingMaterials = false
        openedDownload = nil
        selecting = false
        selected = []
        filter = nil
        query = ""
        focus = jump
        reveal(outputPaths(in: folders) ?? [])
        work.fileJump = nil
    }

    private func reveal(_ addresses: Set<String>) {
        guard !addresses.isEmpty else { return }
        var next = expanded
        let directory = folders
        for node in Node.tree(visibleFiles(catalogFiles(in: directory), in: directory), sort: order) {
            _ = node.reveal(addresses, into: &next)
        }
        expanded = next
    }
}

struct VideoDownloadRowPress: ViewModifier {
    let open: () -> Void
    let directory: () -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .gesture(LongPressGesture(minimumDuration: 0.44, maximumDistance: 14)
                .exclusively(before: TapGesture())
                .onEnded { action in
                    switch action {
                    case .first: directory()
                    case .second: open()
                    }
                })
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open() }
            .accessibilityAction(named: Text("打开下载目录")) { directory() }
            .accessibilityHint("轻点播放，长按打开下载目录")
    }
}

struct SaveVideoToPhotosButton: View {
    let file: LocalFileItem
    @EnvironmentObject private var app: AppEnvironment
    @State private var saving = false
    @State private var saved = false
    @State private var saveError: String?
    @State private var showsSaveError = false

    var body: some View {
        Button {
            saving = true
            Task {
                defer { saving = false }
                do {
                    try await ExportService.saveVideoToPhotos(file.url)
                    saved = true
                    app.toast = "已保存到相册"
                } catch {
                    saved = false
                    saveError = error.localizedDescription
                    showsSaveError = true
                }
            }
        } label: {
            Group {
                if saving {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: saved ? "checkmark" : "square.and.arrow.down")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.accent)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(saving || saved)
        .accessibilityLabel("保存到相册")
        .accessibilityValue(saving ? "正在保存" : saved ? "已保存到相册" : "")
        .accessibilityIdentifier("photo-save:" + file.id)
        .alert("未能保存到相册", isPresented: $showsSaveError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }
}

struct FilePreviewSheet: View {

    /// 同一组文件（图片会传同类图片的完整列表，便于左右翻）
    let items: [LocalFileItem]
    /// 从哪一张开始
    let startID: String?

    @Environment(\.dismiss) private var dismiss
    @State private var index = 0

    private var current: LocalFileItem? {
        guard !items.isEmpty else { return nil }
        return items[min(max(index, 0), items.count - 1)]
    }

    private var isPagedImages: Bool {
        current?.kind == .image && items.count > 1
    }

    var body: some View {
        Group {
            if let item = current {
                if item.kind == .gif {
                    NavigationStack {
                        GIFFilePreview(url: item.url)
                            .navigationTitle(item.displayName)
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
                    }
                    .interactiveDismissDisabled()
                } else if isPagedImages {
                    pagedImages
                } else {
                    singlePreview(item)
                }
            } else {
                Text("文件不存在")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            if let startID, let found = items.firstIndex(where: { $0.id == startID }) {
                index = found
            }
        }
    }

    // MARK: 多图翻页

    private var pagedImages: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $index) {
                ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                    Group {
                        if let image = UIImage(contentsOfFile: item.url.path) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "photo")
                                    .font(.largeTitle)
                                Text("无法加载这张图片")
                                    .font(.footnote)
                            }
                            .foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    .tag(offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            // 顶部：关闭 + 计数
            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.white.opacity(0.16), in: Circle())
                    }

                    Spacer()

                    Text("\(index + 1) / \(items.count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.4), in: Capsule())

                    Spacer()

                    Color.clear.frame(width: 44, height: 44)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                Spacer()

                Text(current?.displayName ?? "")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
            }
        }
    }

    // MARK: 单个文件预览

    private func singlePreview(_ item: LocalFileItem) -> some View {
        NavigationStack {
            QuickLookView(url: item.url)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(item.displayName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}

struct QuickLookView: UIViewControllerRepresentable {

    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        controller.reloadData()
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

struct FileShareRequest: Identifiable {
    let id = UUID()
    let urls: [URL]

    init?(_ urls: [URL]) {
        let files = FileManager.default
        guard !urls.isEmpty, urls.allSatisfy({ $0.isFileURL && files.isReadableFile(atPath: $0.path) }) else { return nil }
        self.urls = urls
    }
}

/// 每次分享使用完整且固定的文件列表。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
