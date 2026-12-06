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

    private init() {}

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
        if let activity, activity.activityState == .dismissed || activity.activityState == .ended {
            self.activity = nil
            lastState = nil
            suppressed = !snapshot.active.isEmpty
        }
        guard let primary = snapshot.active.first(where: \.running) ?? snapshot.active.first else {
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
        previousIDs = Set(snapshot.active.map(\.id))
        guard !suppressed else { return }

        let state = State(title: String(primary.title.prefix(140)), activeCount: snapshot.active.count,
                          progressPercent: Self.percent(primary.progress),
                          phase: primary.running ? .downloading : .waiting,
                          receivedBytes: primary.received)
        let now = Date()
        guard state != lastState else { return }
        let statusChanged = state.title != lastState?.title || state.phase != lastState?.phase ||
            state.activeCount != lastState?.activeCount
        let content = ActivityContent(state: state, staleDate: now.addingTimeInterval(60), relevanceScore: 0)
        if let activity {
            guard statusChanged || now.timeIntervalSince(lastUpdate) >= 2.5 else { return }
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
