import SwiftUI

/// The same expandable tree is used before selecting seed content and after a task has started.
struct TorrentFilesView<Row: View, Toolbar: View>: View {
    let torrentID: Int
    let files: [BTFile]
    let thumbnail: (BTFile) -> FileThumbnailSource?
    @ViewBuilder let toolbar: () -> Toolbar
    @ViewBuilder let row: (BTFile, String, FileThumbnailSource?) -> Row

    @AppStorage("bt.fileOrder") private var order = FileSortOrder.name
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var filter: LocalFileItem.Kind?
    @State private var expanded: Set<String> = []

    private var tree: [FileFolderNode<BTFile>] {
        let entries = files.filter { filter == nil || $0.kind == filter }.map { file in
            let parts = file.name.split(separator: "/")
            return FolderFile(id: "\(file.id)", title: parts.last.map(String.init) ?? file.name,
                              kind: file.kind, size: Int64(clamping: file.size), modified: .distantPast,
                              thumbnail: thumbnail(file), item: file,
                              folders: parts.dropLast().map { .directory(String($0)) })
        }
        return FileFolderNode.tree(entries, sort: order)
    }

    var body: some View {
        let kinds = Set(files.map(\.kind))
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    toolbar()
                    Spacer(minLength: 8)
                    sortMenu
                }
                VStack(alignment: .leading, spacing: 0) {
                    toolbar()
                    sortMenu
                }
            }
            FileTypeChips(kinds: LocalFileItem.Kind.allCases.filter { kinds.contains($0) }, selection: $filter)

            LazyVStack(spacing: 0) {
                ForEach(tree.flatMap { $0.visibleRows(expanded: expanded) }) { entry in
                    if let file = entry.node.file {
                        row(file.item, file.title, file.thumbnail)
                            .modifier(FileBranchInset(depth: entry.depth))
                    } else {
                        folder(entry.node)
                            .modifier(FileBranchInset(depth: entry.depth))
                    }
                }
            }
        }
    }

    private var sortMenu: some View {
        FileSortMenu(order: $order, options: [.name, .type, .size])
    }

    private func folder(_ node: FileFolderNode<BTFile>) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                if expanded.contains(node.id) { expanded.remove(node.id) }
                else { expanded.insert(node.id) }
            }
        } label: {
            FileFolderLabel(title: node.title, detail: nil, count: node.count, size: node.size,
                            thumbnail: node.thumbnail, expanded: expanded.contains(node.id))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("torrent:\(torrentID)/\(node.id)")
    }
}
