import SwiftUI

enum FileSortOrder: String, CaseIterable, Identifiable {
    case recent = "最近修改"
    case name = "按名称"
    case size = "按大小"
    case type = "按类型"

    var id: String { rawValue }
}

struct FileFolderName: Hashable {
    let id: String
    let title: String
    var detail: String? = nil

    static func directory(_ name: String) -> Self {
        Self(id: "directory:\(name)", title: name)
    }
}

struct FolderFile<Item> {
    let id: String
    let title: String
    let kind: LocalFileItem.Kind
    let size: Int64
    let modified: Date
    let thumbnail: FileThumbnailSource?
    let item: Item
    var folders: [FileFolderName]
}

struct FileFolderNode<Item>: Identifiable {
    let id: String
    let title: String
    let detail: String?
    let size: Int64
    let modified: Date
    let representativeKind: LocalFileItem.Kind
    let thumbnail: FileThumbnailSource?
    let count: Int
    let file: FolderFile<Item>?
    let children: [Self]

    private var coverRank: Int {
        guard let thumbnail else { return 3 }
        if thumbnail.kind == .image {
            return thumbnail.url.deletingPathExtension().lastPathComponent.localizedStandardContains("cover") ||
                thumbnail.url.deletingPathExtension().lastPathComponent == "封面" ? 0 : 1
        }
        return 2
    }

    static func tree(_ files: [FolderFile<Item>], sort: FileSortOrder) -> [Self] {
        branch(files, depth: 0, prefix: "folder", sort: sort)
    }

    static func membership(_ files: [FolderFile<Item>]) -> [String: [Item]] {
        var groups: [String: [Item]] = [:]
        for file in files {
            var prefix = "folder"
            for folder in file.folders {
                prefix += "/" + folder.id
                groups[prefix, default: []].append(file.item)
            }
        }
        return groups
    }

    private static func branch(_ files: [FolderFile<Item>], depth: Int, prefix: String,
                               sort: FileSortOrder) -> [Self] {
        var directories: [FileFolderName: [FolderFile<Item>]] = [:]
        var nodes: [Self] = []
        for file in files {
            if depth < file.folders.count {
                directories[file.folders[depth], default: []].append(file)
            } else {
                nodes.append(Self(id: "file:" + file.id, title: file.title, detail: nil,
                                  size: file.size, modified: file.modified, representativeKind: file.kind,
                                  thumbnail: file.thumbnail, count: 1, file: file, children: []))
            }
        }
        for (folder, entries) in directories {
            let id = prefix + "/" + folder.id
            let children = branch(entries, depth: depth + 1, prefix: id, sort: sort)
            let preview = children.min { $0.coverRank < $1.coverRank }
            nodes.append(Self(id: id, title: folder.title, detail: folder.detail,
                              size: children.reduce(0) { sum, child in
                                  let total = sum.addingReportingOverflow(child.size)
                                  return total.overflow ? .max : total.partialValue
                              },
                              modified: children.map(\.modified).max() ?? .distantPast,
                              representativeKind: children.min { $0.representativeKind.order < $1.representativeKind.order }?.representativeKind ?? .other,
                              thumbnail: preview?.thumbnail, count: entries.count, file: nil, children: children))
        }
        return nodes.sorted { a, b in
            switch sort {
            case .recent where a.modified != b.modified: return a.modified > b.modified
            case .size where a.size != b.size: return a.size > b.size
            case .type where a.representativeKind.order != b.representativeKind.order:
                return a.representativeKind.order < b.representativeKind.order
            default: break
            }
            let byName = a.title.localizedStandardCompare(b.title)
            return byName == .orderedSame ? a.id < b.id : byName == .orderedAscending
        }
    }

    func visibleRows(expanded: Set<String>, depth: Int = 0) -> [FileFolderRow<Item>] {
        let row = FileFolderRow(node: self, depth: depth)
        guard expanded.contains(id) else { return [row] }
        return [row] + children.flatMap { $0.visibleRows(expanded: expanded, depth: depth + 1) }
    }

    /// Opens the ancestors of a located result while leaving unrelated folders alone.
    func reveal(_ files: Set<String>, into expanded: inout Set<String>) -> Bool {
        if let file { return files.contains(file.id) }
        var contains = false
        for child in children where child.reveal(files, into: &expanded) {
            contains = true
        }
        if contains { expanded.insert(id) }
        return contains
    }
}

struct FileFolderRow<Item>: Identifiable {
    let node: FileFolderNode<Item>
    let depth: Int
    var id: String { node.id }
}

struct FileFolderLabel: View {
    let title: String
    let detail: String?
    let count: Int
    let size: Int64
    let thumbnail: FileThumbnailSource?
    let expanded: Bool

    var body: some View {
        HStack(spacing: 11) {
            FileRowThumbnail(source: thumbnail, icon: expanded ? "folder.fill" : "folder", isFolder: true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                Text([detail, "\(count) 项", MediaToolkit.sizeLabel(size)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .foregroundStyle(expanded ? Theme.accent : Theme.textSecondary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(expanded ? "已展开" : "已折叠")
    }
}

struct FileSortMenu: View {
    @Binding var order: FileSortOrder
    var options = FileSortOrder.allCases

    var body: some View {
        Menu {
            Picker("文件排序", selection: $order) {
                ForEach(options) { option in Text(option.rawValue).tag(option) }
            }
        } label: {
            Label(order.rawValue, systemImage: "arrow.up.arrow.down")
                .labelStyle(.titleAndIcon)
                .font(.footnote.weight(.medium))
                .frame(minHeight: 44)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize()
        }
        .accessibilityLabel("文件排序")
        .accessibilityValue(order.rawValue)
    }
}

struct FileTypeChips: View {
    let kinds: [LocalFileItem.Kind]
    @Binding var selection: LocalFileItem.Kind?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                FlowFilterChip(title: "全部", selected: selection == nil) { selection = nil }
                ForEach(kinds, id: \.self) { kind in
                    FlowFilterChip(title: kind.label, selected: selection == kind) { selection = kind }
                }
            }
        }
    }
}

struct FileBranchInset: ViewModifier {
    let depth: Int

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
            .padding(.leading, CGFloat(min(depth, 3) * 15))
            .overlay(alignment: .leading) {
                if depth > 0 {
                    Rectangle().fill(Theme.accentMuted).frame(width: 1)
                        .padding(.leading, CGFloat((min(depth, 3) - 1) * 15 + 4))
                }
            }
    }
}
