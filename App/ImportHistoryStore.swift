import Foundation
import Combine

/// 导入历史。只存脱敏字段，最多 300 条。
@MainActor
final class ImportHistoryStore: ObservableObject {

    @Published private(set) var entries: [ImportHistoryEntry] = []

    private let fileURL: URL
    private let maxEntries = 300

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("BiliSavePro", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        fileURL = directory.appendingPathComponent("import-history.json")
        load()
    }

    func add(_ link: DetectedLink, outcome: ImportHistoryEntry.Outcome = .imported) {
        if let index = entries.firstIndex(where: { $0.platform == link.platform && $0.redactedURL == link.redactedURLString }) {
            entries[index].outcome = outcome
            let moved = entries.remove(at: index)
            entries.insert(moved, at: 0)
            persist()
            return
        }
        entries.insert(ImportHistoryEntry(link: link, outcome: outcome), at: 0)
        if entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }
        persist()
    }

    func update(id: UUID, outcome: ImportHistoryEntry.Outcome) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].outcome = outcome
        persist()
    }

    func delete(_ entry: ImportHistoryEntry) {
        entries.removeAll { $0.id == entry.id }
        persist()
    }

    /// 清除导入历史（属于「删除全部下载和元数据」的一部分）
    func clear() {
        entries = []
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = (try? decoder.decode([ImportHistoryEntry].self, from: data)) ?? []
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
