import CloudnWorkspace
import Foundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// 全局依赖容器。UI 层只通过它拿服务，避免到处 new。
@MainActor
final class AppEnvironment: ObservableObject {

    let settings: AppSettings
    let auth: AuthSessionStore
    let history: ImportHistoryStore
    let library: LibraryStore
    let registry: MediaResolverRegistry
    let downloads: DownloadManager
    /// 统一文件库（B 站下载 + BT 下载）
    let filesLibrary = FilesLibrary()
    let work = WorkStore()
    let assets = AssetCatalog()
    /// 直链下载（网盘直链工具拿到的链接直接下）
    let directDownloader = DirectDownloader()
    let webDAVConnections = WebDAVConnections()
    let bt: BTDownloadManager
    let clipboard: ClipboardWatcher
    let detector: LinkDetector

    /// 一次性提示（例如登录失效、设置改动需重启）
    @Published var showsDownloadWorkspace = false

    func openDownloadWorkspace(_ text: String? = nil, offline: Bool = false) {
        FileDeckDownloadServices.present(input: text, offline: offline)
        showsDownloadWorkspace = true
    }

    func openIncomingDownload() {
        if FileDeckDownloadServices.targetsTasks {
            showsDownloadWorkspace = false
            dispatch(.tab("queue"))
        } else {
            showsDownloadWorkspace = true
        }
    }

    func openRemoteAccounts() {
        dispatch(.tab("drives"))
    }

    struct SharedDraft: Equatable {
        let id = UUID()
        let text: String
    }

    @Published var sharedDraft: SharedDraft?
    private var importingArchives = Set<URL>()

    func consumeSharedImport() {
        if let draft = PendingLinkStore.takeDraft() { dispatch(.importDraft(draft)) }
    }

    @Published var toast: String?

    /// 内嵌 Python 运行时的状态（阶段 1 自检用）
    @Published var pythonStatus: String = "未启动"

    convenience init() {
        self.init(settings: AppSettings())
    }

