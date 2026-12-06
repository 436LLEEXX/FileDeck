import CloudnWorkspace
import SwiftUI
import UIKit

/// 解析结果的展示包装（sheet item）
struct ResolvedPresentation: Identifiable {
    let id: String
    let link: DetectedLink
    let media: ResolvedMedia
}

struct HomeView: View {

    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var clipboard: ClipboardWatcher
    @EnvironmentObject private var history: ImportHistoryStore
    @EnvironmentObject private var direct: DirectDownloader
    @Environment(\.isActiveTab) private var isActiveTab

    @State private var inputText = ""
    @State private var identifiedText = ""
    @State private var identified = ImportBatch()
    @State private var selectedFiles: Set<URL> = []
    @State private var presentation: ResolvedPresentation?
    @State private var failure: SourceFailure?
    @State private var resolvingID: UUID?
    @State private var importChecked = false
    @State private var nextBrowser: BrowserTarget?
    @State private var nextWorkspaceInput: (text: String, offline: Bool)?
    @State private var nextRepository: GitHubCatalogLink?
    @State private var repository: GitHubCatalogLink?
    @State private var nextPresentation: ResolvedPresentation?
    @State private var showHistory = false
    @State private var showCapabilities = false
    /// 内置浏览器（可能带起始地址）
    @State private var browserTarget: BrowserTarget?
    /// 桌面模式下，经典导入面板收进 sheet
    @State private var showImportSheet = false
    @State private var importDetent = PresentationDetent.medium
    /// 批量解析进度（多链接一次处理）
    @State private var batch: BatchProgress?
    @State private var batchTask: Task<Void, Never>?

    struct BatchProgress {
        var rows: [BatchRow]
    }

    struct BatchRow: Identifiable {
        let link: DetectedLink
        var id: DetectedLink.ID { link.id }
        var state: State = .waiting
        var selected = false

        enum State {
            case waiting, resolving, native(ResolvedMedia), workspace(FileDeckDownloadServices.PreparedMedia)
            case collection, failed(String), queued
        }

        var preview: (title: String, detail: String, cover: URL?)? {
            switch state {
            case .native(let media):
                let detail = media.imageURLs.flatMap { $0.isEmpty ? nil : "\($0.count) 张图片" }
                    ?? media.bestAvailableQuality?.shortLabel ?? "视频"
                return (media.title, detail, media.coverURL)
            case .workspace(let media): return (media.title, "\(media.fileCount) 个文件", media.cover)
            default: return nil
            }
        }
    }

    /// 浏览器弹层目标
    struct BrowserTarget: Identifiable {
        let id = UUID()
        let url: String?
        var share: CloudDrive.Share? = nil
    }

