import ActivityKit
import CloudnWorkspace
import UIKit

/// ActivityKit presentation for file transfers. The system owns the BT execution activity.
@MainActor
final class DownloadIsland {
    static let shared = DownloadIsland()
    static let visibilityKey = "downloads.showCompactIsland"

    static var isAvailable: Bool {
        guard let plugins = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(atPath: plugins.appendingPathComponent("FileDeckDownloadWidget.appex").path)
    }

    private typealias State = DownloadActivityAttributes.ContentState
    private var activity: Activity<DownloadActivityAttributes>?
    private var previousIDs = Set<UUID>()
    private var lastState: State?
    private var lastUpdate = Date.distantPast
    private var suppressed = false
    private var canStart = false

    /// 平台视频下载（IG / 抖音 / B 站…）的状态来源。
    /// 这条链路不经过网盘下载中心，所以单独接一路，否则视频下载时灵动岛永远是空的。
    struct VideoStatus {
        let title: String
        let progress: Double?
        let receivedBytes: Int64
        let running: Bool
    }

    var videoProvider: (() -> VideoStatus?)?

    private init() {}

    /// 视频下载进度/状态变了，重算一次灵动岛
    func videoDidChange() {
        refresh()
    }

    func connect() {
        guard Self.isAvailable else { return }
        FileDeckDownloadServices.onFileActivityUpdate = { self.refresh() }
        let existing = Activity<DownloadActivityAttributes>.activities
        activity = existing.first { $0.activityState == .active || $0.activityState == .stale }
        for extra in existing where extra.id != activity?.id {
            Task { await extra.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func setForeground(_ foreground: Bool) {
        canStart = foreground
        if foreground { refresh() }
    }

    func visibilityChanged() {
        suppressed = false
        refresh()
    }

    private func refresh() {
        guard Self.isAvailable else { return }
        let enabled = UserDefaults.standard.object(forKey: Self.visibilityKey) as? Bool ?? true
        guard enabled, ActivityAuthorizationInfo().areActivitiesEnabled else {
            previousIDs.removeAll()
            end()
            return
        }

        let snapshot = FileDeckDownloadServices.fileActivitySnapshot(checking: previousIDs)
        let video = videoProvider?()
        if let activity, activity.activityState == .dismissed || activity.activityState == .ended {
            self.activity = nil
            lastState = nil
            suppressed = !snapshot.active.isEmpty || video != nil
        }
        // 网盘 / BT 优先；没有的话看平台视频下载这条链路
        let primary: State?
        if let active = snapshot.active.first(where: \.running) ?? snapshot.active.first {
            previousIDs = Set(snapshot.active.map(\.id))
            primary = State(title: String(active.title.prefix(140)), activeCount: snapshot.active.count,
                            progressPercent: Self.percent(active.progress),
                            phase: active.running ? .downloading : .waiting,
                            receivedBytes: active.received)
        } else if let video {
            primary = State(title: String(video.title.prefix(140)), activeCount: 1,
                            progressPercent: Self.percent(video.progress),
                            phase: video.running ? .downloading : .waiting,
                            receivedBytes: video.receivedBytes)
        } else {
            let completion: State? = if snapshot.allPreviousCompleted, let lastState {
                State(title: lastState.title, activeCount: 0, progressPercent: 100, phase: .completed)
            } else {
                nil
            }
            previousIDs.removeAll()
            suppressed = false
            end(completion: completion)
            return
        }
        guard let primary else { return }
        guard !suppressed else { return }

        let state = primary
        let now = Date()
        guard state != lastState else { return }
        let statusChanged = state.title != lastState?.title || state.phase != lastState?.phase ||
            state.activeCount != lastState?.activeCount
        let content = ActivityContent(state: state, staleDate: now.addingTimeInterval(60), relevanceScore: 0)
        if let activity {
            // 下载中每 0.5 秒推一次：灵动岛只显示百分比数字，间隔太长就会变成「一卡一卡跳」。
            // 非下载态（等待 / 收尾）进度不动，没必要高频，保持 2.5 秒省电。
            let interval: TimeInterval = state.phase == .downloading ? 0.5 : 2.5
            guard statusChanged || now.timeIntervalSince(lastUpdate) >= interval else { return }
            Task { await activity.update(content) }
        } else {
            guard canStart, now.timeIntervalSince(lastUpdate) >= 2.5 else { return }
            lastUpdate = now
            do {
                activity = try Activity.request(attributes: .init(startedAt: now), content: content)
            } catch {
                AppLog.error(AppLog.download, "无法显示下载灵动岛：\(error.localizedDescription)")
                return
            }
        }
        lastState = state
        lastUpdate = now
    }

    private func end(completion: State? = nil) {
        guard let current = activity else { return }
        activity = nil
        lastState = nil
        lastUpdate = .distantPast
        Task {
            if let completion {
                let content = ActivityContent(state: completion, staleDate: nil)
                await current.end(content, dismissalPolicy: .after(Date().addingTimeInterval(4)))
            } else {
                await current.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    static func percent(_ fraction: Double?) -> Int? {
        guard let fraction, fraction.isFinite else { return nil }
        return Int(min(0.99, max(0, fraction)) * 100)
    }
}
