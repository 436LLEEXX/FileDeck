import CloudnWorkspace
import Foundation
import ImageIO
import AVFoundation
import UniformTypeIdentifiers
import Combine

/// 直链 / 嗅探结果下载器（带队列）。
///
/// 场景：浏览器里用「网盘直链助手」类工具拿到直链、或者由网页嗅探抓到的媒体地址。
/// 和 `DownloadManager`（平台解析后下载）刻意分开：直链没有「清晰度 / 分 P」概念。
///
/// 这一版加了四件事：
/// 1. **队列**：嗅探结果可以「全部加入下载」，按并发上限依次跑；
/// 2. **HLS**：`.m3u8` 交给 `HLSExporter` 在线封装成 mp4（不能直接下，否则只能拿到文本）；
/// 3. **分段数可调**：来自设置，并按站点限流（网盘类默认 2 段，避免被风控）；
/// 4. **过期自动重试**：403/412 视为直链过期，重试一次并给出明确提示。
@MainActor
final class DirectDownloader: ObservableObject {
    static let systemBackgroundKey = "downloads.systemBackground"
    struct Group: Equatable {
        let id = UUID()
        let title: String
        let directory: String
        let source: String
    }

    /// 入队参数。referer 对部分 CDN 是硬性校验（尤其嗅探来的 m3u8）。
    struct Item {
        let url: URL
        let name: String?
        let referer: String?
        let access: RemoteAccess?
        let directories: [String]
        let expectedBytes: Int64?

        init(url: URL, name: String? = nil, referer: String? = nil, access: RemoteAccess? = nil,
             directories: [String] = [], expectedBytes: Int64? = nil) {
            self.url = url
            self.name = name
            self.referer = referer
            self.access = access
            self.directories = directories
            self.expectedBytes = expectedBytes
        }
    }

    /// 一条下载任务
    struct Task: Identifiable, Equatable {
        enum State: Equatable {
            case queued
            case running
            case paused
            case finished(URL)
            case failed(String)
        }

        var id = UUID()
        let url: URL
        let name: String
        let referer: String?
        let access: RemoteAccess?
        let group: Group?
        let directories: [String]
        let expectedBytes: Int64?
        var browserSession = false
        var systemBackground = false
        var state: State = .queued
        var progress: Double = 0
        var detail: String = ""
        /// 已收字节（给首页速度采样器算速率用）
        var receivedBytes: Int64 = 0
        var totalBytes: Int64 = 0

        var category: String {
            if let group { return group.source }
            if browserSession { return "网页下载" }
            return systemBackground ? "后台直链" : "直链下载"
        }

        var isActive: Bool {
            switch state {
            case .queued, .running, .paused: return true
            default: return false
            }
        }
    }

    @Published private(set) var tasks: [Task] = []
    /// 当前正在跑的那条（给首页的单任务卡片用）
    @Published private(set) var isDownloading = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var statusText: String?
    @Published private(set) var fileName: String?
    @Published private(set) var lastSavedURL: URL?

    /// 由 AppEnvironment 注入：读分段数 / 并发 / 重试设置
    var settings: AppSettings?
    var onCompletion: ((Task, URL) -> Void)?

    private var segmenters: [UUID: SegmentedDownloader] = [:]
    private var progressTicks: [UUID: Date] = [:]

    private var running: [UUID: Swift.Task<Void, Never>] = [:]
    private var attachments: [UUID: BrowserAttachment] = [:]
    private var cancelledIDs: Set<UUID> = []
    private lazy var system = SystemDownloads(documents: biliDirectory.deletingLastPathComponent())
    private var pumping = false

