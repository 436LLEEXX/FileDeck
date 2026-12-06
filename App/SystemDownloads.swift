import CloudnWorkspace
import Foundation
import UIKit

@MainActor
enum DownloadAlerts {
    static let key = "downloads.completionNotifications"

    static func post(name: String) {
        guard UserDefaults.standard.bool(forKey: key) else { return }
        FileDeckDownloadServices.postCompletionNotification(name)
    }
}

/// The system owns the network task. This journal owns its queue state and final file placement.
@MainActor
final class SystemDownloads: NSObject, @preconcurrency URLSessionDownloadDelegate {
    static let identifier = "com.bilisave.pro.direct.background.v1"

    struct Job: Codable {
        enum Phase: String, Codable { case queued, running, paused, failed, ready }
        let id: UUID
        let url: URL
        let name: String
        var phase: Phase = .queued
        var run: UUID?
        var resumeData: Data?
        var attemptedResume: Bool?
        var failure: String?
        var destination: String?
    }

    var onChange: ((Job) -> Void)?
    var onProgress: ((UUID, Int64, Int64) -> Void)?
    var onSaved: ((Job, URL) -> Void)?
    var onConnected: (() -> Void)?
    private(set) var connected = false

    private let folder: URL
    private let journal: URL
    private let paths: LibraryPaths
    private let fm = FileManager.default
    private var jobs: [Job]
    private var running: [UUID: URLSessionDownloadTask] = [:]
    private var pausing: Set<UUID> = []
    private var lastProgress: [UUID: Date] = [:]
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        return URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }()

    init(documents: URL) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let folder = support.appendingPathComponent("SystemDownloads", isDirectory: true)
        let journal = folder.appendingPathComponent("jobs.json")
        self.folder = folder
        self.journal = journal
        paths = LibraryPaths(documents: documents)
        jobs = (try? Data(contentsOf: journal)).flatMap { try? JSONDecoder().decode([Job].self, from: $0) } ?? []
        super.init()
    }

    func connect() {
        jobs.forEach { onChange?($0) }
        session.getAllTasks { [weak self] tasks in
            let downloads = tasks.compactMap { $0 as? URLSessionDownloadTask }
            Task { @MainActor in self?.reconcile(downloads) }
        }
    }

    private func reconcile(_ downloads: [URLSessionDownloadTask]) {
        for task in downloads {
            if let job = job(for: task), job.phase == .running, running[job.id] == nil {
                running[job.id] = task
                if task.state == .suspended { task.resume() }
            } else {
                task.cancel()
            }
        }
        for job in jobs {
            if job.phase == .ready || (job.phase == .running && fm.fileExists(atPath: staged(job.id).path)) {
                finalize(job.id)
            } else if job.phase == .running && running[job.id] == nil {
                fail(job.id, "下载已中断，点重试可重新加入。")
            }
        }
        connected = true
        onConnected?()
    }

    func enqueue(id: UUID, url: URL, name: String) throws {
        let job = Job(id: id, url: url, name: name)
        jobs.append(job)
        do { try persist() } catch {
            jobs.removeAll { $0.id == id }
            throw error
        }
    }

    func canStart(_ id: UUID) -> Bool { connected && !pausing.contains(id) }

    func start(_ id: UUID) {
        guard canStart(id), let index = jobs.firstIndex(where: { $0.id == id && $0.phase == .queued }) else { return }
        if fm.fileExists(atPath: staged(id).path) {
            finalize(id)
            return
        }
        let run = UUID()
        let task: URLSessionDownloadTask
        if let resumeData = jobs[index].resumeData {
            task = session.downloadTask(withResumeData: resumeData)
            jobs[index].attemptedResume = true
        } else {
            var request = URLRequest(url: jobs[index].url)
            request.httpShouldHandleCookies = false
            task = session.downloadTask(with: request)
            jobs[index].attemptedResume = false
        }
        task.taskDescription = id.uuidString + ":" + run.uuidString
        jobs[index].run = run
        jobs[index].phase = .running
        jobs[index].resumeData = nil
        do {
            try persist()
            running[id] = task
            task.resume()
            onChange?(jobs[index])
        } catch {
            task.cancel()
            fail(id, "无法保存下载任务。请检查可用空间后重试。")
        }
    }

    func pause(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.phase == .running }),
              let task = running.removeValue(forKey: id) else { return }
        pausing.insert(id)
        jobs[index].phase = .paused
        jobs[index].run = nil
        saveAndNotify(id)
        task.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor in
                guard let self else { return }
                self.pausing.remove(id)
                guard let index = self.jobs.firstIndex(where: { $0.id == id }) else { return }
                if self.jobs[index].phase == .paused || self.jobs[index].phase == .queued {
                    self.jobs[index].resumeData = Self.validResumeData(data)
                    self.saveAndNotify(id)
                }
            }
        })
    }

    func requeue(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id && [.paused, .failed].contains($0.phase) }) else { return }
        jobs[index].phase = .queued
        jobs[index].failure = nil
        saveAndNotify(id)
    }

    func cancel(_ id: UUID) {
        let task = running.removeValue(forKey: id)
        fail(id, "已取消")
        try? fm.removeItem(at: staged(id))
        task?.cancel()
    }

    func remove(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.phase == .failed }) else { return }
        jobs.remove(at: index)
        try? persist()
        try? fm.removeItem(at: staged(id))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let job = job(for: downloadTask), job.phase == .running else { return }
        let now = Date()
        if let last = lastProgress[job.id], now.timeIntervalSince(last) < 0.12,
           totalBytesWritten != totalBytesExpectedToWrite { return }
        lastProgress[job.id] = now
        onProgress?(job.id, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let job = job(for: downloadTask), job.phase == .running else { return }
        guard let response = downloadTask.response as? HTTPURLResponse, [200, 206].contains(response.statusCode) else {
            let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            fail(job.id, "下载失败（HTTP \(code)）。请打开原链接确认仍然有效。")
            return
        }
        if response.statusCode == 206 {
            let total = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
            let size = (try? location.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            guard let total, let size, total == Int64(size) else {
                fail(job.id, "续传结果不完整，点重试可重新下载。")
                return
            }
        }
        do {
            try fm.moveItem(at: location, to: staged(job.id))
            finalize(job.id)
        } catch {
            fail(job.id, "保存文件失败。请检查可用空间后重试。")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let job = job(for: task), job.phase == .running else { return }
        if job.attemptedResume == true, lastProgress[job.id] == nil {
            fail(job.id, "断点已失效，重试将从头下载。")
            return
        }
        let resume = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let message = error?.localizedDescription ?? "下载中断，服务器没有返回完整文件。"
        fail(job.id, message, resumeData: resume)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { TransferAppDelegate.finishBackgroundEvents() }
    }

    private func finalize(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        let stage = staged(id)
        do {
            let output: URL
            if fm.fileExists(atPath: stage.path) {
                let name = jobs[index].name
                let kind = LocalFileItem.kind(for: URL(fileURLWithPath: name))
                let parent = [LibraryStore.directoryName, LibraryStore.directDownloads, kind.label].joined(separator: "/")
                guard let directory = paths.url(parent) else { throw URLError(.cannotCreateFile) }
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = MediaToolkit.uniqueURL(name, in: directory)
                guard let path = paths.relative(file) else { throw URLError(.cannotCreateFile) }
                jobs[index].destination = path
                jobs[index].phase = .ready
                try persist()
                try fm.moveItem(at: stage, to: file)
                output = file
            } else {
                guard let path = jobs[index].destination, let file = paths.url(path),
                      fm.fileExists(atPath: file.path) else { throw URLError(.fileDoesNotExist) }
                output = file
            }
            let job = jobs.remove(at: index)
            running[id] = nil
            lastProgress[id] = nil
            onSaved?(job, output)
            try? persist()
        } catch {
            fail(id, "文件已传输但未能入库，请检查存储后重试。")
        }
    }

    private func fail(_ id: UUID, _ message: String, resumeData: Data? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        running[id] = nil
        lastProgress[id] = nil
        jobs[index].phase = .failed
        jobs[index].failure = message
        jobs[index].run = nil
        jobs[index].resumeData = Self.validResumeData(resumeData)
        saveAndNotify(id)
    }

    private func job(for task: URLSessionTask) -> Job? {
        let parts = (task.taskDescription ?? "").split(separator: ":")
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
              let run = UUID(uuidString: String(parts[1])) else { return nil }
        return jobs.first { $0.id == id && $0.run == run }
    }

    private func staged(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".stage") }

    private static func validResumeData(_ data: Data?) -> Data? {
        guard let data, !data.isEmpty, data.count <= 2 * 1024 * 1024 else { return nil }
        return data
    }

    private func persist() throws {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(jobs).write(to: journal, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func saveAndNotify(_ id: UUID) {
        try? persist()
        if let job = jobs.first(where: { $0.id == id }) { onChange?(job) }
    }
}

@MainActor
final class TransferAppDelegate: NSObject, UIApplicationDelegate {
    private static var systemCompletion: (() -> Void)?
    private static var videoCompletion: (() -> Void)?

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == SystemDownloads.identifier {
            Self.systemCompletion = completionHandler
        } else if identifier == DownloadManager.backgroundIdentifier {
            // 平台视频下载的后台会话：等 DownloadManager 的代理把这批事件处理完再回调系统
            Self.videoCompletion = completionHandler
        } else if !FileDeckDownloadServices.routeBackgroundSession(identifier, completion: completionHandler) {
            completionHandler()
        }
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        BackgroundKeepAlive.shared.register()
        FileDeckDownloadServices.configureSystemCallbacks()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let shortcut = options.shortcutItem {
            DispatchQueue.main.async { WorkspaceShortcutDelegate.open(shortcut) }
        }
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = WorkspaceShortcutDelegate.self
        return configuration
    }

    static func finishBackgroundEvents() {
        let completion = systemCompletion
        systemCompletion = nil
        completion?()
    }

    /// 视频下载后台会话的事件处理完了，把系统回调还给它
    static func finishVideoBackgroundEvents() {
        let completion = videoCompletion
        videoCompletion = nil
        completion?()
    }
}


extension Notification.Name {
    static let openDownloadWorkspaceFromShortcut = Notification.Name("FileDeck.openDownloadWorkspaceFromShortcut")
}

final class WorkspaceShortcutDelegate: NSObject, UIWindowSceneDelegate {
    static func open(_ item: UIApplicationShortcutItem) {
        if FileDeckDownloadServices.performShortcut(item) {
            NotificationCenter.default.post(name: .openDownloadWorkspaceFromShortcut, object: nil)
        }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        let opened = FileDeckDownloadServices.performShortcut(shortcutItem)
        if opened { NotificationCenter.default.post(name: .openDownloadWorkspaceFromShortcut, object: nil) }
        completionHandler(opened)
    }
}
