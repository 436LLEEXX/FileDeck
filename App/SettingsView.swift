import CloudnWorkspace
import SwiftUI
import UserNotifications

struct SettingsView: View {
    @AppStorage(DownloadManager.filenameTemplateKey) private var filenameTemplate = ""
    @AppStorage(DirectDownloader.systemBackgroundKey) private var systemBackground = true
    @AppStorage(DownloadIsland.visibilityKey) private var showDownloadIsland = true
    @AppStorage(TransferFeedback.soundKey) private var taskSounds = true
    @AppStorage(DownloadAlerts.key) private var completionNotifications = false
    @State private var requestingNotifications = false
    @State private var showNotificationSettings = false

    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var library: LibraryStore

    @State private var showClearSessions = false
    @State private var showClearDownloads = false
    @State private var proxyPassword = ProxyStore.password()
    @State private var passwordSaveTask: Task<Void, Never>?
    @State private var proxyTesting = false
    @State private var proxyStatus: ProxyTestStatus = .idle

    enum ProxyTestStatus: Equatable {
        case idle
        case ok
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    clipboardSection
                    downloadSection
                    btSection
                    proxySection
                    automationSection
                    accountSection
                    privacySection
                    aboutSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(Theme.pageBackground)
            .onChange(of: proxyPassword) { _, value in
                // 打字时每次按键都写钥匙串太浪费，停手 0.6 秒再落盘
                passwordSaveTask?.cancel()
                passwordSaveTask = Task {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled else { return }
                    ProxyStore.savePassword(value)
                }
            }
            .toggleStyle(TerminalToggleStyle())
            .navigationTitle("设置")
            .confirmationDialog("清除全部本地登录数据？", isPresented: $showClearSessions, titleVisibility: .visible) {
                Button("清除", role: .destructive) { app.clearAllSessions() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除解析和下载使用的本地登录凭据。内置浏览器自己的网页会话可在对应网站退出。")
            }
            .confirmationDialog("删除全部下载和元数据？", isPresented: $showClearDownloads, titleVisibility: .visible) {
                Button("全部删除", role: .destructive) { app.clearAllDownloads() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("包括所有视频、封面、元数据 JSON 与导入历史，操作不可撤销。")
            }
        }
    }

    // MARK: - 剪贴板

    private var clipboardSection: some View {
        TerminalSection("剪贴板", footer: "关闭时（默认）：App 只用系统模式匹配判断「可能有链接」，不读取内容；导入需要你点系统粘贴按钮授权。\n打开后：回到 App 时会直接读取剪贴板，iOS 可能弹出粘贴许可。\n由于 iOS 限制，App 无法在其他 App 使用剪贴板时后台监听，只能在本 App 回到前台时探测。") {
            Toggle("回到前台时自动读取剪贴板", isOn: $settings.autoReadClipboard)
                .tint(Theme.accent)
            HStack {
                Text("当前策略")
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(settings.autoReadClipboard ? "自动读取并识别" : "仅提示，需手动粘贴")
                    .foregroundStyle(settings.autoReadClipboard ? Theme.warning : Theme.success)
            }
            .font(.footnote)
        }
    }

    // MARK: - 下载

