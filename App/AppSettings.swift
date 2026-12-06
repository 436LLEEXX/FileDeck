import Foundation
import Combine

/// 用户偏好。全部落在 UserDefaults，不含任何凭证。
@MainActor
final class AppSettings: ObservableObject {

    private enum Key {
        static let autoReadClipboard = "settings.autoReadClipboard"
        static let preferredQuality = "settings.preferredQuality"
        static let maxRedirects = "settings.maxRedirects"
        static let requestTimeout = "settings.requestTimeout"
        static let saveCoverByDefault = "settings.saveCoverByDefault"
        static let saveDownloadedVideosToPhotos = "settings.saveDownloadedVideosToPhotos"
        static let coverFormat = "settings.coverFormat"
        static let allowBackgroundDownload = "settings.allowBackgroundDownload"
        static let allowThirdPartyMirror = "settings.allowThirdPartyMirror"
        static let backgroundDownloadEnabled = "settings.backgroundDownloadEnabled"
        /// 直链分段下载（IDM 式）。默认开：只对支持 Range 的服务器生效，不支持会自动回退。
        static let multiThreadDownload = "settings.multiThreadDownload"
        /// 仅 Wi-Fi 下载 BT（蜂窝网络下自动暂停，回到 Wi-Fi 恢复）
        static let wifiOnlyDownload = "settings.wifiOnlyDownload"
        /// BT 下行限速（KB/s），0 = 不限
        static let downloadLimitKBps = "settings.downloadLimitKBps"
        /// BT 上行限速（KB/s），0 = 不限
        static let uploadLimitKBps = "settings.uploadLimitKBps"
        /// 下载失败自动重试一次（403/412 直链过期场景）
        static let autoRetryFailedDownload = "settings.autoRetryFailedDownload"
        /// 直链分段数（1–8），仅对支持 Range 的服务器生效
        static let segmentCount = "settings.segmentCount"
        /// 直链同时下载数（1–4）
        static let maxConcurrentDirect = "settings.maxConcurrentDirect"
        // 代理（键名与 ProxyStore 保持一致，两边读写同一份）
        static let proxyEnabled = "settings.proxyEnabled"
        static let proxyKind = "settings.proxyKind"
        static let proxyHost = "settings.proxyHost"
        static let proxyPort = "settings.proxyPort"
        static let proxyUsername = "settings.proxyUsername"
        /// 首页布局（终端墙 / 桌面 / 经典表单）
        /// 旧开关，保留兼容
        static let didOnboard = "settings.didOnboard"
    }

    private let defaults: UserDefaults

    /// 前台自动读取剪贴板。默认关闭（需求：默认仅提示，由用户点 PasteButton 导入）。
    @Published var autoReadClipboard: Bool {
        didSet { defaults.set(autoReadClipboard, forKey: Key.autoReadClipboard) }
    }

    /// 默认画质偏好
    @Published var preferredQuality: QualityPreference {
        didSet { defaults.set(preferredQuality.rawValue, forKey: Key.preferredQuality) }
    }

    /// 短链展开的最大重定向次数
    @Published var maxRedirects: Int {
        didSet { defaults.set(maxRedirects, forKey: Key.maxRedirects) }
    }

    /// 单次请求超时（秒）
    @Published var requestTimeout: Double {
        didSet { defaults.set(requestTimeout, forKey: Key.requestTimeout) }
    }

    /// 下载视频时默认同时保存封面
    @Published var saveCoverByDefault: Bool {
        didSet { defaults.set(saveCoverByDefault, forKey: Key.saveCoverByDefault) }
    }

    @Published var saveDownloadedVideosToPhotos: Bool {
        didSet { defaults.set(saveDownloadedVideosToPhotos, forKey: Key.saveDownloadedVideosToPhotos) }
    }

    /// 封面格式：原始 / jpg / heic（P5 预留，当前只做原始）
    @Published var coverFormat: CoverFormat {
        didSet { defaults.set(coverFormat.rawValue, forKey: Key.coverFormat) }
    }

