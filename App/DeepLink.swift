import Foundation

/// 外部入口（快捷指令 / 分享扩展 / 其它 App 的「用 … 打开」）能触发的动作。
///
/// 设计原则：**每一种能力都要有独立的入口**，而不是只往首页塞一段文本。
/// 这样快捷指令里可以直接写「用 FileDeck 下磁力」「用 FileDeck 打开网盘」。
enum AppRoute: Equatable {
    /// 交给首页识别并解析（视频页链接、网盘直链）
    case save(String)
    case importDraft(String)
    /// 直接进磁力页解析
    case magnet(String)
    /// 直接导入 .torrent 文件
    case torrentFile(URL)
    case archiveFile(URL)
    /// 打开内置浏览器（可选起始地址，nil = 网盘首页）
    case browser(String?)
    /// 取剪贴板里的内容再分流
    case paste
    /// 只切换页面：home / bt / queue / library / settings
    case tab(String)
}

/// 深链解析。
///
/// 支持的写法（大小写不敏感，参数名 url / link / text 任选）：
///
///     bilisave://save?url=https%3A%2F%2Fwww.bilibili.com%2Fvideo%2FBVxxx
///     bilisave://magnet?url=magnet%3A%3Fxt%3Durn%3Abtih%3A…
///     bilisave://browser?url=https%3A%2F%2Fpan.baidu.com%2Fdisk%2Fmain
///     bilisave://paste                 读剪贴板
///     bilisave://tab?name=bt           切到磁力页
///     magnet:?xt=urn:btih:…            其它 App / 浏览器直接唤起
///     file:///…/xxx.torrent            「用 FileDeck 打开」种子文件
enum DeepLink {

    /// `bilisave` 是老名字，保留兼容已有的快捷指令；`shiliu` 是新名字。
    static let scheme = "bilisave"
    static let schemes: Set<String> = ["bilisave", "shiliu"]
    private static let shareScheme = "filedeck-download"

    static func route(from url: URL) -> AppRoute? {
        // 1. 种子文件（文件 App / 其它 App 的「打开方式」）
        if url.isFileURL {
            if url.pathExtension.lowercased() == "torrent" { return .torrentFile(url) }
            return ArchiveTool.suffix(url) == nil ? nil : .archiveFile(url)
        }

        // 2. 磁力链接直接唤起（注册了 magnet: scheme）
        if url.scheme?.lowercased() == "magnet" {
            return .magnet(url.absoluteString)
        }

        guard let rawScheme = url.scheme?.lowercased() else { return nil }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = (comps?.host ?? "").lowercased()

        func value(_ names: [String]) -> String? {
            for name in names {
                if let v = comps?.queryItems?.first(where: { $0.name.lowercased() == name })?.value,
                   !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return v
                }
            }
            return nil
        }

        if rawScheme == shareScheme {
            guard host == "import", let text = value(["text", "url", "link"]) else { return nil }
            return .importDraft(text)
        }
        guard schemes.contains(rawScheme) else { return nil }

        switch host {
        case "import":
            return value(["text", "url", "link"]).map(AppRoute.importDraft)

        case "magnet", "bt", "torrent":
            guard let m = value(["url", "magnet", "link"]) else { return nil }
            return m.lowercased().hasPrefix("magnet:") ? .magnet(m) : .torrentFile(URL(fileURLWithPath: m))

        case "browser", "web", "safari":
            return .browser(value(["url", "link"]))

        case "paste", "clipboard":
            return .paste

        case "tab", "open":
            if let t = value(["name", "tab"]) { return .tab(t.lowercased()) }
            let path = comps?.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
            return path.isEmpty ? nil : .tab(path.lowercased())

        case "save", "":
            if let p = value(["url", "link", "text"]) {
                return p.lowercased().hasPrefix("magnet:") ? .magnet(p) : .save(p)
            }
            // bilisave://<百分号编码的链接>
            let raw = (comps?.path ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let decoded = raw.removingPercentEncoding, !decoded.isEmpty {
                return decoded.lowercased().hasPrefix("magnet:") ? .magnet(decoded) : .save(decoded)
            }
            return .paste

        default:
            // bilisave://www.bilibili.com/video/BVxxx 这种把域名当 host 的写法
            if host.contains(".") {
                let path = comps?.path ?? ""
                return .save("https://" + host + path)
            }
            if let p = value(["url", "link", "text"]) { return .save(p) }
            return nil
        }
    }

    /// 把一段文本（剪贴板 / 其它 App 分享出来的文案）归类成路由
    static func route(fromText text: String) -> AppRoute {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("magnet:") {
            return .magnet(trimmed)
        }
        return .save(trimmed)
    }

    /// 给「快捷指令 / 分享」说明页用的现成模板
    struct Template: Identifiable {
        let id = UUID()
        let title: String
        let detail: String
        let url: String
    }

    static let templates: [Template] = [
        Template(
            title: "保存链接（自动识别平台）",
            detail: "把参数换成快捷指令里的「输入」即可",
            url: "bilisave://save?url=[链接]"
        ),
        Template(
            title: "磁力下载",
            detail: "直接进磁力页解析，解析完会先让你勾选文件",
            url: "bilisave://magnet?url=magnet:?xt=urn:btih:[HASH]"
        ),
        Template(
            title: "打开内置浏览器",
            detail: "不填 url 就是网盘首页；可用来跑 LinkSwift 脚本",
            url: "bilisave://browser?url=https://pan.baidu.com/disk/main"
        ),
        Template(
            title: "读剪贴板",
            detail: "复制了链接之后一键丢进来",
            url: "bilisave://paste"
        ),
        Template(
            title: "切到磁力页",
            detail: "只跳页面，不做别的",
            url: "bilisave://tab?name=bt"
        ),
    ]
}

extension Notification.Name {
    /// 打开内置浏览器（object 是可选起始地址 String）
    static let openBrowser = Notification.Name("com.bilisave.openBrowser")
    /// 切换底部标签页（object 是 home / bt / queue / library / settings）
    static let switchTab = Notification.Name("com.bilisave.switchTab")
}