    init(settings: AppSettings) {
        let auth = AuthSessionStore()
        let library = LibraryStore()
        let policy = settings.urlPolicy
        let client = HTTPClient(policy: policy, timeout: settings.requestTimeout)

        self.settings = settings
        self.auth = auth
        self.history = ImportHistoryStore()
        self.library = library
        self.registry = MediaResolverRegistry(client: client, auth: auth, settings: settings)
        self.downloads = DownloadManager(library: library, policy: policy)
        self.downloads.settings = settings
        self.bt = BTDownloadManager()
        self.bt.settings = settings
        self.directDownloader.settings = settings
        self.clipboard = ClipboardWatcher()
        self.detector = LinkDetector()

        work.onLibraryChange = { [weak self] in self?.filesLibrary.refresh() }
        downloads.resolveSource = { [weak registry] link, index in
            guard let registry else { throw SourceFailure.cancelled }
            return try await registry.resolve(link: link, pageIndex: index)
        }
        FileDeckDownloadServices.onPlatformSignOut = { [weak auth] accountID in
            guard let platform = Platform.allCases.first(where: { $0.accountID == accountID }) else { return }
            auth?.logout(platform)
        }
        FileDeckDownloadServices.onCompletion = { [weak self] result in
            self?.work.record(id: "workspace:\(result.id)", title: result.title, detail: "下载中心",
                              source: .remote, outputs: [result.output])
        }
        FileDeckDownloadServices.onTransferFinished = { name in TransferFeedback.shared.finished(name) }
        FileDeckDownloadServices.onRemoval = { name, count in TransferFeedback.shared.removed(name: name, count: count) }
        FileDeckDownloadServices.onOpenDownloadNotification = { [weak self] in self?.dispatch(.tab("queue")) }
        FileDeckDownloadServices.onDownloadedFile = { [weak self] file in
            await self?.saveDownloadedVideoToPhotos(file)
        }
        downloads.onCompletion = { [weak self] job, outputs in
            self?.work.record(id: "platform:\(job.id)", title: job.displayTitle,
                              detail: "\(job.media.platform.displayName) · \(job.quality.shortLabel)",
                              source: .platform, outputs: outputs, at: job.finishedAt ?? .now)
            TransferFeedback.shared.finished(job.displayTitle)
            Task { for output in outputs { await self?.saveDownloadedVideoToPhotos(output) } }
        }
        directDownloader.onCompletion = { [weak self] task, output in
            Task { await self?.saveDownloadedVideoToPhotos(output) }
            if let group = task.group {
                self?.work.recordRemoteFile(taskGroup: group, output: output)
            } else {
                self?.work.record(id: "direct:\(task.id)", title: output.lastPathComponent,
                                  detail: task.category, source: .direct, outputs: [output])
            }
            TransferFeedback.shared.finished(output.lastPathComponent)
        }
        bt.onLibrarySnapshot = { [weak self] pending, transfers in
            self?.syncMagnetLibrary(pending: pending, transfers: transfers)
        }
        bt.onLibraryMutation = { [weak self] in self?.filesLibrary.refresh() }
        migrateCompletedDownloads()
        directDownloader.reconnectSystemDownloads()
        if FileManager.default.fileExists(atPath: bt.downloadDirectory.appendingPathComponent(".session/session.json").path) {
            bt.ensureEngine()
        }

        // 代理：写进进程环境变量，内嵌 Python（yt-dlp）启动后自动继承。
        // 必须早于任何 Python 初始化，否则只影响后续新建的连接。
        ProxyStore.exportEnvironment()

        // 后台保活：开关打开且有任务在下载时才跑，全下完自动停
        BackgroundKeepAlive.shared.configure { [weak self] in
            guard let self, self.settings.backgroundDownloadEnabled else { return nil }
            let transfers = self.bt.torrents.filter { !$0.stats.finished && ["live", "initializing"].contains($0.stats.state) }
            let count = transfers.count + self.bt.jobs.filter { $0.status == "pending" }.count
            guard count > 0 else { return nil }
            return .init(count: count,
                         received: transfers.reduce(0) { $0 + Int64(clamping: $1.stats.progressBytes) },
                         total: transfers.reduce(0) { $0 + Int64(clamping: $1.stats.totalBytes) })
        }
        keepAliveCancellables = [
            settings.$backgroundDownloadEnabled
                .receive(on: DispatchQueue.main)
                .sink { _ in BackgroundKeepAlive.shared.refresh() },
            bt.$jobs
                .receive(on: DispatchQueue.main)
                .sink { _ in BackgroundKeepAlive.shared.refresh() },
            bt.$torrents
                .receive(on: DispatchQueue.main)
                .sink { _ in BackgroundKeepAlive.shared.refresh() },
        ]

        // 「仅 Wi-Fi」：网络类型变化时通知 BT 管理器暂停/恢复
        NetworkMonitor.shared.onChange = { [weak self] isWiFi in
            self?.bt.applyNetworkPolicy(isWiFi: isWiFi)
        }
        // 开关本身变化时也重新套用一次策略
        keepAliveCancellables.append(
            settings.$wifiOnlyDownload
                .receive(on: DispatchQueue.main)
                .sink { _ in
                    self.bt.applyNetworkPolicy(isWiFi: NetworkMonitor.shared.isWiFi)
                }
        )
    }

    private var keepAliveCancellables: [AnyCancellable] = []