    @Published var allowBackgroundDownload: Bool {
        didSet { defaults.set(allowBackgroundDownload, forKey: Key.allowBackgroundDownload) }
    }

    /// X 的第三方嵌入镜像兜底。
    ///
    /// 只在「官方嵌入接口 + 通用引擎」都拿不到媒体时才会用到，正常推文不会经过第三方。
    /// 关闭后，X 遇到需要登录/年龄确认的内容会直接报「需要登录」，而不是绕道。
    @Published var allowThirdPartyMirror: Bool {
        didSet { defaults.set(allowThirdPartyMirror, forKey: Key.allowThirdPartyMirror) }
    }

    /// BT/磁力下载时是否在后台保活。
    ///
    /// iOS 26 及以上使用系统持续后台任务，其进度界面由 iOS 显示。
    /// 可随时切换，改动立即生效。
    @Published var backgroundDownloadEnabled: Bool {
        didSet { defaults.set(backgroundDownloadEnabled, forKey: Key.backgroundDownloadEnabled) }
    }

    /// 直链分段下载（IDM 式多连接）。
    ///
    /// 实测：不是所有服务器都吃这套。单连接不限速的服务器上，多连接反而可能被限并发
    /// （清华镜像实测：单连接 6.65 MB/s，4 段并行只有 1.06 MB/s）。
    /// 所以**默认关闭**；打开后若前 8 秒总进度低于 5MB，会自动取消并回退单连接。
    @Published var multiThreadDownload: Bool {
        didSet { defaults.set(multiThreadDownload, forKey: Key.multiThreadDownload) }
    }

    /// 仅 Wi-Fi 下载 BT：蜂窝网络下自动暂停，回到 Wi-Fi 自动恢复。
    @Published var wifiOnlyDownload: Bool {
        didSet { defaults.set(wifiOnlyDownload, forKey: Key.wifiOnlyDownload) }
    }

    /// BT 下行限速（KB/s），0 表示不限。**修改后下次启动 App 生效**。
    @Published var downloadLimitKBps: Int {
        didSet { defaults.set(downloadLimitKBps, forKey: Key.downloadLimitKBps) }
    }

    /// BT 上行限速（KB/s），0 表示不限。BT 靠互相上传换取下载，限太低会拖慢自己。
    @Published var uploadLimitKBps: Int {
        didSet { defaults.set(uploadLimitKBps, forKey: Key.uploadLimitKBps) }
    }

    /// 下载失败自动重试一次（直链过期 403/412 时重连再试）
    @Published var autoRetryFailedDownload: Bool {
        didSet { defaults.set(autoRetryFailedDownload, forKey: Key.autoRetryFailedDownload) }
    }

    /// 直链分段数。网盘类站点会被强制压到 2 段（见 DirectDownloader.segments）。
    @Published var segmentCount: Int {
        didSet {
            let clamped = min(max(segmentCount, 1), 8)
            if clamped != segmentCount { segmentCount = clamped; return }
            defaults.set(segmentCount, forKey: Key.segmentCount)
        }
    }

    /// 直链同时下载数
    @Published var maxConcurrentDirect: Int {
        didSet {
            let clamped = min(max(maxConcurrentDirect, 1), 4)
            if clamped != maxConcurrentDirect { maxConcurrentDirect = clamped; return }
            defaults.set(maxConcurrentDirect, forKey: Key.maxConcurrentDirect)
        }
    }

    // MARK: 代理（密码在 Keychain，见 ProxyStore）

    @Published var proxyEnabled: Bool {
        didSet { defaults.set(proxyEnabled, forKey: Key.proxyEnabled) }
    }

    @Published var proxyKind: ProxyConfig.Kind {
        didSet { defaults.set(proxyKind.rawValue, forKey: Key.proxyKind) }
    }

    @Published var proxyHost: String {
        didSet { defaults.set(proxyHost, forKey: Key.proxyHost) }
    }

    @Published var proxyPort: Int {
        didSet { defaults.set(proxyPort, forKey: Key.proxyPort) }
    }

