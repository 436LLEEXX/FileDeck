import SwiftUI
import AVKit

/// 资料库：本地已保存的视频 / 封面 / 元数据。
struct LibraryView: View {

    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var library: LibraryStore

    @State private var filter: Filter = .video
    @State private var playing: LibraryItem?
    @State private var pendingDelete: LibraryItem?
    @State private var showClearConfirm = false

    enum Filter: String, CaseIterable, Identifiable {
        case video, cover, metadata
        var id: String { rawValue }
        var label: String {
            switch self {
            case .video: return "视频"
            case .cover: return "封面"
            case .metadata: return "元数据"
            }
        }
    }

    private var filteredItems: [LibraryItem] {
        let kind: LibraryItem.Kind = {
            switch filter {
            case .video: return .video
            case .cover: return .cover
            case .metadata: return .metadata
            }
        }()
        return library.items.filter { $0.kind == kind }.sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TerminalSegmented(
                    options: Filter.allCases.map { .init(value: $0, label: $0.label) },
                    selection: $filter
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                if filteredItems.isEmpty {
                    Spacer()
                    EmptyHint(
                        title: "还没有\(filter.label)文件",
                        detail: "下载完成后会出现在这里，也可以直接在「文件」App 的 BiliSavePro 目录里查看",
                        systemImage: filter == .video ? "film" : "photo.on.rectangle"
                    )
                    Spacer()
                } else {
                    List {
                        ForEach(filteredItems) { item in
                            row(item)
                                .listRowBackground(Theme.card)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        pendingDelete = item
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.pageBackground)
            .navigationTitle("资料库")
            .toolbar {
                // 统一文件库入口：B 站下载 + 磁力下载都在这里看
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        FilesBrowserView()
                    } label: {
                        Image(systemName: "folder")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Text("占用 \(ByteCountFormatter.string(fromByteCount: library.totalBytes(), countStyle: .file))")
                        Button("在文件中查看") { openInFiles() }
                        Button("删除全部下载和元数据", role: .destructive) {
                            showClearConfirm = true
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .videoPlayer(item: $playing) { (library.url(for: $0), $0.title) }
            .alert("删除文件", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            )) {
                Button("删除", role: .destructive) {
                    if let item = pendingDelete {
                        try? library.delete(item)
                    }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("将从资料库和本地存储中永久删除「\(pendingDelete?.fileName ?? "")」。")
            }
            .confirmationDialog("删除全部下载和元数据？", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("全部删除", role: .destructive) {
                    app.clearAllDownloads()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("包括所有视频、封面、元数据 JSON 与导入历史，操作不可撤销。")
            }
        }
    }

    private func row(_ item: LibraryItem) -> some View {
        Button {
            if item.kind == .video {
                playing = item
            }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(item.platform.tintColor.opacity(0.14))
                    Image(systemName: iconName(for: item))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(item.platform.tintColor)
                }
                .frame(width: 38, height: 38)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                    Text("\(item.displaySize) · \(item.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                    Text(item.fileName)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Theme.textSecondary.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                ShareLink(item: library.url(for: item)) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.footnote)
                }
                .buttonStyle(.borderless)
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }

    private func iconName(for item: LibraryItem) -> String {
        switch item.kind {
        case .video: return "play.fill"
        case .cover: return "photo.fill"
        case .metadata: return "curlybraces"
        }
    }

    private func openInFiles() {
        // 打开「文件」App 中本 App 的目录
        guard let url = URL(string: "shareddocuments://\(library.rootDirectory.path)") else { return }
        UIApplication.shared.open(url)
    }
}

