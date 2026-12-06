import CloudnKit
import SwiftUI
import UIKit
import UserNotifications

@MainActor
public struct FileDeckDownloadWorkspace: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model = AppModel.shared
    private let accent: UIColor
    private let openAccounts: () -> Void

    public init(accent: UIColor, openAccounts: @escaping () -> Void) {
        self.accent = accent
        self.openAccounts = openAccounts
    }

    public var body: some View {
        ResolveView(embedded: true) { dismiss() }
            .acceptsLinkDrop()
            .background(WindowSceneReader { ToastWindowPresenter.shared.install(in: $0, model: model) })
            .environment(model)
            .environment(\.accentTint, accent)
            .tint(Color(uiColor: accent))
            .sheet(item: $model.pendingOfflineInput) { request in
                let supported = model.offlineDrives.filter { model.resolvers.offline(for: $0)?.acceptsOffline(request.text) == true }
                if supported.isEmpty {
                    OfflineSignInView(ed2k: request.text.lowercased().hasPrefix("ed2k:")) {
                        model.pendingOfflineInput = nil
                        dismiss()
                        openAccounts()
                    }
                } else {
                    AddOfflineTaskView(links: request.text, preferredPlatform: supported.first)
                }
            }
    }
}

@MainActor
public struct FileDeckAccountSettings: View {
    @State private var model = AppModel.shared
    private let accent: UIColor

    public init(accent: UIColor) { self.accent = accent }

    public var body: some View {
        AccountsView(embedded: true)
            .background(WindowSceneReader { ToastWindowPresenter.shared.install(in: $0, model: model) })
            .environment(model)
            .environment(\.accentTint, accent)
            .tint(Color(uiColor: accent))
            .sheet(item: $model.availableUpdate) { release in
                UpdateSheet(release: release).presentationDetents([.medium, .large])
            }
    }
}

public extension View {
    /// The host navigation stack also prepares views during push/pop transitions.
    @MainActor
    func fileDeckAccountNavigationEnvironment() -> some View {
        environment(AppModel.shared)
    }
}

struct PendingOfflineInput: Identifiable {
    let id = UUID()
    let text: String
}

