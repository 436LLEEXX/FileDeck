import Foundation
import WebKit

/// 内置浏览器里跑油猴脚本（UserScript）的引擎。
///
/// 为什么走这条路：网盘直链工具（如 LinkSwift）本质是「在网盘网页里借登录态调 API」。
/// 与其在 App 里重写 9 套鉴权，不如**把网页和脚本都装进 App**——
/// 登录、签名、API 变更全由脚本自己处理，我们只负责：
/// 1. 注入脚本 + 补齐油猴专有 API（GM_*）
/// 2. 拦截脚本触发的下载动作，把直链交回原生下载器
///
/// 实测 LinkSwift 依赖 10 个 GM API、4 个外部库（jQuery / SweetAlert2 / md5 / sha256），
/// 这些都已打包进 App，不依赖运行时 CDN。
@MainActor
final class UserScriptEngine {

    struct Script {
        let name: String
        let version: String
        let matches: [String]
        let requires: [String]
        let source: String
    }

    static let shared = UserScriptEngine()

    private(set) var script: Script?

    var version: String { script?.version ?? "0" }

    private init() {
        script = Self.loadCurrent()
    }

    /// 重新加载（脚本更新后调用）
    func reload() {
        script = Self.loadCurrent()
        AppLog.info(AppLog.app, "用户脚本已重载：v\(script?.version ?? "?")")
    }

    // MARK: - 加载

    /// 优先用 `Documents/Scripts/` 下自动更新下来的版本，没有则回退到 App 内置
    private static func loadCurrent() -> Script? {
        if let cached = try? String(contentsOf: ScriptUpdater.shared.cachedScriptURL, encoding: .utf8),
           !cached.isEmpty {
            return parse(cached)
        }
        let path = Bundle.main.bundlePath + "/user-scripts/linkswift.user.js"
        guard FileManager.default.fileExists(atPath: path),
              let source = try? String(contentsOfFile: path, encoding: .utf8) else {
            AppLog.error(AppLog.app, "用户脚本：未找到 linkswift.user.js")
            dlog("用户脚本：bundle 内找不到 linkswift.user.js")
            return nil
        }
        return parse(source)
    }