    private var links: [DetectedLink] { identified.media }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    switch app.settings.homeStyle {
                    case .charcoal:
                        CharcoalHome(
                            onImport: { showImportSheet = true },
                            onBrowser: { openBrowser(nil) },
                            onHistory: { showHistory = true },
                            onPlatforms: { showCapabilities = true }
                        )
                    case .terminal:
                        TerminalHomeView(
                            detectedCount: links.count,
                            onOpenImport: { showImportSheet = true },
                            onOpenBrowser: { browserTarget = BrowserTarget(url: nil) },
                            onSwitchTab: { name in
                                NotificationCenter.default.post(name: .switchTab, object: name)
                            }
                        )
                    case .desktop:
                        DesktopHomeView(
                            onOpenImport: { showImportSheet = true },
                            onOpenBrowser: { browserTarget = BrowserTarget(url: nil) },
                            onSwitchTab: { name in
                                NotificationCenter.default.post(name: .switchTab, object: name)
                            }
                        )
                    case .classic:
                        clipboardBanner
                        importCard
                    }
                    if !Theme.isCharcoal {
                        if !showImportSheet { importResults }
                        if !direct.tasks.isEmpty { directQueueCard }
                        recentCard
                        complianceNote
                    }
                }
                .frame(maxWidth: 600)
                .padding(.horizontal, 18)
                .padding(.top, Theme.isCharcoal ? 4 : 8)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.pageBackground)
            .navigationTitle(Theme.appDisplayName)
            .toolbar(Theme.isCharcoal ? .hidden : .visible, for: .navigationBar)
            .sheet(isPresented: $showHistory, onDismiss: openSharedDraft) { NavigationStack { HistoryView() } }
            .sheet(isPresented: $showCapabilities, onDismiss: openSharedDraft) { NavigationStack { CapabilityMatrixView() } }
            .fullScreenCover(item: $browserTarget, onDismiss: openSharedDraft) { target in
                WebBrowserView(startURL: target.url, cloudShare: target.share)
            }
            .fullScreenCover(item: $repository, onDismiss: openSharedDraft) { target in
                RemoteFoldersView(catalog: target.catalog)
            }
            .sheet(isPresented: $showImportSheet, onDismiss: importDismissed) {
                NavigationStack {
                    ScrollView {
                        VStack(spacing: 14) {
                            clipboardBanner
                            importCard
                            importResults
                            if let failure {
                                FailureCard(failure: failure)
                                if case .needsLogin(platform: .wechatChannels) = failure {
                                    Button("前往账号设置", action: openAccountSettings)
                                        .buttonStyle(FlowButtonStyle(primary: true))
                                }
                            }
                        }
                        .padding(16)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .background(Theme.pageBackground)
                    .navigationTitle("导入链接")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { showImportSheet = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large], selection: $importDetent)
            }
            .onAppear {
                if ProcessInfo.processInfo.environment["BS_WEB"] == "1" {
                    dlog("调试：自动打开内置浏览器")
                    browserTarget = BrowserTarget(url: nil)
                }
                // 冷启动时把扩展/快捷指令存下的链接取回来
                if app.sharedDraft != nil {
                    openSharedDraft()
                } else if let pending = PendingLinkStore.take() {
                    handleSharedLink(pending)
                } else {
                    offerClipboardDraft()
                }
            }
            .onChange(of: clipboard.draft?.id) { _, _ in offerClipboardDraft() }
            .onChange(of: isActiveTab) { _, active in
                guard active else { return }
                if app.sharedDraft != nil { openSharedDraft() } else { offerClipboardDraft() }
            }
            .onChange(of: app.sharedDraft?.id) { _, _ in openSharedDraft() }
            .onChange(of: inputText) { _, text in
                guard text != identifiedText else { return }
                resetBatch()
                identified = ImportBatch()
                selectedFiles = []
                importChecked = false
                failure = nil
            }
            // 内置浏览器（可带起始地址）
            .onReceive(NotificationCenter.default.publisher(for: .openBrowser)) { note in
                let start = note.object as? String
                dlog("深链：打开内置浏览器 \(start ?? "首页")")
                openBrowser(start)
            }
            // 快捷指令 / URL Scheme / 分享进来的链接：自动填入并解析
            .onReceive(NotificationCenter.default.publisher(for: .pendingShareLink)) { note in
                guard let link = note.object as? String, !link.isEmpty else { return }
                PendingLinkStore.clear()
                handleSharedLink(link)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        HistoryView()
                    } label: {
                        CircleIconLabel(icon: "clock.arrow.circlepath", size: 32)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    // 内置浏览器：打开网盘网页，脚本拿到的直链直接给下载器
                    NavigationLink {
                        WebBrowserView()
                    } label: {
                        CircleIconLabel(icon: "safari", size: 32)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        CapabilityMatrixView()
                    } label: {
                        CircleIconLabel(icon: "checklist", size: 32)
                    }
                }
            }
            .sheet(item: $presentation, onDismiss: openSharedDraft) { item in
                MediaDetailView(link: item.link, initialMedia: item.media)
                    .environmentObject(app)
                    .environmentObject(app.downloads)
                    .environmentObject(app.library)
            }
            .alert("无法解析", isPresented: Binding(
                get: { failure != nil && !showImportSheet },
                set: { if !$0 { failure = nil } }
            )) {
                if case .needsLogin(platform: .wechatChannels) = failure {
                    Button("前往账号设置", action: openAccountSettings)
                }
                Button("知道了", role: .cancel) { failure = nil }
            } message: {
                Text(failureMessage)
            }
        }
    }

    // MARK: - 外部入口（快捷指令 / 分享扩展）

    private func openSharedDraft() {
        guard isActiveTab, let draft = app.sharedDraft else { return }
        if showHistory { showHistory = false; return }
        if showCapabilities { showCapabilities = false; return }
        if browserTarget != nil { browserTarget = nil; return }
        if repository != nil { repository = nil; return }
        if presentation != nil { presentation = nil; return }

        app.sharedDraft = nil
        identify(draft.text)
        importDetent = .large
        showImportSheet = true
    }

    /// 处理从外部送进来的内容：自动识别，能直接解析就直接解析。
    private func handleSharedLink(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        identify(trimmed)
        if identified.count == 1, let magnet = identified.magnets.first {
            app.dispatch(.magnet(magnet.link))
            return
        }

        if identified.count == 1, let only = links.first {
            Task { await resolve(only) }
        } else {
            showImportSheet = true
        }
    }

    private func identify(_ text: String, batch: ImportBatch? = nil) {
        if identifiedText != text { resetBatch() }
        identifiedText = text
        inputText = text
        failure = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        importChecked = !trimmed.isEmpty
        identified = batch ?? ImportBatch.identify(trimmed, detector: app.detector)
        selectedFiles = Set(identified.files)
        if identified.count > 0 { importDetent = .large }
    }

    private func offerClipboardDraft() {
        guard isActiveTab, app.settings.autoReadClipboard, !showImportSheet,
              browserTarget == nil, repository == nil, presentation == nil,
              let draft = clipboard.takeDraft() else { return }
        identify(draft.text, batch: draft.batch)
        showImportSheet = true
    }

    private func openBrowser(_ url: String?, share: CloudDrive.Share? = nil) {
        let target = BrowserTarget(url: url, share: share)
        if showImportSheet {
            nextBrowser = target
            showImportSheet = false
        } else {
            browserTarget = target
        }
    }

    private func openRepository(_ link: GitHubCatalogLink) {
        if showImportSheet {
            nextRepository = link
            showImportSheet = false
        } else {
            repository = link
        }
    }

    private func openDownloadWorkspace(_ text: String, offline: Bool = false) {
        if showImportSheet {
            nextWorkspaceInput = (text, offline)
            showImportSheet = false
        } else {
            app.openDownloadWorkspace(text, offline: offline)
        }
    }

    private func importDismissed() {
        if let nextWorkspaceInput {
            self.nextWorkspaceInput = nil
            app.openDownloadWorkspace(nextWorkspaceInput.text, offline: nextWorkspaceInput.offline)
        }
        if let nextBrowser {
            self.nextBrowser = nil
            browserTarget = nextBrowser
        }
        if let nextRepository {
            self.nextRepository = nil
            repository = nextRepository
        }
        if let nextPresentation {
            self.nextPresentation = nil
            presentation = nextPresentation
        }
    }

    @ViewBuilder
    private var importResults: some View {
        if !links.isEmpty {
            detectionCard
            if !(links.count == 1 && links.first?.platform == .xiaohongshu),
               FileDeckDownloadServices.specializedInputTitle(identifiedText) != nil {
                Button("查看解析结果") { openDownloadWorkspace(identifiedText) }
                    .buttonStyle(FlowButtonStyle())
                    .accessibilityIdentifier("import-workspace-batch")
            }
        }
        if !identified.files.isEmpty { directCard }
        if let batch { batchCard(batch) }
        if !identified.magnets.isEmpty {
            SectionCard("磁力链接", systemImage: "bolt.horizontal") {
                ForEach(identified.magnets) { magnet in
                    importRow(title: magnet.name ?? "打开磁力下载", id: "import-magnet:" + magnet.id) {
                        showImportSheet = false
                        app.dispatch(.magnet(magnet.link))
                    }
                    Button("离线到网盘") { openDownloadWorkspace(magnet.link, offline: true) }
                        .font(.caption.weight(.medium)).frame(minHeight: 44)
                }
            }
        }
        if !identified.ed2k.isEmpty {
            SectionCard("eD2k 文件", systemImage: "externaldrive.badge.plus") {
                ForEach(identified.ed2k) { file in
                    importRow(title: file.name, detail: MediaToolkit.sizeLabel(file.size) + " · 网盘离线下载",
                              id: "import-ed2k-offline") {
                        openDownloadWorkspace(file.link, offline: true)
                    }
                }
            }
        }
        if !identified.shares.isEmpty {
            SectionCard("网盘分享", systemImage: "externaldrive") {
                ForEach(identified.shares) { share in
                    if let dropbox = DropboxShareLink(share.url), share.accessCode == nil {
                        importRow(title: share.drive.rawValue, detail: dropbox.isFolder ? "整夹下载为 ZIP" : dropbox.suggestedName,
                                  id: "import-dropbox-download") {
                            let count = direct.enqueue([
                                .init(url: dropbox.downloadURL, name: dropbox.suggestedName, access: .dropbox(folder: dropbox.isFolder))
                            ], folderTitle: dropbox.suggestedName, source: "Dropbox")
                            guard count > 0 else { app.toast = "该分享已在下载队列中"; return }
                            showImportSheet = false
                            app.work.openQueue()
                        }
                        Button("在浏览器中打开分享") { openBrowser(share.url.absoluteString, share: share) }
                            .font(.caption.weight(.medium))
                            .frame(minHeight: 44)
                    } else {
                        importRow(title: share.drive.rawValue, detail: share.accessCode == nil ? "浏览分享" : "已识别提取码",
                                  id: "import-cloud:" + share.drive.rawValue) {
                            let input = share.url.absoluteString + (share.accessCode.map { " 提取码：" + $0 } ?? "")
                            if FileDeckDownloadServices.specializedInputTitle(input) != nil {
                                openDownloadWorkspace(input)
                            } else {
                                openBrowser(share.url.absoluteString, share: share)
                            }
                        }
                        Button("在浏览器中打开分享") { openBrowser(share.url.absoluteString, share: share) }
                            .font(.caption.weight(.medium)).frame(minHeight: 44)
                    }
                }
            }
        }
        if !identified.repositories.isEmpty {
            SectionCard("GitHub", systemImage: "folder") {
                ForEach(identified.repositories) { link in
                    VStack(alignment: .leading, spacing: 3) {
                        importRow(title: link.title, detail: link.releasesURL == nil ? "查看发行版" : "浏览仓库",
                                  id: "import-github:" + link.title) { openRepository(link) }
                        if let address = link.releasesURL, let releases = GitHubCatalogLink(address) {
                            Button("查看发行版") { openRepository(releases) }
                                .font(.caption.weight(.medium)).frame(minHeight: 44)
                                .accessibilityIdentifier("import-releases:" + link.title)
                        }
                    }
                }
            }
        }
        if !identified.websites.isEmpty {
            SectionCard("网页", systemImage: "safari") {
                ForEach(identified.websites, id: \.self) { url in
                    if let title = FileDeckDownloadServices.specializedInputTitle(url.absoluteString) {
                        importRow(title: title, detail: "查看解析结果", id: "import-workspace:" + title) {
                            openDownloadWorkspace(url.absoluteString)
                        }
                    } else {
                        importRow(title: url.host ?? "打开网页", detail: url.path == "/" ? nil : url.path, id: "import-web") {
                            openBrowser(url.absoluteString)
                        }
                    }
                }
            }
        }
        if importChecked, identified.count == 0 {
            Text("未识别到支持的链接。请检查分享地址是否完整。")
                .font(.footnote).foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func importRow(title: String, detail: String? = nil, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    if let detail, !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.textSecondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var failureMessage: String {
        guard let failure else { return "" }
        return [failure.errorDescription, failure.recoverySuggestion]
            .compactMap { $0 }
            .joined(separator: "\n\n")
    }

    // MARK: - 剪贴板提示

    @ViewBuilder
    private var clipboardBanner: some View {
        if clipboard.hasClipboardCandidate {
            HStack(spacing: 10) {
                Image(systemName: "doc.on.clipboard.fill")
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("剪贴板里可能有链接")
                        .font(.subheadline.weight(.semibold))
                    Text("确认后才会读取内容")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 0)
                // 系统级粘贴按钮：由 iOS 授予一次性读取权限，不弹「允许粘贴」提示
                PasteButton(payloadType: String.self) { strings in
                    guard let text = strings.first else { return }
                    identify(text, batch: clipboard.acceptPastedText(text))
                }
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .fixedSize()
            }
            .padding(12)
            .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        }
    }

    // MARK: - 输入区

    private var importCard: some View {
        SectionCard("导入分享文案或链接", systemImage: "square.and.arrow.down") {
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $inputText)
                        .accessibilityLabel("分享文案或链接")
                        .accessibilityIdentifier("import-link-input")
                        .frame(minHeight: 104, maxHeight: 160)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .background(Theme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    if inputText.isEmpty {
                        Text("粘贴分享文案、视频、网盘、GitHub、直链或磁力")
                            .font(.footnote)
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }

                HStack(spacing: 10) {
                    PasteButton(payloadType: String.self) { strings in
                        guard let text = strings.first else { return }
                        identify(text, batch: clipboard.acceptPastedText(text))
                    }
                    .buttonBorderShape(.capsule)
                    .controlSize(.regular)
                    .fixedSize()

                    Button {
                        identify(inputText)
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
                        )
                    } label: {
                        Label("识别链接", systemImage: "text.magnifyingglass")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(FlowButtonStyle(primary: true))
                    .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !inputText.isEmpty {
                    Button(role: .destructive) {
                        identify("")
                    } label: {
                        Text("清空")
                            .font(.caption)
                    }
                }
            }
        }
    }

    // MARK: - 识别结果

    private var directCard: some View {
        SectionCard("文件直链", systemImage: "arrow.down.doc") {
            ForEach(identified.files, id: \.self) { url in
                Button {
                    if !selectedFiles.insert(url).inserted { selectedFiles.remove(url) }
                } label: {
                    HStack {
                        Image(systemName: selectedFiles.contains(url) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selectedFiles.contains(url) ? Theme.accent : Theme.textSecondary)
                        Text(url.lastPathComponent.isEmpty ? (url.host ?? "文件") : url.lastPathComponent)
                            .font(.footnote).foregroundStyle(Theme.textPrimary).lineLimit(2)
                        Spacer()
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedFiles.contains(url) ? .isSelected : [])
                .accessibilityIdentifier("import-direct:" + url.lastPathComponent)
            }
            Button {
                let chosen = identified.files.filter { selectedFiles.contains($0) }
                let count = direct.enqueue(chosen.map { .init(url: $0) })
                guard count > 0 else { app.toast = "这些文件已在下载队列中"; return }
                showImportSheet = false
                app.work.openQueue()
            } label: {
                Label(identified.files.count == 1 ? "加入下载任务" : "加入下载任务（\(selectedFiles.count)）", systemImage: "arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(FlowButtonStyle(primary: true))
            .disabled(selectedFiles.isEmpty)
            .accessibilityIdentifier("import-download-direct")
        }
    }

    private func openAccountSettings() {
        failure = nil
        showImportSheet = false
        app.openRemoteAccounts()
    }

    private func prepareBatch(_ items: [DetectedLink]) {
        guard batchTask == nil else { return }
        batch = BatchProgress(rows: items.map { BatchRow(link: $0) })
        resolveBatchRows(Array(items.indices))
    }

    private func resetBatch() {
        batchTask?.cancel()
        batch = nil
    }

    private func resolveBatchRows(_ indices: [Int]) {
        guard batchTask == nil else { return }
        batchTask = Task {
            defer { batchTask = nil }
            for index in indices {
                guard !Task.isCancelled, let link = batch?.rows[index].link else { return }
                batch?.rows[index].state = .resolving
                do {
                    let result: BatchRow.State
                    if link.platform == .xiaohongshu {
                        let media = try await FileDeckDownloadServices.prepareXiaohongshu(link.url.absoluteString)
                        if media.collection { result = .collection }
                        else if media.fileCount > 0 { result = .workspace(media) }
                        else { result = .failed("没有可下载的文件") }
                    } else {
                        let media = try await app.registry.resolve(link: link)
                        if media.parts.count > 1 { result = .collection }
                        else if media.imageURLs?.isEmpty == false ||
                            (media.parts.contains(where: { $0.hasPlayableVideo }) && media.bestAvailableQuality != nil) {
                            result = .native(media)
                        } else { result = .failed("没有可下载的媒体") }
                    }
                    try Task.checkCancellation()
                    batch?.rows[index].state = result
                    let canSelect = batch?.rows[index].preview != nil
                    batch?.rows[index].selected = canSelect
                } catch {
                    if Task.isCancelled {
                        batch?.rows[index].state = .waiting
                        return
                    }
                    batch?.rows[index].state = .failed(batchFailureMessage(error))
                }
            }
        }
    }

    private func batchFailureMessage(_ error: Error) -> String {
        switch error {
        case SourceFailure.needsLogin(let platform):
            return "请在「网盘 → 平台账号」登录\(platform.displayName)，然后重试。"
        case SourceFailure.http(404, _), SourceFailure.invalidShortLink, SourceFailure.unsupportedLink:
            return "链接可能已失效，请重新复制分享链接。"
        case SourceFailure.riskControl, SourceFailure.http(429, _):
            return "平台暂时限制访问，请稍后重试。"
        case SourceFailure.network, is URLError:
            return "网络请求失败，请检查网络后重试。"
        case SourceFailure.permissionDenied, SourceFailure.regionRestricted, SourceFailure.http(403, _):
            return "平台拒绝访问，请在原 App 确认该内容可打开。"
        case SourceFailure.drmProtected, SourceFailure.noPlayableStream:
            return "没有可下载的媒体。"
        default:
            return "无法读取页面，请确认原链接仍能打开后重试。"
        }
    }

    private func enqueueBatchSelection() {
        guard batchTask == nil, var state = batch else { return }
        var count = 0
        for index in state.rows.indices where state.rows[index].selected {
            let row = state.rows[index]
            let enqueued: Bool
            switch row.state {
            case .native(let media):
                if let images = media.imageURLs, !images.isEmpty {
                    enqueued = direct.enqueueChannelImages(images, title: media.title) > 0
                } else if let part = media.parts.first(where: { $0.hasPlayableVideo }),
                          let quality = media.bestAvailableQuality {
                    enqueued = app.downloads.enqueue(media: media, partIndex: part.index, quality: quality,
                        saveCover: app.settings.saveCoverByDefault, source: row.link) != nil
                } else { enqueued = false }
            case .workspace(let media):
                enqueued = FileDeckDownloadServices.enqueuePrepared(media) > 0
            default: continue
            }
            state.rows[index].selected = false
            if enqueued {
                state.rows[index].state = .queued
                app.history.add(row.link, outcome: .downloaded)
                count += 1
            } else {
                state.rows[index].state = .failed("已在队列中，或目前无法加入下载")
            }
        }
        batch = state
        app.toast = "本次已加入 \(count) 条下载"
    }

    private func batchCard(_ progress: BatchProgress) -> some View {
        let retry = progress.rows.indices.filter {
            if case .failed = progress.rows[$0].state { return true }
            if case .waiting = progress.rows[$0].state { return true }
            return false
        }
        let selectedCount = progress.rows.count { $0.selected }
        return SectionCard("批量解析", systemImage: "square.stack.3d.down.right") {
            ForEach(Array(progress.rows.enumerated()), id: \.element.id) { index, row in
                if let preview = row.preview {
                    Button {
                        batch?.rows[index].selected.toggle()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: row.selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(row.selected ? Theme.accent : Theme.textSecondary)
                            if let cover = preview.cover {
                                AsyncImage(url: cover) { $0.resizable().scaledToFill() } placeholder: {
                                    Image(systemName: "photo").foregroundStyle(Theme.textSecondary)
                                }
                                .frame(width: 42, height: 32).clipped().clipShape(.rect(cornerRadius: 5))
                                .accessibilityHidden(true)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(preview.title.isEmpty ? row.link.platform.displayName : preview.title)
                                    .font(.subheadline).foregroundStyle(Theme.textPrimary).lineLimit(2)
                                Text(row.link.platform.displayName + " · " + preview.detail)
                                    .font(.caption).foregroundStyle(Theme.textSecondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(row.selected ? .isSelected : [])
                } else {
                    batchStatusRow(row)
                }
            }
            if batchTask != nil {
                Button("停止解析") { batchTask?.cancel() }.frame(minHeight: 44)
            } else if !retry.isEmpty {
                Button("解析未完成的 \(retry.count) 条") { resolveBatchRows(retry) }.frame(minHeight: 44)
            }
            if selectedCount > 0 {
                Button("下载所选（\(selectedCount) 条）", action: enqueueBatchSelection)
                    .buttonStyle(FlowButtonStyle())
                    .disabled(batchTask != nil)
            }
        }
    }

    @ViewBuilder
    private func batchStatusRow(_ row: BatchRow) -> some View {
        let title = row.link.platform.displayName
        switch row.state {
        case .waiting: Label(title + " · 待解析", systemImage: "clock")
        case .resolving: HStack { ProgressView(); Text(title + " · 解析中") }
        case .queued: Label(title + " · 已入队", systemImage: "checkmark.circle")
        case .failed(let message):
            VStack(alignment: .leading, spacing: 3) {
                Text(title + " · 失败").font(.subheadline)
                Text(message).font(.caption).foregroundStyle(Theme.textSecondary)
            }
        case .collection:
            Button(title + " · 打开合集选择") {
                let text = row.link.url.absoluteString
                if FileDeckDownloadServices.specializedInputTitle(text) != nil {
                    openDownloadWorkspace(text)
                } else {
                    Task { await resolve(row.link) }
                }
            }
                .frame(minHeight: 44)
        case .native, .workspace: EmptyView()
        }
    }

    /// 直链 / 嗅探队列
    private var directQueueCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("下载队列", systemImage: "arrow.down.circle")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("清除已完成") { direct.clearFinished() }
                    .font(.caption)
            }
            ForEach(direct.tasks.suffix(6)) { task in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(task.name)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        Text(stateLabel(task))
                            .font(.caption2)
                            .foregroundStyle(stateColor(task))
                    }
                    if task.isActive {
                        WorkProgressTrack(progress: task.totalBytes > 0 || task.progress > 0 ? task.progress : nil)
                    }
                    // 失败时把原因摆出来，别让用户只看到「失败」两个字
                    if case .failed = task.state, !task.detail.isEmpty {
                        Text(task.detail)
                            .font(.caption2)
                            .foregroundStyle(Theme.warning)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.cornerRadius))
    }

    private func stateLabel(_ task: DirectDownloader.Task) -> String {
        switch task.state {
        case .queued: return "排队中"
        case .paused: return "已暂停"
        case .running: return "\(Int(task.progress * 100))%"
        case .finished: return "已完成"
        case .failed: return "失败"
        }
    }

    private func stateColor(_ task: DirectDownloader.Task) -> Color {
        switch task.state {
        case .queued, .running, .paused: return Theme.textSecondary
        case .finished: return Theme.success
        case .failed: return Theme.warning
        }
    }

    private var detectionCard: some View {
        SectionCard("识别结果（\(links.count)）", systemImage: "sparkles") {
            VStack(spacing: 8) {
                ForEach(links) { link in
                    Button {
                        if link.platform == .xiaohongshu {
                            openDownloadWorkspace(link.url.absoluteString)
                        } else {
                            Task { await resolve(link) }
                        }
                    } label: {
                        linkRow(link)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("import-media:" + link.platform.rawValue)
                    .disabled(resolvingID != nil)
                }

                // 多条链接可以先预览解析结果，再选择要下载的内容。
                if links.count > 1 {
                    Button {
                        prepareBatch(links)
                    } label: {
                        Label("批量解析（\(links.count) 条）",
                              systemImage: "square.stack.3d.down.right.fill")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(Theme.prominentText)
                    .tint(Theme.accent)
                    .disabled(batchTask != nil)
                    .padding(.top, 2)
                }
            }
        }
    }

    private func linkRow(_ link: DetectedLink) -> some View {
        HStack(spacing: 11) {
            PlatformGlyph(platform: link.platform, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(link.platform.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if link.isShortLink {
                        StatusChip(text: "短链", tint: Theme.warning, filled: true)
                    }
                    if link.contentId == nil && !link.isShortLink {
                        StatusChip(text: "非视频页", tint: Theme.textSecondary)
                    }
                }
                Text(link.redactedURLString)
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("置信度 \(link.confidenceLabel)\(link.needsExpansion ? " · 需要联网展开" : "")")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 4)
            if resolvingID == link.id {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    if link.platform == .xiaohongshu {
                        Text("浏览器加载中")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            } else {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary.opacity(0.6))
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    // MARK: - 最近导入

    @ViewBuilder
    private var recentCard: some View {
        if !history.entries.isEmpty {
            SectionCard("最近导入", systemImage: "clock") {
                VStack(spacing: 10) {
                    ForEach(Array(history.entries.prefix(3))) { entry in
                        HStack(spacing: 10) {
                            PlatformGlyph(platform: entry.platform, size: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.platform.displayName)
                                    .font(.caption.weight(.medium))
                                Text(entry.redactedURL)
                                    .font(.caption2)
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 4)
                            StatusChip(text: entry.outcome.label)
                        }
                    }
                    NavigationLink {
                        HistoryView()
                    } label: {
                        Text("查看全部历史")
                            .font(.caption.weight(.medium))
                    }
                }
            }
        }
    }

    private var complianceNote: some View {
        Text("仅支持归档你有权保存的内容。App 不破解 DRM、不绕过付费与地区限制；解析失败时会给出具体原因，不会显示不存在的清晰度。")
            .font(.caption2)
            .foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    // MARK: - 解析

    private func resolve(_ link: DetectedLink) async {
        resolvingID = link.id
        defer { resolvingID = nil }
        do {
            let media = try await app.registry.resolve(link: link)
            history.add(link, outcome: .resolved)
            let result = ResolvedPresentation(id: media.id, link: link, media: media)
            if showImportSheet {
                nextPresentation = result
                showImportSheet = false
            } else {
                presentation = result
            }
        } catch let sourceFailure as SourceFailure {
            failure = sourceFailure
            history.add(link, outcome: .failed(sourceFailure.code))
        } catch {
            failure = .parseFailed(error.localizedDescription)
        }
    }
}
