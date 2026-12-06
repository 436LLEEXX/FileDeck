import Foundation
import Combine
import Darwin

/// 资料库里的一条本地文件记录（B 站下载 + BT 下载统一表示）。
struct LocalFileItem: Identifiable, Hashable {

    enum Kind: String, CaseIterable, Sendable {
        case video, gif, image, audio, pdf, archive, text, other

        var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }

        var label: String {
            switch self {
            case .video: return "视频"
            case .gif: return "GIF"
            case .image: return "图片"
            case .text: return "文本"
            case .pdf: return "PDF"
            case .audio: return "音频"
            case .archive: return "压缩包"
            case .other: return "其它"
            }
        }

        var systemImage: String {
            switch self {
            case .video: return "play.rectangle"
            case .gif: return "rectangle.on.rectangle"
            case .image: return "photo"
            case .text: return "doc.text"
            case .pdf: return "doc.richtext"
            case .audio: return "music.note"
            case .archive: return "archivebox"
            case .other: return "doc"
            }
        }
    }

    /// 来源：B 站解析下载 / BT 磁力
    enum Origin: String {
        case bili, bt

        var label: String {
            switch self {
            case .bili: return "B 站"
            case .bt: return "磁力"
            }
        }
    }

    let id: String          // 资料库用相对路径，磁力预览用本地 URL
    let url: URL
    let displayName: String
    let size: Int64
    let modified: Date
    let origin: Origin
    let kind: Kind

    var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var thumbnailSource: FileThumbnailSource? {
        FileThumbnailSource(url: url, kind: kind, modified: modified, size: size)
    }

    /// 能不能直接在 App 里预览
    var isPreviewable: Bool {
        switch kind {
        case .video, .gif, .image, .text, .pdf, .audio: return true
        default: return false
        }
    }

    static func kind(for url: URL) -> Kind {
        if ArchiveTool.suffix(url) != nil { return .archive }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "mp4", "m4v", "mov", "mkv", "avi", "ts", "webm", "flv", "wmv", "mpg", "mpeg", "rmvb", "3gp":
            return .video
        case "gif":
            return .gif
        case "jpg", "jpeg", "png", "heic", "heif", "webp", "bmp", "tiff":
            return .image
        case "txt", "log", "md", "json", "xml", "csv", "srt", "ass", "vtt", "ini", "conf", "yml", "yaml", "swift", "py", "js", "html", "css":
            return .text
        case "pdf":
            return .pdf
        case "mp3", "m4a", "aac", "flac", "wav", "opus", "ogg", "ape":
            return .audio
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso", "img", "dmg":
            return .archive
        default:
            return .other
        }
    }
}

/// 扫描本机下载目录，汇总成统一的文件列表。
///
/// 两套产物的来源不同，但用户希望能「在一个地方看到所有下载好的东西」：
/// - B 站解析下载 → `Documents/BiliSavePro/`
/// - BT 磁力      → `Documents/Downloads/`（多文件种子会有子目录）
@MainActor
final class FilesLibrary: ObservableObject {

    @Published private(set) var items: [LocalFileItem] = []
    @Published private(set) var isScanning = false

    struct MediaSidecar: Decodable {
        let platform: Platform
        let title: String
        let contentId: String?
    }

    private(set) var mediaSidecars: [String: MediaSidecar] = [:]
    private var sidecarDates: [String: Date] = [:]

    private let fileManager = FileManager.default
    var pendingBTPaths: Set<String> = []

    private var paths: LibraryPaths { LibraryPaths(documents: biliDirectory.deletingLastPathComponent()) }

