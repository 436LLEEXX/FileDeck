import Foundation
import SwiftUI

/// 磁力 / 种子下载管理器。
///
/// 职责：懒初始化 BT 引擎、提交任务、定时轮询进度，把状态喂给 UI。
/// 引擎调用本身在内部串行队列 + 后台线程执行，不会卡界面。
@MainActor
final class BTDownloadManager: ObservableObject {

    @Published private(set) var torrents: [BTTorrent] = []
    @Published private(set) var jobs: [BTJob] = []
    @Published private(set) var ready = false
    /// 正在启动引擎（UI 用它决定显示转圈还是错误）
    @Published private(set) var starting = false
    /// 是否成功监听入站端口。false = 只能主动连出去，peer 会少很多。
    @Published private(set) var canListen = true
    @Published var errorMessage: String?

    /// 等待用户勾选文件的新任务（元数据就绪后自动暂停，确认后才开下）。
    /// 非空时 UI 会自动弹出选择面板。
    @Published var pendingSelectionTorrent: BTTorrent?

    private var pollTask: Task<Void, Never>?
    private var engineStarted = false
    private var magnetByJob: [String: String] = [:]
    private var pendingMagnets: [String] = []
    private var pendingTorrentFiles: [URL] = []

    /// 由 AppEnvironment 注入：读限速、仅 Wi-Fi 等设置
    var settings: AppSettings?
    var onLibrarySnapshot: (([URL], [FinishedTransfer]) -> Void)?
    var onLibraryMutation: (() -> Void)?

    struct FinishedTransfer {
        let title: String
        let key: String
        let files: [URL]
        let date: Date
        let announceCompletion: Bool
    }

    private struct StoredSession: Decodable {
        struct Transfer: Decodable {
            let only_files: Set<Int>?
            let output_folder: String
            let info_hash: String
        }
        let torrents: [String: Transfer]
    }

    private var indexedTorrents: [Int: String] = [:]
    private var awaitingCompletionFeedback: Set<Int> = []
    private var currentSelections: [Int: Set<Int>] = [:]
    private var storedSelections: [Int: Set<Int>] = [:]
    private var verifiedFiles: [Int: [Int: FileThumbnailSource]] = [:]
    private var verifiedLocations: [Int: [Int: URL]] = [:]

    /// 因「仅 Wi-Fi」策略被自动暂停的任务（回到 Wi-Fi 只恢复这些，不碰用户手动暂停的）
    private var pausedByPolicy: Set<Int> = []