    private func saveDownloadedVideoToPhotos(_ file: URL) async {
        guard settings.saveDownloadedVideosToPhotos,
              let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .movie) else { return }
        do {
            try await ExportService.saveVideoToPhotos(file, requestAccess: false)
        } catch {
            toast = "视频已下载，相册保存失败：\(error.localizedDescription)"
        }
    }

    private func migrateCompletedDownloads() {
        guard !work.migratedDownloads else { return }
        for item in library.videos {
            work.record(id: "previous:\(item.id)", title: item.title, detail: item.platform.displayName,
                        source: .platform, outputs: [library.url(for: item)], at: item.createdAt, refresh: false)
        }
        work.markDownloadsMigrated()
    }

    private func syncMagnetLibrary(pending: [URL], transfers: [BTDownloadManager.FinishedTransfer]) {
        let paths = Set(pending.compactMap(work.paths.relative))
        let changed = filesLibrary.pendingBTPaths != paths
        filesLibrary.pendingBTPaths = paths
        let before = work.receipts.count
        for result in transfers {
            let addresses = result.files.compactMap(work.paths.relative)
            let id = WorkStore.magnetReceiptID(name: result.key, paths: addresses)
            let title = result.title.isEmpty ? (result.files.first?.lastPathComponent ?? "磁力下载") : result.title
            work.record(id: id, title: title, detail: "磁力下载 · \(addresses.count) 个文件",
                        source: .magnet, outputs: result.files, at: result.date, refresh: false)
            if result.announceCompletion { TransferFeedback.shared.finished(title) }
        }
        if changed || before != work.receipts.count { filesLibrary.refresh() }
    }

    /// 内嵌 Python 运行时自检：初始化 + 加载 yt-dlp，结果写进状态与日志。
    ///
    /// 启动 1.5s 后才跑，避免和首帧渲染抢资源；失败不影响主流程。
    func runPythonSelfCheck() {
        dlog("自检开始（脚本 v\(UserScriptEngine.shared.version)）")
        // BT 引擎自检不依赖 Python，放最前面，避免被后面的分支提前 return 跳过
        let debugEnvs = ProcessInfo.processInfo.environment
            .filter { $0.key.hasPrefix("BS_") }
            .keys.sorted()
        if !debugEnvs.isEmpty {
            AppLog.info(AppLog.app, "调试环境变量：\(debugEnvs)")
        }
        if let raw = ProcessInfo.processInfo.environment["BS_BT_MAGNET"], !raw.isEmpty {
            Task { await runBTSelfCheck(magnet: raw) }
        }
        if let raw = ProcessInfo.processInfo.environment["BS_BT_FILE"], !raw.isEmpty {
            Task { await runBTSelfCheck(filePath: raw) }
        }
        // 后台检查油猴脚本更新（失败静默，用内置版本）
        Task { await ScriptUpdater.shared.checkForUpdate() }

        // 调试用：BS_SEG_TEST=1 用 4 段并行下测试文件；=2 用单连接对照。结果走 stdout（console 可见）
        if let mode = ProcessInfo.processInfo.environment["BS_SEG_TEST"], !mode.isEmpty {
            Task { await runSegmentBenchmark(mode == "1") }
        }

        guard pythonStatus == "未启动" else { return }
        let boot = PythonBridge.bootstrap()
        guard boot.ok else {
            pythonStatus = "启动失败：\(boot.detail)"
            AppLog.error(AppLog.app, "Python 启动失败：\(boot.detail)")
            return
        }

        guard let raw = PythonBridge.call(module: "bilisave.extract", function: "selftest"),
              let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            pythonStatus = "已就绪，但依赖自检无返回"
            AppLog.error(AppLog.app, "Python 自检：selftest 无返回")
            return
        }

        let pythonVersion = dict["python"] as? String ?? "未知"
        let ytDlp = dict["yt_dlp"] as? String ?? "未知"
        let extractors = dict["extractors"] as? Int ?? 0

        if dict["ok"] as? Bool == true {
            pythonStatus = "已就绪（Python \(pythonVersion) / yt-dlp \(ytDlp) / \(extractors) 个解析器）"
        } else {
            pythonStatus = "依赖缺失（Python \(pythonVersion) / yt-dlp \(ytDlp)）"
        }
        AppLog.info(AppLog.app, "Python 自检：\(raw)")

        // 调试用：启动时带了 BS_PROBE_URL 就跑一次真实解析，方便不开 UI 验证
        if let probe = ProcessInfo.processInfo.environment["BS_PROBE_URL"], !probe.isEmpty {
            let opts = ProcessInfo.processInfo.environment["BS_PROBE_OPTS"] ?? "{}"
            AppLog.info(AppLog.app, "开始探测：\(probe)")
            let started = Date()
            guard let result = PythonBridge.call(module: "bilisave.extract",
                                                 function: "probe",
                                                 args: [probe, opts]) else {
                AppLog.error(AppLog.app, "探测无返回（Python 侧异常）")
                return
            }
            let cost = String(format: "%.2f", Date().timeIntervalSince(started))
            AppLog.info(AppLog.app, "探测完成（\(cost)s）：\(YtDlpProbe.summarize(result))")
        }

        // 调试用：BS_RESOLVE_URL 走完整的「识别 → 选路 → 解析 → 映射」链路，
        // 用来验证 ResolvedMedia 是否真的带出了可选清晰度
        if let raw = ProcessInfo.processInfo.environment["BS_RESOLVE_URL"], !raw.isEmpty {
            Task { await runResolveCheck(raw) }
        }

        // 调试用：BS_DOWNLOAD_URL 再往下走一步，真下载一个文件并落盘
        if let raw = ProcessInfo.processInfo.environment["BS_DOWNLOAD_URL"], !raw.isEmpty {
            Task { await runDownloadCheck(raw) }
        }

        // 调试用：BS_BT_MAGNET / BS_BT_FILE 验证 BT 引擎（实际已提前到函数开头）
    }

    /// 分段下载对照测试：同一个文件，分别用 4 段并行与单连接下载，打印耗时。
    /// 结果走 stdout，`devicectl --console` 能直接看到（os_log 看不到）。
    private func runSegmentBenchmark(_ segmented: Bool) async {
        // 清华镜像的 Ubuntu ISO，支持 Range，国内直连速度稳定
        guard let url = URL(string: "https://mirrors.tuna.tsinghua.edu.cn/ubuntu-releases/24.04/ubuntu-24.04.3-live-server-amd64.iso") else { return }
        let request = URLRequest(url: url)

        print("[seg] 模式=\(segmented ? "4 段并行" : "单连接")")

        let probe = await SegmentedDownloader.probe(request)
        print("[seg] 探测：total=\(probe.total) supportsRange=\(probe.supportsRange)")
        guard probe.supportsRange, probe.total > 0 else {
            print("[seg] 该地址不支持 Range，测试中止")
            return
        }

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("segbench.bin")
        try? FileManager.default.removeItem(at: dest)
        let started = Date()
        let limit: Int64 = 120 * 1024 * 1024      // 只测 120MB，避免下满整个 4GB
        var lastReceived: Int64 = 0

        do {
            try await SegmentedDownloader.shared.download(
                request,
                total: probe.total,
                segments: segmented ? 4 : 1,
                to: dest
            ) { received, _ in
                lastReceived = received
                if received % (30 * 1024 * 1024) < 300_000 {
                    let cost = Date().timeIntervalSince(started)
                    let mbps = Double(received) / max(cost, 0.1) / 1024 / 1024
                    print("[seg] \(received / 1024 / 1024)MB  \(String(format: "%.2f", mbps)) MB/s")
                }
                if received > limit {
                    SegmentedDownloader.shared.cancel()
                }
            }
            print("[seg] 完整完成")
        } catch {
            // 到达 120MB 主动取消会走到这里，按实测数据算速度
            let cost = Date().timeIntervalSince(started)
            let mbps = Double(lastReceived) / max(cost, 0.1) / 1024 / 1024
            print("[seg] 停止 received=\(lastReceived / 1024 / 1024)MB 耗时=\(String(format: "%.1f", cost))s 平均=\(String(format: "%.2f", mbps)) MB/s")
        }

        for index in 0..<8 {
            let seg = dest.deletingLastPathComponent()
                .appendingPathComponent(dest.lastPathComponent + ".seg\(index)")
            try? FileManager.default.removeItem(at: seg)
        }
        try? FileManager.default.removeItem(at: dest)
    }

    private func runBTSelfCheck(magnet: String? = nil, filePath: String? = nil) async {
        AppLog.info(AppLog.app, "BT 自检开始（magnet=\(magnet != nil) file=\(filePath ?? "-")）")
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BT", isDirectory: true).path
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let started = Date()
        let ok = await BittorrentEngine.initializeAsync(dataDir: dir)
        let cost = String(format: "%.2f", Date().timeIntervalSince(started))
        AppLog.info(AppLog.app, "BT 初始化（\(cost)s）：\(ok)")
        guard ok else { return }

        if let magnet {
            if let job = BittorrentEngine.addMagnet(magnet) {
                AppLog.info(AppLog.app, "BT 磁力已提交 job=\(job)")
            } else {
                AppLog.error(AppLog.app, "BT 磁力提交失败")
                return
            }
        } else if let filePath {
            // 环境变量给的是相对文件名时，拼到 Documents 目录下
            let resolved: String
            if filePath.hasPrefix("/") {
                resolved = filePath
            } else {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
                resolved = docs + "/" + filePath
            }
            guard let id = BittorrentEngine.addFile(resolved) else {
                AppLog.error(AppLog.app, "BT 种子添加失败：\(resolved)")
                return
            }
            AppLog.info(AppLog.app, "BT 种子已添加 id=\(id)")

            // 流式服务与文件列表
            let files = BittorrentEngine.files(torrentId: id)
            if let first = files.first {
                AppLog.info(AppLog.app, "BT 文件数=\(files.count) 首个=\(first.name) \(first.sizeLabel)")
            } else {
                AppLog.info(AppLog.app, "BT 文件列表为空")
            }
            if let port = BittorrentEngine.startStreamingServer() {
                AppLog.info(AppLog.app, "BT 流式服务端口 \(port)")
                if let url = BittorrentEngine.streamURL(torrentId: id, fileId: 0) {
                    AppLog.info(AppLog.app, "BT 播放地址 \(url.absoluteString)")
                }
            } else {
                AppLog.error(AppLog.app, "BT 流式服务启动失败")
            }
        }

        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let (torrents, jobs, canListen) = BittorrentEngine.list()
            if !canListen {
                AppLog.info(AppLog.app, "BT 监听降级：仅出站模式")
            }
            if !jobs.isEmpty {
                let summary = jobs.map { "\($0.status)\($0.error.map { ":" + $0 } ?? "")" }.joined(separator: ",")
                AppLog.info(AppLog.app, "BT jobs: \(summary)")
            }
            if !torrents.isEmpty {
                for t in torrents {
                    let speed = t.stats.downloadSpeed ?? "-"
                    let peers = t.stats.peerCount.map(String.init) ?? "-"
                    AppLog.info(AppLog.app, "BT #\(t.id) 《\(t.name)》 \(t.stats.stateLabel) \(t.progressLabel) 速度=\(speed) peers=\(peers)")
                }
            }
        }
    }

    /// 端到端验证：识别 → 解析 → 入队 → 等结果，把落盘路径和大小写进日志
    private func runDownloadCheck(_ text: String) async {
        guard let link = detector.detectFirst(in: text) else {
            AppLog.error(AppLog.app, "下载验证：识别失败")
            return
        }
        do {
            let media = try await registry.resolve(link: link)
            guard let part = media.parts.first(where: \.hasPlayableVideo) else {
                AppLog.error(AppLog.app, "下载验证：没有可下载分集")
                return
            }
            guard let quality = media.bestAvailableQuality else {
                AppLog.error(AppLog.app, "下载验证：没有可下载清晰度")
                return
            }
            let partIndex = media.parts.firstIndex { $0.id == part.id } ?? 0
            AppLog.info(AppLog.app, "下载验证：开始下载 \(quality.shortLabel) 分集\(partIndex)")
            guard let jobID = downloads.enqueue(media: media, partIndex: partIndex, quality: quality, source: link) else {
                AppLog.error(AppLog.app, "下载验证：入队失败")
                return
            }
            // 最多等 3 分钟，把最终状态打出来
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let job = downloads.jobs.first(where: { $0.id == jobID }) else { break }
                if job.state.isTerminal {
                    if let url = job.outputURL,
                       let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 {
                        AppLog.info(AppLog.app, "下载验证：完成 \(url.lastPathComponent) 大小=\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))")
                    } else {
                        AppLog.error(AppLog.app, "下载验证：\(job.state.label) \(job.errorMessage ?? "无输出文件")")
                    }
                    return
                }
            }
            AppLog.error(AppLog.app, "下载验证：超时未完成")
        } catch let failure as SourceFailure {
            AppLog.error(AppLog.app, "下载验证：解析失败 [\(failure.code)] \(failure.errorDescription ?? "")")
        } catch {
            AppLog.error(AppLog.app, "下载验证：\(error.localizedDescription)")
        }
    }

    private func runResolveCheck(_ text: String) async {
        guard let link = detector.detectFirst(in: text) else {
            AppLog.error(AppLog.app, "识别失败：\(text)")
            return
        }
        AppLog.info(AppLog.app, "识别：\(link.platform.fileTag) 置信度=\(link.confidenceLabel) 短链=\(link.isShortLink)")
        let started = Date()
        do {
            let media = try await registry.resolve(link: link)
            let cost = String(format: "%.2f", Date().timeIntervalSince(started))
            let qualities = media.qualities.map { "\($0.shortLabel)\($0.isSelectable ? "" : "(禁用)")" }
            AppLog.info(AppLog.app, """
            解析成功（\(cost)s）：\(media.platform.fileTag) | \(media.title) | 作者=\(media.author ?? "无") \
            | 时长=\(media.durationLabel) | 分集=\(media.parts.count) \
            | 档位=[\(qualities.joined(separator: ","))] | 来源=\(media.sourceNote)
            """)
            for part in media.parts.prefix(3) {
                let videos = part.videoStreams.map { "\($0.qualityLabel ?? "?")\($0.isHLS ? "/HLS" : "")" }
                AppLog.info(AppLog.app, "  分集\(part.index)《\(part.title)》视频=\(videos.joined(separator: ",")) 音频=\(part.audioStreams.count) 静音源=\(part.allowsSilentOutput)")
            }
        } catch let failure as SourceFailure {
            let cost = String(format: "%.2f", Date().timeIntervalSince(started))
            AppLog.error(AppLog.app, "解析失败（\(cost)s）[\(failure.code)] \(failure.errorDescription ?? "")")
        } catch {
            AppLog.error(AppLog.app, "解析异常：\(error.localizedDescription)")
        }
    }

    func handleForeground() {
        filesLibrary.refresh()
        clipboard.checkOnForeground(allowRead: settings.autoReadClipboard)
        auth.refresh()
        consumeSharedImport()
        // 快捷指令 / URL Scheme 送来的链接：转给首页填入并解析
        if let link = PendingLinkStore.take() {
            NotificationCenter.default.post(name: .pendingShareLink, object: link)
        }
    }

    /// 处理外部打开（URL Scheme / 磁力 / 种子文件深链）
    func handleIncomingURL(_ url: URL) {
        guard let route = DeepLink.route(from: url) else {
            toast = "无法识别的链接"
            dlog("深链：无法识别 \(url.absoluteString.prefix(80))")
            return
        }
        if case .importDraft = route {
            dlog("已收到共享链接")
        } else {
            dlog("深链：\(route)")
        }
        dispatch(route)
    }

    /// 执行一个外部入口请求。分享扩展、快捷指令、URL Scheme 都走这里。
    func dispatch(_ route: AppRoute) {
        switch route {
        case .archiveFile(let input):
            guard importingArchives.insert(input).inserted else { return }
            let accessed = input.startAccessingSecurityScopedResource()
            Task {
                defer {
                    importingArchives.remove(input)
                    if accessed { input.stopAccessingSecurityScopedResource() }
                }
                do {
                    let staging = try await Task.detached(priority: .userInitiated) {
                        let directory = MediaToolkit.outputDirectory.appendingPathComponent("导入压缩包", isDirectory: true)
                        let manager = FileManager.default
                        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                        let staging = directory.appendingPathComponent(".import-" + UUID().uuidString)
                        var keepStaging = false
                        defer { if !keepStaging { try? manager.removeItem(at: staging) } }
                        var coordinationError: NSError?
                        var result: Result<Void, Error>?
                        NSFileCoordinator().coordinate(readingItemAt: input, options: [], error: &coordinationError) { url in
                            result = Result {
                                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                                    throw CocoaError(.fileReadUnsupportedScheme)
                                }
                                try manager.copyItem(at: url, to: staging)
                            }
                        }
                        if let coordinationError { throw coordinationError }
                        guard let result else { throw CocoaError(.fileReadUnknown) }
                        try result.get()
                        keepStaging = true
                        return staging
                    }.value
                    defer { try? FileManager.default.removeItem(at: staging) }
                    let output = MediaToolkit.uniqueURL(input.lastPathComponent, in: staging.deletingLastPathComponent())
                    try FileManager.default.moveItem(at: staging, to: output)
                    showsDownloadWorkspace = false
                    work.record(id: "archive-import:" + UUID().uuidString, title: output.lastPathComponent,
                                detail: "导入压缩包", source: .tool, outputs: [output])
                    if let address = work.paths.relative(output) {
                        work.locate(title: output.lastPathComponent, paths: [address])
                    }
                    dispatch(.tab("library"))
                    toast = "压缩包已保存到文件"
                } catch {
                    toast = "导入压缩包失败：\(error.localizedDescription)"
                }
            }

        case .importDraft(let text):
            let draft = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !draft.isEmpty else { return }
            showsDownloadWorkspace = false
            sharedDraft = SharedDraft(text: draft)
            NotificationCenter.default.post(name: .switchTab, object: "home")

        case .save(let link):
            // 首页负责识别 + 解析；同时落一份到 UserDefaults，冷启动也不会丢
            PendingLinkStore.enqueue(link)
            NotificationCenter.default.post(name: .pendingShareLink, object: link)
            NotificationCenter.default.post(name: .switchTab, object: "home")
            toast = "已接收分享内容"

        case .magnet(let magnet):
            bt.ensureEngine()
            bt.addMagnet(magnet)
            NotificationCenter.default.post(name: .switchTab, object: "bt")
            toast = "磁力已提交，解析后先选文件"

        case .torrentFile(let url):
            bt.ensureEngine()
            bt.addTorrentFile(url)
            NotificationCenter.default.post(name: .switchTab, object: "bt")
            toast = "正在导入种子文件"

        case .browser(let start):
            NotificationCenter.default.post(name: .openBrowser, object: start)
            NotificationCenter.default.post(name: .switchTab, object: "home")

        case .paste:
            let text = (UIPasteboard.general.string ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                toast = "剪贴板里没有内容"
                return
            }
            dispatch(DeepLink.route(fromText: text))

        case .tab(let name):
            NotificationCenter.default.post(name: .switchTab, object: name)
        }
    }

    /// 「退出并清除本地登录数据」
    func clearAllSessions() {
        auth.logoutAll()
        Task {
            await FileDeckDownloadServices.clearAccounts()
            toast = "已清除保存的登录凭据"
        }
    }

    /// 「删除全部下载和元数据」
    func clearAllDownloads() {
        downloads.cancelAll()
        do {
            try library.deleteAll()
            history.clear()
            do { try assets.clear() }
            catch { AppLog.error(AppLog.app, "无法清除本地素材备注：\(error.localizedDescription)") }
            filesLibrary.refresh()
            toast = "已删除全部下载与元数据"
        } catch {
            toast = "删除失败：\(error.localizedDescription)"
        }
    }

    var activeJobCount: Int {
        downloads.jobs.filter { !$0.state.isTerminal }.count
    }
}