    var biliDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(LibraryStore.directoryName, isDirectory: true)
    }

    var btDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    /// 这些是引擎/系统的内部文件，不该出现在资料库里
    private let ignoredNames: Set<String> = [".session", ".trash", "bt-status.json", "diag.log"]


    func refresh() {
        isScanning = true
        var result: [LocalFileItem] = []
        result.append(contentsOf: scan(directory: biliDirectory, origin: .bili))
        result.append(contentsOf: scan(directory: btDirectory, origin: .bt))
        refreshSidecars(from: result)
        items = result.sorted { $0.modified > $1.modified }
        isScanning = false
    }

    func items(kind: LocalFileItem.Kind?) -> [LocalFileItem] {
        guard let kind else { return items }
        return items.filter { $0.kind == kind }
    }

    /// 按类型统计（过滤条上用）
    func counts() -> [LocalFileItem.Kind: Int] {
        var map: [LocalFileItem.Kind: Int] = [:]
        for item in items {
            map[item.kind, default: 0] += 1
        }
        return map
    }

    /// Remove the confirmed files and prune only directories that are now empty.
    func delete(_ targets: [LocalFileItem]) -> Set<String> {
        var removed: Set<String> = []
        var parents: Set<String> = []
        for target in targets {
            // Recheck the sandbox path and unfinished torrents when the dialog is accepted.
            guard !pendingBTPaths.contains(target.id), let url = paths.url(target.id) else { continue }
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                try fileManager.removeItem(at: url)
            } catch {
                let failure = error as NSError
                guard failure.domain == NSCocoaErrorDomain,
                      [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) else { continue }
            }
            removed.insert(target.id)
            if target.kind == .video {
                for companion in companions(afterRemovingVideo: url) {
                    guard let id = paths.relative(companion), let safeURL = paths.url(id),
                          !pendingBTPaths.contains(id) else { continue }
                    if (try? fileManager.removeItem(at: safeURL)) != nil { removed.insert(id) }
                }
            }
            var parts = target.id.split(separator: "/").dropLast()
            while parts.count > 1 {
                parents.insert(parts.joined(separator: "/"))
                parts = parts.dropLast()
            }
        }
        for parent in parents.sorted(by: { $0.count > $1.count }) {
            guard let url = paths.url(parent) else { continue }
            // rmdir is nonrecursive; hidden files and unfinished downloads keep the directory intact.
            url.withUnsafeFileSystemRepresentation { path in
                if let path { _ = Darwin.rmdir(path) }
            }
        }
        refresh()
        return removed
    }

    /// Only platform downloads have the app-generated sidecar naming convention.
    private func companions(afterRemovingVideo url: URL) -> [URL] {
        guard let relative = paths.relative(url) else { return [] }
        let parts = relative.split(separator: "/")
        guard parts.count == 5, parts[0] == LibraryStore.directoryName,
              parts[1] == LibraryStore.platformDownloads,
              Platform.allCases.contains(where: { $0.displayName == String(parts[2]) }) else { return [] }
        let folder = url.deletingLastPathComponent()
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let entries = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(resourceKeys)),
              !entries.contains(where: { LocalFileItem.kind(for: $0) == .video }) else { return [] }
        return entries.filter { entry in
            let kind = LocalFileItem.kind(for: entry)
            let isCover = entry.deletingPathExtension().lastPathComponent == "封面" &&
                (kind == .image || kind == .gif)
            guard isCover || entry.lastPathComponent == "详情.json",
                  let values = try? entry.resourceValues(forKeys: resourceKeys) else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
    }

    // MARK: - 扫描

    private func refreshSidecars(from items: [LocalFileItem]) {
        var current: [String: Date] = [:]
        for item in items where item.kind == .text && item.url.pathExtension.lowercased() == "json" &&
            item.id.split(separator: "/").count == 2 && item.size <= 1024 * 1024 &&
            Platform.allCases.contains(where: { item.displayName.hasPrefix($0.fileTag + "-") }) {
            current[item.id] = item.modified
            if sidecarDates[item.id] == item.modified { continue }
            mediaSidecars[item.id] = (try? Data(contentsOf: item.url, options: .mappedIfSafe))
                .flatMap { try? JSONDecoder().decode(MediaSidecar.self, from: $0) }
        }
        mediaSidecars = mediaSidecars.filter { current[$0.key] != nil }
        sidecarDates = current
    }

    private func scan(directory: URL, origin: LocalFileItem.Origin) -> [LocalFileItem] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: keys,
                                                      options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var results: [LocalFileItem] = []
        for case let url as URL in enumerator {
            if ignoredNames.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let ext = url.pathExtension.lowercased()
            if ext == "part" || ext == "bitv" || (ext.hasPrefix("seg") && Int(ext.dropFirst(3)) != nil) { continue }
            if let item = makeItem(url: url, origin: origin) { results.append(item) }
        }
        return results
    }

    private func makeItem(url: URL, origin: LocalFileItem.Origin) -> LocalFileItem? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true, let path = paths.relative(url),
              path != "\(LibraryStore.directoryName)/\(LibraryStore.indexFileName)",
              !pendingBTPaths.contains(path) else { return nil }

        let size = Int64(values.fileSize ?? 0)

        return LocalFileItem(
            id: path,
            url: url,
            displayName: url.lastPathComponent,
            size: size,
            modified: values.contentModificationDate ?? Date.distantPast,
            origin: origin,
            kind: LocalFileItem.kind(for: url)
        )
    }
}
