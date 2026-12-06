import Foundation
import UIKit
import WebKit

/// 小红书页面加载器。
///
/// 为什么必须用 WKWebView：
/// 小红书的 `xhs_sec_server` 会按 **TLS 指纹**拦截非浏览器客户端——纯 URLSession/curl
/// 请求笔记页会被 302 到 `/404/sec_xxx`，而系统浏览器内核发出的握手是正常 Safari 指纹，
/// 页面能正常渲染。桌面端的 XHS-Downloader 用 curl_cffi 模拟 Chrome 指纹解决同一问题，
/// iOS 上无法改 TLS 库，所以用 WKWebView 是最直接、也最"不作弊"的方式：
/// 它就是一个真实浏览器在访问公开页面，不伪造任何东西。
///
/// 代价：解析耗时约 3–8 秒，且必须短暂创建 WebView（1×1，几乎不可见）。
@MainActor
final class XHSWebLoader {

    private var isBusy = false

    /// 加载笔记页并取出 `window.__INITIAL_STATE__.note.noteDetailMap[*].note`
    func loadNote(url: URL, timeout: TimeInterval = 25) async throws -> [String: Any] {
        while isBusy {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        isBusy = true
        defer { isBusy = false }

        let webView = makeWebView()
        defer { teardown(webView) }

        AppLog.info(AppLog.media, "小红书：用内置浏览器加载 \(url.host ?? "-")\(url.path)")
        webView.load(URLRequest(url: url))

        // 给导航留出启动时间，再进入轮询
        try await Task.sleep(nanoseconds: 700_000_000)

        let deadline = Date().addingTimeInterval(timeout)
        var attempts = 0
        while Date() < deadline {
            attempts += 1
            if let note = try? await extractNote(from: webView), !note.isEmpty {
                AppLog.info(AppLog.media, "小红书：第 \(attempts) 次轮询拿到笔记数据")
                return note
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }

        // 区分「被拦截」和「单纯超时」
        if let title = try? await evaluate(webView, script: "document.title") as? String,
           title.contains("不见了") || title.contains("登录") {
            throw SourceFailure.needsLogin(platform: .xiaohongshu)
        }
        throw SourceFailure.noPlayableStream("页面加载超时，未获取到笔记数据（笔记可能已删除或需要登录）")
    }

    // MARK: - 页面

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // 复用默认数据存储，用户在小红书登录过的话 Cookie 会带上
        configuration.websiteDataStore = .default()

        let webView = WKWebView(frame: CGRect(x: -2, y: -2, width: 1, height: 1), configuration: configuration)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.01

        // 必须加入视图层级，否则 WebKit 可能不执行页面脚本
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
            window.addSubview(webView)
        }
        return webView
    }

    private func teardown(_ webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
    }

    private func extractNote(from webView: WKWebView) async throws -> [String: Any]? {
        let script = """
        (function(){
          try {
            var st = window.__INITIAL_STATE__;
            if (!st || !st.note || !st.note.noteDetailMap) return "";
            var map = st.note.noteDetailMap;
            var ids = Object.keys(map);
            for (var i = 0; i < ids.length; i++) {
              var item = map[ids[i]];
              if (item && item.note) { return JSON.stringify(item.note); }
            }
            return "";
          } catch (e) { return ""; }
        })()
        """
        let result = try await evaluate(webView, script: script)
        guard let text = result as? String, !text.isEmpty, text != "null",
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private func evaluate(_ webView: WKWebView, script: String) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result)
                }
            }
        }
    }
}
