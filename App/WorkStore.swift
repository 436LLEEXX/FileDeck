import Foundation
import Combine
import CryptoKit

/// Stores only paths inside the app's library. Absolute sandbox locations can change between installs.
struct LibraryPaths: Sendable {
    let documents: URL

    private static let roots = ["BiliSavePro", "Downloads"]

    func relative(_ url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let root = documents.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasPrefix(root + "/") else { return nil }
        let result = String(path.dropFirst(root.count + 1))
        return valid(result) ? result : nil
    }

    func url(_ relativePath: String) -> URL? {
        guard valid(relativePath) else { return nil }
        let url = documents.appendingPathComponent(relativePath)
        return relative(url) == relativePath ? url : nil
    }

    private func valid(_ value: String) -> Bool {
        let pieces = value.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count >= 2, let root = pieces.first, Self.roots.contains(String(root)) else { return false }
        return pieces.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix(".") }
    }
}

struct WorkReceipt: Identifiable, Codable, Equatable {
    enum Source: String, Codable {
        case platform, direct, remote, magnet, tool, extraction
        var icon: String {
            switch self {
            case .platform: "play.rectangle"
            case .direct: "link"
            case .remote: "folder"
            case .magnet: "bolt.horizontal"
            case .tool: "square.grid.2x2"
            case .extraction: "archivebox"
            }
        }
    }

    let id: String
    let title: String
    let detail: String
    let source: Source
    let finished: Date
    let paths: [String]
    let archive: String?
}

struct FileJump: Equatable {
    let id = UUID()
    let title: String
    let paths: [String]
    var expandArchive: String? = nil
}

struct ToolOptions: Sendable {
    var format = MediaToolkit.ImageFormat.jpeg
    var quality = 0.85
    var maxPixel = 2000
    var targetKB: Int?
    var start = 0.0
    var end = 0.0
    var duration = 0.0
    var fps = 12
    var width = 480
    var frameCount = 10
    var maxHeight = 720
    var targetMB: Double?
    var archiveFormat = ArchiveFormat.zip
    var archivePassword = ""
    var watermarkMode = WatermarkMode.local
    var watermarkAreas: [WatermarkArea] = []
}

struct LocalWork: Identifiable, Equatable {
    enum Phase: Equatable {
        case queued, running, done, failed(String)
    }

    let id: UUID
    let title: String
    let kind: ToolKind
    let archive: String?
    var phase: Phase = .queued
    var progress: Double?
    var status = "待处理"
    var paths: [String] = []

    var active: Bool { phase == .queued || phase == .running }
}

/// Completion records survive app launches. Media URLs and request credentials stay in the original engines.
@MainActor
final class WorkStore: ObservableObject {
    @Published private(set) var receipts: [WorkReceipt] = []
    @Published private(set) var local: [LocalWork] = []
    @Published var fileJump: FileJump?
    @Published var toolRequest: ToolLaunch?
    @Published var queueRequest: QueueFilter?

    let paths: LibraryPaths
    var onLibraryChange: (() -> Void)?

    private struct Saved: Codable {
        var receipts: [WorkReceipt]
        var hidden: Set<String>
        var extractions: [String: WorkReceipt]?
        var migratedDownloads: Bool?
    }

    private struct Request {
        let id: UUID
        let kind: ToolKind
        let inputs: [URL]
        let scopes: [URL]
        let options: ToolOptions
    }

    private let storage: URL
    private var requests: [Request] = []
    private var runningID: UUID?
    private var hidden: Set<String> = []
    private var known: Set<String> = []
    private var extractions: [String: WorkReceipt] = [:]
    private(set) var migratedDownloads = false
    private var latestUpdates: [UUID: Date] = [:]