    @Published var proxyUsername: String {
        didSet { defaults.set(proxyUsername, forKey: Key.proxyUsername) }
    }

    var proxyConfig: ProxyConfig {
        ProxyConfig(
            enabled: proxyEnabled,
            kind: proxyKind,
            host: proxyHost,
            port: proxyPort,
            username: proxyUsername,
            password: ProxyStore.password()
        )
    }

    let homeStyle = HomeStyle.charcoal

    enum HomeStyle {
        case charcoal, terminal, desktop, classic
    }

    @Published var didOnboard: Bool {
        didSet { defaults.set(didOnboard, forKey: Key.didOnboard) }
    }

    enum CoverFormat: String, CaseIterable, Identifiable {
        case original
        case jpeg
        case heic

        var id: String { rawValue }
        var label: String {
            switch self {
            case .original: return "原始格式"
            case .jpeg: return "JPG"
            case .heic: return "HEIC"
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.autoReadClipboard = defaults.bool(forKey: Key.autoReadClipboard)
        self.preferredQuality = QualityPreference(rawValue: defaults.string(forKey: Key.preferredQuality) ?? "") ?? .best
        let storedRedirects = defaults.integer(forKey: Key.maxRedirects)
        self.maxRedirects = storedRedirects == 0 ? 5 : min(max(storedRedirects, 1), 10)
        let storedTimeout = defaults.double(forKey: Key.requestTimeout)
        self.requestTimeout = storedTimeout == 0 ? 20 : min(max(storedTimeout, 5), 60)
        self.saveCoverByDefault = defaults.object(forKey: Key.saveCoverByDefault) as? Bool ?? true
        self.saveDownloadedVideosToPhotos = defaults.bool(forKey: Key.saveDownloadedVideosToPhotos)
        self.coverFormat = CoverFormat(rawValue: defaults.string(forKey: Key.coverFormat) ?? "") ?? .original
        self.allowBackgroundDownload = defaults.object(forKey: Key.allowBackgroundDownload) as? Bool ?? false
        self.allowThirdPartyMirror = defaults.object(forKey: Key.allowThirdPartyMirror) as? Bool ?? true
        self.backgroundDownloadEnabled = defaults.object(forKey: Key.backgroundDownloadEnabled) as? Bool ?? true
        self.multiThreadDownload = defaults.object(forKey: Key.multiThreadDownload) as? Bool ?? true
        self.wifiOnlyDownload = defaults.object(forKey: Key.wifiOnlyDownload) as? Bool ?? true
        self.downloadLimitKBps = defaults.integer(forKey: Key.downloadLimitKBps)
        self.uploadLimitKBps = defaults.integer(forKey: Key.uploadLimitKBps)
        self.autoRetryFailedDownload = defaults.object(forKey: Key.autoRetryFailedDownload) as? Bool ?? true
        let storedSegments = defaults.integer(forKey: Key.segmentCount)
        self.segmentCount = storedSegments == 0 ? 4 : min(max(storedSegments, 1), 8)
        let storedConcurrent = defaults.integer(forKey: Key.maxConcurrentDirect)
        self.maxConcurrentDirect = storedConcurrent == 0 ? 2 : min(max(storedConcurrent, 1), 4)
        self.proxyEnabled = defaults.bool(forKey: Key.proxyEnabled)
        self.proxyKind = ProxyConfig.Kind(rawValue: defaults.string(forKey: Key.proxyKind) ?? "") ?? .http
        self.proxyHost = defaults.string(forKey: Key.proxyHost) ?? ""
        self.proxyPort = defaults.integer(forKey: Key.proxyPort)
        self.proxyUsername = defaults.string(forKey: Key.proxyUsername) ?? ""
        self.didOnboard = defaults.bool(forKey: Key.didOnboard)
        AppAppearance.apply(homeStyle)
    }

    var urlPolicy: URLGuard {
        URLGuard(maxRedirects: maxRedirects)
    }
}
