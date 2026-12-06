import UIKit
import UniformTypeIdentifiers

/// 分享扩展：把别的 App 分享出来的链接 / 文本 / 磁力，直接交给主 App 处理。
///
/// 关键点：
/// - **不需要 App Group**：扩展只是把内容拼成 `bilisave://` 深链交给主 App，
///   不共享文件容器，免费开发者证书也能签名（每个 .appex 各占一个 App ID）。
/// - 打开主 App 用两步：先试官方的 `extensionContext.open`，不行再走 responder chain 的
///   `openURL:`（分享扩展里 `extensionContext.open` 在部分系统版本会被拒绝）。
final class ShareViewController: UIViewController {

    private var handled = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !handled else { return }
        handled = true
        collect()
    }

    // MARK: - 取内容

    private func collect() {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem], !items.isEmpty else {
            finish(cancelled: true)
            return
        }

        let providers = items.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else {
            // 有些 App 只给 attributedContentText
            let text = items.compactMap { $0.attributedContentText?.string }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { finish(cancelled: true) } else { deliver(text: text) }
            return
        }

        // 优先级：URL > 纯文本（磁力通常以文本形式分享）
        if let p = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) {
            p.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { [weak self] item, _ in
                var value: String?
                if let url = item as? URL { value = url.absoluteString }
                else if let data = item as? Data { value = String(data: data, encoding: .utf8) }
                else if let s = item as? String { value = s }
                DispatchQueue.main.async {
                    if let value, !value.isEmpty { self?.deliver(text: value) }
                    else { self?.fallbackText(items) }
                }
            }
            return
        }

        if let p = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) {
            p.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { [weak self] item, _ in
                let value = (item as? String) ?? (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
                DispatchQueue.main.async {
                    if let value, !value.isEmpty { self?.deliver(text: value) }
                    else { self?.fallbackText(items) }
                }
            }
            return
        }

        fallbackText(items)
    }

    private func fallbackText(_ items: [NSExtensionItem]) {
        let text = items.compactMap { $0.attributedContentText?.string }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { finish(cancelled: true) } else { deliver(text: text) }
    }

    // MARK: - 交给主 App

    private func deliver(text raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { finish(cancelled: true); return }

        let route: String
        if text.lowercased().hasPrefix("magnet:") {
            route = "bilisave://magnet?url=" + encode(text)
        } else if let first = firstURL(in: text) {
            route = "bilisave://save?url=" + encode(first)
        } else {
            route = "bilisave://save?url=" + encode(text)
        }

        guard let url = URL(string: route) else { finish(cancelled: true); return }
        open(url)
    }

    /// 分享文案里通常混着标题和链接，取第一个 http(s) 链接
    private func firstURL(in text: String) -> String? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        let match = detector.firstMatch(in: text, options: [], range: range)
        guard let url = match?.url, url.scheme?.hasPrefix("http") == true else { return nil }
        return url.absoluteString
    }

    private func encode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&?=+#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func open(_ url: URL) {
        // 1) 官方接口
        extensionContext?.open(url) { [weak self] success in
            if success {
                self?.finish(cancelled: false)
            } else {
                DispatchQueue.main.async { self?.openViaResponderChain(url) }
            }
        }
    }

    /// 2) 兜底：沿响应链找能处理 openURL: 的对象（分享扩展里常用）
    private func openViaResponderChain(_ url: URL) {
        var responder: UIResponder? = self
        let selector = sel_registerName("openURL:")
        while let current = responder {
            if current.responds(to: selector) {
                current.perform(selector, with: url)
                finish(cancelled: false)
                return
            }
            responder = current.next
        }
        finish(cancelled: true)
    }

    private func finish(cancelled: Bool) {
        if cancelled {
            extensionContext?.cancelRequest(withError: NSError(
                domain: "com.bilisave.share",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "没有可分享的内容"]
            ))
        } else {
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }
}
