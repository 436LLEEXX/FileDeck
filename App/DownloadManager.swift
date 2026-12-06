import Foundation
import AVFoundation
import UIKit

/// 平台下载队列中的一条任务。
struct DownloadJob: Identifiable, Codable {
    let id: UUID
    let media: ResolvedMedia
    let partIndex: Int
    let partTitle: String
    let quality: QualityOption
    var state: TaskState
    /// nil 表示服务端未提供总大小，UI 显示不确定进度
    var progress: Double?
    var receivedBytes: Int64
    var totalBytes: Int64?
    var outputFileName: String
    var outputURL: URL?
    var errorMessage: String?
    var createdAt: Date
    var finishedAt: Date?
    var preferredVideoName: String? = nil
    var isRefreshingSource = false

    var displayTitle: String {
        partTitle.isEmpty ? media.title : partTitle
    }

    var byteLabel: String {
        let received = ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)
        if let totalBytes, totalBytes > 0 {
            let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            return "\(received) / \(total)"
        }
        return received
    }
}

/// 下载队列。
///
/// 行为约定：
/// - 任务之间串行，单个任务内部的视频轨/音频轨并行；
/// - 只有经过 `Remuxer` 校验（含音轨、时长 > 0）才允许进入 `.completed`；
/// - 取消 / 删除会同步清理临时文件。
@MainActor
final class DownloadManager: NSObject, ObservableObject {

    /// 视频下载专用的系统后台会话标识。必须与 App 启动时注册的一致，系统才能把事件唤醒投递给本进程。
    static let backgroundIdentifier = "com.bilisave.pro.video.background.v1"

    @Published private(set) var jobs: [DownloadJob] = []

    private let library: LibraryStore
    private let policy: URLGuard
    private let coverClient: HTTPClient
    private var session: URLSession!

    /// 由 AppEnvironment 注入，用来读取「分段下载」等开关
    var settings: AppSettings?
    var resolveSource: ((DetectedLink, Int) async throws -> ResolvedMedia)?
    var onCompletion: ((DownloadJob, [URL]) -> Void)?
    private var runningJobID: UUID?
    private var transferTask: Task<Void, Never>?
    private var segmenter: SegmentedDownloader?
    private var contexts: [UUID: JobContext] = [:]
    private var refreshBeforeRetry: Set<UUID> = []
    /// 自己维护任务表：新 SDK 的 URLSession.allTasks 已改为 async 访问
    private var runningTasks: [UUID: [URLSessionTask]] = [:]

    private enum StreamSlot: String, Codable {
        case video
        case audio
        case merged
    }

    private struct JobContext: Codable {
        let media: ResolvedMedia
        let partIndex: Int
        let partTitle: String
        let quality: QualityOption
        let videoStream: StreamInfo
        let audioStream: StreamInfo?
        /// 源内容本身无声（GIF），允许静音导出
        let allowsSilent: Bool
        let saveCover: Bool
        let source: DetectedLink?
        var refreshed = false
        var receivedVideo: Int64 = 0
        var expectedVideo: Int64?
        var receivedAudio: Int64 = 0
        var expectedAudio: Int64?
        var videoDone = false
        var audioDone = false
        var videoFile: URL?
        var audioFile: URL?

        var videoURL: URL { videoStream.url }
        var audioURL: URL? { audioStream?.url }
    }

    private struct Checkpoint: Codable {
        let job: DownloadJob
        let context: JobContext
        let tasks: [StreamSlot: Int]
    }

