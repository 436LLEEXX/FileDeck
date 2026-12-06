import SwiftUI
import UIKit
import WebKit

/// 内置浏览器：在 App 里打开网盘网页，自动注入油猴脚本（LinkSwift），
/// 脚本拿到的下载链接会被拦截并交给原生下载器。
///
/// 关键点：
/// - **Cookie 持久化**（`WKWebsiteDataStore.default()`）——登录一次，下次还认
/// - 只对网盘域名注入脚本（571KB 的脚本不能每个页面都跑）
/// - **GM_xmlhttpRequest 走原生代理**：网盘 API 多为跨域，网页 fetch 会被 CORS 拦；
///   这里用 URLSession 发，并把 WKWebView 的 Cookie 一并带上（两者默认不共享）
/// - 拦截到直链后弹确认，用户点「下载」才走 `DirectDownloader`
struct WebBrowserView: View {

    /// 起始地址（深链 `bilisave://browser?url=` 传进来；nil = 网盘首页）
    let startURL: String?
    let cloudShare: CloudDrive.Share?

    @EnvironmentObject private var direct: DirectDownloader
    @EnvironmentObject private var work: WorkStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @StateObject private var model: WebBrowserModel
    @State private var keyboardVisible = false
    @State private var showCloudLogin = false
    @State private var copiedCode = false

    @State private var pendingLink: String?
    @State private var transferError: String?
    @State private var editingURL = false
    @State private var draftURL = ""
    /// 嗅探结果面板
    @State private var showSniffer = false
    @State private var captureSave: Task<Void, Never>?