    init(documents: URL? = nil, storage: URL? = nil) {
        let fm = FileManager.default
        paths = LibraryPaths(documents: documents ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0])
        self.storage = storage ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shiliu", isDirectory: true)
            .appendingPathComponent("completed-work.json")
        if let data = try? Data(contentsOf: self.storage),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            receipts = saved.receipts
            known = Set(receipts.map(\.id))
            hidden = saved.hidden
            extractions = saved.extractions ?? [:]
            migratedDownloads = saved.migratedDownloads ?? false
        }
    }

    func record(
        id: String, title: String, detail: String, source: WorkReceipt.Source,
        outputs: [URL], at date: Date = .now, archive: String? = nil, refresh: Bool = true
    ) {
        guard !known.contains(id), !hidden.contains(id) else { return }
        var seen: Set<String> = []
        let addresses = outputs.compactMap(paths.relative).filter { seen.insert($0).inserted }
        guard !addresses.isEmpty else { return }
        known.insert(id)
        let receipt = WorkReceipt(id: id, title: title, detail: detail, source: source,
                                  finished: date, paths: addresses, archive: archive)
        if source == .extraction, let archive { extractions[archive] = receipt }
        receipts.insert(receipt, at: 0)
        if receipts.count > 1, receipts[1].finished > date { receipts.sort { $0.finished > $1.finished } }
        save()
        if refresh { onLibraryChange?() }
    }

    func markDownloadsMigrated() {
        migratedDownloads = true
        save()
    }

    func recordRemoteFile(taskGroup: DirectDownloader.Group, output: URL) {
        let id = "remote:" + taskGroup.id.uuidString
        guard let address = paths.relative(output) else { return }
        let prior = receipts.first { $0.id == id }
        guard prior?.paths.contains(address) != true else { return }
        let addresses = (prior?.paths ?? []) + [address]
        receipts.removeAll { $0.id == id }
        known.remove(id)
        record(id: id, title: taskGroup.title, detail: "\(taskGroup.source) · \(addresses.count) 个文件",
               source: .remote, outputs: addresses.compactMap(paths.url))
    }

    func openTool(_ kind: ToolKind, file: LocalFileItem? = nil) {
        var inputs: [URL] = []
        if let file {
            guard let url = paths.url(file.id), available([file.id]).contains(file.id), kind.accepts(url) else { return }
            inputs.append(url)
        }
        openTool(kind, inputs: inputs)
    }

    func openTool(_ kind: ToolKind, inputs: [URL]) {
        let available = inputs.filter { kind.accepts($0) && FileManager.default.fileExists(atPath: $0.path) }
        guard inputs.isEmpty || !available.isEmpty else { return }
        toolRequest = ToolLaunch(kind: kind, inputs: available)
        NotificationCenter.default.post(name: .switchTab, object: "tools")
    }

    func openQueue(_ filter: QueueFilter = .active) {
        queueRequest = filter
        NotificationCenter.default.post(name: .switchTab, object: "queue")
    }

    static func magnetReceiptID(name: String, paths: [String]) -> String {
        let digest = SHA256.hash(data: Data(([name] + paths.sorted()).joined(separator: "\u{1f}").utf8))
        return "magnet:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    func forget(_ receipt: WorkReceipt) {
        guard known.contains(receipt.id) else { return }
        receipts.removeAll { $0.id == receipt.id }
        known.remove(receipt.id)
        // Persistent BT state is polled again the next time the app opens.
        if receipt.source == .magnet { hidden.insert(receipt.id) }
        if receipt.id.hasPrefix("local:"), let uuid = UUID(uuidString: String(receipt.id.dropFirst(6))) {
            local.removeAll { $0.id == uuid && !$0.active }
        }
        save()
        TransferFeedback.shared.removed(name: receipt.title, history: true)
    }

    func clearHistory() {
        hidden.formUnion(receipts.lazy.filter { $0.source == .magnet }.map(\.id))
        receipts = []
        known.removeAll()
        local.removeAll { !$0.active }
        save()
    }

    func locate(title: String, paths addresses: [String], expandArchive: String? = nil) {
        fileJump = FileJump(title: title, paths: addresses, expandArchive: expandArchive)
        NotificationCenter.default.post(name: .switchTab, object: "files")
    }

    func available(_ addresses: [String]) -> [String] {
        addresses.filter { path in
            guard let file = paths.url(path) else { return false }
            return (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    /// ZIP result group stays tied to the original package after restart.
    func extraction(for archive: String) -> WorkReceipt? {
        guard let receipt = extractions[archive], !available(receipt.paths).isEmpty else { return nil }
        return receipt
    }

    func activeExtraction(for archive: String) -> LocalWork? {
        local.first { $0.archive == archive && $0.active }
    }

    @discardableResult
    func start(_ kind: ToolKind, inputs: [URL], options: ToolOptions = ToolOptions()) -> UUID? {
        guard let first = inputs.first else { return nil }
        let archive = kind == .zipExtract ? paths.relative(first) : nil
        if let archive, let existing = activeExtraction(for: archive) { return existing.id }
        let id = UUID()
        // Acquire an independent lease while the source picker still has access.
        let scopes = inputs.filter { $0.startAccessingSecurityScopedResource() }
        local.insert(LocalWork(id: id, title: inputs.count == 1 ? first.lastPathComponent
                               : "\(first.lastPathComponent) 等 \(inputs.count) 项",
                               kind: kind, archive: archive), at: 0)
        requests.append(Request(id: id, kind: kind, inputs: inputs, scopes: scopes, options: options))
        pump()
        return id
    }

    func removeLocal(_ id: UUID) {
        // Running encoders finish writing before their result is exposed.
        guard runningID != id, let item = local.first(where: { $0.id == id }) else { return }
        if let index = requests.firstIndex(where: { $0.id == id }) {
            requests.remove(at: index).scopes.forEach { $0.stopAccessingSecurityScopedResource() }
        }
        local.removeAll { $0.id == id }
        TransferFeedback.shared.removed(name: item.title)
    }

    private func pump() {
        guard runningID == nil, !requests.isEmpty else { return }
        let req = requests.removeFirst()
        let archive = local.first(where: { $0.id == req.id })?.archive
        runningID = req.id
        edit(req.id) { $0.phase = .running; $0.status = "正在准备" }
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { req.scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
            let update: @Sendable (String, Double?) -> Void = { [weak self] status, progress in
                Task { @MainActor in self?.report(req.id, status: status, progress: progress) }
            }
            do {
                let files = try await LocalWorkRunner.run(req.kind, inputs: req.inputs,
                                                          options: req.options, sibling: archive != nil, report: update)
                await self?.completed(id: req.id, files: files)
            } catch {
                await self?.failed(id: req.id, message: error.localizedDescription)
            }
        }
    }

    private func report(_ id: UUID, status: String, progress: Double?) {
        guard runningID == id, let item = local.first(where: { $0.id == id }) else { return }
        let now = Date()
        if item.status == status, let previous = latestUpdates[id], now.timeIntervalSince(previous) < 0.09 { return }
        latestUpdates[id] = now
        edit(id) { job in
            job.status = status
            job.progress = progress.flatMap { $0.isFinite ? max(0, min(0.99, $0)) : nil }
        }
    }

    private func completed(id: UUID, files: [URL]) {
        guard let item = local.first(where: { $0.id == id }) else { return }
        let outputs = files.compactMap(paths.relative)
        guard !outputs.isEmpty else { failed(id: id, message: "没有找到保存的文件"); return }
        edit(id) {
            $0.phase = .done
            $0.progress = 1
            $0.paths = outputs
            $0.status = "已保存 \(outputs.count) 项"
        }
        record(id: "local:" + id.uuidString, title: item.title, detail: item.kind.title,
               source: item.kind == .zipExtract ? .extraction : .tool, outputs: files, archive: item.archive)
        end(id)
    }

    private func failed(id: UUID, message: String) {
        edit(id) { $0.phase = .failed(message); $0.status = "处理失败" }
        end(id)
    }

    private func end(_ id: UUID) {
        latestUpdates[id] = nil
        runningID = nil
        pump()
    }

    private func edit(_ id: UUID, _ change: (inout LocalWork) -> Void) {
        if let index = local.firstIndex(where: { $0.id == id }) { change(&local[index]) }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: storage.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Saved(receipts: receipts, hidden: hidden, extractions: extractions,
                                                       migratedDownloads: migratedDownloads))
            try data.write(to: storage, options: .atomic)
        } catch {
            AppLog.error(AppLog.app, "无法写入本地完成记录：\(error.localizedDescription)")
        }
    }
}

