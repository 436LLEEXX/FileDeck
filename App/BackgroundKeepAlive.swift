import BackgroundTasks
import UIKit

/// BT sockets run inside the app. Request execution while the user is in the foreground.
@MainActor
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()

    struct Work {
        let count: Int
        let received: Int64
        let total: Int64
    }

    private var identifier: String { (Bundle.main.bundleIdentifier ?? "") + ".bt.transfer" }
    private var currentWork: (() -> Work?)?
    private var current: BGTask?
    private var registered = false
    private var submitted = false
    private var grace: UIBackgroundTaskIdentifier = .invalid

    func register() {
        guard #available(iOS 26.0, *) else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask,
                      let work = self.currentWork?() else {
                    self.submitted = false
                    task.setTaskCompleted(success: false)
                    return
                }
                self.current = task
                task.expirationHandler = { [weak self, weak task] in
                    DispatchQueue.main.async {
                        guard let self, let task, self.current === task else { return }
                        self.current = nil
                        task.setTaskCompleted(success: false)
                        // Allow a new request when the user next brings the app forward.
                    }
                }
                self.update(task, work)
            }
        }
    }

    func configure(_ currentWork: @escaping () -> Work?) { self.currentWork = currentWork }

    func foreground() {
        endGrace()
        if current == nil && submitted {
            if #available(iOS 26.0, *) { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
            submitted = false
        }
        refresh()
    }

    func background() {
        guard currentWork?() != nil, current == nil, grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "FileDeck BT") {
            MainActor.assumeIsolated { self.endGrace() }
        }
    }

    private func endGrace() {
        if grace != .invalid {
            UIApplication.shared.endBackgroundTask(grace)
            grace = .invalid
        }
    }

    func refresh() {
        guard let work = currentWork?() else {
            if #available(iOS 26.0, *), submitted {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            }
            current?.setTaskCompleted(success: true)
            current = nil
            submitted = false
            endGrace()
            return
        }
        guard #available(iOS 26.0, *), registered else { return }
        if let task = current as? BGContinuedProcessingTask {
            update(task, work)
        } else if !submitted && UIApplication.shared.applicationState == .active {
            let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "磁力下载", subtitle: "正在连接")
            request.strategy = .queue
            submitted = true
            do { try BGTaskScheduler.shared.submit(request) }
            catch { AppLog.error(AppLog.download, "系统暂未接受磁力后台任务：\(error.localizedDescription)") }
        }
    }

    @available(iOS 26.0, *)
    private func update(_ task: BGContinuedProcessingTask, _ work: Work) {
        endGrace()
        let total = max(1, work.total)
        let received = min(total, work.received)
        if task.progress.totalUnitCount != total { task.progress.totalUnitCount = total }
        if task.progress.completedUnitCount != received { task.progress.completedUnitCount = received }
        let subtitle = work.total == 0 ? "获取种子信息" : "\(work.count) 个任务"
        if task.subtitle != subtitle { task.updateTitle("磁力下载", subtitle: subtitle) }
    }
}