    private static func parse(_ source: String) -> Script {
        // 两个坑都要处理：
        // 1. 文件可能带 UTF-8 BOM（\u{FEFF}），会让首行 hasPrefix("//") 失败；
        // 2. **这个脚本用 \r（CR）做行尾**，不统一换成 \n 的话整个脚本会被当成一行，
        //    元信息全埋在中间，@version / @require 一个都提取不到（实测踩过）。
        var cleaned = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if cleaned.hasPrefix("\u{FEFF}") {
            cleaned = String(cleaned.dropFirst())
        }
        dlog("parse: 长度=\(cleaned.count) 首行=\(String(cleaned.prefix(40)).replacingOccurrences(of: "\n", with: "⏎"))")
        var name = "UserScript"
        var version = "0"
        var matches: [String] = []
        var requires: [String] = []

        for line in cleaned.split(separator: "\n", omittingEmptySubsequences: false).prefix(150) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("//") else { continue }
            let body = text.dropFirst(2).trimmingCharacters(in: .whitespaces)
            // 注意 "@namespace".hasPrefix("@name") 为 true，必须带分隔符匹配
            if body.hasPrefix("@name ") || body.hasPrefix("@name\t") {
                name = body.replacingOccurrences(of: "@name", with: "").trimmingCharacters(in: .whitespaces)
            } else if body.hasPrefix("@version") {
                version = body.replacingOccurrences(of: "@version", with: "").trimmingCharacters(in: .whitespaces)
            } else if body.hasPrefix("@match") {
                matches.append(body.replacingOccurrences(of: "@match", with: "").trimmingCharacters(in: .whitespaces))
            } else if body.hasPrefix("@require") {
                requires.append(body.replacingOccurrences(of: "@require", with: "").trimmingCharacters(in: .whitespaces))
            }
        }
        return Script(name: name, version: version, matches: matches, requires: requires, source: source)
    }

    // MARK: - 依赖

    /// 把 `@require` 的远程地址映射到本地打包文件（离线可用，避免 CDN 卡住）
    private static func localDependency(for remote: String) -> String? {
        let name: String
        if remote.contains("jquery") {
            name = "jquery.min.js"
        } else if remote.contains("sweetalert2") {
            name = "sweetalert2.min.js"
        } else if remote.contains("js-md5") || remote.contains("/md5") {
            name = "md5.min.js"
        } else if remote.contains("sha256") {
            name = "sha256.js"
        } else {
            return nil
        }
        // 注意：不能用 url(forResource:withExtension:nil) —— name 里已经带 ".min.js"，
        // 会被当成完整文件名去找而失败（这就是 jQuery 一直没加载的原因）。
        let path = Bundle.main.bundlePath + "/user-scripts/deps/" + name
        guard FileManager.default.fileExists(atPath: path),
              let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            dlog("依赖加载失败：\(name)")
            return nil
        }
        dlog("依赖已加载：\(name) \(text.count) 字符")
        return text
    }

    // MARK: - GM shim

    /// GM_* 的 polyfill。油猴提供的特权 API，在 WKWebView 里用 localStorage / 原生代理模拟。
    static func gmShim(version: String, scriptName: String) -> String {
        """
        (function() {
          if (window.__biliSaveGMReady) return;
          window.__biliSaveGMReady = true;

          const PREFIX = 'gm.';
          window.GM_getValue = function(key, def) {
            try {
              const raw = localStorage.getItem(PREFIX + key);
              if (raw === null) return def;
              return JSON.parse(raw);
            } catch (e) { return def; }
          };
          window.GM_setValue = function(key, value) {
            try { localStorage.setItem(PREFIX + key, JSON.stringify(value)); } catch (e) {}
          };
          window.GM_deleteValue = function(key) {
            try { localStorage.removeItem(PREFIX + key); } catch (e) {}
          };
          window.GM_setClipboard = function(text) {
            try { navigator.clipboard.writeText(text); } catch (e) {}
          };
          window.GM_openInTab = function(url) { window.open(url, '_blank'); };

          window.__gmMenuCommands = window.__gmMenuCommands || [];
          window.GM_registerMenuCommand = function(name, fn) {
            window.__gmMenuCommands.push({ name: name, fn: fn });
          };

          window.GM_info = {
            script: {
              name: \(jsString(scriptName)),
              version: \(jsString(version)),
              description: '',
              matches: []
            },
            scriptHandler: 'BiliSavePro',
            version: '1.0'
          };

          // 跨域请求走原生代理（网页 fetch 会被 CORS 拦，网盘 API 常是跨域）
          window.__gmXHRCallbacks = window.__gmXHRCallbacks || {};
          window.GM_xmlhttpRequest = function(opts) {
            const id = 'xhr_' + Date.now() + '_' + Math.random().toString(36).slice(2, 8);
            window.__gmXHRCallbacks[id] = opts;
            try {
              window.webkit.messageHandlers.gmXHR.postMessage({
                id: id,
                url: opts.url,
                method: opts.method || 'GET',
                headers: opts.headers || {},
                data: opts.data || null
              });
            } catch (e) {
              // 没有原生通道时退回 fetch
              fetch(opts.url, { method: opts.method || 'GET', headers: opts.headers, credentials: 'include' })
                .then(function(r) { return r.text().then(function(t) {
                  opts.onload && opts.onload({ status: r.status, responseText: t });
                }); })
                .catch(function(err) { opts.onerror && opts.onerror(err); });
            }
          };

          window.GM_getResourceText = function(name) {
            return (window.__gmResources && window.__gmResources[name]) || '';
          };

          window.unsafeWindow = window;

          // ---- 关键：拦截下载，把直链交回原生 ----
          function report(url, source) {
            if (!url) return;
            try {
              window.webkit.messageHandlers.biliSaveLink.postMessage({
                url: String(url),
                source: source
              });
            } catch (e) {}
          }

          const originalClick = HTMLAnchorElement.prototype.click;
          HTMLAnchorElement.prototype.click = function() {
            try {
              const href = this.href || '';
              const looksLikeFile = this.hasAttribute('download')
                || /\\.(zip|rar|7z|tar|gz|mp4|mkv|avi|mov|mp3|flac|pdf|apk|exe|iso|dmg|docx?|xlsx?|pptx?)(\\?|$)/i.test(href);
              if (looksLikeFile) report(href, 'anchor');
            } catch (e) {}
            return originalClick.apply(this, arguments);
          };

          const originalOpen = window.open;
          window.open = function(url) {
            if (url) report(url, 'window.open');
            return originalOpen.apply(window, arguments);
          };

          try {
            const originalAssign = location.assign.bind(location);
            location.assign = function(url) {
              report(url, 'location.assign');
              return originalAssign(url);
            };
          } catch (e) {}

          // ---- 诊断：把页面 console 的错误转给原生 ----
          try {
            const originalError = console.error;
            console.error = function() {
              try {
                window.webkit.messageHandlers.diag?.postMessage({
                  level: 'error',
                  text: Array.from(arguments).map(String).join(' ')
                });
              } catch (e) {}
              return originalError.apply(console, arguments);
            };
          } catch (e) {}

          // 启动标记，原生侧可以查它确认脚本环境就绪
          window.__biliSaveGMReady = true;
        })();
        """
    }

    private static func jsString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// 生成需要注入的全部 user script（依赖 → shim → 脚本本体）
    func makeUserScripts() -> [WKUserScript] {
        dlog("makeUserScripts: script=\(script != nil) requires=\(script?.requires.count ?? -1) version=\(version)")
        var scripts: [WKUserScript] = []

        if let script {
            for remote in script.requires {
                guard let source = Self.localDependency(for: remote) else { continue }
                scripts.append(WKUserScript(
                    source: Self.onSupportedHost(source),
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                ))
            }
        }

        scripts.append(WKUserScript(
            source: Self.onSupportedHost(Self.gmShim(version: version, scriptName: script?.name ?? "UserScript")),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        if let script {
            scripts.append(WKUserScript(
                source: Self.onSupportedHost(script.source),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
        }
        return scripts
    }

    private nonisolated static let supportedHosts = [
        "pan.baidu.com", "yun.baidu.com", "openapi.baidu.com",
        "alipan.com", "aliyundrive.com",
        "yun.139.com", "caiyun.139.com", "cloud.189.cn",
        "pan.xunlei.com", "pan.quark.cn", "drive.uc.cn",
        "123pan.com", "123pan.cn", "123684.com", "123865.com", "123952.com", "123912.com",
    ]

    nonisolated static func permitsScripts(at url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url?.host?.lowercased() else { return false }
        return supportedHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    func shouldInject(url: URL?) -> Bool { Self.permitsScripts(at: url) }

    private static func onSupportedHost(_ source: String) -> String {
        let hosts = supportedHosts.map(jsString).joined(separator: ",")
        return """
        if ((location.protocol === "https:" || location.protocol === "http:") &&
            [\(hosts)].some(host => location.hostname === host || location.hostname.endsWith("." + host))) {
        \(source)
        }
        """
    }
}