    init(startURL: String? = nil, loginOnly: Bool = false, cloudShare: CloudDrive.Share? = nil) {
        self.startURL = startURL
        self.cloudShare = cloudShare
        _model = StateObject(wrappedValue: WebBrowserModel(loginOnly: loginOnly))
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            Divider()
            if let share = cloudShare, CloudDrive.provider(for: model.webView.url ?? share.url) == share.drive,
               let code = share.accessCode, verticalSizeClass != .compact || !keyboardVisible {
                shareCodeBar(code)
            }

            ZStack(alignment: .top) {
                AdaptiveBrowserContainer(webView: model.webView)
                if model.isLoading {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(Theme.accent)
                }
            }

            if verticalSizeClass != .compact || !keyboardVisible {
                Divider()
                if model.isCapturing { captureBar } else { bottomBar }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
        .sheet(isPresented: $showSniffer) {
            SniffedMediaSheet(
                sniffer: model.sniffer,
                onDownload: { item in
                    direct.enqueue([Self.item(from: item)])
                },
                onDownloadAll: { items in
                    direct.enqueue(items.map { Self.item(from: $0) })
                },
                onPageMedia: { item in
                    Task { await model.handlePageMedia(item) }
                }
            )
        }
        .sheet(isPresented: $showCloudLogin, onDismiss: {
            if let cloudShare { model.load(cloudShare.url.absoluteString) }
        }) {
            NavigationStack {
                CloudLoginView(preferredDrive: cloudShare?.drive)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("返回分享") { showCloudLogin = false } } }
            }
        }
        .background(Theme.pageBackground)
        .onDisappear {
            model.rejectAttachment()
            captureSave?.cancel()
            if model.isCapturing { Task { await model.captureAction("cancel") } }
        }
        .onReceive(model.$captureStatus.compactMap { $0 }) { message in
            transferError = message
        }
        .onAppear {
            if model.openInitialPage(startURL) && model.downloadScriptsEnabled {
                Task { await ScriptUpdater.shared.checkForUpdate() }
            }
        }
        .onChange(of: model.detectedLink) { _, link in
            if let link {
                pendingLink = link
                model.detectedLink = nil
            }
        }
        .alert("保存此文件？", isPresented: Binding(
            get: { pendingLink != nil || model.attachment != nil },
            set: { if !$0 { pendingLink = nil; model.rejectAttachment() } }
        )) {
            Button("下载") {
                if let attachment = model.takeAttachment() {
                    do {
                        try direct.accept(attachment)
                        dismiss()
                        work.openQueue()
                    } catch {
                        attachment.cancel()
                        transferError = "无法保存下载，请检查可用空间后重试。"
                    }
                } else if let link = pendingLink, let url = URL(string: link) {
                    let referer = model.webView.url.flatMap { $0.host }.map { "https://\($0)/" }
                    direct.enqueue([.init(url: url, referer: referer)])
                    dismiss()
                    work.openQueue()
                }
                pendingLink = nil
            }
            Button("取消", role: .cancel) {
                pendingLink = nil
                model.rejectAttachment()
            }
        } message: {
            if let attachment = model.attachment {
                Text(attachment.name + (attachment.size > 0 ? " · " + MediaToolkit.sizeLabel(attachment.size) : ""))
            } else if let link = pendingLink {
                let url = URL(string: link)
                Text(url?.lastPathComponent.isEmpty == false ? (url?.lastPathComponent ?? "文件") : (url?.host ?? "文件"))
            }
        }
        .alert("下载失败", isPresented: Binding(
            get: { transferError != nil },
            set: { if !$0 { transferError = nil } }
        )) {
            Button("确定", role: .cancel) { transferError = nil }
        } message: { Text(transferError ?? "") }
    }

    private func shareCodeBar(_ code: String) -> some View {
        HStack {
            Label("提取码 \(code)", systemImage: "key")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
            Spacer()
            Button(copiedCode ? "已复制" : "复制") {
                UIPasteboard.general.setItems([["public.utf8-plain-text": code]], options: [
                    .localOnly: true, .expirationDate: Date().addingTimeInterval(300)
                ])
                copiedCode = true
            }
            .font(.footnote.weight(.medium))
            .frame(minWidth: 44, minHeight: 36)
            .accessibilityIdentifier("cloud-copy-code")
        }
        .padding(.horizontal, 16)
        .background(Theme.card)
    }

    /// 嗅探结果 → 下载参数。带上来源页 Referer，CDN 校验时成功率高很多。
    private static func item(from media: SniffedMedia) -> DirectDownloader.Item {
        DirectDownloader.Item(
            url: media.url,
            name: media.displayName,
            referer: media.pageHost.isEmpty ? nil : "https://\(media.pageHost)/"
        )
    }

    // MARK: - 顶部

    private var navigationBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("关闭浏览器")

            if editingURL {
                TextField("输入网址", text: $draftURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.footnote)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("browser-address")
                    .layoutPriority(1)
                    .onSubmit {
                        model.load(draftURL)
                        editingURL = false
                    }
            } else {
                Button {
                    draftURL = model.urlString
                    editingURL = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textSecondary)
                        Text(model.displayHost)
                            .font(.footnote)
                            .lineLimit(1)
                            .foregroundStyle(Theme.textPrimary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(Theme.field, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("browser-address-button")
                .layoutPriority(1)
            }

            Menu {
                if cloudShare != nil {
                    Button("网页登录", systemImage: "person.crop.circle") { showCloudLogin = true }
                }
                Button("适应屏幕", systemImage: "arrow.up.left.and.arrow.down.right") {
                    model.webView.fitToScreen()
                }
                Button(model.prefersDesktop ? "切换手机版" : "切换桌面版",
                       systemImage: model.prefersDesktop ? "iphone" : "desktopcomputer") {
                    model.toggleContentMode()
                }
                if !model.menuCommands.isEmpty {
                    Divider()
                    ForEach(Array(model.menuCommands.enumerated()), id: \.offset) { index, name in
                        Button(name) { Task { await model.invokeMenuCommand(index) } }
                    }
                }
            } label: {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("浏览器工具")

            Button {
                model.webView.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("重新载入")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, verticalSizeClass == .compact ? 1 : 5)
    }

    // MARK: - 底部

    private var captureBar: some View {
        HStack(spacing: 12) {
            Button("取消") {
                if let captureSave { captureSave.cancel() }
                else { Task { await model.captureAction("cancel") } }
            }
                .frame(minHeight: 44)
            Spacer(minLength: 4)
            Label(model.finishingCapture ? "正在保存轨道" : "捕获中",
                  systemImage: model.finishingCapture ? "arrow.down.circle" : "record.circle.fill")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.warning)
            Spacer(minLength: 4)
            Button("停止并保存") { saveCapture() }
                .disabled(captureSave != nil)
                .fontWeight(.semibold)
                .frame(minHeight: 44)
                .accessibilityIdentifier("browser-save-capture")
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .tint(Theme.accent)
    }

    private func saveCapture() {
        captureSave = Task { @MainActor in
            defer { captureSave = nil }
            guard let capture = await model.captureAction("save") else { return }
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: capture.directory)
                return
            }
            direct.acceptCapture(capture)
            dismiss()
            work.openQueue()
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            toolButton("chevron.left", enabled: model.canGoBack) { model.goBack() }
            toolButton("chevron.right", enabled: model.canGoForward) { model.goForward() }
            toolButton("house", enabled: true) { model.loadHome() }

            if model.downloadScriptsEnabled {
                // 嗅探：与站点无关地抓页面里的媒体
                Button {
                    showSniffer = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 17))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(model.sniffer.downloadable.isEmpty
                                             ? Theme.textSecondary.opacity(0.45)
                                             : Theme.accent)
                        if !model.sniffer.downloadable.isEmpty {
                            Text("\(min(model.sniffer.downloadable.count, 99))")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Theme.accent, in: Capsule())
                                .offset(x: -8, y: 6)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("发现的媒体")
                .accessibilityIdentifier("browser-sniffer")
            }

            toolButton("safari", enabled: true) {
                if let url = URL(string: model.urlString) {
                    UIApplication.shared.open(url)
                }
            }
        }
        .padding(.vertical, verticalSizeClass == .compact ? 1 : 5)
    }

    private func toolButton(_ icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(enabled ? Theme.textPrimary : Theme.textSecondary.opacity(0.35))
        }
        .disabled(!enabled)
    }
}