private struct OfflineSignInView: View {
    let ed2k: Bool
    let signIn: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "externaldrive").font(.title2).foregroundStyle(Color.clayInk)
                Text("登录网盘后添加离线任务")
                    .font(.headline)
                Text(ed2k ? "eD2k 链接可交给 PikPak。登录后可以选择保存目录并查看任务进度。"
                     : "登录支持离线下载的网盘后，可以选择保存目录并查看任务进度。")
                    .multilineTextAlignment(.center).foregroundStyle(Color.ink2)
                Button("前往账号设置", action: signIn).buttonStyle(PillButtonStyle(kind: .primary))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
            .background(Color.paper)
            .navigationTitle("离线下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}

@MainActor
public enum FileDeckDownloadServices {
    public struct Completion {
        public let id: UUID
        public let title: String
        public let output: URL
    }

    public struct Transfer {
        public struct Group {
            public let id: UUID
            public let title: String
            public let completed: Int
            public let total: Int
        }

        public enum State: Equatable { case waiting, downloading, paused, preparing, failed }
        public let id: UUID
        public let title: String
        public let source: String
        public let state: State
        public let progress: Double?
        public let received: Int64
        public let total: Int64
        public let error: String?
        public let canRefresh: Bool
        public let backgrounded: Bool
        public let isSingleFile: Bool
        public let group: Group?
    }

    public struct FileActivityTransfer {
        public let id: UUID
        public let title: String
        public let progress: Double?
        public let running: Bool
        public let received: Int64
    }

    public static var onFileActivityUpdate: (() -> Void)?

    public static func fileActivitySnapshot(checking ids: Set<UUID>) -> (
        active: [FileActivityTransfer], allPreviousCompleted: Bool
    ) {
        let items = AppModel.shared.downloads.items
        let active = items.compactMap { item -> FileActivityTransfer? in
            guard item.request.kind == .file, item.status.isActive else { return nil }
            return FileActivityTransfer(id: item.id, title: item.displayName, progress: item.fraction,
                                        running: item.status != .queued, received: item.receivedBytes)
        }
        let allPreviousCompleted = !ids.isEmpty &&
            items.count(where: { ids.contains($0.id) && $0.status == .completed }) == ids.count
        return (active, allPreviousCompleted)
    }

    public static var activeCount: Int { AppModel.shared.downloads.activeCount }

    public static var transfers: [Transfer] {
        let store = AppModel.shared.downloads
        let groups = store.itemsByGroup.compactMapValues { members -> Transfer.Group? in
            guard members.count > 1, let group = members.first?.request.group else { return nil }
            return Transfer.Group(id: group.id, title: group.title,
                                  completed: members.count { $0.status == .completed }, total: members.count)
        }
        return store.items.compactMap { item in
            let state: Transfer.State
            switch item.status {
            case .queued: state = .waiting
            case .running: state = .downloading
            case .paused: state = .paused
            case .merging: state = .preparing
            case .failed: state = .failed
            case .completed: return nil
            }
            return Transfer(id: item.id, title: item.displayName, source: item.request.source,
                            state: state, progress: item.fraction, received: item.receivedBytes,
                            total: item.totalBytes, error: item.errorMessage, canRefresh: item.request.canRefresh,
                            backgrounded: item.backgrounded, isSingleFile: item.request.kind == .file,
                            group: item.request.group.flatMap { groups[$0.id] })
        }
    }

    public static func setCompletionNotifications(_ enabled: Bool) {
        AppModel.shared.settings.notifyOnFinish = enabled
    }

    public static func postCompletionNotification(_ name: String) {
        Notifier.downloadFinished(name)
    }

    public static func pauseAll() { AppModel.shared.downloads.pauseAll() }

    public static func resumeAll() { AppModel.shared.downloads.resumeAll() }

    public static func pause(_ id: UUID) {
        let store = AppModel.shared.downloads
        if let item = store.items.first(where: { $0.id == id }) { store.pause(item) }
    }

    public static func resume(_ id: UUID) {
        let store = AppModel.shared.downloads
        if let item = store.items.first(where: { $0.id == id }) { store.resume(item) }
    }

    public static func remove(_ id: UUID) {
        let store = AppModel.shared.downloads
        if let item = store.items.first(where: { $0.id == id && $0.status != .completed }) {
            store.remove(item, deleteFile: false)
        }
    }

    public static func refreshLink(_ id: UUID) async throws {
        let store = AppModel.shared.downloads
        if let item = store.items.first(where: { $0.id == id }) { try await store.refreshLink(item) }
    }

    public static var targetsTasks: Bool { AppModel.shared.selectedTab == .downloads }

    public static var onPlatformSignOut: ((String) -> Void)?

    public static func platformSession(accountID: String, host: String) async -> String? {
        guard let kind = AccountKind(rawValue: accountID), !kind.isDrive,
              case .cookies(let domains) = kind.capture else { return nil }
        // 元宝只有元宝自己的接口需要会话，登录页的上级域名不能用于原生解析。
        let domainsForRequest = kind == .yuanbao ? ["yuanbao.tencent.com"] : domains
        let host = host.lowercased()
        guard domainsForRequest.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        return await AppModel.shared.accounts.vault.cookie(for: kind)
    }

    public static func clearAccounts() async {
        let accounts = AppModel.shared.accounts
        for kind in AccountKind.allCases where accounts.isLoggedIn(kind) || accounts.count(for: kind) > 0 {
            await accounts.logout(kind)
        }
    }

    public static var onCompletion: ((Completion) -> Void)?
    public static var onTransferFinished: ((String) -> Void)?
    public static var onRemoval: ((String?, Int) -> Void)?
    public static var onOpenDownloadNotification: (() -> Void)?
    public static var onDownloadedFile: ((URL) async -> Void)?

    public static func websiteDownloads() -> [URL: String] {
        let downloads = AppModel.shared.downloads
        return Dictionary(downloads.items.compactMap { item -> (URL, String)? in
            guard item.status == .completed, case .video = item.request.refresh,
                  let file = downloads.engine.fileURL(for: item) else { return nil }
            return (file.standardizedFileURL, item.request.source)
        }, uniquingKeysWith: { _, latest in latest })
    }

    public static var websiteSourceNames: Set<String> {
        Set(VideoPlatform.allCases.map(\.displayName))
    }
    private static var shortcutPresentation = false

    public static func consumeShortcutPresentation() -> Bool {
        defer { shortcutPresentation = false }
        return shortcutPresentation
    }

    public static func present(input: String? = nil, accounts: Bool = false, offline: Bool = false, downloads: Bool = false) {
        AppModel.shared.pendingInput = offline ? nil : input
        AppModel.shared.pendingOfflineInput = offline ? input.map { PendingOfflineInput(text: $0) } : nil
        AppModel.shared.selectedTab = accounts ? .me : (downloads ? .downloads : .resolve)
    }

    public static func specializedInputTitle(_ text: String) -> String? {
        switch DetectedInput.detect(text) {
        case .share(let share): share.platform.displayName
        case .video(let video): video.platform.displayName
        case .github: "GitHub"
        case .magnet: "磁力下载"
        default: nil
        }
    }

    public static func enqueueDirect(url: URL, name: String, referer: String?, connections: Int, size: Int64?) {
        var headers: [String: String] = [:]
        if let referer { headers["Referer"] = referer }
        var request = DownloadRequest(url: url.absoluteString, headers: headers, fileName: name,
                                      expectedSize: size ?? -1, source: "直链下载")
        request.connectionLimit = min(8, max(1, connections))
        let engine = AppModel.shared.downloads.engine
        Task { await engine.enqueueDirectIfNeeded(request) }
    }

    public struct PreparedMedia {
        fileprivate let result: VideoParseResult
        public var title: String { result.title }
        public var cover: URL? { URL(string: result.cover) }
        public var fileCount: Int { result.defaultDownloads.count }
        public var collection: Bool { !result.entries.isEmpty }
    }

    public static func prepareXiaohongshu(_ source: String) async throws -> PreparedMedia {
        guard let link = VideoLinkParser.parse(source), link.platform == .xiaohongshu else {
            throw CloudnError("无法识别小红书链接")
        }
        let result = try await AppModel.shared.videoService.parse(link)
        try Task.checkCancellation()
        return PreparedMedia(result: result)
    }

    public static func enqueuePrepared(_ media: PreparedMedia) -> Int {
        BatchJob.enqueueDefaultDownloads(media.result, app: AppModel.shared,
            folder: FileNames.base(media.title, fallback: "小红书"))
    }

    public static func enqueueXiaohongshu(_ source: String) async throws -> Bool {
        enqueuePrepared(try await prepareXiaohongshu(source)) > 0
    }

    private static let notificationDelegate = AppDelegate()

    public static func configureSystemCallbacks() {
        UNUserNotificationCenter.current().delegate = notificationDelegate
        QuickActions.refresh(AppModel.shared)
    }

    public static func routeURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "filedeck-download" else { return false }
        let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "text" || $0.name == "url" }?.value
        if let text, text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("ed2k://") {
            present(input: text, offline: true)
        } else {
            AppModel.shared.handle(url: url)
        }
        return true
    }

    public static func performShortcut(_ item: UIApplicationShortcutItem) -> Bool {
        guard QuickActions.perform(item, model: AppModel.shared) else { return false }
        shortcutPresentation = true
        return true
    }

    public static func scenePhaseChanged(_ phase: ScenePhase) {
        AppModel.shared.scenePhaseChanged(phase)
    }

    public static func routeBackgroundSession(_ identifier: String, completion: @escaping () -> Void) -> Bool {
        guard identifier == BackgroundTransfers.identifier else { return false }
        AppModel.shared.background.setSystemCompletion(completion)
        return true
    }

    static func complete(_ item: DownloadItem, file: URL) {
        onCompletion?(.init(id: item.id, title: item.displayName, output: file))
    }
}
