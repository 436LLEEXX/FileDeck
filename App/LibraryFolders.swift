import CloudnWorkspace
import Foundation

enum LibraryGrouping: String, CaseIterable, Identifiable {
    case downloads = "按下载分组"
    case source = "按来源分组"
    case type = "按类型分组"

    var id: String { rawValue }
}

struct LibraryFolders {
    private struct Location {
        var source: FileFolderName
        var folders: [FileFolderName]
    }

    private struct LegacyMedia {
        let key: String
        let title: String
        let platform: Platform
    }

    private static let magnet = FileFolderName(id: "source:magnet", title: "磁力")
    private static let direct = FileFolderName(id: "source:direct", title: "直链下载")
    private static let tools = FileFolderName(id: "source:tools", title: "工具产物")
    private static let other = FileFolderName(id: "source:other", title: "本机文件")

    private let paths: [String: Location]
    private let videoDownloads: [String: FileFolderName]

    @MainActor
    init(files: FilesLibrary, library: LibraryStore, work: WorkStore) {
        let items = files.items
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let recorded = Dictionary(library.items.map { ("\(LibraryStore.directoryName)/\($0.fileName)", $0) },
                                  uniquingKeysWith: { _, newer in newer })
        var addresses = Dictionary(uniqueKeysWithValues: byID.map { key, item in (key, Self.originalLocation(item)) })
        Self.placeLegacy(items: items, records: recorded, sidecars: files.mediaSidecars, into: &addresses)

        for receipt in work.receipts.reversed() {
            let present = receipt.paths.compactMap { byID[$0] }
            switch receipt.source {
            case .magnet:
                let members = present.filter { $0.origin == .bt }
                let firstDirectory = members.first.flatMap { item -> Substring? in
                    let pieces = item.id.split(separator: "/")
                    return pieces.count > 2 ? pieces[1] : nil
                }
                let hasCommonDirectory = firstDirectory.map { String($0).localizedStandardCompare(receipt.title) == .orderedSame } == true &&
                    members.allSatisfy { item in
                    let pieces = item.id.split(separator: "/")
                    return pieces.count > 2 && pieces[1] == firstDirectory
                }
                let folder = FileFolderName(id: receipt.id, title: receipt.title, detail: "磁力")
                for item in members {
                    let names = Self.subfolders(item.id, drop: hasCommonDirectory ? 2 : 1)
                    addresses[item.id] = Location(source: Self.magnet, folders: [folder] + names)
                }
            case .direct:
                for item in present where item.origin != .bt {
                    if item.id.split(separator: "/").count == 2 {
                        addresses[item.id] = Location(source: Self.direct, folders: [Self.directFolder(item.kind.label)])
                    } else {
                        addresses[item.id]?.source = Self.direct
                    }
                }
            case .tool:
                let folder = FileFolderName(id: receipt.id, title: receipt.title, detail: receipt.detail)
                for item in present {
                    addresses[item.id] = Location(source: Self.tools, folders: present.count > 1 ? [folder] : [])
                }
            case .platform, .remote, .extraction:
                break
            }
        }

        let archives = items.filter { ArchiveTool.suffix($0.url) != nil }.sorted { $0.id.count < $1.id.count }
        for item in archives {
            guard let extraction = work.extraction(for: item.id), var location = addresses[item.id] else { continue }
            let file = FileFolderName(id: "archive:" + item.id, title: item.displayName)
            location.folders.append(file)
            addresses[item.id] = location
            let parentDepth = item.id.split(separator: "/").count
            for path in extraction.paths where byID[path] != nil {
                let inside = Self.subfolders(path, drop: parentDepth)
                addresses[path] = Location(source: location.source, folders: location.folders + inside)
            }
        }
        paths = addresses

        let websiteFiles = FileDeckDownloadServices.websiteDownloads()
        let websiteSources = FileDeckDownloadServices.websiteSourceNames
        var websiteDirectories: [String: FileFolderName] = [:]
        var byFile: [String: FileFolderName] = [:]
        for item in items where item.kind == .video {
            if let folder = addresses[item.id]?.folders.first,
               folder.id.hasPrefix("download:") || folder.id.hasPrefix("legacy:") ||
               (folder.id.hasPrefix("remote:") && folder.detail.map { websiteSources.contains($0) || $0 == "X" } == true) {
                websiteDirectories[folder.id] = folder
            } else if let source = websiteFiles[item.url.standardizedFileURL] {
                let parts = item.id.split(separator: "/")
                if parts.count > 3 {
                    let path = parts.dropLast().joined(separator: "/")
                    let title = String(parts[parts.count - 2])
                    websiteDirectories[path + "/"] = FileFolderName(id: "website:" + path, title: title, detail: source)
                } else {
                    byFile[item.id] = FileFolderName(id: "website:" + item.id,
                                                     title: item.url.deletingPathExtension().lastPathComponent,
                                                     detail: source)
                }
            }
        }
        for item in items {
            if let key = addresses[item.id]?.folders.first?.id, let folder = websiteDirectories[key] {
                byFile[item.id] = folder
            } else if let slash = item.id.lastIndex(of: "/"),
                      let folder = websiteDirectories[String(item.id[...slash])] {
                byFile[item.id] = folder
            }
        }
        videoDownloads = byFile
    }

    func videoDownload(for file: LocalFileItem) -> FileFolderName? { videoDownloads[file.id] }