    var biliDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BiliSavePro", isDirectory: true)
    }

    /// 判断一段文本是不是「单个文件直链」。
    ///
    /// 判定条件很克制：必须是 http(s)、必须带文件扩展名、并且不是已知平台的页面链接
    /// （平台链接要走解析器，不能当直链下）。
    static func directURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: \.isWhitespace),
              let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }

        // 平台页面链接交给解析器
        if LinkDetector().detect(in: trimmed).isEmpty == false {
            return nil
        }

        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, ext.count <= 5, ext.allSatisfy({ $0.isLetter || $0.isNumber }) else {
            return nil
        }
        return url
    }

    // MARK: - 入队

    func start(url: URL, preferredName: String? = nil) {
        enqueue([Item(url: url, name: preferredName)])
    }

    @discardableResult
    func enqueueChannelImages(_ urls: [URL], title: String) -> Int {
        let items = urls.enumerated().map { index, url in
            Item(url: url, name: String(format: "%03d.jpg", index + 1), access: .wechatImages)
        }
        return enqueue(items, folderTitle: title, source: RemoteAccess.wechatImages.title)
    }

    /// 批量入队（嗅探结果「全部加入下载」走这里）
    @discardableResult
    func enqueue(_ items: [Item], folderTitle: String? = nil, source: String? = nil) -> Int {
        var seen = Set(tasks.lazy.filter(\.isActive).map(\.url))
        let available = items.filter { item in
            (item.access?.permits(item.url) ?? true) && seen.insert(item.url).inserted
        }
        guard !available.isEmpty else { return 0 }
        let group: Group?
        if let folderTitle, let source {
            let folder = remoteDirectory.appendingPathComponent(source, isDirectory: true)
            let existing = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            let reserved = tasks.compactMap(\.group).filter { $0.source == source }.map(\.directory)
            let title = Self.safeComponent(folderTitle, fallback: "下载目录")
            let directory = FilenameSanitizer.uniquify(title, existingLowercased: Set((existing + reserved).map { $0.lowercased() }))
            group = Group(title: title, directory: directory, source: source)
        } else {
            group = nil
        }
        let paths = Self.reserveDirectoryNames(for: available)
        var used = paths.used
        var handedOff = 0
        let added = available.compactMap { item -> Task? in
            let proposed = item.name ?? item.url.lastPathComponent
            let directories = paths.mapped[item.directories] ?? []
            var name = Self.safeFileName(proposed, fallbackExtension: item.url.pathExtension)
            if group != nil {
                name = Self.safeComponent(name, fallback: "文件")
                var occupied = used[directories, default: []]
                name = FilenameSanitizer.uniquify(name, existingLowercased: occupied)
                occupied.insert(name.lowercased())
                used[directories] = occupied
            }
            let useBackground = UserDefaults.standard.object(forKey: Self.systemBackgroundKey) as? Bool ?? true
            if useBackground, group == nil, settings?.proxyEnabled != true, item.access == nil,
               item.url.user == nil, item.url.password == nil,
               ["http", "https"].contains(item.url.scheme?.lowercased() ?? ""),
               item.url.pathExtension.lowercased() != "m3u8" {
                let count = settings?.multiThreadDownload == false ? 1 : segments(for: item.url)
                let referer = item.referer ?? item.url.host.map { (item.url.scheme ?? "https") + "://" + $0 + "/" }
                FileDeckDownloadServices.enqueueDirect(url: item.url, name: Self.safeComponent(name, fallback: "下载文件"),
                                                       referer: referer, connections: count, size: item.expectedBytes)
                handedOff += 1
                return nil
            }
            return Task(url: item.url, name: name, referer: item.referer, access: item.access,
                        group: group, directories: directories, expectedBytes: item.expectedBytes)
        }
        tasks.append(contentsOf: added)
        if statusText == nil { statusText = "已加入队列" }
        pump()
        return added.count + handedOff
    }

    func cancel() {
        tasks.filter(\.isActive).map(\.id).forEach(cancel)
    }

    func cancel(_ id: UUID) {
        guard tasks.contains(where: { $0.id == id && $0.isActive }) else { return }
        if tasks.first(where: { $0.id == id })?.systemBackground == true {
            system.cancel(id)
            return
        }
        if let task = running[id] {
            cancelledIDs.insert(id)
            task.cancel()
            segmenters[id]?.cancel()
        }
        attachments[id]?.cancel()
        update(id) { $0.state = .failed("已取消"); $0.detail = "已取消" }
        syncSummary()
    }

    func dismissFailure(_ id: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == id }),
              case .failed = tasks[index].state else { return }
        system.remove(id)
        let removed = tasks.remove(at: index)
        TransferFeedback.shared.removed(name: removed.name)
    }

    func retry(_ id: UUID) {
        if tasks.first(where: { $0.id == id })?.systemBackground == true {
            system.requeue(id)
            return
        }
        guard running[id] == nil,
              let index = tasks.firstIndex(where: { $0.id == id }), !tasks[index].browserSession,
              case .failed = tasks[index].state else { return }
        tasks[index].state = .queued
        tasks[index].detail = ""
        tasks[index].progress = 0
        tasks[index].receivedBytes = 0
        tasks[index].totalBytes = 0
        pump()
    }

    func pause(_ id: UUID) { system.pause(id) }

    func reconnectSystemDownloads() {
        system.onChange = { [weak self] job in self?.applySystemJob(job) }
        system.onProgress = { [weak self] id, received, total in
            self?.transferProgress(id, received: received, total: total)
        }
        system.onSaved = { [weak self] job, file in
            self?.finish(job.id, destination: file)
            self?.progressTicks.removeValue(forKey: job.id)
            self?.pump()
        }
        system.onConnected = { [weak self] in self?.pump() }
        system.connect()
    }

    private func applySystemJob(_ job: SystemDownloads.Job) {
        var item = tasks.first(where: { $0.id == job.id }) ??
            Task(id: job.id, url: job.url, name: job.name, referer: nil, access: nil,
                 group: nil, directories: [], expectedBytes: nil)
        item.systemBackground = true
        switch job.phase {
        case .queued: item.state = .queued; item.detail = "等待后台下载"
        case .running: item.state = .running; item.detail = "系统后台下载"
        case .ready: item.state = .running; item.detail = "正在入库"
        case .paused:
            item.state = .paused
            item.detail = job.resumeData == nil ? "已暂停 · 继续时重新请求" : "已暂停 · 已保存断点"
        case .failed:
            item.detail = job.failure ?? "下载失败"
            item.state = .failed(item.detail)
        }
        if let index = tasks.firstIndex(where: { $0.id == job.id }) { tasks[index] = item }
        else { tasks.append(item) }
        pump()
    }

    func clearFinished() {
        tasks.removeAll { task in
            if case .finished = task.state { return true }
            return false
        }
    }

    /// Download the response with WebKit's original cookie and authentication context.
    func accept(_ attachment: BrowserAttachment) throws {
        guard let address = attachment.url else { throw URLError(.badURL) }
        let name = Self.safeComponent(attachment.name, fallback: "下载文件")
        var item = Task(url: address, name: name, referer: nil, access: nil,
                        group: nil, directories: [], expectedBytes: nil)
        item.browserSession = true
        item.state = .running
        item.detail = "浏览器下载中"
        item.totalBytes = attachment.size
        let id = item.id
        let folder = biliDirectory.appendingPathComponent(".download-" + id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(name)
        tasks.append(item)
        attachments[id] = attachment
        syncSummary()
        attachment.save(to: destination, progress: { [weak self] received, total in
            self?.transferProgress(id, received: received, total: total)
        }) { [weak self] result in
            Swift.Task { @MainActor in
                defer {
                    try? FileManager.default.removeItem(at: folder)
                    self?.attachments[id] = nil
                    self?.progressTicks[id] = nil
                }
                guard let self, self.tasks.contains(where: { $0.id == id && $0.state == .running }) else { return }
                do {
                    try result.get()
                    if attachment.isPageMP4 {
                        let asset = AVURLAsset(url: destination)
                        guard try await !asset.load(.hasProtectedContent) else {
                            throw SourceFailure.remuxFailed("网页媒体带有内容保护")
                        }
                        _ = try await Remuxer.inspect(fileURL: destination, expectsAudio: false)
                    }
                    try self.publish(id, staged: destination)
                } catch {
                    guard self.tasks.contains(where: { $0.id == id && $0.state == .running }) else { return }
                    self.fail(id, message: attachment.isPageMP4
                         ? "视频没有完整的可播放分片，请重新播放后再试。"
                         : "浏览器下载失败。请重新打开分享，在网页上再试。")
                }
            }
        }
    }

    func acceptCapture(_ capture: BrowserCapturePair) {
        let name = Self.safeComponent((capture.name as NSString).deletingPathExtension, fallback: "网页媒体") + ".mp4"
        var item = Task(url: capture.origin, name: name, referer: nil, access: nil,
                        group: nil, directories: [], expectedBytes: nil)
        item.browserSession = true
        item.state = .running
        item.detail = "正在合并网页音视频"
        let id = item.id
        tasks.append(item)
        syncSummary()
        running[id] = Swift.Task { [weak self] in
            defer {
                try? FileManager.default.removeItem(at: capture.directory)
                self?.running[id] = nil
                self?.cancelledIDs.remove(id)
                self?.pump()
            }
            guard let self else { return }
            do {
                let merged = capture.directory.appendingPathComponent("output", isDirectory: true)
                try FileManager.default.createDirectory(at: merged, withIntermediateDirectories: false)
                let output = merged.appendingPathComponent(name)
                _ = try await Remuxer.merge(videoURL: capture.directory.appendingPathComponent("video.mp4"),
                                            audioURL: capture.directory.appendingPathComponent("audio.mp4"),
                                            outputURL: output, alignCapturedTracks: true)
                try self.publish(id, staged: output)
            } catch {
                guard !Swift.Task.isCancelled else { return }
                self.fail(id, message: error.localizedDescription)
            }
        }
    }

    // MARK: - 调度

    private func pump() {
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        let limit = max(1, min(settings?.maxConcurrentDirect ?? 2, 4))
        while running.count + tasks.filter({ $0.systemBackground && $0.state == .running }).count < limit {
            guard let next = tasks.first(where: { $0.state == .queued && (!$0.systemBackground || system.canStart($0.id)) }) else { break }
            if next.systemBackground { system.start(next.id) }
            else { start(next.id) }
        }
        syncSummary()
    }

    private func start(_ id: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].state = .running
        tasks[index].detail = "正在探测…"

        let task = Swift.Task { [weak self] in
            guard let self else { return }
            await self.run(id: id)
        }
        running[id] = task
    }

    private func run(id: UUID) async {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        let item = tasks[index]
        defer {
            running[id] = nil
            cancelledIDs.remove(id)
            progressTicks.removeValue(forKey: id)
            pump()
        }

        try? FileManager.default.createDirectory(at: biliDirectory, withIntermediateDirectories: true)
        // HLS 会封装成 MP4，文件名不能留 .m3u8，否则资料库按扩展名判成文本/播放列表
        let isHLS = item.access == nil && item.url.pathExtension.lowercased() == "m3u8"
        let finalName = isHLS
            ? (item.name as NSString).deletingPathExtension + ".mp4"
            : item.name
        let folder = biliDirectory.appendingPathComponent(".download-" + id.uuidString, isDirectory: true)
        let destination = folder.appendingPathComponent(finalName)
        defer { try? FileManager.default.removeItem(at: folder) }

        do {
            try Swift.Task.checkCancellation()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            if let access = item.access {
                var request = try access.request(item.url)
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                update(id) {
                    $0.detail = "下载中"
                    $0.totalBytes = item.expectedBytes ?? 0
                }
                try await downloadSingle(request, to: destination, id: id, access: access)
                if access == .wechatImages {
                    guard let image = CGImageSourceCreateWithURL(destination as CFURL, nil),
                          CGImageSourceGetCount(image) > 0, let identifier = CGImageSourceGetType(image),
                          let type = UTType(identifier as String), type.conforms(to: .image),
                          let ext = type.preferredFilenameExtension else {
                        throw URLError(.cannotDecodeContentData, userInfo: [NSLocalizedDescriptionKey: "服务器没有返回可读取的图片"])
                    }
                    let normalized = destination.deletingPathExtension().appendingPathExtension(ext)
                    if normalized != destination { try FileManager.default.moveItem(at: destination, to: normalized) }
                    try publish(id, staged: normalized)
                    return
                }
                if let expected = item.expectedBytes,
                   let bytes = (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                   Int64(bytes) != expected {
                    throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "文件大小与远程目录不同，请刷新目录后重新下载。"])
                }
                try publish(id, staged: destination)
                return
            }
            if isHLS {
                update(id) { $0.detail = "HLS 封装中…" }
                let hlsHeaders = item.referer.map { ["Referer": $0] }
                _ = try await HLSExporter.export(
                    remoteURL: item.url,
                    headers: hlsHeaders,
                    outputURL: destination,
                    allowSilent: false
                ) { ratio in
                    Swift.Task { @MainActor in self.update(id) { $0.progress = ratio } }
                }
                try publish(id, staged: destination)
                return
            }

            var request = URLRequest(url: item.url)
            request.timeoutInterval = 30
            // 有些网盘直链会校验 Referer：嗅探来的用来源页，其它用目标域兜底
            if let referer = item.referer {
                request.setValue(referer, forHTTPHeaderField: "Referer")
            } else if let scheme = item.url.scheme, let host = item.url.host {
                request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
            }

            let probe = await SegmentedDownloader.probe(request)
            let segmented = settings?.multiThreadDownload != false && probe.supportsRange && probe.total >= 12 * 1024 * 1024
            update(id) {
                $0.detail = segmented ? "分段下载中" : "下载中"
                $0.totalBytes = probe.total
            }

            if segmented {
                let segmenter = SegmentedDownloader()
                segmenters[id] = segmenter
                defer {
                    segmenter.invalidate()
                    segmenters[id] = nil
                }
                try Swift.Task.checkCancellation()
                try await segmenter.download(
                    request, total: probe.total, segments: segments(for: item.url), to: destination
                ) { received, total in
                    self.transferProgress(id, received: received, total: total)
                }
            } else {
                try await downloadSingle(request, to: destination, id: id)
            }
            try publish(id, staged: destination)
        } catch {
            // 403/412 = 直链过期（签名 URL 常见），重试一次再报错
            let stale = Self.looksStale(error)
            if item.access == nil, stale, settings?.autoRetryFailedDownload ?? true, !cancelledIDs.contains(id) {
                update(id) { $0.detail = "直链已过期，正在重试…" }
                try? await Swift.Task.sleep(nanoseconds: 600_000_000)
                if !Swift.Task.isCancelled,
                   (try? await retryOnce(requestFor: item, to: destination, id: id)) != nil,
                   (try? publish(id, staged: destination)) != nil { return }
            }
            let message = cancelledIDs.contains(id)
                ? "已取消"
                : (stale && item.access == nil ? "直链已过期（403/412），请回浏览器重新解析后再下" : error.localizedDescription)
            fail(id, message: message)
        }
    }

    private func retryOnce(requestFor item: Task, to destination: URL, id: UUID) async throws {
        var request = URLRequest(url: item.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if let referer = item.referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        } else if let scheme = item.url.scheme, let host = item.url.host {
            request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
        }
        try await downloadSingle(request, to: destination, id: id)
    }

    private func downloadSingle(_ request: URLRequest, to destination: URL, id: UUID, access: RemoteAccess? = nil) async throws {
        let transfer = SingleFileTransfer(destination: destination, access: access) { [weak self] count, total in
            Swift.Task { @MainActor in self?.transferProgress(id, received: count, total: total) }
        }
        try await transfer.download(request)
    }

    private func transferProgress(_ id: UUID, received: Int64, total: Int64) {
        guard !cancelledIDs.contains(id) else { return }
        let now = Date()
        if received < total || total <= 0, let previous = progressTicks[id], now.timeIntervalSince(previous) < 0.12 { return }
        progressTicks[id] = now
        update(id) {
            guard $0.state == .running else { return }
            $0.receivedBytes = received
            $0.totalBytes = max(0, total)
            $0.progress = total > 0 ? min(0.99, Double(received) / Double(total)) : 0
        }
    }

    private func publish(_ id: UUID, staged: URL) throws {
        try Swift.Task.checkCancellation()
        guard let item = tasks.first(where: { $0.id == id }), item.state == .running else { throw CancellationError() }
        let folder: URL
        if let group = item.group {
            let directory = [LibraryStore.directoryName, LibraryStore.remoteDownloads, group.source, group.directory] + item.directories
            let paths = LibraryPaths(documents: biliDirectory.deletingLastPathComponent())
            guard let safe = paths.url(directory.joined(separator: "/")) else { throw URLError(.cannotCreateFile) }
            folder = safe
        } else {
            let kind = LocalFileItem.kind(for: staged)
            folder = biliDirectory.appendingPathComponent(LibraryStore.directDownloads, isDirectory: true)
                .appendingPathComponent(kind.label, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = MediaToolkit.uniqueURL(staged.lastPathComponent, in: folder)
        try FileManager.default.moveItem(at: staged, to: destination)
        finish(id, destination: destination)
    }

    private static func looksStale(_ error: Error) -> Bool {
        let text = String(describing: error)
        return text.contains("403") || text.contains("412")
    }

    private var remoteDirectory: URL {
        biliDirectory.appendingPathComponent(LibraryStore.remoteDownloads, isDirectory: true)
    }

    private static func safeComponent(_ value: String, fallback: String) -> String {
        var text = FilenameSanitizer.sanitizeComponent(value, maxCharacters: 180)
        let ext = (text as NSString).pathExtension
        if text.utf8.count > 185 {
            let suffix = !ext.isEmpty && ext.utf8.count < 16 ? "." + ext : ""
            if !suffix.isEmpty { text = (text as NSString).deletingPathExtension }
            while text.utf8.count + suffix.utf8.count > 185 { text.removeLast() }
            text = text.trimmingCharacters(in: CharacterSet(charactersIn: ". ")) + suffix
        }
        return text.isEmpty ? fallback : text
    }

    private static func reserveDirectoryNames(for items: [Item]) -> (mapped: [[String]: [String]], used: [[String]: Set<String>]) {
        var mapped: [[String]: [String]] = [:]
        var used: [[String]: Set<String>] = [:]
        for item in items {
            var remote: [String] = []
            var local: [String] = []
            for component in item.directories {
                remote.append(component)
                if let existing = mapped[remote] {
                    local = existing
                    continue
                }
                var occupied = used[local, default: []]
                let name = FilenameSanitizer.uniquify(safeComponent(component, fallback: "文件夹"), existingLowercased: occupied)
                occupied.insert(name.lowercased())
                used[local] = occupied
                local.append(name)
                mapped[remote] = local
            }
        }
        return (mapped, used)
    }

    // MARK: - 状态

    private func update(_ id: UUID, _ mutate: (inout Task) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        mutate(&tasks[index])
        syncSummary()
    }

    private func finish(_ id: UUID, destination: URL) {
        update(id) {
            $0.state = .finished(destination)
            $0.progress = 1
            $0.detail = "已保存"
        }
        if let task = tasks.first(where: { $0.id == id }) { onCompletion?(task, destination) }
        AppLog.info(AppLog.download, "直链下载完成：\(destination.lastPathComponent)")
        syncSummary()
    }

    private func fail(_ id: UUID, message: String) {
        update(id) {
            $0.state = .failed(message)
            $0.detail = message
        }
        AppLog.error(AppLog.download, "直链下载失败：\(message)")
        syncSummary()
    }

    /// 把「当前正在跑的那条」映射到旧 UI 用的单任务字段
    private func syncSummary() {
        let active = tasks.first { $0.state == .running } ?? tasks.first { $0.state == .queued }
        isDownloading = tasks.contains { $0.state == .running }
        if let active {
            progress = active.progress
            statusText = active.detail.isEmpty ? "下载中…" : active.detail
            fileName = active.name
        } else if let last = tasks.last(where: {
            if case .finished = $0.state { return true } else { return false }
        }) {
            progress = 1
            statusText = "已保存到资料库"
            fileName = last.name
            if case .finished(let url) = last.state { lastSavedURL = url }
        }
    }

    // MARK: - 分段策略

    /// 站点评流：网盘类对并发敏感，压到 2 段；其余按设置（1–8）。
    private func segments(for url: URL) -> Int {
        let configured = max(1, min(settings?.segmentCount ?? 4, 8))
        let host = url.host?.lowercased() ?? ""
        let sensitive = ["baidu", "115", "quark", "aliyundrive", "alipan", "weiyun", "123pan"]
        if sensitive.contains(where: { host.contains($0) }) {
            return min(configured, 2)
        }
        return configured
    }

    private static func safeFileName(_ raw: String, fallbackExtension: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            name = "download"
        }
        // 去掉查询串残留和非法字符
        if let questionMark = name.firstIndex(of: "?") {
            name = String(name[name.startIndex..<questionMark])
        }
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
        name = name.components(separatedBy: illegal).joined(separator: "_")
        if (name as NSString).pathExtension.isEmpty, !fallbackExtension.isEmpty {
            name = name + ".\(fallbackExtension)"
        }
        let visible = name.drop(while: { $0 == "." })
        return visible.isEmpty ? "download.bin" : String(visible)
    }
}