// MARK: - 浏览器模型

@MainActor
final class WebBrowserModel: NSObject, ObservableObject {

    @Published var urlString = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var displayHost = "网盘"
    @Published var detectedLink: String?
    @Published var menuCommands: [String] = []
    @Published private(set) var prefersDesktop: Bool
    /// 网页媒体嗅探（与站点无关的兜底：油猴脚本抓不到的站点靠它）
    let sniffer = MediaSniffer()
    @Published private(set) var attachment: BrowserAttachment?
    @Published private(set) var isCapturing = false
    @Published private(set) var captureStatus: String?
    @Published private(set) var finishingCapture = false
    private var capturePageID = UUID()
    private var offeredAttachment: BrowserAttachment?

    let webView: AdaptiveWebView
    let downloadScriptsEnabled: Bool
    private var observations: [NSKeyValueObservation] = []
    private var openedInitialPage = false

    init(loginOnly: Bool) {
        self.prefersDesktop = !loginOnly
        self.downloadScriptsEnabled = !loginOnly
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.preferredContentMode = loginOnly ? .mobile : .desktop
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let controller = WKUserContentController()
        if !loginOnly {
            controller.addUserScript(MediaSniffer.makeUserScript())
            controller.addUserScript(BrowserMediaCapture.script())
            for script in UserScriptEngine.shared.makeUserScripts() {
                controller.addUserScript(script)
            }
        }
        config.userContentController = controller

        webView = AdaptiveWebView(configuration: config)
        super.init()

        if !loginOnly {
            let relay = BrowserScriptRelay(model: self)
            for name in ["biliSaveLink", "gmXHR", "diag", "sniff"] {
                controller.add(relay, name: name)
            }
        }

        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true

        observations = [
            webView.observe(\.canGoBack) { [weak self] _, _ in
                Task { @MainActor in self?.canGoBack = self?.webView.canGoBack ?? false }
            },
            webView.observe(\.canGoForward) { [weak self] _, _ in
                Task { @MainActor in self?.canGoForward = self?.webView.canGoForward ?? false }
            },
            webView.observe(\.isLoading) { [weak self] _, _ in
                Task { @MainActor in self?.isLoading = self?.webView.isLoading ?? false }
            },
            webView.observe(\.url) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self, let url = self.webView.url else { return }
                    self.urlString = url.absoluteString
                    self.displayHost = url.host ?? "网盘"
                }
            },
        ]
    }

    @discardableResult
    func openInitialPage(_ address: String?) -> Bool {
        guard !openedInitialPage else { return false }
        openedInitialPage = true
        if let address, !address.isEmpty { load(address) } else { loadHome() }
        return true
    }

    func loadHome() { load("https://pan.baidu.com/disk/main") }

    func toggleContentMode() {
        prefersDesktop.toggle()
        webView.reload()
    }

    func load(_ text: String) {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !trimmed.lowercased().hasPrefix("http") {
            trimmed = "https://" + trimmed
        }
        guard let url = URL(string: trimmed) else { return }
        webView.load(URLRequest(url: url))
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }

    func handlePageMedia(_ media: SniffedMedia) async {
        if media.kind == .fileBlob {
            await captureAction("blob", address: media.url)
        } else if media.kind == .mseBlob {
            await captureAction("start", address: media.url)
        }
    }

    @discardableResult
    func captureAction(_ command: String, address: URL? = nil) async -> BrowserCapturePair? {
        guard downloadScriptsEnabled, !finishingCapture else { return nil }
        captureStatus = nil
        finishingCapture = command == "save"
        let page = capturePageID
        defer {
            finishingCapture = false
            if command == "save" || command == "cancel" { isCapturing = false }
        }
        do {
            let result = try await callCaptureAction(command, address: address)
            if let message = result as? String, !message.isEmpty {
                captureStatus = message
            } else if command == "start" {
                isCapturing = true
            } else if command == "save", let fields = result as? [String: Any] {
                do {
                    let pair = try await readCapture(fields, page: page)
                    if capturePageID == page { _ = try? await callCaptureAction("cancel") }
                    return pair
                } catch {
                    if capturePageID == page { _ = try? await callCaptureAction("cancel") }
                    throw error
                }
            }
        } catch is CancellationError {
            return nil
        } catch {
            if command != "cancel" {
                captureStatus = capturePageID == page ? error.localizedDescription : "页面已切换，请重新选择媒体。"
            }
        }
        return nil
    }

    private func callCaptureAction(_ command: String, address: URL? = nil) async throws -> Any? {
        try await webView.callAsyncJavaScript(
            "return window.__fileDeckMediaAction(command, address);",
            arguments: ["command": command, "address": address?.absoluteString ?? ""],
            contentWorld: .page
        )
    }

    private func readCapture(_ fields: [String: Any], page: UUID) async throws -> BrowserCapturePair {
        let maximum = 96 * 1024 * 1024
        guard let videoSize = fields["video"] as? Int, let audioSize = fields["audio"] as? Int,
              videoSize > 0, audioSize > 0, audioSize < maximum, videoSize <= maximum - audioSize,
              let name = fields["name"] as? String, let origin = webView.url,
              ["https", "http"].contains(origin.scheme?.lowercased() ?? "") else {
            throw SourceFailure.remuxFailed("网页未提供完整的音视频轨道")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FileDeckCapture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            for (track, size) in [("video", videoSize), ("audio", audioSize)] {
                let file = directory.appendingPathComponent(track + ".mp4")
                guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let writer = try FileHandle(forWritingTo: file)
                defer { try? writer.close() }
                let chunk = 384 * 1024
                for offset in stride(from: 0, to: size, by: chunk) {
                    try Task.checkCancellation()
                    guard capturePageID == page else { throw URLError(.cancelled) }
                    let count = min(chunk, size - offset)
                    let value = try await webView.callAsyncJavaScript(
                        "return await window.__fileDeckMediaChunk(track, offset, count);",
                        arguments: ["track": track, "offset": offset, "count": count], contentWorld: .page
                    )
                    guard let base64 = value as? String, base64.utf8.count == ((count + 2) / 3) * 4,
                          let bytes = Data(base64Encoded: base64), bytes.count == count else {
                        throw SourceFailure.remuxFailed("网页媒体分片已失效或受保护")
                    }
                    try writer.write(contentsOf: bytes)
                }
            }
            try Task.checkCancellation()
            guard capturePageID == page else { throw URLError(.cancelled) }
            return BrowserCapturePair(directory: directory, name: name, origin: origin)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func takeAttachment() -> BrowserAttachment? {
        let ready = attachment
        attachment = nil
        offeredAttachment = nil
        return ready
    }

    func rejectAttachment() {
        offeredAttachment?.cancel()
        offeredAttachment = nil
        attachment = nil
    }

    private func offer(_ download: WKDownload) {
        guard downloadScriptsEnabled, offeredAttachment == nil else { download.cancel { _ in }; return }
        offeredAttachment = BrowserAttachment(download: download, didOffer: { [weak self] ready in
            self?.attachment = ready
        }, didAbort: { [weak self] in
            self?.offeredAttachment = nil
            self?.attachment = nil
        })
    }

    // MARK: - 脚本菜单

    func refreshMenuCommands() async {
        let js = "JSON.stringify((window.__gmMenuCommands||[]).map(function(c){return c.name}))"
        guard let raw = try? await webView.evaluateJavaScript(js) as? String,
              let data = raw.data(using: .utf8),
              let names = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return
        }
        menuCommands = names
    }

    func invokeMenuCommand(_ index: Int) async {
        _ = try? await webView.evaluateJavaScript("window.__gmMenuCommands[\(index)].fn()")
    }

    // MARK: - GM_xmlhttpRequest 原生代理

    /// 网页里的 fetch 会被 CORS 拦，这里用 URLSession 发，并带上 WKWebView 的 Cookie
    func handleGMXHR(_ body: [String: Any]) async {
        guard let id = body["id"] as? String,
              let urlString = body["url"] as? String,
              let url = URL(string: urlString) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = body["method"] as? String ?? "GET"
        request.timeoutInterval = 30

        if let headers = body["headers"] as? [String: String] {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        if let dataString = body["data"] as? String {
            request.httpBody = dataString.data(using: .utf8)
        }

        // WKWebView 与 URLSession 的 Cookie 不共享，手动搬过来
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        if let host = url.host?.lowercased() {
            let matched = cookies.filter { cookie in
                let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return host == domain || host.hasSuffix("." + domain)
            }
            if !matched.isEmpty {
                let header = matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                request.setValue(header, forHTTPHeaderField: "Cookie")
            }
        }

        do {
            let (data, response) = try await ProxyStore.sharedSession.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let text = String(data: data, encoding: .utf8) ?? ""
            await deliverXHR(id: id, payload: ["status": status, "responseText": text])
        } catch {
            dlog("GM_xmlhttpRequest 失败：\(error.localizedDescription)")
            await deliverXHR(id: id, payload: ["status": 0, "responseText": "", "error": error.localizedDescription])
        }
    }

    private func deliverXHR(id: String, payload: [String: Any]) async {
        guard id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }

        let status = payload["status"] as? Int ?? 0
        let js = """
        if (window.__gmXHRCallbacks && window.__gmXHRCallbacks['\(id)']) {
          var cb = window.__gmXHRCallbacks['\(id)'];
          try {
            if (\(status) > 0) { cb.onload && cb.onload(\(json)); }
            else { cb.onerror && cb.onerror(\(json)); }
          } catch (e) {}
          delete window.__gmXHRCallbacks['\(id)'];
        }
        """
        _ = try? await webView.evaluateJavaScript(js)
    }
}