    func folders(for file: LocalFileItem, grouping: LibraryGrouping) -> [FileFolderName] {
        guard let location = paths[file.id] else { return [] }
        switch grouping {
        case .downloads:
            return location.folders
        case .source:
            return [location.source] + location.folders
        case .type:
            return [FileFolderName(id: "kind:" + file.kind.rawValue, title: file.kind.label)]
        }
    }

    func relatedFiles(to targets: Set<String>) -> Set<String> {
        let folders = Set(targets.compactMap { paths[$0]?.folders.first?.id }.filter {
            $0.hasPrefix("legacy:") || $0.hasPrefix("download:") || $0.hasPrefix("remote:")
        })
        guard !folders.isEmpty else { return targets }
        return targets.union(paths.compactMap { key, location in
            guard let folder = location.folders.first?.id, folders.contains(folder) else { return nil }
            return key
        })
    }

    private static func directFolder(_ name: String) -> FileFolderName {
        FileFolderName(id: "direct-kind:" + name, title: name, detail: direct.title)
    }

    private static func platformSource(_ name: String) -> FileFolderName {
        FileFolderName(id: "source:platform:" + name, title: name)
    }

    private static func originalLocation(_ file: LocalFileItem) -> Location {
        let pieces = file.id.split(separator: "/")
        if file.origin == .bt {
            return Location(source: magnet, folders: subfolders(file.id, drop: 1))
        }
        if pieces.count >= 5 && (pieces[1] == LibraryStore.platformDownloads || pieces[1] == "Platform") {
            let source = String(pieces[2])
            let download = FileFolderName(id: "download:" + pieces.prefix(4).joined(separator: "/"),
                                          title: String(pieces[3]), detail: source)
            return Location(source: platformSource(source), folders: [download] + subfolders(file.id, drop: 4))
        }
        if pieces.count >= 4 && pieces[1] == LibraryStore.directDownloads {
            let name = String(pieces[2])
            return Location(source: direct, folders: [directFolder(name)] + subfolders(file.id, drop: 3))
        }
        if pieces.count >= 5 && pieces[1] == LibraryStore.remoteDownloads {
            let source = String(pieces[2])
            let remote = FileFolderName(id: "source:remote:" + source, title: source)
            let folder = FileFolderName(id: "remote:" + pieces.prefix(4).joined(separator: "/"),
                                        title: String(pieces[3]), detail: source)
            return Location(source: remote, folders: [folder] + subfolders(file.id, drop: 4))
        }
        return Location(source: other, folders: subfolders(file.id, drop: 1))
    }

    private static func subfolders(_ address: String, drop: Int) -> [FileFolderName] {
        address.split(separator: "/").dropFirst(drop).dropLast().map { .directory(String($0)) }
    }

    private static func legacyStem(_ item: LocalFileItem, platform: Platform) -> String {
        let stem = item.url.deletingPathExtension().lastPathComponent
        let prefix = platform.fileTag + "-"
        let visible = stem.hasPrefix(prefix) ? String(stem.dropFirst(prefix.count)) : stem
        return visible.replacingOccurrences(
            of: #"(?i)-(?:cover|[0-9]{3,4}p(?:60|hdr)?|[248]k|原画|最高|默认|gif)(?: \([0-9]+\))?$"#,
            with: "", options: .regularExpression
        )
    }

    private static func placeLegacy(items: [LocalFileItem], records: [String: LibraryItem],
                                    sidecars: [String: FilesLibrary.MediaSidecar], into paths: inout [String: Location]) {
        let legacy = items.filter { $0.origin != .bt && $0.id.split(separator: "/").count == 2 }
        var groups: [String: [LegacyMedia]] = [:]
        var media: [String: LegacyMedia] = [:]
        for item in legacy {
            let record = records[item.id]
            let sidecar = sidecars[item.id]
            guard let platform = sidecar?.platform ?? record?.platform ??
                Platform.allCases.first(where: { item.displayName.hasPrefix($0.fileTag + "-") }) else { continue }
            let stem = legacyStem(item, platform: platform)
            let stemKey = platform.rawValue + ":file:" + stem
            let contentId = sidecar?.contentId ?? record?.contentId
            let key = contentId.flatMap { $0.isEmpty ? nil : platform.rawValue + ":media:" + $0 } ?? stemKey
            let details = LegacyMedia(key: key, title: sidecar?.title ?? record?.title ?? stem, platform: platform)
            media[item.id] = details
            groups[stemKey, default: []].append(details)
        }

        var assigned: [String: LegacyMedia] = [:]
        for item in legacy {
            guard let info = media[item.id] else { continue }
            let stem = info.platform.rawValue + ":file:" + legacyStem(item, platform: info.platform)
            assigned[item.id] = groups[stem]?.first(where: { $0.key != stem }) ?? info
        }

        // A single label per key keeps siblings together even if an old part and its sidecar have different titles.
        var labels: [String: LegacyMedia] = [:]
        for item in legacy where sidecars[item.id] != nil || records[item.id]?.kind == .video {
            if let assigned = assigned[item.id] { labels[assigned.key] = assigned }
        }
        for item in legacy {
            guard let info = assigned[item.id] else { continue }
            if labels[info.key] == nil { labels[info.key] = info }
            let label = labels[info.key] ?? info
            let source = label.platform.displayName
            paths[item.id] = Location(source: platformSource(source),
                                      folders: [FileFolderName(id: "legacy:" + label.key, title: label.title, detail: source)])
        }
    }
}