enum LocalWorkRunner {
    static func run(
        _ kind: ToolKind, inputs: [URL], options o: ToolOptions, sibling: Bool,
        report: @escaping @Sendable (String, Double?) -> Void
    ) async throws -> [URL] {
        guard let first = inputs.first else { throw MediaToolkit.ToolError.badInput("先选择文件") }
        if kind == .zipExtract {
            report("正在读取目录", nil)
            return try extract(first, sibling: sibling, password: o.archivePassword, report: report)
        }

        let fm = FileManager.default
        let directory = MediaToolkit.outputDirectory
        let staging = directory.appendingPathComponent(".work-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }

        let result: [URL]
        switch kind {
        case .longScreenshot:
            throw MediaToolkit.ToolError.badInput("请在长截图工具中预览并保存")
        case .imageWatermark, .videoWatermark:
            result = [try await WatermarkTool.process(first, video: kind == .videoWatermark,
                        mode: o.watermarkMode, areas: o.watermarkAreas, to: staging, report: report)]
        case .imageConvert, .imageCompress, .imageTargetSize:
            let opt = MediaToolkit.ImageOptions(format: kind == .imageConvert ? o.format : .jpeg,
                                                 quality: kind == .imageTargetSize ? 0.9 : o.quality,
                                                 maxPixel: kind == .imageTargetSize ? nil : o.maxPixel,
                                                 targetKB: kind == .imageTargetSize ? o.targetKB : nil)
            var files: [URL] = []
            report("正在处理图片", 0)
            for (index, input) in inputs.enumerated() {
                files.append(try MediaToolkit.convertImage(input, options: opt, to: staging))
                report("处理图片 · \(index + 1)/\(inputs.count)", Double(index + 1) / Double(inputs.count))
            }
            result = files
        case .videoToGIF:
            report("正在读取视频", nil)
            result = [try await MediaToolkit.videoToGIF(first, start: o.start, duration: o.duration,
                                                        fps: o.fps, maxWidth: o.width,
                                                        progress: { report("抽帧并编码 GIF", $0) }, to: staging)]
        case .gifToMP4:
            report("正在读取 GIF", nil)
            result = [try await MediaToolkit.gifToMP4(first, progress: { report("逐帧编码 MP4", $0) }, to: staging)]
        case .videoFrames:
            report("正在读取视频", nil)
            result = try await MediaToolkit.extractFrames(first, count: o.frameCount, progress: { report("提取视频画面", $0) }, to: staging)
        case .videoToMP4, .videoCompress:
            report("正在准备导出", nil)
            result = [try await MediaToolkit.compressVideo(first, maxHeight: kind == .videoToMP4 ? 2160 : o.maxHeight,
                                                           targetMB: o.targetMB, progress: { report("正在导出视频", $0) }, to: staging)]
        case .extractAudio:
            report("正在读取音轨", nil)
            result = [try await MediaToolkit.extractAudio(first, progress: { report("正在导出音轨", $0) }, to: staging)]
        case .audioTrim:
            report("正在准备裁剪", nil)
            result = [try await MediaToolkit.trimAudio(first, start: o.start, end: o.end,
                                                       progress: { report("正在导出音频", $0) }, to: staging)]
        case .audioJoin:
            report("正在拼接音轨", nil)
            result = [try await MediaToolkit.joinAudio(inputs, progress: { report("正在导出音频", $0) }, to: staging)]
        case .imageToPDF:
            report("正在生成 PDF", 0)
            result = [try MediaToolkit.imagesToPDF(inputs, progress: { report("正在生成 PDF", $0) }, to: staging)]
        case .zipExtract:
            throw MediaToolkit.ToolError.badInput("请选择压缩包")
        case .zipCompress:
            report("正在打包", nil)
            let base = inputs.count == 1 ? first.lastPathComponent : "打包-\(inputs.count)项"
            let name = base + "." + o.archiveFormat.rawValue
            result = [try ArchiveTool.compress(inputs, to: MediaToolkit.uniqueURL(name, in: staging),
                                              format: o.archiveFormat, progress: { report("正在打包", $0) })]
        }
        guard !result.isEmpty else { throw MediaToolkit.ToolError.failed("没有生成文件") }
        report("正在保存结果", nil)
        var published: [URL] = []
        do {
            for file in result {
                let destination = MediaToolkit.uniqueURL(file.lastPathComponent, in: directory)
                try fm.moveItem(at: file, to: destination)
                published.append(destination)
            }
        } catch {
            for file in published { try? fm.removeItem(at: file) }
            throw error
        }
        return published
    }

    private static func extract(_ archive: URL, sibling: Bool, password: String,
                                report: @escaping (String, Double?) -> Void) throws -> [URL] {
        let fm = FileManager.default
        let parent = sibling ? archive.deletingLastPathComponent() : MediaToolkit.outputDirectory
        let name = ArchiveTool.stem(archive) + "（解压）"
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".extract-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        report("正在解压", nil)
        let files = try ArchiveTool.extract(archive, into: staging, password: password)
        guard !files.isEmpty else { throw MediaToolkit.ToolError.failed("压缩包没有可保存的文件") }
        let destination = MediaToolkit.uniqueURL(name, in: parent)
        let names = files.map { String($0.path.dropFirst(staging.path.count + 1)) }
        // Publish the whole extracted folder at once, next to the package.
        try fm.moveItem(at: staging, to: destination)
        return names.map { destination.appendingPathComponent($0) }
    }
}