// MARK: - 消息处理

extension WebBrowserModel: WKScriptMessageHandler {

    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        if message.name != "sniff" {
            guard message.frameInfo.isMainFrame,
                  UserScriptEngine.permitsScripts(at: message.frameInfo.request.url) else { return }
        }
        switch message.name {
        case "biliSaveLink":
            let value: String?
            if let dict = message.body as? [String: Any] {
                value = dict["url"] as? String
            } else {
                value = message.body as? String
            }
            guard let url = value, !url.isEmpty else { return }
            Task { @MainActor in self.detectedLink = url }

        case "gmXHR":
            guard let body = message.body as? [String: Any] else { return }
            Task { @MainActor in await self.handleGMXHR(body) }

        case "sniff":
            guard let body = message.body as? [String: Any],
                  let url = body["url"] as? String else { return }
            let kind = body["kind"] as? String
            Task { @MainActor in
                self.sniffer.ingest(url: url, kindHint: kind, pageHost: message.frameInfo.securityOrigin.host)
            }

        case "diag":
            if let body = message.body as? [String: Any],
               let text = body["text"] as? String {
                dlog("页面 console.\(body["level"] as? String ?? "log"): \(text.prefix(300))")
            }

        default:
            break
        }
    }
}

// MARK: - 导航

extension WebBrowserModel: WKNavigationDelegate {

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        if downloadScriptsEnabled, let url = navigationAction.request.url,
           ["https", "http", "blob", "data"].contains(url.scheme?.lowercased() ?? ""),
           navigationAction.shouldPerformDownload ||
               (navigationAction.navigationType == .linkActivated && Self.looksLikeFile(url)) {
            decisionHandler(.download, preferences)
            return
        }
        if navigationAction.targetFrame == nil, navigationAction.navigationType == .linkActivated {
            webView.load(navigationAction.request)
            decisionHandler(.cancel, preferences)
            return
        }
        if navigationAction.targetFrame?.isMainFrame != false {
            preferences.preferredContentMode = prefersDesktop ? .desktop : .mobile
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if downloadScriptsEnabled, navigationResponse.isForMainFrame,
           let headers = navigationResponse.response as? HTTPURLResponse,
           (200..<300).contains(headers.statusCode),
           !navigationResponse.canShowMIMEType ||
               headers.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        offer(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        offer(download)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // 新页面开始加载：清掉上一页的嗅探结果，避免混在一起
        sniffer.clear()
        capturePageID = UUID()
        isCapturing = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard downloadScriptsEnabled, let url = webView.url,
              UserScriptEngine.shared.shouldInject(url: url) else { return }

        // 确认脚本环境是否注入成功（排查用）
        webView.evaluateJavaScript(
            "JSON.stringify({ready: !!window.__biliSaveGMReady, menu: (window.__gmMenuCommands||[]).length, jq: typeof jQuery !== 'undefined'})"
        ) { result, _ in
            if let json = result as? String {
                dlog("脚本环境 \(url.host ?? "?"): \(json)")
            }
        }
        Task { await refreshMenuCommands() }
    }

    private static func looksLikeFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        let fileExts: Set<String> = [
            "zip", "rar", "7z", "tar", "gz", "mp4", "mkv", "avi", "mov",
            "mp3", "flac", "pdf", "apk", "exe", "iso", "dmg", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        ]
        return fileExts.contains(ext)
    }
}

@MainActor
private final class BrowserScriptRelay: NSObject, WKScriptMessageHandler {
    weak var model: WebBrowserModel?

    init(model: WebBrowserModel) { self.model = model }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        model?.userContentController(controller, didReceive: message)
    }
}