    /// 磁力链接的元数据要靠 peer 交换，纯 DHT 在国内网络基本拿不到。
    /// **不管原链接有没有 tracker，都追加这一组**（去重），尽量多一条路。
    private static let fallbackTrackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://tracker.openbittorrent.com:6969/announce",
        "https://tracker.gbitt.info:443/announce",
        "http://open.acgtracker.com:1096/announce",
        "http://tr.bangumi.moe:6969/announce",
    ]

    /// 记录每个解析作业的开始时间，用于超时提示
    private var jobStartedAt: [String: Date] = [:]

    var downloadDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    // MARK: - 引擎

    func ensureEngine() {
        guard !engineStarted else { return }
        engineStarted = true
        starting = true
        errorMessage = nil

        let dir = downloadDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let downBps = UInt32(max(0, settings?.downloadLimitKBps ?? 0)) * 1024
        let upBps = UInt32(max(0, settings?.uploadLimitKBps ?? 0)) * 1024

        Task.detached(priority: .userInitiated) {
            let ok = await BittorrentEngine.initializeAsync(dataDir: dir.path, downBps: downBps, upBps: upBps)
            await MainActor.run {
                self.starting = false
                self.ready = ok
                if ok {
                    self.errorMessage = nil
                    self.startPolling()
                    let queued = self.pendingMagnets
                    self.pendingMagnets.removeAll()
                    queued.forEach { self.addMagnet($0) }
                    let files = self.pendingTorrentFiles
                    self.pendingTorrentFiles.removeAll()
                    files.forEach { self.submitTorrentFile($0) }
                } else {
                    self.errorMessage = BittorrentEngine.lastError
                        ?? "BT 引擎初始化失败（未知原因）"
                }
            }
        }

        // 真机上若被「本地网络」权限拦住，引擎可能长时间不返回：给个超时提示，别让用户干等
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard let self, !self.ready, self.starting else { return }
            self.starting = false
            self.errorMessage = "引擎启动超过 20 秒仍未完成。请检查是否弹出了「本地网络」权限框（需要允许），或稍后点重试。"
        }
    }

    /// 失败后重试（例如用户从模拟器换到真机）
    func retryEngine() {
        guard !ready else { return }
        engineStarted = false
        ensureEngine()
    }

    // MARK: - 仅 Wi-Fi 策略

    /// 网络切换时调用。非 Wi-Fi 且开了「仅 Wi-Fi」就暂停活跃任务；回到 Wi-Fi 恢复。
    /// 只记录/恢复**因策略暂停**的任务，不会碰用户手动暂停的。
    func applyNetworkPolicy(isWiFi: Bool) {
        guard let settings, settings.wifiOnlyDownload else { return }

        if isWiFi {
            guard !pausedByPolicy.isEmpty else { return }
            for id in pausedByPolicy {
                _ = BittorrentEngine.resume(id: id)
            }
            AppLog.info(AppLog.download, "回到 Wi-Fi，恢复 \(pausedByPolicy.count) 个任务")
            pausedByPolicy.removeAll()
        } else {
            var paused = 0
            for torrent in torrents where !torrent.stats.finished && torrent.stats.state == "live" {
                if BittorrentEngine.pause(id: torrent.id) {
                    pausedByPolicy.insert(torrent.id)
                    paused += 1
                }
            }
            if paused > 0 {
                AppLog.info(AppLog.download, "非 Wi-Fi（仅 Wi-Fi 模式），暂停 \(paused) 个任务")
            }
        }
    }

    /// 新加任务时如果不在 Wi-Fi 且开了仅 Wi-Fi，立刻暂停
    private func pauseIfCellular(_ torrentId: Int) {
        guard let settings, settings.wifiOnlyDownload,
              !NetworkMonitor.shared.isWiFi else { return }
        if BittorrentEngine.pause(id: torrentId) {
            pausedByPolicy.insert(torrentId)
            AppLog.info(AppLog.download, "非 Wi-Fi，新任务已暂停（回 Wi-Fi 自动继续）")
        }
    }

    /// 已知任务（用于识别新增任务：非 Wi-Fi 下新任务要立刻暂停）
    private var knownTorrentIDs: Set<Int> = []

    /// 用户主动添加的磁力解析作业 key —— 作业完成后对应的任务要进入「先选文件」流程
    private var userJobKeys: Set<String> = []

    /// 等元数据的任务 id（元数据就绪就暂停 + 弹选择面板）
    private var lastProgress: [Int: (bytes: UInt64, since: Date)] = [:]

    private var awaitingSelection: Set<Int> = []

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let (torrents, jobs, canListen) = BittorrentEngine.list()
                self?.trackProgress(torrents)
                self?.torrents = torrents
                self?.jobs = jobs.filter { $0.status == "pending" || $0.status == "failed" }
                self?.canListen = canListen

                // 新出现的任务：若当前不在 Wi-Fi 且开了仅 Wi-Fi，立刻暂停
                if let self {
                    let ids = Set(torrents.map(\.id))
                    let fresh = ids.subtracting(self.knownTorrentIDs)
                    self.knownTorrentIDs = ids
                    for id in fresh {
                        self.pauseIfCellular(id)
                    }
                    self.resolveUserJobs(jobs)
                    self.checkAwaitingSelection()
                    self.publishLibrary(torrents)
                }

                self?.dumpStatus(torrents, jobs: jobs, canListen: canListen)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func trackProgress(_ transfers: [BTTorrent]) {
        let active = transfers.filter { $0.stats.state == "live" && !$0.stats.finished }
        let ids = Set(active.map(\.id))
        lastProgress = lastProgress.filter { ids.contains($0.key) }
        let now = Date()
        for torrent in active where lastProgress[torrent.id]?.bytes != torrent.stats.progressBytes {
            lastProgress[torrent.id] = (torrent.stats.progressBytes, now)
        }
    }

    func transferStatus(_ torrent: BTTorrent) -> String {
        let stats = torrent.stats
        guard stats.state == "live", !stats.finished,
              let sample = lastProgress[torrent.id], Date().timeIntervalSince(sample.since) >= 20 else {
            return stats.stateLabel
        }
        switch stats.peerCount {
        case 0: return "等待可用节点"
        case .some: return "已连接节点 · 暂无新数据"
        case nil: return "暂无新数据 · 节点信息不可用"
        }
    }

    // MARK: - 状态导出（便于从外部诊断，不用抓 UI）

    private var lastDump = Date.distantPast

    /// 每 5 秒把当前任务状态写到 Documents/bt-status.json。
    /// 目的：出问题时可以直接从电脑读这个文件看速度/peer/进度，不必盯着手机。
    private func dumpStatus(_ torrents: [BTTorrent], jobs: [BTJob], canListen: Bool) {
        guard Date().timeIntervalSince(lastDump) >= 5 else { return }
        lastDump = Date()

        let items: [[String: Any]] = torrents.map { t in
            [
                "id": t.id,
                "name": t.name,
                "state": t.stats.state,
                "progressPercent": (t.stats.progress ?? 0) * 100,
                "progressBytes": t.stats.progressBytes,
                "totalBytes": t.stats.totalBytes,
                "speed": t.stats.downloadSpeed ?? "-",
                "peers": t.stats.peerCount ?? -1,
                "finished": t.stats.finished,
                "error": t.stats.error ?? "",
            ]
        }
        let jobItems: [[String: Any]] = jobs.map {
            ["key": $0.key, "status": $0.status, "elapsed": Int(jobElapsed($0.key)),
             "error": $0.error ?? ""]
        }
        let dict: [String: Any] = [
            "updatedAt": ISO8601DateFormatter().string(from: Date()),
            "canListen": canListen,
            "torrents": items,
            "jobs": jobItems,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted]) else { return }
        let url = downloadDirectory.deletingLastPathComponent().appendingPathComponent("bt-status.json")
        try? data.write(to: url)
    }

    // MARK: - 添加任务

    func addMagnet(_ raw: String) {
        ensureEngine()
        guard ready else {
            if !pendingMagnets.contains(raw) { pendingMagnets.append(raw) }; return
        }
        let magnet = Self.appendTrackers(to: raw)
        if let job = BittorrentEngine.addMagnet(magnet) {
            AppLog.info(AppLog.download, "BT 磁力已提交 job=\(job)")
            jobStartedAt[job] = Date()
            magnetByJob[job] = raw
            userJobKeys.insert(job)
            jobs.append(BTJob(key: job, status: "pending", torrentId: nil, error: nil))
            BackgroundKeepAlive.shared.refresh()
            errorMessage = nil
        } else {
            errorMessage = "磁力链接无效或引擎未就绪"
        }
    }

    /// 某个解析作业已经等了多久（秒）。UI 用来显示进度感 + 超时提示。
    func jobElapsed(_ key: String) -> TimeInterval {
        guard let started = jobStartedAt[key] else { return 0 }
        return Date().timeIntervalSince(started)
    }

    func forgetJob(_ key: String) {
        guard BittorrentEngine.cancelJob(key) else {
            errorMessage = "暂时无法移除解析任务，请稍后重试"
            return
        }
        magnetByJob[key] = nil
        jobs.removeAll { $0.key == key }
        jobStartedAt.removeValue(forKey: key)
        userJobKeys.remove(key)
        TransferFeedback.shared.removed()
    }

    func canRetryJob(_ key: String) -> Bool { magnetByJob[key] != nil }

    func retryJob(_ key: String) {
        guard let magnet = magnetByJob[key] else { return }
        forgetJob(key)
        guard magnetByJob[key] == nil else { return }
        addMagnet(magnet)
    }

    func addTorrentFile(_ url: URL) {
        ensureEngine()
        // document picker 给的是安全作用域 URL，需要 startAccessing 才能读
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        // librqbit 按路径读取，先拷到自己的临时目录再喂给它
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("bt-import-\(UUID().uuidString).torrent")
        do {
            try FileManager.default.copyItem(at: url, to: temp)
        } catch {
            errorMessage = "读取种子文件失败：\(error.localizedDescription)"
            return
        }
        guard ready else {
            pendingTorrentFiles.append(temp)
            return
        }
        submitTorrentFile(temp)
    }

    private func submitTorrentFile(_ file: URL) {
        defer { try? FileManager.default.removeItem(at: file) }
        if let id = BittorrentEngine.addFile(file.path) {
            AppLog.info(AppLog.download, "BT 种子已添加 id=\(id)")
            errorMessage = nil
            markAwaitingSelection(id)
        } else {
            errorMessage = "种子文件无效"
        }
    }

    // MARK: - 先选文件再下载

    /// 磁力解析作业完成 → 拿到任务 id，进入「等元数据就绪」名单。
    private func resolveUserJobs(_ snapshot: [BTJob]) {
        guard !userJobKeys.isEmpty else { return }
        for job in snapshot where job.status != "pending" {
            guard userJobKeys.remove(job.key) != nil else { continue }
            if job.status != "failed" {
                jobStartedAt[job.key] = nil
                magnetByJob[job.key] = nil
            }
            if let id = job.torrentId {
                markAwaitingSelection(id)
            }
        }
    }

    private func markAwaitingSelection(_ id: Int) {
        guard !awaitingSelection.contains(id) else { return }
        awaitingSelection.insert(id)
        // 种子文件的元数据是立即可用的，这里顺手查一次，能弹就直接弹
        checkAwaitingSelection()
    }

    /// 元数据就绪的新任务：立刻暂停，弹出手动勾选面板。
    /// 用户确认后才恢复下载（confirmSelection）。
    private func checkAwaitingSelection() {
        guard !awaitingSelection.isEmpty, pendingSelectionTorrent == nil else { return }
        for id in awaitingSelection {
            let list = files(for: id)
            guard !list.isEmpty else { continue }   // 元数据还没到
            // 任务还没出现在轮询快照里（刚加完的种子），留着下个轮询周期再试
            guard let torrent = torrents.first(where: { $0.id == id }) else { continue }
            awaitingSelection.remove(id)
            guard list.count > 1 else { continue }  // 单文件没得选，直接下
            _ = BittorrentEngine.pause(id: id)
            AppLog.info(AppLog.download, "任务 \(id) 元数据就绪，暂停等待用户选择文件")
            pendingSelectionTorrent = torrent
            return
        }
    }

    /// 用户在勾选面板点「开始下载」
    @discardableResult
    func confirmSelection(torrentId: Int, selected: Set<Int>) -> Bool {
        let total = files(for: torrentId).count
        guard applyFileSelection(torrentId: torrentId, selected: selected, totalFiles: total) else { return false }
        pendingSelectionTorrent = nil
        awaitingCompletionFeedback.insert(torrentId)

        // 尊重「仅 Wi-Fi」：非 Wi-Fi 时保持暂停，回 Wi-Fi 自动继续
        if let settings, settings.wifiOnlyDownload, !NetworkMonitor.shared.isWiFi {
            pausedByPolicy.insert(torrentId)
            AppLog.info(AppLog.download, "非 Wi-Fi（仅 Wi-Fi 模式），选择完成后保持暂停")
        } else {
            _ = BittorrentEngine.resume(id: torrentId)
            AppLog.info(AppLog.download, "已确认选择，开始下载（\(selected.count)/\(total) 个文件）")
        }
        return true
    }

    /// 用户在勾选面板点「取消」：任务整个删掉
    func cancelSelection(torrentId: Int) {
        awaitingSelection.remove(torrentId)
        if pendingSelectionTorrent?.id == torrentId { pendingSelectionTorrent = nil }
        delete(torrentId, deleteFiles: true)
    }

    // MARK: - 控制

    func pause(_ id: Int) { _ = BittorrentEngine.pause(id: id) }
    func resume(_ id: Int) { _ = BittorrentEngine.resume(id: id) }

    func delete(_ id: Int, deleteFiles: Bool) {
        let name = torrents.first(where: { $0.id == id })?.name
        if BittorrentEngine.delete(id: id, deleteFiles: deleteFiles) {
            torrents.removeAll { $0.id == id }
            knownTorrentIDs.remove(id)
            awaitingCompletionFeedback.remove(id)
            pausedByPolicy.remove(id)
            awaitingSelection.remove(id)
            if pendingSelectionTorrent?.id == id { pendingSelectionTorrent = nil }
            indexedTorrents[id] = nil
            currentSelections[id] = nil
            storedSelections[id] = nil
            verifiedFiles[id] = nil
            verifiedLocations[id] = nil
            fileCache[id] = nil
            onLibraryMutation?()
            TransferFeedback.shared.removed(name: name)
        }
    }

    /// 整个种子的下载目录（仅多文件种子有；单文件直接放下载根目录）。
    /// 分享这个目录时系统会自动打包成 zip，等于「保留压缩包形式」。
    func torrentFolderURL(torrentId: Int) -> URL? {
        guard let torrent = torrents.first(where: { $0.id == torrentId }) else { return nil }
        guard files(for: torrentId).count > 1 else { return nil }
        let folder = downloadDirectory.appendingPathComponent(torrent.name, isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return folder
    }

    /// 本地文件的 URL（存在才返回）。非视频文件的「分享到文件」靠它。
    func localFileURL(torrentId: Int, fileId: Int) -> URL? {
        guard let path = BittorrentEngine.filePath(torrentId: torrentId, fileId: fileId),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// 任务里最值得播放的那个文件：体积最大的视频文件（没有视频就退化为最大文件）。
    /// 边下边播的主入口靠它——用户不必展开文件列表去挑。
    func primaryPlayableFile(torrentId: Int) -> BTFile? {
        let videoExts: Set<String> = [
            "mp4", "mkv", "avi", "mov", "m4v", "ts", "webm", "flv", "wmv", "mpg", "mpeg",
        ]
        let files = self.files(for: torrentId)
        guard !files.isEmpty else { return nil }
        let videos = files.filter {
            videoExts.contains(($0.name as NSString).pathExtension.lowercased())
        }
        return videos.max(by: { $0.size < $1.size })
    }

    /// 设置任务下载哪些文件。全部选中时传空（让引擎走"全下"，少一层过滤）。
    @discardableResult
    func applyFileSelection(torrentId: Int, selected: Set<Int>, totalFiles: Int) -> Bool {
        guard !selected.isEmpty else { return false }
        let ids = selected.count >= totalFiles ? [] : selected.sorted()
        guard BittorrentEngine.setOnlyFiles(torrentId: torrentId, fileIds: ids) else { return false }
        currentSelections[torrentId] = selected
        indexedTorrents[torrentId] = nil
        AppLog.info(AppLog.download, "已设置下载文件：\(ids.isEmpty ? "全部" : "\(ids.count) 个")")
        return true
    }

    func selectedFileIDs(for torrentId: Int) -> Set<Int> {
        currentSelections[torrentId] ?? storedSelections[torrentId] ?? Set(files(for: torrentId).map(\.id))
    }

    func completedLocation(torrentId: Int, fileId: Int) -> URL? {
        guard let url = verifiedLocations[torrentId]?[fileId],
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func thumbnail(torrentId: Int, fileId: Int) -> FileThumbnailSource? {
        guard let preview = verifiedFiles[torrentId]?[fileId],
              FileManager.default.fileExists(atPath: preview.url.path) else { return nil }
        return preview
    }

    /// 是否有任务在跑（给后台保活判断用）
    var hasActiveTasks: Bool {
        torrents.contains { !$0.stats.finished && $0.stats.state != "paused" && $0.stats.state != "error" }
    }

    // MARK: - 文件与播放

    private var fileCache: [Int: [BTFile]] = [:]
    private var serverStarted = false

    /// 列出任务里的文件（带缓存，元数据不变时不会重复取）。
    func files(for torrentId: Int) -> [BTFile] {
        if let cached = fileCache[torrentId] { return cached }
        let list = BittorrentEngine.files(torrentId: torrentId)
        if !list.isEmpty { fileCache[torrentId] = list }
        return list
    }

    /// 生成播放地址。返回 nil 表示引擎/服务还没就绪。
    func playURL(torrentId: Int, fileId: Int) -> URL? {
        if !serverStarted {
            guard BittorrentEngine.startStreamingServer() != nil else { return nil }
            serverStarted = true
        }
        return BittorrentEngine.streamURL(torrentId: torrentId, fileId: fileId)
    }

    private func publishLibrary(_ transfers: [BTTorrent]) {
        let ids = Set(transfers.map(\.id))
        awaitingCompletionFeedback.formIntersection(ids)
        verifiedFiles = verifiedFiles.filter { ids.contains($0.key) }
        verifiedLocations = verifiedLocations.filter { ids.contains($0.key) }
        guard !transfers.isEmpty else { onLibrarySnapshot?([], []); return }
        let stateURL = downloadDirectory.appendingPathComponent(".session/session.json")
        let stored = (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode(StoredSession.self, from: $0) }
        let libraryPaths = LibraryPaths(documents: downloadDirectory.deletingLastPathComponent())
        var pending: [URL] = []
        var completed: [FinishedTransfer] = []
        for torrent in transfers {
            let entry = stored?.torrents[String(torrent.id)]
            let key = entry?.info_hash ?? torrent.name
            if !torrent.stats.finished, torrent.stats.state == "live" {
                awaitingCompletionFeedback.insert(torrent.id)
            }
            if let entry { storedSelections[torrent.id] = entry.only_files }
            if torrent.stats.finished, indexedTorrents[torrent.id] == key { continue }
            verifiedFiles[torrent.id] = nil
            verifiedLocations[torrent.id] = nil
            let chosen = currentSelections[torrent.id] ?? storedSelections[torrent.id]
            let candidates = files(for: torrent.id).filter { chosen?.contains($0.id) ?? true }
            let folder = entry.map { URL(fileURLWithPath: $0.output_folder, isDirectory: true) }
            var urls: [URL] = []
            var date = Date.distantPast
            for file in candidates {
                let engineURL = BittorrentEngine.filePath(torrentId: torrent.id, fileId: file.id).map {
                    URL(fileURLWithPath: $0)
                }
                let options = [engineURL, folder?.appendingPathComponent(file.name)]
                    .compactMap { $0 }
                    .filter { libraryPaths.relative($0) != nil }
                if torrent.stats.finished {
                    for url in options {
                        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                              values.isRegularFile == true, let size = values.fileSize,
                              size >= 0, UInt64(size) == file.size else { continue }
                        urls.append(url)
                        let stamp = values.contentModificationDate ?? .distantPast
                        date = max(date, stamp)
                        verifiedLocations[torrent.id, default: [:]][file.id] = url
                        if let thumbnail = FileThumbnailSource(url: url, kind: file.kind, modified: stamp, size: Int64(size)) {
                            verifiedFiles[torrent.id, default: [:]][file.id] = thumbnail
                        }
                        break
                    }
                } else {
                    pending.append(contentsOf: options)
                }
            }
            if torrent.stats.finished, !urls.isEmpty {
                // Wait for the metadata to survive restart before caching the engine's transient ID.
                let verified = urls.count == candidates.count
                if entry != nil && verified { indexedTorrents[torrent.id] = key }
                let announce = verified && awaitingCompletionFeedback.remove(torrent.id) != nil
                completed.append(FinishedTransfer(title: torrent.name, key: key, files: urls,
                                                  date: date == .distantPast ? .now : date,
                                                  announceCompletion: announce))
            }
        }
        onLibrarySnapshot?(pending, completed)
    }

    // MARK: - tracker 兜底

    private static func appendTrackers(to magnet: String) -> String {
        var result = magnet
        var separator = magnet.contains("?") ? "&" : "?"
        var added = 0
        for tracker in fallbackTrackers {
            // 原链接已经带了的就别重复加
            guard !result.contains(tracker) else { continue }
            guard let encoded = tracker.addingPercentEncoding(
                withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~:/?"))
            ) else { continue }
            result += separator + "tr=" + encoded
            separator = "&"
            added += 1
        }
        if added > 0 {
            AppLog.info(AppLog.download, "磁力追加 \(added) 个兜底 tracker")
        }
        return result
    }
}
