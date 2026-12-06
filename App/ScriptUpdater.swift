import Foundation

/// 油猴脚本的自动更新。
///
/// 策略（保守优先）：
/// - 启动后在后台拉远端脚本，**只读前面的元信息块判断 `@version`**
/// - 比本地新才整份下载，覆盖到 `Documents/Scripts/`
/// - 任何一步失败都静默回退到「内置版本」，绝不影响主流程
@MainActor
final class ScriptUpdater: ObservableObject {

    static let shared = ScriptUpdater()

    /// GitHub raw 地址（文件名带中文，需要百分号编码）
    private let remoteURL = URL(
        string: "https://raw.githubusercontent.com/hmjz100/LinkSwift/main/%EF%BC%88%E6%94%B9%EF%BC%89%E7%BD%91%E7%9B%98%E7%9B%B4%E9%93%BE%E4%B8%8B%E8%BD%BD%E5%8A%A9%E6%89%8B.user.js"
    )

    @Published private(set) var lastCheckMessage: String?

    var scriptsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Scripts", isDirectory: true)
    }

    /// 下载下来的脚本（存在就用它，否则用 App 内置的）
    var cachedScriptURL: URL {
        scriptsDirectory.appendingPathComponent("linkswift.user.js")
    }

    private init() {}

    // MARK: - 检查更新

    /// 上次真正发请求的时间。启动时和打开浏览器时都会调进来，10 分钟内不重复拉。
    private var lastCheckedAt: Date?

    func checkForUpdate(force: Bool = false) async {
        if !force, let last = lastCheckedAt, Date().timeIntervalSince(last) < 600 {
            dlog("脚本更新：10 分钟内已检查过，跳过")
            return
        }
        lastCheckedAt = Date()
        dlog("脚本更新：开始检查（本地 v\(UserScriptEngine.shared.version)）")
        guard let remoteURL else {
            dlog("脚本更新：远端地址无效")
            return
        }
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData

        dlog("脚本更新：请求 \(remoteURL.lastPathComponent.prefix(40))…")

        let payload: (Data, URLResponse)
        do {
            payload = try await URLSession.shared.data(for: request)
        } catch {
            lastCheckMessage = "更新检查失败（网络）"
            AppLog.info(AppLog.app, "用户脚本：更新检查失败，继续用本地版本")
            dlog("脚本更新：网络失败（\(error.localizedDescription)），用本地 v\(UserScriptEngine.shared.version)")
            return
        }

        let (data, response) = payload
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            lastCheckMessage = "更新检查失败（HTTP \(code)）"
            dlog("脚本更新：HTTP \(code)，用本地版本")
            return
        }
        guard let text = String(data: data, encoding: .utf8) else {
            lastCheckMessage = "远端脚本文本解析失败"
            dlog("脚本更新：远端脚本文本解析失败（\(data.count) 字节）")
            return
        }
        dlog("脚本更新：远端 \(data.count) 字节，v\(Self.version(in: text) ?? "?")（本地 v\(UserScriptEngine.shared.version)）")

        guard let remoteVersion = Self.version(in: text) else {
            lastCheckMessage = "远端脚本格式异常"
            return
        }

        let localVersion = UserScriptEngine.shared.version
        if remoteVersion.compare(localVersion, options: .numeric) != .orderedDescending {
            lastCheckMessage = "已是最新 v\(localVersion)"
            AppLog.info(AppLog.app, "用户脚本：已是最新 v\(localVersion)")
            dlog("脚本更新：已是最新 v\(localVersion)（远端 v\(remoteVersion)）")
            return
        }

        // 版本更新，落盘
        do {
            try FileManager.default.createDirectory(at: scriptsDirectory, withIntermediateDirectories: true)
            try data.write(to: cachedScriptURL, options: .atomic)
            UserScriptEngine.shared.reload()
            lastCheckMessage = "已更新到 v\(remoteVersion)"
            AppLog.info(AppLog.app, "用户脚本：v\(localVersion) → v\(remoteVersion)")
            dlog("脚本更新：v\(localVersion) → v\(remoteVersion) 已落盘")
        } catch {
            lastCheckMessage = "写入失败：\(error.localizedDescription)"
            AppLog.error(AppLog.app, "用户脚本更新写入失败：\(error.localizedDescription)")
        }
    }

    /// 从脚本文本里读 `@version`
    ///
    /// 注意：上游脚本用的是 **CRLF 换行**，而 Swift 把 `\r\n` 视为**单个 Character**，
    /// `split(separator: "\n")` 一条都切不开（整份 542KB 会变成「一行」），
    /// 所以必须用 `components(separatedBy: .newlines)` 或先归一化换行符。
    private static func version(in text: String) -> String? {
        var normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalized.hasPrefix("\u{FEFF}") {
            normalized = String(normalized.dropFirst())
        }
        let lines = normalized.components(separatedBy: .newlines)
        for line in lines.prefix(150) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("//") else { continue }
            let body = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard body.hasPrefix("@version ") || body.hasPrefix("@version\t") else { continue }
            return body.dropFirst("@version".count).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}
