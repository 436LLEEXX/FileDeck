import CloudnWorkspace
import SwiftUI

@main
struct BiliSaveProApp: App {

    @UIApplicationDelegateAdaptor(TransferAppDelegate.self) private var transferDelegate
    @StateObject private var app: AppEnvironment
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(DownloadIsland.visibilityKey) private var showDownloadIsland = true

    init() {
        let environment = AppEnvironment()
        _app = StateObject(wrappedValue: environment)
        DownloadIsland.shared.connect()
    }
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .environmentObject(app.settings)
                .environmentObject(app.auth)
                .environmentObject(app.clipboard)
                .environmentObject(app.downloads)
                .environmentObject(app.bt)
                .environmentObject(app.library)
                .environmentObject(app.filesLibrary)
                .environmentObject(app.directDownloader)
                .environmentObject(app.history)
                .environmentObject(app.work)
                .environmentObject(app.assets)
                .tint(Theme.accent)
                .task {
                    // 延迟一点，避免和首帧渲染抢资源；失败不影响主流程
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    app.runPythonSelfCheck()
                }
                .onChange(of: showDownloadIsland) { _, _ in DownloadIsland.shared.visibilityChanged() }
                .onChange(of: scenePhase, initial: true) { _, newPhase in
                    DownloadIsland.shared.setForeground(newPhase == .active)
                    // 只在前台活动时探测剪贴板（iOS 无法后台监听）
                    FileDeckDownloadServices.scenePhaseChanged(newPhase)
                    if newPhase == .active {
                        BackgroundKeepAlive.shared.foreground()
                        app.handleForeground()
                    } else if newPhase == .background {
                        BackgroundKeepAlive.shared.background()
                    }
                }
                .onOpenURL { url in
                    // bilisave://save?url=... —— 其它 App / 快捷指令可以直接唤起
                    if url.isFileURL {
                        app.handleIncomingURL(url)
                    } else if case .importDraft(let draft) = DeepLink.route(from: url) {
                        app.dispatch(.importDraft(draft))
                    } else if FileDeckDownloadServices.routeURL(url) {
                        app.openIncomingDownload()
                    } else {
                        app.handleIncomingURL(url)
                    }
                }
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var direct: DirectDownloader
    @EnvironmentObject private var bt: BTDownloadManager
    @EnvironmentObject private var work: WorkStore
    // 调试用：BS_TAB=bt 时启动直接停在磁力页，方便截图/验证
    @State private var selection: AppTab = {
        // 调试钩子：launch 时带 BS_TAB=bt|tools|queue|library|settings 可直接落到对应页
        switch ProcessInfo.processInfo.environment["BS_TAB"] {
        case "bt": return .bt
        case "tools": return .tools
        case "queue": return .queue
        case "library": return .library
        case "settings": return .settings
        case "drives": return .drives
        default: return .home
        }
    }()
    /// 风格切换后强制重建，让所有页面重新读 Theme
    @State private var appearanceToken = UUID()
    /// 访问过的 tab：首次切入才创建，之后保留（导航栈与滚动位置不丢）
    @State private var visited: Set<AppTab> = []

    private var activeCount: Int {
        downloads.jobs.filter { !$0.state.isTerminal }.count + direct.tasks.filter(\.isActive).count +
            bt.torrents.filter { !$0.stats.finished && $0.stats.state != "error" }.count +
            bt.jobs.filter { $0.status != "failed" }.count + work.local.filter(\.active).count +
            FileDeckDownloadServices.activeCount
    }

    private var dockDownloadState: DownloadActivityAttributes.ContentState? {
        let remote = FileDeckDownloadServices.fileActivitySnapshot(checking: []).active.first(where: \.running)
        if let remote {
            return .init(title: remote.title, activeCount: activeCount,
                         progressPercent: DownloadIsland.percent(remote.progress), phase: .downloading,
                         receivedBytes: remote.received)
        }
        if let magnet = bt.torrents.first(where: {
            !$0.stats.finished && $0.stats.state == "live" && bt.pendingSelectionTorrent?.id != $0.id
        }) {
            return .init(title: magnet.name, activeCount: activeCount,
                         progressPercent: DownloadIsland.percent(magnet.stats.progress),
                         phase: (magnet.stats.peerCount ?? 0) > 0 ? .downloading : .waiting,
                         receivedBytes: Int64(clamping: magnet.stats.progressBytes))
        }
        if bt.jobs.contains(where: { $0.status == "pending" }) {
            return .init(title: "获取种子信息", activeCount: activeCount, progressPercent: nil, phase: .waiting)
        }
        return nil
    }