    private var backgroundTasks: [StreamSlot: Int] = [:]
    private static var checkpointURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("FileDeckVideoTransfers/active.json")
    }

    private func saveCheckpoint() throws {
        guard let id = runningJobID, let context = contexts[id],
              let job = jobs.first(where: { $0.id == id }) else { return }
        var directory = Self.checkpointURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try directory.setResourceValues(resources)
        try JSONEncoder().encode(Checkpoint(job: job, context: context, tasks: backgroundTasks))
            .write(to: Self.checkpointURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func restoreCheckpoint() {
        guard let data = try? Data(contentsOf: Self.checkpointURL),
              let snapshot = try? JSONDecoder().decode(Checkpoint.self, from: data) else { return }
        var job = snapshot.job
        var context = snapshot.context
        let id = job.id
        job.state = .downloading
        job.isRefreshingSource = false
        for slot in [StreamSlot.video, .audio] {
            let file = Self.tempFileURL(jobID: id, slot: slot)
            let onDisk = FileManager.default.fileExists(atPath: file.path)
            if slot == .video {
                context.videoDone = context.videoDone && onDisk
                context.videoFile = context.videoDone ? file : nil
            } else {
                context.audioDone = context.audioDone && onDisk
                context.audioFile = context.audioDone ? file : nil
            }
        }
        jobs = [job]
        contexts[id] = context
        runningJobID = id
        backgroundTasks = snapshot.tasks
        Task { [weak self] in
            guard let self else { return }
            let tasks = await session.allTasks
            guard runningJobID == id, let context = contexts[id] else { return }
            if context.videoDone && (context.audioStream == nil || context.audioDone) {
                await finalize(jobID: id)
                return
            }
            let matching = tasks.filter { handles($0, jobID: id) }
            runningTasks[id] = matching
            for task in matching where task.state == .suspended { task.resume() }
            // 已完成的后台任务有时先从 allTasks 消失，稍后才送达代理回调。
            try? await Task.sleep(for: .seconds(2))
            guard runningJobID == id, let context = contexts[id],
                  jobs.first(where: { $0.id == id })?.state == .downloading else { return }
            let present = Set((await session.allTasks).compactMap { task -> StreamSlot? in
                guard handles(task, jobID: id) else { return nil }
                return Self.decode(taskDescription: task.taskDescription)?.1
            })
            guard runningJobID == id, jobs.first(where: { $0.id == id })?.state == .downloading else { return }
            if context.videoStream.isHLS {
                beginTransfer(jobID: id, isHLS: true)
            } else {
                startSingle(jobID: id, excluding: present)
            }
        }
    }

    init(library: LibraryStore, policy: URLGuard) {
        self.library = library
        self.policy = policy
        self.coverClient = HTTPClient(policy: policy)
        super.init()

        // 走系统后台会话：退到后台、锁屏、甚至进程被系统回收后，单连接任务仍由系统接着下完，
        // 下完再唤醒本类做封装。之前用 default 会话，一进后台连接就被冻结，封装也跟着「操作已停止」。
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.backgroundIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60 * 60 * 6
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 主队列回调，便于直接驱动 @MainActor 状态；进度回调本身很轻
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)

        // 平台视频下载不经过网盘下载中心，这里把当前任务报给灵动岛，
        // 否则视频在下载时灵动岛一直是空白。
        DownloadIsland.shared.videoProvider = { [weak self] in
            guard let self else { return nil }
            let states: [TaskState] = [.downloading, .remuxing]
            guard let job = self.jobs.first(where: { states.contains($0.state) }) else { return nil }
            return DownloadIsland.VideoStatus(
                title: job.displayTitle,
                progress: job.state == .downloading ? job.progress : nil,
                receivedBytes: job.receivedBytes,
                running: job.state == .downloading
            )
        }

        // 后台会话本身由系统接着下，但「下完之后封装 + 存相册」仍在本进程里跑。
        // 进后台时申请一段执行时间，否则进程一被挂起，收尾就停在那里：
        // 用户看到的就是「后台下载不行」。任务结束 / 回前台马上归还。
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.segmenter?.cancel()
                self?.beginBackgroundAssertion()
            }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.endBackgroundAssertion() }
        }
        restoreCheckpoint()
    }

    private var backgroundAssertion: UIBackgroundTaskIdentifier = .invalid

    /// 收尾（封装 / 保存 / 落盘）期间向系统多要一点时间；没有任务时不占额度
    private func beginBackgroundAssertion() {
        guard backgroundAssertion == .invalid else { return }
        guard jobs.contains(where: { [TaskState.downloading, .remuxing].contains($0.state) }) else { return }
        backgroundAssertion = UIApplication.shared.beginBackgroundTask(withName: "FileDeck video finalize") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundAssertion() }
        }
    }

    private func endBackgroundAssertion() {
        guard backgroundAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundAssertion)
        backgroundAssertion = .invalid
    }

    // MARK: - 入队

    static let filenameTemplateKey = "downloads.filenameTemplate"

    private static func expandFilenameTemplate(_ template: String, fields: [String: String]) -> String {
        template.replacing(/\{[a-z]+\}/) { match in
            fields[String(match.output)] ?? String(match.output)
        }
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func enqueue(media: ResolvedMedia, partIndex: Int, quality: QualityOption, saveCover: Bool = true,
                 source: DetectedLink? = nil, customName: String? = nil) -> UUID? {
        guard let part = media.parts[safe: partIndex] else {
            AppLog.error(AppLog.download, "入队失败：找不到分 P \(partIndex)")
            return nil
        }
        guard let videoStream = pickVideoStream(part: part, quality: quality) else {
            AppLog.error(AppLog.download, "入队失败：没有可选视频流")
            return nil
        }

        var audioStream: StreamInfo?
        if part.requiresRemux {
            guard let audio = part.audioStreams.first else {
                // resolver 理应已拦截，这里再兜一层
                AppLog.error(AppLog.download, "入队失败：分离音视频但缺音频流")
                return nil
            }
            audioStream = audio
        }

        let jobID = UUID()
        let defaultName = FilenameSanitizer.make(
            platform: media.platform,
            author: media.author,
            title: part.title.isEmpty ? media.title : part.title,
            contentId: media.contentId,
            quality: quality.shortLabel,
            fileExtension: "mp4"
        )

        let template = UserDefaults.standard.string(forKey: Self.filenameTemplateKey) ?? ""
        let timestamp = Date.now
        let fields = [
            "{title}": part.title.isEmpty ? media.title : part.title,
            "{author}": media.author ?? "",
            "{platform}": media.platform.displayName,
            "{quality}": quality.shortLabel,
            "{date}": timestamp.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        ]
        let manual = customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = manual.isEmpty ? Self.expandFilenameTemplate(template, fields: fields) : manual
        let stem = name.lowercased().hasSuffix(".mp4") ? String(name.dropLast(4)) : name
        var safeStem = FilenameSanitizer.sanitizeComponent(stem)
        while safeStem.utf8.count > 220 { safeStem.removeLast() }
        let preferredName = safeStem.isEmpty ? nil : safeStem + ".mp4"
        let fileName = preferredName ?? defaultName

        let job = DownloadJob(
            id: jobID,
            media: media,
            partIndex: partIndex,
            partTitle: part.title,
            quality: quality,
            state: .pending,
            progress: nil,
            receivedBytes: 0,
            totalBytes: nil,
            outputFileName: fileName,
            outputURL: nil,
            errorMessage: nil,
            createdAt: Date(),
            finishedAt: nil,
            preferredVideoName: preferredName
        )
        jobs.insert(job, at: 0)
        contexts[jobID] = JobContext(
            media: media,
            partIndex: partIndex,
            partTitle: part.title,
            quality: quality,
            videoStream: videoStream,
            audioStream: audioStream,
            allowsSilent: part.allowsSilentOutput,
            saveCover: saveCover,
            source: source
        )
        AppLog.info(AppLog.download,
                    "入队 \(media.platform.fileTag) 分P=\(partIndex) 音轨=\(audioStream != nil) HLS=\(videoStream.isHLS) 静音源=\(part.allowsSilentOutput)")
        pump()
        return jobID
    }

    private func pickVideoStream(part: MediaPart, quality: QualityOption) -> StreamInfo? {
        // 自研解析器用 qualityId 精确对档；yt-dlp 侧的 format_id 各平台不同，
        // 用清晰度标签做二级匹配，避免「选了 720P 却下了最高档」
        if let exact = part.videoStreams.first(where: { $0.qualityId == quality.id }) {
            return exact
        }
        if let byLabel = part.videoStreams.first(where: {
            $0.qualityLabel == quality.shortLabel || $0.qualityLabel == quality.label
        }) {
            return byLabel
        }
        return part.videoStreams.max { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    // MARK: - 调度

    private func pump() {
        guard runningJobID == nil else { return }
        guard let next = jobs.last(where: { job in
            if case .pending = job.state { return true }
            return false
        }) else { return }
        start(jobID: next.id)
    }

    private func start(jobID: UUID) {
        guard let context = contexts[jobID], let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        runningJobID = jobID
        jobs[index].state = .downloading
        jobs[index].errorMessage = nil
        backgroundTasks = [:]
        do { try saveCheckpoint() } catch {
            AppLog.error(AppLog.download, "无法保存下载恢复信息：\(error.localizedDescription)")
        }
        DownloadIsland.shared.videoDidChange()

        if refreshBeforeRetry.remove(jobID) != nil {
            transferFailed(jobID: jobID, failure: .network("正在重新解析来源"), refreshNow: true)
        } else {
            beginTransfer(jobID: jobID, isHLS: context.videoStream.isHLS)
        }
    }

    private func beginTransfer(jobID: UUID, isHLS: Bool) {
        transferTask = Task {
            if isHLS {
                await downloadHLS(jobID: jobID)
            } else {
                await startDirect(jobID: jobID)
            }
        }
    }

    /// 直链下载入口：优先分段并行，条件不满足或失败则回退单连接。
    private func startDirect(jobID: UUID) async {
        guard let context = contexts[jobID] else { return }
        let videoRequest = makeRequest(context.videoStream, media: context.media)

        // 分段下载用的是前台会话：退到后台连接会被冻结，所以只在 App 活跃时分段。
        // 后台一律走系统后台会话的单连接，锁屏、切走都能下完。
        if (settings?.multiThreadDownload ?? false), UIApplication.shared.applicationState == .active {
            let probe = await SegmentedDownloader.probe(videoRequest)
            guard !Task.isCancelled, runningJobID == jobID else { return }
            if UIApplication.shared.applicationState == .active, probe.supportsRange, probe.total >= 12 * 1024 * 1024 {
                let destination = Self.tempFileURL(jobID: jobID, slot: .video)
                AppLog.info(AppLog.download, "分段下载：\(probe.total) 字节，最多 \(settings?.segmentCount ?? 4) 段并行")
                let segmenter = SegmentedDownloader()
                self.segmenter = segmenter
                defer {
                    if self.segmenter === segmenter { self.segmenter = nil }
                    segmenter.invalidate()
                }
                let began = Date()
                var stalled = false
                do {
                    try await segmenter.download(
                        videoRequest,
                        total: probe.total,
                        segments: settings?.segmentCount ?? 4,
                        to: destination
                    ) { [weak self] received, total in
                        // 有些服务器限并发，多连接反而更慢：8 秒还没下到 5MB 就判定为负优化
                        if !stalled, received < 5 * 1024 * 1024,
                           Date().timeIntervalSince(began) > 8 {
                            stalled = true
                            segmenter.cancel()
                        }
                        self?.updateProgress(jobID: jobID, slot: .video, received: received, expected: total)
                    }
                    guard !Task.isCancelled, runningJobID == jobID else { cleanupTempFiles(jobID: jobID); return }
                    if stalled {
                        AppLog.info(AppLog.download, "分段速度过低（服务器限并发），回退单连接")
                        try? FileManager.default.removeItem(at: destination)
                        startSingle(jobID: jobID)
                        return
                    }
                    AppLog.info(AppLog.download, "分段下载完成")
                    streamCompleted(jobID: jobID, slot: .video, file: destination)
                    startAudioIfNeeded(jobID: jobID)
                    return
                } catch {
                    guard !Task.isCancelled, runningJobID == jobID else { cleanupTempFiles(jobID: jobID); return }
                    if stalled {
                        try? FileManager.default.removeItem(at: destination)
                        startSingle(jobID: jobID)
                        return
                    }
                    AppLog.error(AppLog.download, "分段下载失败，回退单连接：\(error.localizedDescription)")
                }
            } else {
                AppLog.debug(AppLog.download, "服务器不支持 Range 或文件过小，走单连接")
            }
        }

        guard !Task.isCancelled, runningJobID == jobID else { return }
        startSingle(jobID: jobID)
    }

    private func startSingle(jobID: UUID, excluding existing: Set<StreamSlot> = []) {
        guard let context = contexts[jobID] else { return }
        if !context.videoDone && !existing.contains(.video) {
            startBackgroundStream(context.videoStream, slot: .video, jobID: jobID)
        }
        if let audio = context.audioStream, !context.audioDone, !existing.contains(.audio) {
            startBackgroundStream(audio, slot: .audio, jobID: jobID)
        }
    }

    private func startAudioIfNeeded(jobID: UUID) {
        guard let audio = contexts[jobID]?.audioStream else { return }
        startBackgroundStream(audio, slot: .audio, jobID: jobID)
    }

    private func startBackgroundStream(_ stream: StreamInfo, slot: StreamSlot, jobID: UUID) {
        guard runningJobID == jobID, let context = contexts[jobID] else { return }
        let task = session.downloadTask(with: makeRequest(stream, media: context.media))
        task.taskDescription = Self.encode(jobID: jobID, slot: slot)
        runningTasks[jobID, default: []].append(task)
        backgroundTasks[slot] = task.taskIdentifier
        do { try saveCheckpoint() } catch {
            AppLog.error(AppLog.download, "无法保存后台传输信息：\(error.localizedDescription)")
        }
        task.resume()
    }

    /// HLS 专用路径：导出到临时文件后与普通任务共用收尾逻辑
    private func downloadHLS(jobID: UUID) async {
        guard let context = contexts[jobID] else { return }
        let destination = Self.tempFileURL(jobID: jobID, slot: .video)
        try? FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        do {
            let inspection = try await HLSExporter.export(
                remoteURL: context.videoURL,
                headers: makeRequest(context.videoStream, media: context.media).allHTTPHeaderFields,
                outputURL: destination,
                // 原来这里写的是 `|| context.audioStream == nil`，而 HLS 路径下 audioStream 恒为 nil，
                // 等于把音轨检查整个关掉了。只有解析层明确标记无声的源（GIF）才放行。
                allowSilent: context.allowsSilent
            ) { [weak self] progress in
                Task { @MainActor in
                    self?.applyHLSProgress(jobID: jobID, progress: progress)
                }
            }
            guard !Task.isCancelled, runningJobID == jobID else { cleanupTempFiles(jobID: jobID); return }
            transferTask = nil
            AppLog.info(AppLog.download, "HLS 封装完成 \(String(format: "%.1f", inspection.duration))s")
            streamCompleted(jobID: jobID, slot: .video, file: destination)
        } catch {
            guard runningJobID == jobID else { cleanupTempFiles(jobID: jobID); return }
            transferFailed(jobID: jobID, failure: error as? SourceFailure ?? .remuxFailed(error.localizedDescription))
        }
    }

    private func applyHLSProgress(jobID: UUID, progress: Double) {
        guard runningJobID == jobID, let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[index].progress = min(1.0, max(0, progress))
        DownloadIsland.shared.videoDidChange()
    }

    private func makeRequest(_ stream: StreamInfo, media: ResolvedMedia) -> URLRequest {
        var request = URLRequest(url: stream.url)
        // 平台给的下行请求头优先：TikTok / 小红书 CDN 会校验 UA 甚至自定义头
        if let headers = stream.headers, !headers.isEmpty {
            for (field, value) in headers {
                request.setValue(value, forHTTPHeaderField: field)
            }
        }
        // yt-dlp 的 http_headers 里常常带着抓页面用的 `Accept: text/html`。
        // 拿这个头去请求媒体文件，CDN 会返回 HTML（403 页），下游 AVFoundation
        // 就只能报「无法打开」。媒体下载必须显式声明接受任意类型。
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(YtDlpResolver.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Referer") == nil,
           let referer = media.platform.requiredReferer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        return request
    }

    // MARK: - 进度

    private func updateProgress(jobID: UUID, slot: StreamSlot, received: Int64, expected: Int64?) {
        guard var context = contexts[jobID] else { return }
        switch slot {
        case .video:
            context.receivedVideo = received
            if let expected { context.expectedVideo = expected }
        case .audio:
            context.receivedAudio = received
            if let expected { context.expectedAudio = expected }
        case .merged:
            break
        }
        contexts[jobID] = context
        refreshProgress(jobID: jobID)
    }

    private func refreshProgress(jobID: UUID) {
        guard let context = contexts[jobID], let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        let received = context.receivedVideo + context.receivedAudio
        let expectedTotal: Int64? = {
            guard let video = context.expectedVideo ?? context.videoStream.contentLength, video > 0 else { return nil }
            guard let audioStream = context.audioStream else { return video }
            guard let audio = context.expectedAudio ?? audioStream.contentLength, audio > 0 else { return nil }
            return video + audio
        }()

        jobs[index].receivedBytes = received
        jobs[index].totalBytes = expectedTotal
        jobs[index].progress = expectedTotal.map { min(0.99, Double(received) / Double($0)) }
        DownloadIsland.shared.videoDidChange()
    }

    private func streamCompleted(jobID: UUID, slot: StreamSlot, file: URL) {
        guard var context = contexts[jobID] else { return }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        switch slot {
        case .video:
            context.videoDone = true
            context.videoFile = file
            if let size, size > 0 {
                context.receivedVideo = size
                context.expectedVideo = size
            }
        case .audio:
            context.audioDone = true
            context.audioFile = file
            if let size, size > 0 {
                context.receivedAudio = size
                context.expectedAudio = size
            }
        case .merged:
            break
        }
        contexts[jobID] = context
        backgroundTasks[slot] = nil
        do { try saveCheckpoint() } catch {
            AppLog.error(AppLog.download, "无法保存已完成的轨道：\(error.localizedDescription)")
        }
        refreshProgress(jobID: jobID)

        let needsAudio = context.audioURL != nil
        if context.videoDone && (!needsAudio || context.audioDone) {
            Task { await finalize(jobID: jobID) }
        }
    }

    // MARK: - 收尾

    private func finalize(jobID: UUID) async {
        guard runningJobID == jobID, let context = contexts[jobID],
              let index = jobs.firstIndex(where: { $0.id == jobID && $0.state == .downloading }) else { return }
        jobs[index].state = .remuxing
        jobs[index].progress = 1
        DownloadIsland.shared.videoDidChange()
        // 收尾阶段可能在后台跑：确保有执行时间，做完立刻归还
        beginBackgroundAssertion()
        defer {
            TransferAppDelegate.finishVideoBackgroundEvents()
            if runningJobID == jobID { releaseTransfer(jobID: jobID) }
            if !jobs.contains(where: { [TaskState.downloading, .remuxing].contains($0.state) }) {
                endBackgroundAssertion()
            }
        }

        do {
            guard let videoFile = context.videoFile else {
                throw SourceFailure.noPlayableStream("没有下载到视频文件")
            }
            let source: URL
            let inspection: Remuxer.Inspection
            if let audioFile = context.audioFile {
                source = Self.tempFileURL(jobID: jobID, slot: .merged)
                inspection = try await Remuxer.merge(videoURL: videoFile, audioURL: audioFile, outputURL: source)
            } else {
                source = videoFile
                inspection = try await Remuxer.inspect(fileURL: videoFile, expectsAudio: false)
            }
            let cover = context.saveCover ? await fetchCover(for: context.media) : nil
            guard runningJobID == jobID, let idx = jobs.firstIndex(where: { $0.id == jobID && $0.state == .remuxing }) else {
                cleanupTempFiles(jobID: jobID)
                return
            }

            let urls = try library.saveDownload(video: source, cover: cover, media: context.media,
                                                title: jobs[idx].displayTitle, quality: context.quality.shortLabel,
                                                duration: inspection.duration, preferredVideoName: jobs[idx].preferredVideoName)
            jobs[idx].state = .completed
            jobs[idx].outputURL = urls.first
            jobs[idx].outputFileName = urls.first?.lastPathComponent ?? jobs[idx].outputFileName
            jobs[idx].finishedAt = Date()
            DownloadIsland.shared.videoDidChange()
            onCompletion?(jobs[idx], urls)
            AppLog.info(AppLog.download, "完成：\(jobs[idx].outputFileName)（\(String(format: "%.1f", inspection.duration))s）")
            cleanupTempFiles(jobID: jobID)
            contexts[jobID] = nil
        } catch {
            guard runningJobID == jobID else { cleanupTempFiles(jobID: jobID); return }
            fail(jobID: jobID, failure: (error as? SourceFailure) ?? .remuxFailed(error.localizedDescription))
        }
    }

    /// 进程被系统回收后重启：旧后台会话里的任务下完时，内存里的任务表已经空了。
    /// 把成品挪进「平台下载」，至少不让已经下好的文件跟着临时目录一起被清掉。
    private func rescueOrphan(_ location: URL, slot: StreamSlot) {
        guard contexts.isEmpty, jobs.isEmpty else { return }
        let directory = library.rootDirectory.appendingPathComponent(LibraryStore.platformDownloads, isDirectory: true)
        let ext = slot == .audio ? "m4a" : "mp4"
        let name = "后台下载-" + String(UUID().uuidString.prefix(8)) + "." + ext
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
            AppLog.info(AppLog.download, "后台恢复：已保住孤儿文件 \(name)")
        } catch {
            AppLog.error(AppLog.download, "后台恢复保存失败：\(error.localizedDescription)")
        }
    }

    private func fetchCover(for media: ResolvedMedia) async -> (Data, String)? {
        guard let coverURL = media.coverURL else { return nil }
        do {
            let response = try await coverClient.fetch(coverURL, platform: media.platform,
                                                      allowedHosts: media.platform.trustedMediaHosts,
                                                      maxBytes: 24 * 1024 * 1024)
            guard response.isSuccess, !response.data.isEmpty else { return nil }
            let ext = FilenameSanitizer.normalizedExtension(coverURL.pathExtension.isEmpty ? "jpg" : coverURL.pathExtension)
            let imageType = LocalFileItem.kind(for: URL(fileURLWithPath: "cover." + ext))
            return (response.data, imageType == .image || imageType == .gif ? ext : "jpg")
        } catch {
            AppLog.error(AppLog.download, "封面保存失败：\(error.localizedDescription)")
            return nil
        }
    }

    private func fail(jobID: UUID, failure: SourceFailure) {
        if let index = jobs.firstIndex(where: { $0.id == jobID }) {
            jobs[index].isRefreshingSource = false
            jobs[index].state = .failed(failure)
            jobs[index].errorMessage = failure.errorDescription
            jobs[index].finishedAt = Date()
        }
        DownloadIsland.shared.videoDidChange()
        // 失败时移除半成品，避免用户以为拿到了文件
        if let context = contexts[jobID], let file = context.videoFile {
            try? FileManager.default.removeItem(at: file)
        }
        cleanupTempFiles(jobID: jobID)
        AppLog.error(AppLog.download, "任务失败 \(failure.code)：\(failure.errorDescription ?? "")")
    }

    private func handles(_ task: URLSessionTask, jobID: UUID) -> Bool {
        guard runningJobID == jobID, let (_, slot) = Self.decode(taskDescription: task.taskDescription) else { return false }
        return backgroundTasks[slot] == task.taskIdentifier
    }

    private func releaseTransfer(jobID: UUID) {
        runningTasks.removeValue(forKey: jobID)?.forEach { $0.cancel() }
        transferTask = nil
        backgroundTasks = [:]
        try? FileManager.default.removeItem(at: Self.checkpointURL)
        runningJobID = nil
        pump()
    }

    private func transferFailed(jobID: UUID, failure: SourceFailure, refreshNow: Bool = false) {
        guard runningJobID == jobID else { return }
        runningTasks.removeValue(forKey: jobID)?.forEach { $0.cancel() }
        backgroundTasks = [:]
        let expired: Bool
        if case .http(let status, _) = failure {
            expired = [401, 403, 404, 410, 412].contains(status)
        } else {
            expired = false
        }
        guard refreshNow || (expired && settings?.autoRetryFailedDownload != false),
              var context = contexts[jobID], !context.refreshed,
              let source = context.source, let resolveSource,
              let index = jobs.firstIndex(where: { $0.id == jobID }) else {
            fail(jobID: jobID, failure: failure)
            releaseTransfer(jobID: jobID)
            return
        }

        context.refreshed = true
        contexts[jobID] = context
        cleanupTempFiles(jobID: jobID)
        jobs[index].progress = nil
        jobs[index].receivedBytes = 0
        jobs[index].totalBytes = nil
        jobs[index].isRefreshingSource = true

        transferTask = Task {
            do {
                let fresh = try await resolveSource(source, context.partIndex)
                try Task.checkCancellation()
                guard runningJobID == jobID, let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
                let replacement = try replacementContext(fresh, matching: context)
                contexts[jobID] = replacement
                jobs[index].isRefreshingSource = false
                beginTransfer(jobID: jobID, isHLS: replacement.videoStream.isHLS)
            } catch {
                guard !Task.isCancelled, runningJobID == jobID else { return }
                fail(jobID: jobID, failure: error as? SourceFailure ?? .parseFailed(error.localizedDescription))
                releaseTransfer(jobID: jobID)
            }
        }
    }

    private func replacementContext(_ media: ResolvedMedia, matching previous: JobContext) throws -> JobContext {
        guard media.platform == previous.media.platform,
              previous.media.contentId == nil || media.contentId == previous.media.contentId,
              let oldPart = previous.media.parts[safe: previous.partIndex],
              let part = media.parts.first(where: { $0.id == oldPart.id }) else {
            throw SourceFailure.noPlayableStream("重新解析后找不到原来选择的分集")
        }

        // Prefer the original format ID when offered. A changed ID may still describe the same format.
        let sameFormat: (StreamInfo) -> Bool = { stream in
            stream.kind == previous.videoStream.kind && stream.height == previous.videoStream.height &&
                stream.isHDR == previous.videoStream.isHDR && stream.isHLS == previous.videoStream.isHLS &&
                (stream.codecs == nil || previous.videoStream.codecs == nil || stream.codecs == previous.videoStream.codecs)
        }
        let candidates = part.videoStreams.filter(sameFormat)
        let originalLabel = previous.videoStream.qualityLabel
        let video = candidates.first { $0.qualityId != nil && $0.qualityId == previous.videoStream.qualityId &&
            (originalLabel == nil || $0.qualityLabel == originalLabel)
        } ?? candidates.first { originalLabel != nil && $0.qualityLabel == originalLabel }
            ?? (previous.videoStream.qualityId == nil && originalLabel == nil && candidates.count == 1 ? candidates.first : nil)
        guard let video else { throw SourceFailure.noPlayableStream("重新解析后找不到原来选择的清晰度") }
        let audio = previous.audioStream == nil ? nil : part.audioStreams.first
        if previous.audioStream != nil && audio == nil { throw SourceFailure.audioTrackMissing }

        return JobContext(media: media, partIndex: previous.partIndex, partTitle: part.title, quality: previous.quality,
                          videoStream: video, audioStream: audio, allowsSilent: part.allowsSilentOutput,
                          saveCover: previous.saveCover, source: previous.source, refreshed: true)
    }

    // MARK: - 用户操作

    func cancel(jobID: UUID) {
        refreshBeforeRetry.remove(jobID)
        runningTasks[jobID]?.forEach { $0.cancel() }
        runningTasks[jobID] = nil

        if let index = jobs.firstIndex(where: { $0.id == jobID }) {
            jobs[index].isRefreshingSource = false
            jobs[index].state = .cancelled
            jobs[index].finishedAt = Date()
            jobs[index].errorMessage = nil
        }
        cleanupTempFiles(jobID: jobID)
        contexts[jobID] = nil
        if runningJobID == jobID {
            transferTask?.cancel()
            segmenter?.cancel()
            segmenter = nil
            releaseTransfer(jobID: jobID)
        }
    }

    func remove(jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        cancel(jobID: jobID)
        jobs.removeAll { $0.id == jobID }
        TransferFeedback.shared.removed(name: job.displayTitle)
    }

    func retry(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard case .failed = jobs[index].state, var context = contexts[jobID] else { return }
        context.refreshed = false
        context.videoDone = false
        context.audioDone = false
        context.videoFile = nil
        context.audioFile = nil
        context.receivedVideo = 0
        context.receivedAudio = 0
        context.expectedVideo = nil
        context.expectedAudio = nil
        contexts[jobID] = context
        if context.source != nil && resolveSource != nil { refreshBeforeRetry.insert(jobID) }
        jobs[index].state = .pending
        jobs[index].finishedAt = nil
        jobs[index].progress = nil
        jobs[index].receivedBytes = 0
        jobs[index].totalBytes = nil
        pump()
    }

    func clearFinished() {
        jobs.removeAll { $0.state == .completed }
    }

    func cancelAll() {
        jobs.filter { !$0.state.isTerminal }.forEach { cancel(jobID: $0.id) }
    }

    // MARK: - 临时文件

    private func cleanupTempFiles(jobID: UUID) {
        let dir = Self.tempDirectory(jobID: jobID)
        try? FileManager.default.removeItem(at: dir)
    }

    nonisolated private static func tempDirectory(jobID: UUID) -> URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("FileDeckVideoTransfers", isDirectory: true)
            .appendingPathComponent(jobID.uuidString, isDirectory: true)
    }

    nonisolated private static func tempFileURL(jobID: UUID, slot: StreamSlot) -> URL {
        tempDirectory(jobID: jobID).appendingPathComponent("\(slot.rawValue).mp4")
    }

    nonisolated private static func encode(jobID: UUID, slot: StreamSlot) -> String {
        "\(jobID.uuidString)|\(slot.rawValue)"
    }

    nonisolated private static func decode(taskDescription: String?) -> (UUID, StreamSlot)? {
        guard let description = taskDescription else { return nil }
        let parts = description.split(separator: "|")
        guard parts.count == 2, let jobID = UUID(uuidString: String(parts[0])),
              let slot = StreamSlot(rawValue: String(parts[1])) else { return nil }
        return (jobID, slot)
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {

    /// 后台会话把这批事件处理完之后必须调用系统给的回调，否则系统会一直认为 App 还在忙，后续唤醒会被降权。
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            if let id = runningJobID, let context = contexts[id], context.videoDone,
               context.audioStream == nil || context.audioDone {
                // The last track is already on disk. Finish merging before returning the wake-up callback.
                return
            }
            TransferAppDelegate.finishVideoBackgroundEvents()
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let (jobID, slot) = Self.decode(taskDescription: downloadTask.taskDescription) else { return }
        let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        MainActor.assumeIsolated {
            guard self.handles(downloadTask, jobID: jobID) else { return }
            self.updateProgress(jobID: jobID, slot: slot, received: totalBytesWritten, expected: expected)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let (jobID, slot) = Self.decode(taskDescription: downloadTask.taskDescription) else { return }
        MainActor.assumeIsolated {
            guard self.handles(downloadTask, jobID: jobID) else {
                if let response = downloadTask.response as? HTTPURLResponse,
                   (200..<300).contains(response.statusCode),
                   !["text/html", "application/json"].contains(response.mimeType?.lowercased() ?? "") {
                    self.rescueOrphan(location, slot: slot)
                }
                return
            }
            if let response = downloadTask.response as? HTTPURLResponse {
                if !(200..<300).contains(response.statusCode) {
                    self.transferFailed(jobID: jobID, failure: .http(status: response.statusCode, host: response.url?.host ?? ""))
                    return
                }
                if ["text/html", "application/json"].contains(response.mimeType?.lowercased() ?? "") {
                    self.transferFailed(jobID: jobID, failure: .noPlayableStream("媒体地址返回了错误或登录页面"),
                                        refreshNow: self.settings?.autoRetryFailedDownload != false)
                    return
                }
            }
            let destination = Self.tempFileURL(jobID: jobID, slot: slot)
            let fileManager = FileManager.default
            do {
                try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fileManager.removeItem(at: destination)
                try fileManager.moveItem(at: location, to: destination)
                self.streamCompleted(jobID: jobID, slot: slot, file: destination)
            } catch {
                self.transferFailed(jobID: jobID, failure: .remuxFailed("临时文件写入失败：\(error.localizedDescription)"))
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        guard let (jobID, _) = Self.decode(taskDescription: task.taskDescription) else { return }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        MainActor.assumeIsolated {
            guard self.handles(task, jobID: jobID) else { return }
            self.transferFailed(jobID: jobID, failure: .network(error.localizedDescription))
        }
    }
}