    private var downloadSection: some View {
        TerminalSection("下载与解析", footer: "默认画质为「最高可用」；若该视频没有对应档位，会自动回退到最高可用并提示。\n重定向次数与超时的修改在下次启动 App 后生效。\n多线程分段下载：把直链切成多段并行拉。只在服务器单连接限速时才提速；如果服务器限并发（很多国内镜像如此），反而更慢 —— 平台视频由下载器视传输情况回退。百度 / 115 / 夸克这类网盘会自动压到 2 段，避免触发风控。\n「失败自动重试一次」：直链带签名、有时效，遇到 403/412 会自动换连接再试一遍；仍失败说明链接真过期了，需要回浏览器重新解析。BT 下载本身是多节点并行，与此开关无关。") {
            Picker("默认画质", selection: $settings.preferredQuality) {
                ForEach(QualityPreference.allCases) { preference in
                    Text(preference.label).tag(preference)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("平台视频文件名模板").font(.subheadline)
                TextField("留空沿用默认命名", text: $filenameTemplate)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text("适用于主下载器。可用 {title}、{author}、{platform}、{quality}、{date}。单次改名优先。")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Toggle("下载视频时同时保存封面", isOn: $settings.saveCoverByDefault)
            Toggle("链接视频下载后存到相册", isOn: $settings.saveDownloadedVideosToPhotos)
                .accessibilityIdentifier("settings-save-link-videos-to-photos")
                .onChange(of: settings.saveDownloadedVideosToPhotos) { _, enabled in
                    guard enabled else { return }
                    Task {
                        if !(await ExportService.canAddToPhotos(requestAccess: true)),
                           settings.saveDownloadedVideosToPhotos {
                            settings.saveDownloadedVideosToPhotos = false
                            app.toast = "请在 iOS 设置中允许 FileDeck 向相册添加内容"
                        }
                    }
                }
            TerminalNavRow(title: "AI 去水印", subtitle: "配置 fal.ai API 密钥", icon: "eraser") {
                WatermarkAPISettingsView()
            }
                .tint(Theme.accent)

            Toggle("多线程分段下载", isOn: $settings.multiThreadDownload)
                .tint(Theme.accent)

            Toggle("普通直链使用系统后台下载", isOn: $systemBackground)
                .tint(Theme.accent)
            if systemBackground {
                Text("适用于新加入的普通文件直链。可在任务里暂停或继续，续传取决于服务器。启用 App 代理时使用原下载方式。")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            if DownloadIsland.isAvailable {
                Toggle("显示小灵动岛", isOn: $showDownloadIsland)
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("settings-download-island")
                Text("用于直链与网盘文件。关闭后，下载照常继续。")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Toggle("任务音效", isOn: $taskSounds)
                .toggleStyle(.switch)
                .accessibilityIdentifier("settings-task-sounds")
            Toggle("下载完成提醒", isOn: Binding(
                get: { completionNotifications },
                set: { enabled in
                    if !enabled {
                        completionNotifications = false
                        FileDeckDownloadServices.setCompletionNotifications(false)
                        return
                    }
                    requestingNotifications = true
                    Task {
                        defer { requestingNotifications = false }
                        let allowed = (try? await UNUserNotificationCenter.current()
                            .requestAuthorization(options: [.alert, .badge, .sound])) == true
                        completionNotifications = allowed
                        FileDeckDownloadServices.setCompletionNotifications(allowed)
                        if !allowed { showNotificationSettings = true }
                    }
                }
            ))
            .tint(Theme.accent)
            .disabled(requestingNotifications)
            .alert("允许下载完成提醒", isPresented: $showNotificationSettings) {
                Button("打开 iOS 设置") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Button("稍后", role: .cancel) {}
            } message: {
                Text("在 iOS 设置中打开 FileDeck 的通知，再回来开启下载完成提醒。")
            }

            Stepper(value: $settings.maxRedirects, in: 1...10) {
                HStack {
                    Text("短链最大重定向")
                    Spacer()
                    Text("\(settings.maxRedirects) 次")
                        .foregroundStyle(Theme.textSecondary)
                        .monospacedDigit()
                }
            }

            Stepper(value: $settings.segmentCount, in: 1...8) {
                HStack {
                    Text("直链分段数")
                    Spacer()
                    Text("\(settings.segmentCount) 段")
                        .foregroundStyle(Theme.textSecondary)
                        .monospacedDigit()
                }
            }

            Stepper(value: $settings.maxConcurrentDirect, in: 1...4) {
                HStack {
                    Text("同时下载数")
                    Spacer()
                    Text("\(settings.maxConcurrentDirect) 个")
                        .foregroundStyle(Theme.textSecondary)
                        .monospacedDigit()
                }
            }

            Toggle("失败自动重试一次", isOn: $settings.autoRetryFailedDownload)
                .tint(Theme.accent)

            Stepper(value: $settings.requestTimeout, in: 5...60, step: 5) {
                HStack {
                    Text("请求超时")
                    Spacer()
                    Text("\(Int(settings.requestTimeout)) 秒")
                        .foregroundStyle(Theme.textSecondary)
                        .monospacedDigit()
                }
            }
        }
    }

    // MARK: - 磁力 / 种子下载

    private var btSection: some View {
        TerminalSection("磁力 / 种子下载", footer: "iOS 26 及以上可向系统申请在切后台和锁屏时继续磁力任务。低电量、长时间无进度或系统资源紧张时可能中断；旧版 iOS 仅有短暂后台时间。\n「仅 Wi-Fi」：蜂窝网络下自动暂停所有 BT 任务，回到 Wi-Fi 自动继续（不影响你手动暂停的任务）。\n限速改为 0 表示不限；**修改后需重启 App 生效**。BT 靠互相上传换取下载，上行限太低会拖慢自己。") {
            Picker("磁力后台", selection: $settings.backgroundDownloadEnabled) {
                Text("后台继续").tag(true)
                Text("仅前台").tag(false)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("磁力后台")
            .padding(.vertical, 4)
            Text(settings.backgroundDownloadEnabled
                 ? "磁力后台进度由 iOS 显示。已展开时，向上推可以收起。"
                 : "磁力继续在 FileDeck 内下载，切后台时不再申请持续运行或显示系统进度。")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            Toggle("仅 Wi-Fi 下载", isOn: $settings.wifiOnlyDownload)
                .tint(Theme.accent)

            HStack {
                Text("当前网络")
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(NetworkMonitor.shared.interfaceLabel)
                    .foregroundStyle(NetworkMonitor.shared.isWiFi ? Theme.success : Theme.warning)
            }
            .font(.footnote)

            HStack {
                Text("下行限速")
                Spacer()
                TextField("不限", value: $settings.downloadLimitKBps, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                Text("KB/s")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
            }
            HStack {
                Text("上行限速")
                Spacer()
                TextField("不限", value: $settings.uploadLimitKBps, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                Text("KB/s")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    // MARK: - 网络代理

    private var proxySection: some View {
        TerminalSection("网络代理", footer: "作用于：平台解析、直链 / 嗅探下载、油猴脚本的跨域请求、内嵌 Python（yt-dlp）。\n**内置浏览器（WKWebView）不走这个代理** —— iOS 没有给单个网页视图设代理的公开接口，需要整机级代理只能上 Network Extension。\nSOCKS5 不支持账号密码，需要鉴权请用 HTTP 代理。") {
            Toggle("使用代理", isOn: $settings.proxyEnabled)
                .tint(Theme.accent)

            if settings.proxyEnabled {
                Picker("类型", selection: $settings.proxyKind) {
                    ForEach(ProxyConfig.Kind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }

                HStack {
                    Text("服务器")
                    Spacer()
                    TextField("127.0.0.1", text: $settings.proxyHost)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .frame(maxWidth: 180)
                }

                HStack {
                    Text("端口")
                    Spacer()
                    TextField("7890", value: $settings.proxyPort, format: .number)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numberPad)
                        .frame(maxWidth: 100)
                }

                if settings.proxyKind == .http {
                    HStack {
                        Text("用户名")
                        Spacer()
                        TextField("可选", text: $settings.proxyUsername)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .frame(maxWidth: 180)
                    }
                    SecureField("密码（可选，存钥匙串）", text: $proxyPassword)
                }

                HStack {
                    Text(proxyStatusText)
                        .font(.caption2)
                        .foregroundStyle(settings.proxyConfig.isActive ? Theme.success : Theme.warning)
                    Spacer()
                    Button("测试") {
                        Task { await testProxy() }
                    }
                    .font(.footnote.weight(.medium))
                    .disabled(!settings.proxyConfig.isActive || proxyTesting)
                }
            }
        }
    }

    private func testProxy() async {
        proxyTesting = true
        defer { proxyTesting = false }
        let config = settings.proxyConfig
        guard config.isActive, let url = URL(string: "https://www.apple.com/library/test/success.html") else {
            proxyStatus = .failed("配置不完整")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.httpMethod = "HEAD"
        let session = ProxyStore.session(timeout: 8, resourceTimeout: 12)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            proxyStatus = (200..<400).contains(code) ? .ok : .failed("HTTP \(code)")
        } catch {
            proxyStatus = .failed(error.localizedDescription)
        }
    }

    private var proxyStatusText: String {
        switch proxyStatus {
        case .idle:
            return settings.proxyConfig.isActive
                ? "已配置 \(settings.proxyHost):\(settings.proxyPort)"
                : "填好服务器与端口后生效"
        case .ok:
            return "代理可用"
        case .failed(let message):
            return "失败：\(message)"
        }
    }

    // MARK: - 快捷指令 / 分享接入

    private var automationSection: some View {
        TerminalSection("外部入口", footer: "支持 bilisave:// 深链、magnet: 磁力链接、.torrent 文件「用本 App 打开」，以及在快捷指令里把动作放进共享表单。") {
            TerminalNavRow(
                title: "快捷指令与分享",
                subtitle: "从别的 App 直接唤起下载 / 磁力 / 浏览器",
                icon: "square.and.arrow.down.on.square"
            ) {
                ShortcutsHelpView()
            }
        }
    }

    // MARK: - 账号

    private var accountSection: some View {
        TerminalSection("账号", footer: "公开内容可以先直接导入。需要权限时，再登录对应平台。登录凭据保存在本机钥匙串。") {
            TerminalNavRow(title: "WebDAV 连接", subtitle: "连接 NAS 或其他网络目录", icon: "server.rack") {
                WebDAVConnectionsView(connections: app.webDAVConnections)
            }
        }
    }

    // MARK: - 隐私

    private var privacySection: some View {
        TerminalSection("隐私与数据", footer: "日志只记录脱敏后的主机、路径、状态码与耗时；不会记录 Cookie、Authorization、带签名的媒体地址或手机号。当前占用：\(ByteCountFormatter.string(fromByteCount: library.totalBytes(), countStyle: .file))。") {
            TerminalNavRow(
                title: "平台能力与限制",
                subtitle: nil,
                icon: "checklist"
            ) {
                CapabilityMatrixView()
            }

            Toggle(isOn: $settings.allowThirdPartyMirror) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("X 允许第三方兜底")
                    Text("官方接口拿不到媒体时，把推文 ID 交给公开嵌入镜像读取地址（不携带任何 Cookie）")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
            }

            Button(role: .destructive) {
                showClearSessions = true
            } label: {
                Label("退出并清除本地登录数据", systemImage: "key.slash")
            }

            Button(role: .destructive) {
                showClearDownloads = true
            } label: {
                Label("删除全部下载和元数据", systemImage: "trash")
            }
        }
    }

    // MARK: - 关于

    private var aboutSection: some View {
        TerminalSection("关于", footer: "\(Theme.appDisplayName) 是个人侧载工具，用于归档你有权保存的内容。不破解 DRM、不绕过付费墙、不提供地区限制规避，也不代表平台授权第三方下载。") {
            HStack {
                Text("版本")
                Spacer()
                Text(appVersion)
                    .foregroundStyle(Theme.textSecondary)
                    .monospacedDigit()
            }
            TerminalNavRow(
                title: "使用边界与合规说明",
                subtitle: nil,
                icon: "doc.text"
            ) {
                ComplianceDetailView()
            }
        }
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}

struct ComplianceDetailView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("支持范围").font(.headline)
                Text("""
                App 只处理你有权归档或已获得明确授权的内容。对于需要登录、付费、订阅或 DRM 保护的内容，只使用你本人账号在当前权限范围内的能力，不提供任何绕过手段。
                """)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

                Text("明确不做的事").font(.headline)
                ForEach([
                    "不破解 Widevine / FairPlay 等 DRM",
                    "不伪造登录状态或绕过付费墙",
                    "不提供地区限制规避",
                    "不把 Cookie 发送给第三方或媒体 CDN",
                    "不把 App 截图当作原始封面"
                ], id: \.self) { item in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.danger)
                            .padding(.top, 2)
                        Text(item).font(.subheadline)
                    }
                }

                Text("已知限制").font(.headline)
                Text("""
                · 剪贴板无法后台监听，只能在本 App 前台时探测；
                · 后台下载受系统调度影响，App 被强制退出时可能中断；
                · 网页会话登录不等于官方授权，可能过期或触发风控；
                · X / 小红书的解析依赖公开页面元数据，被反爬拦截时会明确报错。
                """)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.pageBackground)
        .navigationTitle("使用边界")
        .navigationBarTitleDisplayMode(.inline)
    }
}