    /// 兼容旧的 `Tab.xxx` 写法
    typealias Tab = AppTab

    var body: some View {
        ZStack {
            Theme.pageBackground.ignoresSafeArea()

            ForEach(AppTab.allCases, id: \.self) { tab in
                if visited.contains(tab) {
                    page(tab)
                        .environment(\.isActiveTab, selection == tab)
                        .opacity(selection == tab ? 1 : 0)
                        .allowsHitTesting(selection == tab)
                        .accessibilityHidden(selection != tab)
                        .zIndex(selection == tab ? 1 : 0)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if Theme.isCharcoal {
                CharcoalDock(selection: $selection, queueBadge: activeCount, downloadState: dockDownloadState)
            } else {
                TerminalTabBar(selection: $selection, queueBadge: activeCount)
            }
        }
        .sheet(isPresented: $app.showsDownloadWorkspace) {
            FileDeckDownloadWorkspace(accent: UIColor(Theme.accent), openAccounts: app.openRemoteAccounts)
                .presentationBackground(Theme.pageBackground)
        }
        .onAppear {
            visited.insert(selection)
            app.consumeSharedImport()
            if FileDeckDownloadServices.consumeShortcutPresentation() { app.openIncomingDownload() }
            openPendingLongScreenshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: LongScreenshotLaunchRequest.notification)) { _ in
            openPendingLongScreenshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            openPendingLongScreenshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sharedImportReady)) { _ in
            app.consumeSharedImport()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openDownloadWorkspaceFromShortcut)) { _ in
            if FileDeckDownloadServices.consumeShortcutPresentation() { app.openIncomingDownload() }
        }
        .onChange(of: selection) { _, new in visited.insert(new) }
        .overlay(alignment: .top) {
            if let toast = app.toast {
                ToastBanner(text: toast) {
                    app.toast = nil
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.toast)
        .task(id: app.toast) {
            guard let message = app.toast else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled, app.toast == message { app.toast = nil }
        }
        // 切换首页风格后重建视图树（selection 保留，不会跳回首页）
        .onReceive(NotificationCenter.default.publisher(for: .appearanceChanged)) { _ in
            appearanceToken = UUID()
        }
        .id(appearanceToken)
        .preferredColorScheme((Theme.isTerminal || Theme.isCharcoal) ? .dark : nil)
        // 深链 / 分享扩展 / 快捷指令要求切页面
        .onReceive(NotificationCenter.default.publisher(for: .switchTab)) { note in
            guard let name = note.object as? String else { return }
            switch name {
            case "bt", "magnet", "torrent": selection = .bt
            case "tools", "toolbox": selection = .tools
            case "queue", "downloads": selection = .queue
            case "library", "files": selection = .library
            case "settings": selection = .settings
            case "drives": selection = .drives
            default: selection = .home
            }
            visited.insert(selection)
        }
    }
}

extension RootView {
    private func openPendingLongScreenshot() {
        guard LongScreenshotLaunchRequest.take() else { return }
        work.openTool(.longScreenshot)
    }

    @ViewBuilder
    func page(_ tab: AppTab) -> some View {
        switch tab {
        case .home: HomeView()
        case .bt: BTView()
        case .tools: ToolboxView()
        case .queue: QueueView()
        case .library: FilesBrowserView()
        case .settings: SettingsView()
        case .drives:
            NavigationStack { FileDeckAccountSettings(accent: UIColor(Theme.accent)) }
                .fileDeckAccountNavigationEnvironment()
        }
    }
}

/// 当前页面是否为可见 tab。ZStack 保活后 `onDisappear` 不再触发，
/// 需要动画/定时器的页面靠它自行停跑（省电）。
private struct ActiveTabKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var isActiveTab: Bool {
        get { self[ActiveTabKey.self] }
        set { self[ActiveTabKey.self] = newValue }
    }
}

struct ToastBanner: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Theme.success)
            Text(text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
    }
}
