import SwiftUI

struct RemoteFoldersView: View {
    let catalog: RemoteCatalog

    @EnvironmentObject private var app: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var trail: [Location]
    @State private var cache: [RemoteCatalog.Folder: [RemoteCatalog.Entry]] = [:]
    @State private var selected: Set<URL> = []
    @State private var selecting = false
    @State private var revision = 0
    @State private var loading = true
    @State private var error: String?
    @State private var batchError: String?
    @State private var collecting: Task<Void, Never>?

    private struct Location: Hashable {
        let name: String
        let folder: RemoteCatalog.Folder
    }

    private struct Load: Hashable {
        let folder: RemoteCatalog.Folder
        let revision: Int
    }

    init(catalog: RemoteCatalog) {
        self.catalog = catalog
        _trail = State(initialValue: [Location(name: catalog.title, folder: catalog.root)])
    }

    private var current: Location { trail.last! }
    private var entries: [RemoteCatalog.Entry] { cache[current.folder] ?? [] }
    private var collectionIsIndex: Bool { current.folder.kind == .githubReleases && entries.allSatisfy(\.isFolder) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                locationBar
                    .background(Theme.pageBackground)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        content
                    }
                    .frame(maxWidth: 600)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity)
                }
                .refreshable { await load(current.folder, refresh: true) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
            .background(Theme.pageBackground)
            .navigationTitle(catalog.access.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { collecting?.cancel(); dismiss() }
                        .accessibilityIdentifier("remote-close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("刷新目录", systemImage: "arrow.clockwise") { revision += 1 }
                        if let website = catalog.website { Link(destination: website) { Label("在 GitHub 中打开", systemImage: "safari") } }
                    } label: { Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44) }
                    .accessibilityLabel("目录菜单")
                    .disabled(collecting != nil)
                }
            }
            .task(id: Load(folder: current.folder, revision: revision)) {
                await load(current.folder, refresh: revision > 0)
            }
        }
        .interactiveDismissDisabled(collecting != nil)
        .onDisappear { collecting?.cancel() }
    }

    private var locationBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(catalog.subtitle)
                .font(.footnote).foregroundStyle(Theme.textSecondary).lineLimit(1)
            HStack(alignment: .top) {
                Text(current.name)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("remote-directory-heading")
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if !entries.isEmpty {
                    Button(selecting ? "完成" : "选择") {
                        selecting.toggle()
                        if !selecting { selected.removeAll() }
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(collecting != nil)
                    .accessibilityIdentifier("remote-select-mode")
                }
            }
            if trail.count > 1 {
                Button {
                    navigate(to: Array(trail.dropLast()))
                } label: {
                    Label(trail.dropLast().last?.name ?? "返回上一级", systemImage: "chevron.left")
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("返回上一级")
                .accessibilityIdentifier("remote-up")
                .disabled(collecting != nil)
            }
        }
        .frame(maxWidth: 600, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var content: some View {
        if let error {
            EmptyHint(title: "目录读取失败", detail: error, systemImage: "exclamationmark.circle")
            Button("重试") { revision += 1 }
                .buttonStyle(FlowButtonStyle())
                .accessibilityIdentifier("remote-retry")
        } else if loading && entries.isEmpty {
            ProgressView("正在读取目录")
                .tint(Theme.accent)
                .frame(maxWidth: .infinity, minHeight: 116)
        } else if entries.isEmpty {
            EmptyHint(title: current.folder.kind == .githubReleases ? "暂无发行文件" : "空目录",
                      detail: "", systemImage: "folder")
        } else {
            if let batchError {
                Label(batchError, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(Theme.warning)
            }
            LazyVStack(spacing: 0) {
                ForEach(entries) { entry in row(entry) }
            }
            .disabled(collecting != nil)
        }
    }

    private func row(_ entry: RemoteCatalog.Entry) -> some View {
        HStack(spacing: 5) {
            if selecting {
                Button { toggle(entry) } label: {
                    Image(systemName: selected.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 19))
                        .foregroundStyle(selected.contains(entry.id) ? Theme.accent : Theme.textSecondary)
                        .frame(width: 44, height: 54)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("选择 \(entry.name)")
                .accessibilityAddTraits(selected.contains(entry.id) ? .isSelected : [])
                .accessibilityIdentifier("remote-select:" + entry.name)
            }
            Button {
                if case .folder(let subfolder) = entry.target {
                    navigate(to: trail + [Location(name: entry.name, folder: subfolder)])
                } else {
                    selecting = true
                    toggle(entry)
                }
            } label: {
                HStack(spacing: 10) {
                    let icon = entry.isFolder ? "folder" : LocalFileItem.kind(for: entry.id).systemImage
                    FlowIcon(symbol: icon, size: 35, emphasized: entry.isFolder)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.name)
                            .foregroundStyle(Theme.textPrimary)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                        if let size = entry.size {
                            Text(MediaToolkit.sizeLabel(size))
                                .font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    Spacer(minLength: 3)
                    Image(systemName: entry.isFolder ? "chevron.right" : "arrow.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                }
                .frame(minHeight: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("remote-entry:" + entry.name)
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    @ViewBuilder
    private var actionBar: some View {
        if collecting != nil || (error == nil && !loading && !entries.isEmpty) {
            VStack(spacing: 8) {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                if collecting != nil {
                    HStack {
                        ProgressView().tint(Theme.accent)
                        Text("正在整理下载文件…").font(.footnote)
                        Spacer()
                        Button("取消") { collecting?.cancel() }
                            .font(.footnote).frame(minHeight: 44)
                    }
                    .padding(.horizontal, 18)
                } else if !collectionIsIndex || selecting {
                    Button {
                        enqueue(selected.isEmpty ? entries : entries.filter { selected.contains($0.id) })
                    } label: {
                        Label(selecting ? "下载所选 \(selected.count) 项" : "下载此目录", systemImage: "arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(FlowButtonStyle(primary: true))
                    .disabled(selecting && selected.isEmpty)
                    .accessibilityIdentifier("remote-download")
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
                }
            }
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
            .background(Theme.pageBackground)
        }
    }

    private func navigate(to route: [Location]) {
        selected = []
        selecting = false
        error = nil
        batchError = nil
        revision = 0
        loading = cache[route.last!.folder] == nil
        trail = route
    }

    @MainActor
    private func load(_ folder: RemoteCatalog.Folder, refresh: Bool) async {
        if !refresh, cache[folder] != nil { loading = false; return }
        loading = true
        error = nil
        do {
            let result = try await catalog.contents(of: folder)
            try Task.checkCancellation()
            cache[folder] = result
        } catch {
            if !Task.isCancelled, current.folder == folder { self.error = error.localizedDescription }
        }
        if !Task.isCancelled, current.folder == folder { loading = false }
    }

    private func toggle(_ entry: RemoteCatalog.Entry) {
        if !selected.insert(entry.id).inserted { selected.remove(entry.id) }
    }

    private func enqueue(_ rootEntries: [RemoteCatalog.Entry]) {
        guard collecting == nil, !rootEntries.isEmpty else { return }
        batchError = nil
        let name = current.name
        collecting = Task {
            defer { collecting = nil }
            var pending = rootEntries.reversed().map { ($0, [String]()) }
            var inspected = 0
            var files: [DirectDownloader.Item] = []
            do {
                while let (entry, parents) = pending.popLast() {
                    try Task.checkCancellation()
                    inspected += 1
                    guard inspected <= 2_000, parents.count <= 32 else { throw RemoteCatalogError.batchTooLarge }
                    switch entry.target {
                    case .file(let url):
                        files.append(.init(url: url, name: entry.name, access: catalog.access,
                                           directories: parents, expectedBytes: entry.size))
                    case .folder(let location):
                        let children: [RemoteCatalog.Entry]
                        if let known = cache[location] {
                            children = known
                        } else {
                            children = try await catalog.contents(of: location)
                            try Task.checkCancellation()
                            cache[location] = children
                        }
                        pending.append(contentsOf: children.reversed().map { ($0, parents + [entry.name]) })
                    }
                }
                try Task.checkCancellation()
                guard !files.isEmpty else { batchError = "所选目录没有可下载的文件。"; return }
                let count = app.directDownloader.enqueue(files, folderTitle: name, source: catalog.access.title)
                guard count > 0 else { batchError = "这些文件已在下载队列中。"; return }
                dismiss()
                app.work.openQueue()
                app.toast = "已加入 \(count) 个文件"
            } catch {
                if !Task.isCancelled { batchError = error.localizedDescription }
            }
        }
    }
}