/// Keeps the response body on disk, with byte counts from the same request that publishes the file.
private final class SingleFileTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let access: RemoteAccess?
    private let report: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancelled = false
    // Download delegate callbacks are serial for this session.
    private var saved = false
    private var fileError: Error?

    init(destination: URL, access: RemoteAccess?, report: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destination = destination
        self.access = access
        self.report = report
    }

    func download(_ request: URLRequest) async throws {
        let config = access == nil ? URLSessionConfiguration.default : .ephemeral
        if access != nil {
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
        }
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3 * 60 * 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        ProxyStore.current.apply(to: config)
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request)
                lock.lock()
                self.continuation = continuation
                self.task = task
                let cancelled = self.cancelled
                lock.unlock()
                if cancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            self.lock.lock()
            self.cancelled = true
            let task = self.task
            self.lock.unlock()
            task?.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        report(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let access else { completionHandler(request); return }
        guard let url = request.url, access.permits(url) else { completionHandler(nil); return }
        var allowed = request
        access.applyAuthorization(to: &allowed)
        completionHandler(allowed)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let response = downloadTask.response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            fileError = URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "下载失败（HTTP \(code)）"])
            return
        }
        do {
            if case .dropbox(let folder) = access {
                let disposition = response.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
                let html = ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased() ?? "")
                if html, !disposition.hasPrefix("attachment") {
                    throw URLError(.cannotDecodeContentData, userInfo: [
                        NSLocalizedDescriptionKey: "Dropbox 返回了登录或分享页面，请在浏览器中打开分享后下载。"
                    ])
                }
                if folder {
                    let handle = try FileHandle(forReadingFrom: location)
                    defer { try? handle.close() }
                    let signature = try handle.read(upToCount: 4)
                    guard signature == Data([0x50, 0x4b, 0x03, 0x04]) || signature == Data([0x50, 0x4b, 0x05, 0x06]) else {
                        throw URLError(.cannotDecodeContentData, userInfo: [
                            NSLocalizedDescriptionKey: "Dropbox 没有返回 ZIP，请检查分享权限和文件夹大小。"
                        ])
                    }
                }
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            saved = true
        } catch {
            fileError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.task = nil
        let cancelled = self.cancelled
        lock.unlock()
        if cancelled {
            continuation?.resume(throwing: CancellationError())
        } else if let failure = error ?? fileError {
            continuation?.resume(throwing: failure)
        } else if saved {
            continuation?.resume()
        } else {
            continuation?.resume(throwing: URLError(.cannotCreateFile))
        }
    }
}
