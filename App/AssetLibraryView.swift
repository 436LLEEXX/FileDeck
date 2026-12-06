import SwiftUI
import UniformTypeIdentifiers

/// An alternate view of the same FileDeck library. Files are not copied into a second library.
struct AssetLibraryView: View {
    @EnvironmentObject private var files: FilesLibrary
    @EnvironmentObject private var work: WorkStore
    @EnvironmentObject private var assets: AssetCatalog
    @State private var query = ""
    @State private var kind: LocalFileItem.Kind?
    @State private var detail: AssetLibraryItem?
    @State private var playing: AssetLibraryItem?
    @State private var importing = false
    @State private var showsImporter = false
    @State private var error: String?

    let folders: LibraryFolders
    let failedDeletions: Int
    let onDelete: (LocalFileItem) -> Void
    let onOpenDirectory: (LocalFileItem) -> Void

    private var keyword: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let catalog = localAssets()
        let availableKinds = Set(catalog.map { $0.file.kind }).union([.video, .image])
        let items = catalog.filter { (kind == nil || $0.file.kind == kind) && matches($0) }
        let sections = Dictionary(grouping: items) { $0.file.kind }
        return VStack(alignment: .leading, spacing: 11) {
            FlowSearchField(prompt: "搜索标题、来源或标签", query: $query)
                .accessibilityIdentifier("asset-search")
            FileTypeChips(kinds: LocalFileItem.Kind.allCases.filter { availableKinds.contains($0) || $0 == kind },
                          selection: $kind)
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(Theme.danger)
            }
            if failedDeletions > 0 {
                Label("\(failedDeletions) 个文件未能删除，可刷新后重试。", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(Theme.warning)
            }
            if items.isEmpty {
                EmptyHint(title: emptyTitle,
                          detail: keyword.isEmpty ? "下载完成或导入的文件会出现在这里。" : "试试文件名、来源或已添加的标签。",
                          systemImage: "tray")
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(LocalFileItem.Kind.allCases, id: \.self) { section in
                    if let group = sections[section] {
                        if kind == nil {
                            Text(section.label)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.top, 12)
                                .padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(group) { item in
                            row(item)
                            Rectangle().fill(Theme.hairline).frame(height: 1).accessibilityHidden(true)
                        }
                    }
                }
            }
            .padding(.bottom, 8)
        }
        .sheet(item: $detail) { item in
            AssetDetailView(item: item)
        }
        .videoPlayer(item: $playing) { ($0.file.url, $0.title) }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): importFiles(urls)
            case .failure(let error): self.error = error.localizedDescription
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button { showsImporter = true } label: {
                Label(importing ? "正在导入" : "导入文件", systemImage: "plus")
            }
            .buttonStyle(FlowButtonStyle())
            .disabled(importing)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.vertical, 8)
            .background(Theme.pageBackground)
            .accessibilityIdentifier("asset-import")
        }
    }

    private var emptyTitle: String {
        guard keyword.isEmpty else { return "没有找到素材" }
        return kind.map { "暂无" + $0.label } ?? "暂无素材"
    }

    private func row(_ item: AssetLibraryItem) -> some View {
        HStack(spacing: 1) {
            primaryAction(item)
                .frame(maxWidth: .infinity, alignment: .leading)
            if item.file.kind == .video {
                SaveVideoToPhotosButton(file: item.file)
                Menu {
                    Button("素材详情", systemImage: "info.circle") { detail = item }
                    if item.showsDownloadDirectory {
                        Button("打开下载目录", systemImage: "folder") { onOpenDirectory(item.file) }
                    }
                } label: {
                    Image(systemName: "ellipsis").foregroundStyle(Theme.textSecondary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("更多视频操作")
                .accessibilityIdentifier("asset-more:" + item.id)
            }
            Button { onDelete(item.file) } label: {
                Image(systemName: "trash").font(.system(size: 15))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除 \(item.file.displayName)")
            .accessibilityIdentifier("asset-delete:" + item.id)
        }
        .frame(minHeight: 58)
    }

    @ViewBuilder
    private func primaryAction(_ item: AssetLibraryItem) -> some View {
        if item.showsDownloadDirectory {
            rowLabel(item)
                .modifier(VideoDownloadRowPress(open: { playing = item }, directory: { onOpenDirectory(item.file) }))
                .accessibilityIdentifier("asset-row:" + item.id)
        } else {
            Button {
                if item.file.kind == .video { playing = item } else { detail = item }
            } label: {
                rowLabel(item)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("asset-row:" + item.id)
        }
    }

    private func rowLabel(_ item: AssetLibraryItem) -> some View {
        HStack(spacing: 9) {
            FileRowThumbnail(source: item.file.thumbnailSource, icon: item.file.kind.systemImage)
                .overlay {
                    if item.file.kind == .video {
                        Image(systemName: "play.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 23, height: 23)
                            .background(.black.opacity(0.64), in: Circle())
                            .accessibilityHidden(true)
                    }
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(([item.source] + assets.tags(item.id)).joined(separator: " · "))
                    .font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.textPrimary)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }

    private func localAssets() -> [AssetLibraryItem] {
        var receipts: [String: WorkReceipt] = [:]
        for receipt in work.receipts {
            for id in receipt.paths where receipts[id] == nil { receipts[id] = receipt }
        }
        return files.items.compactMap { file in
            guard file.id != "\(LibraryStore.directoryName)/\(LibraryStore.indexFileName)" else { return nil }
            let download = folders.videoDownload(for: file)
            guard file.kind == .video || download == nil else { return nil }
            let path = folders.folders(for: file, grouping: .source)
            let receipt = receipts[file.id]
            let groupTitle = path.dropFirst().first.flatMap { folder in
                ["download:", "remote:", "legacy:"].contains { folder.id.hasPrefix($0) } ? folder.title : nil
            }
            let title = download?.title ?? receipt?.title ?? groupTitle ?? file.displayName
            let source = download == nil ? (receipt?.detail ?? path.first?.title ?? "本机文件") :
                (path.first?.title ?? "下载视频")
            return AssetLibraryItem(title: title, source: source, file: file, showsDownloadDirectory: download != nil)
        }
    }

    private func matches(_ item: AssetLibraryItem) -> Bool {
        guard !keyword.isEmpty else { return true }
        let fields = [item.title, item.source, item.file.id, item.file.displayName] + assets.tags(item.id)
        return fields.contains { $0.localizedStandardContains(keyword) }
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty, !importing else { return }
        error = nil
        importing = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (outputs: [URL], failed: Int) in
                let manager = FileManager.default
                var outputs: [URL] = []
                let directory = MediaToolkit.outputDirectory.appendingPathComponent("导入素材", isDirectory: true)
                do { try manager.createDirectory(at: directory, withIntermediateDirectories: true) }
                catch { return ([], urls.count) }
                for input in urls {
                    let access = input.startAccessingSecurityScopedResource()
                    defer { if access { input.stopAccessingSecurityScopedResource() } }
                    var coordinationError: NSError?
                    NSFileCoordinator().coordinate(readingItemAt: input, options: [], error: &coordinationError) { url in
                        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
                        let staging = directory.appendingPathComponent(".import-" + UUID().uuidString)
                        defer { try? manager.removeItem(at: staging) }
                        do {
                            try manager.copyItem(at: url, to: staging)
                            let destination = MediaToolkit.uniqueURL(input.lastPathComponent, in: directory)
                            try manager.moveItem(at: staging, to: destination)
                            outputs.append(destination)
                        } catch { }
                    }
                }
                return (outputs, urls.count - outputs.count)
            }.value
            importing = false
            if result.failed > 0 { error = "\(result.failed) 个文件未能导入，可从系统文件重新选择。" }
            for output in result.outputs {
                work.record(id: "asset-import:" + UUID().uuidString, title: output.lastPathComponent,
                            detail: "本机导入", source: .tool, outputs: [output], refresh: false)
            }
            files.refresh()
        }
    }
}

struct AssetLibraryItem: Identifiable {
    let title: String
    let source: String
    let file: LocalFileItem
    let showsDownloadDirectory: Bool

    var id: String { file.id }
}
