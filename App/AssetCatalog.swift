import Combine
import Foundation

/// Library annotations use relative file IDs. Existing files and download receipts keep their own storage.
@MainActor
final class AssetCatalog: ObservableObject {
    private struct Archive: Codable {
        var tags: [String: [String]] = [:]
        var subtitles: [String: String] = [:]
    }

    @Published private var archive: Archive
    private let file: URL

    init() {
        file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BiliSavePro/asset-catalog.json")
        archive = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Archive.self, from: $0) } ?? Archive()
    }

    func tags(_ id: String) -> [String] { archive.tags[id] ?? [] }
    func subtitle(_ id: String) -> String? { archive.subtitles[id] }

    func setTags(_ input: String, for id: String) throws {
        var next = archive
        var seen = Set<String>()
        let labels = input.split { ",，、\n".contains($0) }
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32)) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        next.tags[id] = labels.isEmpty ? nil : Array(labels.prefix(16))
        try persist(next)
    }

    func setSubtitle(_ subtitle: String?, for id: String) throws {
        var next = archive
        next.subtitles[id] = subtitle
        try persist(next)
    }

    func removeFileNotes(_ ids: Set<String>) throws {
        var next = archive
        for id in ids {
            next.tags[id] = nil
            next.subtitles[id] = nil
        }
        next.subtitles = next.subtitles.filter { !ids.contains($0.value) }
        try persist(next)
    }

    func clear() throws { try persist(Archive()) }

    private func persist(_ next: Archive) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        archive = next
    }
}

struct SRTCue: Identifiable, Equatable, Sendable {
    let id: Int
    let start: Double
    let end: Double
    let text: String

    static func read(_ url: URL) throws -> [Self] {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 2 * 1024 * 1024 else {
            throw MediaToolkit.ToolError.badInput("字幕超过 2 MB，请拆分后重试。")
        }
        let data = try Data(contentsOf: url)
        let decoded = String(data: data, encoding: .utf8) ??
            String(data: data, encoding: .utf16) ?? String(data: data, encoding: .utf16LittleEndian)
        guard let decoded else { throw MediaToolkit.ToolError.badInput("请将字幕另存为 UTF-8 SRT。") }
        let normalized = decoded.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        let blocks = normalized.replacingOccurrences(of: #"\n[\t ]*\n+"#, with: "\n\n", options: .regularExpression)
            .components(separatedBy: "\n\n")
        let cues = blocks.enumerated().compactMap { index, block -> Self? in
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
            guard let position = lines.prefix(2).firstIndex(where: { $0.contains("-->") }) else { return nil }
            let times = lines[position].components(separatedBy: "-->")
            guard times.count == 2, let start = timestamp(times[0]), let end = timestamp(times[1]),
                  start < end else { return nil }
            let text = lines.dropFirst(position + 1).joined(separator: "\n")
                .replacingOccurrences(of: #"</?(i|b|u|font)(\s[^>]*)?>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Self(id: index, start: start, end: end, text: text)
        }
        guard !cues.isEmpty else { throw MediaToolkit.ToolError.badInput("没有可读取的 SRT 台词。") }
        return cues.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    private static func timestamp(_ text: String) -> Double? {
        guard let head = text.split(whereSeparator: \.isWhitespace).first else { return nil }
        let fields = head.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard fields.count == 3, let hours = Int(fields[0]), hours >= 0, hours <= 999,
              let minutes = Int(fields[1]), (0..<60).contains(minutes),
              let seconds = Double(fields[2]), seconds.isFinite, (0..<60).contains(seconds) else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }
}
