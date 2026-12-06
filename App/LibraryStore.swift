import Foundation
import Combine

/// 资料库条目。只保存相对文件名，绝对路径运行时拼（沙盒路径可能变化）。
struct LibraryItem: Identifiable, Codable, Hashable {
    enum Kind: String, Codable {
        case video
        case cover
        case metadata
    }

    let id: UUID
    let kind: Kind
    let fileName: String
    let createdAt: Date
    let sizeBytes: Int64
    let platform: Platform
    let title: String
    let author: String?
    let contentId: String?
    let qualityLabel: String?
    let durationSeconds: Double?

    var displaySize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

/// 本地资料库：Documents/BiliSavePro。
/// 打开 `UIFileSharingEnabled` 后可直接在「文件」App 的「我的 iPhone」里看到。
@MainActor
final class LibraryStore: ObservableObject {

    @Published private(set) var items: [LibraryItem] = []

    static let directoryName = "BiliSavePro"
    static let indexFileName = "library.json"
    static let platformDownloads = "平台下载"
    static let remoteDownloads = "远程下载"
    static let directDownloads = "直链下载"

    private let fileManager = FileManager.default
    let rootDirectory: URL

    init() {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        rootDirectory = documents.appendingPathComponent(Self.directoryName, isDirectory: true)

        if !fileManager.fileExists(atPath: rootDirectory.path) {
            try? fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        }
        reload()
    }

    var indexURL: URL { rootDirectory.appendingPathComponent(Self.indexFileName) }

    func url(for item: LibraryItem) -> URL {
        rootDirectory.appendingPathComponent(item.fileName)
    }

    // MARK: - 查询

    var videos: [LibraryItem] {
        items.filter { $0.kind == .video }.sorted { $0.createdAt > $1.createdAt }
    }

    var covers: [LibraryItem] {
        items.filter { $0.kind == .cover }.sorted { $0.createdAt > $1.createdAt }
    }

    func totalBytes() -> Int64 {
        items.reduce(0) { $0 + $1.sizeBytes }
    }

    /// 重名处理：与磁盘上已有文件及索引双重比对
    func uniqueFileName(_ proposed: String) -> String {
        var existing = Set(items.map { $0.fileName.lowercased() })
        if let onDisk = try? fileManager.contentsOfDirectory(atPath: rootDirectory.path) {
            existing.formUnion(onDisk.map { $0.lowercased() })
        }
        return FilenameSanitizer.uniquify(proposed, existingLowercased: existing)
    }

    // MARK: - 写入

    func register(
        kind: LibraryItem.Kind,
        fileName: String,
        platform: Platform,
        title: String,
        author: String?,
        contentId: String?,
        qualityLabel: String?,
        durationSeconds: Double?
    ) {
        let fileURL = rootDirectory.appendingPathComponent(fileName)
        let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let item = LibraryItem(
            id: UUID(),
            kind: kind,
            fileName: fileName,
            createdAt: Date(),
            sizeBytes: size,
            platform: platform,
            title: title,
            author: author,
            contentId: contentId,
            qualityLabel: qualityLabel,
            durationSeconds: durationSeconds
        )
        items.append(item)
        persist()
    }

    /// Publishes validated video and its sidecars as one folder.
    func saveDownload(video: URL, cover: (Data, String)?, media: ResolvedMedia,
                      title: String, quality: String, duration: Double, preferredVideoName: String? = nil) throws -> [URL] {
        let platformFolder = rootDirectory.appendingPathComponent(Self.platformDownloads, isDirectory: true)
            .appendingPathComponent(media.platform.displayName, isDirectory: true)
        try fileManager.createDirectory(at: platformFolder, withIntermediateDirectories: true)

        let staging = rootDirectory.appendingPathComponent(".incoming-" + UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: staging) }

        let qualityName = FilenameSanitizer.sanitizeComponent(quality, maxCharacters: 16)
        let videoName = preferredVideoName ?? (qualityName.isEmpty ? "视频.mp4" : "视频-\(qualityName).mp4")
        try fileManager.moveItem(at: video, to: staging.appendingPathComponent(videoName))
        var contents: [(String, LibraryItem.Kind)] = [(videoName, .video)]
        let metadataName = "详情.json"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(media),
           (try? data.write(to: staging.appendingPathComponent(metadataName), options: .atomic)) != nil {
            contents.append((metadataName, .metadata))
        }
        if let (data, ext) = cover {
            let name = "封面." + ext
            if (try? data.write(to: staging.appendingPathComponent(name), options: .atomic)) != nil {
                contents.append((name, .cover))
            }
        }

        var folderName = FilenameSanitizer.sanitizeComponent(title, maxCharacters: 64)
        while folderName.utf8.count > 170 { folderName.removeLast() }
        if folderName.isEmpty { folderName = "视频" }
        let destination = MediaToolkit.uniqueURL(folderName, in: platformFolder)
        try fileManager.moveItem(at: staging, to: destination)
        let relativeBase = "\(Self.platformDownloads)/\(media.platform.displayName)/\(destination.lastPathComponent)"
        let result = contents.map { destination.appendingPathComponent($0.0) }
        let now = Date()
        let indexed = zip(contents, result).map { entry, file in
            LibraryItem(id: UUID(), kind: entry.1, fileName: "\(relativeBase)/\(entry.0)",
                        createdAt: now,
                        sizeBytes: Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0),
                        platform: media.platform, title: title, author: media.author, contentId: media.contentId,
                        qualityLabel: entry.1 == .video ? quality : nil,
                        durationSeconds: entry.1 == .video ? duration : nil)
        }
        items.append(contentsOf: indexed)
        persist()
        return result
    }

    func saveCover(data: Data, proposedName: String, platform: Platform, title: String, contentId: String?) throws -> String {
        let name = uniqueFileName(proposedName)
        let url = rootDirectory.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        register(kind: .cover, fileName: name, platform: platform, title: title,
                 author: nil, contentId: contentId, qualityLabel: nil, durationSeconds: nil)
        return name
    }

    // MARK: - 删除

    func delete(_ item: LibraryItem) throws {
        let url = self.url(for: item)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
        items.removeAll { $0.id == item.id }
        persist()
    }

    /// 「删除全部下载和元数据」
    func deleteAll() throws {
        let contents = (try? fileManager.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in contents {
            try? fileManager.removeItem(at: url)
        }
        items = []
        persist()
    }

    // MARK: - 持久化

    func reload() {
        guard let data = try? Data(contentsOf: indexURL) else { items = []; return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode([LibraryItem].self, from: data))
            ?? (try? JSONDecoder().decode([LibraryItem].self, from: data)) ?? []
        let paths = LibraryPaths(documents: rootDirectory.deletingLastPathComponent())
        items = decoded.filter { item in
            let expected = "\(Self.directoryName)/\(item.fileName)"
            guard let file = paths.url(expected) else { return false }
            return (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(items) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}
